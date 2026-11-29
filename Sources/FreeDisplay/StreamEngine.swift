import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import QuartzCore
import ScreenCaptureKit

/// Streams one display's picture (a FreeDisplay virtual display) into a borderless full-screen window on another
/// display. Unlike mirroring, the target keeps its own desktop and mode: nothing here changes the display
/// configuration, it only captures with ScreenCaptureKit and draws the frames, aspect-fit, in a window.
///
/// Screen Recording permission is asked for only when a stream starts. The stream stops, and its window closes, when
/// the user presses Esc on it or stops it from the panel, when either display goes away, or when capture fails.
/// SDR only: HDR content is captured and shown as SDR.
@MainActor
public final class StreamEngine {
    public static let shared = StreamEngine()

    public enum State: Equatable {
        case idle
        case starting
        case streaming(source: CGDirectDisplayID, target: CGDirectDisplayID)
    }

    /// A display that can be streamed from or to.
    public struct Endpoint: Identifiable, Equatable {
        public let id: CGDirectDisplayID
        public let name: String
        public let pixelWidth: Int
        public let pixelHeight: Int
    }

    public enum StartError: Error, Equatable {
        case busy, sameDisplay, sourceUnavailable, targetUnavailable, permissionDenied, cancelled
        case captureFailed(String)

        public var message: String {
            switch self {
            case .busy:
                return L10n.tr(zh: "已经在串流", en: "a stream is already running")
            case .sameDisplay:
                return L10n.tr(zh: "源和目标不能是同一台显示器", en: "the source and the target must be different displays")
            case .sourceUnavailable:
                return L10n.tr(zh: "源显示器不在线", en: "the source display is not online")
            case .targetUnavailable:
                return L10n.tr(zh: "目标显示器不可用", en: "the target display is not available")
            case .permissionDenied:
                return StreamEngine.permissionHint
            case .cancelled:
                return L10n.tr(zh: "已取消", en: "cancelled")
            case .captureFailed(let detail):
                return L10n.tr(zh: "无法捕获画面（\(detail)）", en: "capture failed (\(detail))")
            }
        }
    }

    public enum StopReason: Equatable {
        case user, sourceGone, targetGone, permissionDenied
        case streamFailed(String)

        public var message: String {
            switch self {
            case .user:
                return L10n.tr(zh: "已停止串流", en: "Streaming stopped")
            case .sourceGone:
                return L10n.tr(zh: "源显示器已断开，串流已停止", en: "The source display went away; streaming stopped")
            case .targetGone:
                return L10n.tr(zh: "目标显示器已断开，串流已停止", en: "The target display went away; streaming stopped")
            case .permissionDenied:
                return L10n.tr(zh: "屏幕录制权限被撤销，串流已停止", en: "Screen Recording permission was revoked; streaming stopped")
            case .streamFailed(let detail):
                return L10n.tr(zh: "串流出错已停止：\(detail)", en: "Streaming stopped after an error: \(detail)")
            }
        }
    }

    public nonisolated static var permissionHint: String {
        L10n.tr(
            zh: "需要屏幕录制权限：在“系统设置 → 隐私与安全性 → 录屏与系统录音”中允许 FreeDisplay，然后退出并重新打开 FreeDisplay",
            en: "Screen Recording permission is needed: allow FreeDisplay in System Settings → Privacy & Security → Screen & System Audio Recording, then quit and reopen FreeDisplay"
        )
    }

    public private(set) var state: State = .idle {
        didSet {
            if state != oldValue {
                onStateChange?(state)
            }
        }
    }

    public var onStateChange: ((State) -> Void)?
    /// Called when a running stream ends, with the reason (not when a start fails; `start` returns that).
    public var onStop: ((StopReason) -> Void)?

    private var stream: SCStream?
    private var output: StreamOutput?
    private var window: StreamWindow?
    private var screenObserver: NSObjectProtocol?
    /// A target that went missing gets a moment to come back: a physical display can drop out for a few seconds
    /// while macOS reconfigures (3.3 s measured on a G24H2 with macOS 27, about 2 s after a virtual display appeared).
    private var targetGrace: Task<Void, Never>?
    private var generation = 0 // bumped by every teardown, so a start that is still awaiting notices it was cancelled

    private init() {}

    // MARK: - Displays

    /// Online FreeDisplay virtual displays that can be captured.
    public static func sources() -> [Endpoint] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count))
            .filter { CGDisplayVendorNumber($0) == VirtualDisplayEngine.vendorID && CGDisplayIsActive($0) != 0 }
            .map { endpoint(for: $0) }
    }

    /// Displays with their own desktop that a stream can be shown on: every screen except FreeDisplay's virtual ones
    /// and `source`.
    public static func targets(excluding source: CGDirectDisplayID) -> [Endpoint] {
        NSScreen.screens.compactMap { screenID($0) }
            .filter { $0 != source && CGDisplayVendorNumber($0) != VirtualDisplayEngine.vendorID }
            .map { endpoint(for: $0) }
    }

    private static func endpoint(for id: CGDirectDisplayID) -> Endpoint {
        let screenName = NSScreen.screens.first { screenID($0) == id }?.localizedName
        let mode = CGDisplayCopyDisplayMode(id)
        return Endpoint(
            id: id,
            name: screenName ?? L10n.tr(zh: "显示器 \(id)", en: "Display \(id)"),
            pixelWidth: mode?.pixelWidth ?? Int(CGDisplayPixelsWide(id)),
            pixelHeight: mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(id))
        )
    }

    private static func screenID(_ screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    private static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screenID($0) == id }
    }

    // MARK: - Start and stop

    /// Starts showing `source` full screen on `target`. Asks for Screen Recording permission the first time.
    public func start(source: CGDirectDisplayID, target: CGDirectDisplayID) async -> Result<Void, StartError> {
        guard state == .idle else { return .failure(.busy) }
        // A display can't show itself, and neither may mirror the other: the window would end up in its own capture.
        guard source != target, CGDisplayMirrorsDisplay(target) != source, CGDisplayMirrorsDisplay(source) != target else {
            return .failure(.sameDisplay)
        }
        guard CGDisplayIsOnline(source) != 0, CGDisplayIsActive(source) != 0 else { return .failure(.sourceUnavailable) }
        guard let screen = Self.screen(for: target) else { return .failure(.targetUnavailable) }
        if !CGPreflightScreenCaptureAccess() {
            // Shows the system prompt the first time; later calls return false at once.
            guard CGRequestScreenCaptureAccess() else { return .failure(.permissionDenied) }
        }

        state = .starting
        let token = generation
        let window = StreamWindow(screen: screen, sourceName: Self.endpoint(for: source).name)
        window.onEscape = { [weak self] in self?.finish(.user) }
        self.window = window
        // The window must be on screen before the shareable-content query, so that it can be excluded from capture.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            return abandon(token, Self.isPermissionError(error) ? .permissionDenied : .captureFailed(error.localizedDescription))
        }
        guard token == generation else { return .failure(.cancelled) }
        guard let display = content.displays.first(where: { $0.displayID == source }) else {
            return abandon(token, .sourceUnavailable)
        }
        let ownWindows = content.windows.filter { $0.windowID == CGWindowID(window.windowNumber) }
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)

        let config = SCStreamConfiguration()
        let size = Self.captureSize(source: source, target: target)
        config.width = size.width
        config.height = size.height
        let hz = CGDisplayCopyDisplayMode(target).map { $0.refreshRate } ?? 0
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(hz >= 24 ? hz.rounded() : 60))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.queueDepth = 5
        config.showsCursor = true

        let output = StreamOutput(layer: window.videoLayer)
        output.onError = { [weak self] error in self?.streamDidFail(error) }
        let stream = SCStream(filter: filter, configuration: config, delegate: output)
        do {
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            try await stream.startCapture()
        } catch {
            output.detach()
            return abandon(token, Self.isPermissionError(error) ? .permissionDenied : .captureFailed(error.localizedDescription))
        }
        guard token == generation else {
            output.detach()
            try? await stream.stopCapture()
            return .failure(.cancelled)
        }

        self.stream = stream
        self.output = output
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.checkDisplays() }
        }
        state = .streaming(source: source, target: target)
        return .success(())
    }

    /// Stops the stream and closes its window. The displays' modes are left as they are.
    public func stop() {
        finish(.user)
    }

    /// Undoes a start that failed part-way, unless a stop already did.
    private func abandon(_ token: Int, _ error: StartError) -> Result<Void, StartError> {
        if token == generation {
            teardown()
            state = .idle
        }
        return .failure(error)
    }

    private func finish(_ reason: StopReason) {
        guard state != .idle else { return }
        let wasStreaming = state != .starting
        teardown()
        state = .idle
        if wasStreaming {
            onStop?(reason)
        }
    }

    private func teardown() {
        generation += 1
        if let output = output {
            output.detach()
        }
        if let stream = stream {
            stream.stopCapture { _ in }
        }
        stream = nil
        output = nil
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
            screenObserver = nil
        }
        targetGrace?.cancel()
        targetGrace = nil
        window?.onEscape = nil
        window?.orderOut(nil)
        window?.close()
        window = nil
    }

    private func checkDisplays() {
        guard case .streaming(let source, let target) = state else { return }
        if CGDisplayIsOnline(source) == 0 || CGDisplayIsActive(source) == 0 {
            finish(.sourceGone)
        } else if let screen = Self.screen(for: target) {
            targetGrace?.cancel()
            targetGrace = nil
            if let window = window {
                if window.frame != screen.frame {
                    window.setFrame(screen.frame, display: true)
                }
                if !window.isVisible {
                    window.orderFrontRegardless()
                }
            }
        } else if targetGrace == nil {
            // Hidden meanwhile: macOS would move it onto another screen, the source included.
            window?.orderOut(nil)
            targetGrace = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard let self = self, !Task.isCancelled else { return }
                self.targetGrace = nil
                if case .streaming(_, let target) = self.state, Self.screen(for: target) == nil {
                    self.finish(.targetGone)
                } else {
                    self.checkDisplays()
                }
            }
        }
    }

    private func streamDidFail(_ error: Error) {
        guard case .streaming(let source, _) = state else { return }
        let ns = error as NSError
        // A removed display ends the stream with "no capture source" before macOS reports it offline.
        if CGDisplayIsOnline(source) == 0
            || (ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.Code.noCaptureSource.rawValue) {
            finish(.sourceGone)
        } else if Self.isPermissionError(error) {
            finish(.permissionDenied)
        } else {
            finish(.streamFailed(error.localizedDescription))
        }
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.Code.userDeclined.rawValue
    }

    /// The source's pixel size, scaled down (keeping its aspect ratio) to fit the target's pixels: capturing more than
    /// the target can show only costs memory and time.
    private static func captureSize(source: CGDirectDisplayID, target: CGDirectDisplayID) -> (width: Int, height: Int) {
        let s = endpoint(for: source), t = endpoint(for: target)
        let sw = max(s.pixelWidth, 1), sh = max(s.pixelHeight, 1)
        let scale = min(1, Double(max(t.pixelWidth, 1)) / Double(sw), Double(max(t.pixelHeight, 1)) / Double(sh))
        let even = { (x: Double) -> Int in max(2, Int((x / 2).rounded()) * 2) }
        return (even(Double(sw) * scale), even(Double(sh) * scale))
    }
}

/// Receives frames on its own queue and puts each new one into the window's layer.
private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "local.opensource.FreeDisplay.stream", qos: .userInteractive)
    /// Called on the main actor when the stream stops with an error.
    var onError: (@MainActor (Error) -> Void)?

    private let lock = NSLock()
    private var layer: CALayer?
    private var held: [CMSampleBuffer] = [] // keeps the surface on screen from being reused while it is shown

    init(layer: CALayer) {
        self.layer = layer
    }

    func detach() {
        lock.lock()
        layer = nil
        held.removeAll()
        lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete, // idle and blank frames carry no new picture
              let pixelBuffer = sampleBuffer.imageBuffer,
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
            return
        }
        lock.lock()
        defer { lock.unlock() }
        guard let layer = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = surface
        CATransaction.commit()
        held.append(sampleBuffer)
        if held.count > 2 {
            held.removeFirst()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            self.onError?(error)
        }
    }
}

/// Borderless black window covering the target screen, menu bar included. Esc stops the stream.
private final class StreamWindow: NSWindow {
    var onEscape: (() -> Void)?
    let videoLayer = CALayer()

    init(screen: NSScreen, sourceName: String) {
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = true
        hasShadow = false
        backgroundColor = .black
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        setFrame(screen.frame, display: false)

        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        videoLayer.frame = view.bounds
        videoLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        videoLayer.contentsGravity = .resizeAspect // aspect-fit, black bars
        videoLayer.backgroundColor = NSColor.black.cgColor
        view.layer?.addSublayer(videoLayer)

        let hint = NSTextField(labelWithString: L10n.tr(
            zh: "正在串流 \(sourceName)。按 Esc 或在 FreeDisplay 面板中点“停止串流”结束。",
            en: "Streaming \(sourceName). Press Esc, or Stop Streaming in the FreeDisplay panel, to end."
        ))
        hint.font = .systemFont(ofSize: 15, weight: .medium)
        hint.textColor = .white
        hint.alignment = .center
        hint.wantsLayer = true
        hint.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        hint.layer?.cornerRadius = 8
        hint.sizeToFit()
        let size = NSSize(width: hint.frame.width + 32, height: hint.frame.height + 16)
        hint.frame = NSRect(x: (view.bounds.width - size.width) / 2, y: view.bounds.height - size.height - 60,
                            width: size.width, height: size.height)
        hint.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
        view.addSubview(hint)

        // Always there, in the corner: with the target as the only real screen, the window covers the menu bar and
        // the FreeDisplay panel, and Esc only reaches the window once it is key again.
        let stop = FirstClickButton(title: L10n.tr(zh: "停止串流", en: "Stop Streaming"))
        stop.bezelStyle = .rounded
        stop.controlSize = .regular
        stop.sizeToFit()
        stop.frame.origin = NSPoint(x: view.bounds.width - stop.frame.width - 16, y: view.bounds.height - stop.frame.height - 16)
        stop.autoresizingMask = [.minXMargin, .minYMargin]
        stop.alphaValue = 0.7
        stop.onClick = { [weak self] in self?.onEscape?() }
        view.addSubview(stop)
        stopButton = stop
        contentView = view

        Task { @MainActor [weak hint] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.5
                hint?.animator().alphaValue = 0
            }, completionHandler: nil)
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    private(set) var stopButton: NSButton?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            onEscape?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

/// A button that works on the first click, even while FreeDisplay isn't the active app.
private final class FirstClickButton: NSButton {
    var onClick: (() -> Void)?

    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        self.target = self
        self.action = #selector(clicked)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    @objc private func clicked() { onClick?() }
}
