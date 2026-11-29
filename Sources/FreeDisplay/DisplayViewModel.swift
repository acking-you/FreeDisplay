import Foundation
import AppKit
import CoreGraphics
import ServiceManagement
import Combine

@MainActor
public final class DisplayViewModel: ObservableObject {
    @Published public var displays: [DisplayDevice] = []
    @Published public var selectedDisplayID: CGDirectDisplayID = CGMainDisplayID() {
        didSet {
            if selectedDisplayID != oldValue {
                loadColorSettings()
            }
        }
    }
    // Brightness and warmth of the selected display; each display keeps its own (BrightnessController).
    @Published public var brightness: Double = 100.0
    @Published public var warmth: Double = 0.0
    /// Whether the selected display takes brightness over DDC/CI.
    @Published public private(set) var hardwareDDC: Bool = false
    @Published public var launchAtLogin: Bool = false
    @Published public var statusMessage: String? = nil
    @Published public var language: AppLanguage = L10n.current

    // Safety revert state when changing refresh rate
    @Published public var pendingRevertSeconds: Int = 0
    private var revertTimer: Timer?
    private var previousModeForRevert: (displayID: CGDirectDisplayID, modeNumber: Int32, targetModeNumber: Int32)?

    // Virtual-display HiDPI fallback (VirtualDisplayEngine): seconds left before an unconfirmed start is undone
    @Published public var virtualConfirmSeconds: Int = 0
    @Published public var virtualBusy: Bool = false
    private var virtualTimer: Timer?
    private var virtualRestoreTried: Set<String> = []
    private let virtualDisplaysKey = "FreeDisplay.virtualHiDPIDisplays"
    /// Panels the user kept a #8 mirrored size on: physical key → "WxH".
    private let virtualTargetsKey = "FreeDisplay.virtualHiDPITargets"

    // Standalone virtual displays (#6), their mirrors onto real panels (#7) and HiDPI sizes past the canvas cap (#8);
    // the logic is in DisplayViewModel+VirtualDisplays.swift.
    @Published public internal(set) var virtualConfigs: [VirtualDisplayConfig] = VirtualDisplayStore.load()
    @Published public internal(set) var customBusy: Set<UUID> = []
    @Published public internal(set) var mirrorConfirmSeconds: Int = 0
    @Published public internal(set) var pendingMirrorPanel: CGDirectDisplayID?
    @Published public internal(set) var unswitchableSizes: [CGDirectDisplayID: Set<String>] = [:]
    /// While a panel mirrors the fallback's virtual display: its own HiDPI sizes, to go back to.
    @Published public private(set) var mirroredPanelNativeModes: [DisplayModeItem] = []
    var mirrorTimer: Timer?
    var mirrorRestoreTried: Set<String> = []
    var virtualObservers: [NSObjectProtocol] = []
    /// The check that runs once the screens have settled (scheduleMirrorCheck).
    var mirrorCheck: Task<Void, Never>?

    private var screenObserver: NSObjectProtocol?

    // Custom HiDPI sizes in the display override (#3–#5); see DisplayViewModel+CustomHiDPI.swift.
    @Published public internal(set) var hiDPINotice: String?
    @Published public internal(set) var hiDPIActivating = false
    private var localeObserver: NSObjectProtocol?

    // Streaming a virtual display into a full-screen window on another display (StreamEngine)
    @Published public private(set) var streamState: StreamEngine.State = .idle
    @Published public var streamSourceID: CGDirectDisplayID = 0
    @Published public var streamTargetID: CGDirectDisplayID = 0
    /// Why the last stream failed to start or stopped on its own; shown in the stream section until the next start.
    @Published public private(set) var streamNotice: String?
    @Published public private(set) var streamNeedsPermission = false

    public init() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
        language = L10n.current
        refreshDisplays()
        BrightnessController.shared.adoptLegacySettings(for: colorTargetID)
        BrightnessController.shared.reapply(to: colorDisplayIDs)
        loadColorSettings()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.refreshDisplays()
                self.syncVirtualHiDPI()
                self.syncCustomVirtualDisplays()
                BrightnessController.shared.reapply(to: self.colorDisplayIDs)
                self.loadColorSettings()
            }
        }

        localeObserver = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.language = L10n.current
                self.refreshDisplays()
            }
        }

        syncVirtualHiDPI()
        StreamEngine.shared.onStateChange = { [weak self] state in self?.streamState = state }
        StreamEngine.shared.onStop = { [weak self] reason in
            if reason != .user {
                self?.streamNotice = reason.message
                self?.streamNeedsPermission = reason == .permissionDenied
            }
        }
        setUpVirtualDisplays()
    }

    deinit {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let lobs = localeObserver {
            NotificationCenter.default.removeObserver(lobs)
        }
    }

    public var selectedDisplay: DisplayDevice? {
        displays.first(where: { $0.id == selectedDisplayID }) ?? displays.first
    }

    public func refreshDisplays() {
        language = L10n.current
        var list = SkyLightEngine.shared.queryDisplays()
        let engine = VirtualDisplayEngine.shared
        if let s = engine.session {
            // While a panel mirrors the virtual HiDPI display, list the two as one: the virtual display, whose modes
            // the controls switch, under the panel's name and size. The mirroring panel itself is hidden.
            // A mirroring panel is not in the active list; read its own modes directly.
            let hz = list.first(where: { $0.id == s.virtualID })?.currentMode?.refreshRate ?? 60
            mirroredPanelNativeModes = Self.nativeFractionalModes(of: s, preferredHz: hz)
            list.removeAll { $0.id == s.physicalID }
            list = list.map { d in
                guard d.id == s.virtualID else { return d }
                return DisplayDevice(
                    id: d.id,
                    name: s.physicalName,
                    isBuiltIn: false,
                    diagonalInches: s.diagonalInches,
                    nativeWidth: s.nativeWidth,
                    nativeHeight: s.nativeHeight,
                    nativePPI: s.nativePPI,
                    currentMode: d.currentMode,
                    safeModes: d.safeModes.filter { $0.width <= s.nativeWidth },
                    virtualHiDPI: true
                )
            }
        } else {
            mirroredPanelNativeModes = []
        }
        // A panel mirroring a custom virtual display is driven by it: list only the virtual display, named after both.
        list.removeAll { engine.mirrors[$0.id] != nil }
        list = list.map { d in
            guard let custom = engine.customDisplays.values.first(where: { $0.displayID == d.id }) else { return d }
            let panel = engine.mirrors.values.first { $0.virtualID == d.id }
            return DisplayDevice(
                id: d.id,
                name: panel.map { "\(custom.config.name) → \($0.physicalName)" } ?? custom.config.name,
                isBuiltIn: false,
                diagonalInches: d.diagonalInches,
                nativeWidth: d.nativeWidth,
                nativeHeight: d.nativeHeight,
                nativePPI: d.nativePPI,
                currentMode: d.currentMode,
                safeModes: d.safeModes
            )
        }
        // a virtual display that is going away after a stop
        let owned = engine.ownedDisplayIDs
        list.removeAll { CGDisplayVendorNumber($0.id) == VirtualDisplayEngine.vendorID && !owned.contains($0.id) }
        displays = list
        if !list.contains(where: { $0.id == selectedDisplayID }), let first = list.first {
            selectedDisplayID = first.id
        }
    }

    // MARK: - Virtual-display HiDPI fallback

    /// The panel's own fractional HiDPI modes while it mirrors the fallback's virtual display, one per size, at
    /// `preferredHz` when offered: the native sizes to go back to (#8).
    private static func nativeFractionalModes(of s: VirtualDisplayEngine.Session, preferredHz hz: Int) -> [DisplayModeItem] {
        let ratio = Double(s.nativeWidth) / Double(max(1, s.nativeHeight))
        // While mirroring, the panel also lists the mirrored size as a mode of its own; that one isn't native.
        let mirrorMode = SkyLightEngine.shared.fetchCurrentModeNumber(for: s.physicalID)
        var best: [String: DisplayModeItem] = [:]
        for m in SkyLightEngine.shared.fetchAllModes(for: s.physicalID)
        where m.isSafe && m.isHiDPI && m.refreshRate > 0 && abs(m.aspectRatio - ratio) < 0.04
            && m.width < s.nativeWidth - 8 && m.width * 2 > s.nativeWidth + 8
            && m.modeNumber != mirrorMode && !(m.width == s.targetWidth && m.height == s.targetHeight) {
            let key = "\(m.width)x\(m.height)"
            guard let e = best[key] else {
                best[key] = m
                continue
            }
            let mHits = m.refreshRate == hz, eHits = e.refreshRate == hz
            if (mHits && !eHits) || (mHits == eHits && (m.refreshRate > e.refreshRate
                || (m.refreshRate == e.refreshRate && m.depth > e.depth))) {
                best[key] = m
            }
        }
        return best.values.sorted { $0.width > $1.width }
    }

    public var virtualHiDPIAvailable: Bool { VirtualDisplayEngine.shared.isAvailable }

    /// The display brightness and warmth act on for an entry of `displays`: the real panel, also while it mirrors
    /// the virtual HiDPI display.
    private func colorID(for id: CGDirectDisplayID) -> CGDirectDisplayID {
        if let s = VirtualDisplayEngine.shared.session, id == s.virtualID {
            return s.physicalID
        }
        if let m = VirtualDisplayEngine.shared.mirrors.values.first(where: { $0.virtualID == id }) {
            return m.physicalID
        }
        return id
    }

    private var colorTargetID: CGDirectDisplayID { colorID(for: selectedDisplayID) }

    private var colorDisplayIDs: [CGDirectDisplayID] { displays.map { colorID(for: $0.id) } }

    private func loadColorSettings() {
        let saved = BrightnessController.shared.settings(for: colorTargetID)
        brightness = saved.brightness
        warmth = saved.warmth
        hardwareDDC = BrightnessController.shared.supportsHardwareDDC(for: colorTargetID)
    }

    /// Turns the virtual-display fallback on for the selected display. It is undone after 15 seconds unless the user
    /// keeps it, the same safety net as a refresh-rate change. With a `target`, the virtual display offers just that
    /// looks-like size: one macOS can't give the panel itself (#8).
    public func enableVirtualHiDPI(target: (width: Int, height: Int)? = nil) {
        guard let disp = selectedDisplay, !disp.isBuiltIn, !disp.virtualHiDPI, !virtualBusy else { return }
        virtualBusy = true
        Task { @MainActor in
            let result = await VirtualDisplayEngine.shared.start(for: disp, target: target)
            self.virtualBusy = false
            switch result {
            case .success(let virtualID):
                self.selectedDisplayID = virtualID
                self.refreshDisplays()
                self.startVirtualCountdown()
            case .failure(let error):
                self.refreshDisplays()
                self.showFlashMessage(L10n.tr(
                    zh: "虚拟屏开启失败：\(error.message)",
                    en: "Virtual display failed: \(error.message)"
                ))
            }
        }
    }

    /// Keeps the fallback and remembers the panel, so it comes back on the next launch or reconnect.
    public func confirmVirtualHiDPI() {
        guard let s = VirtualDisplayEngine.shared.session else { return }
        cancelVirtualTimer()
        if let w = s.targetWidth, let h = s.targetHeight {
            var targets = UserDefaults.standard.dictionary(forKey: virtualTargetsKey) as? [String: String] ?? [:]
            targets[s.physicalKey] = "\(w)x\(h)"
            UserDefaults.standard.set(targets, forKey: virtualTargetsKey)
        } else {
            var kept = UserDefaults.standard.stringArray(forKey: virtualDisplaysKey) ?? []
            if !kept.contains(s.physicalKey) {
                kept.append(s.physicalKey)
            }
            UserDefaults.standard.set(kept, forKey: virtualDisplaysKey)
        }
        showFlashMessage(L10n.tr(zh: "已保留虚拟屏 HiDPI，下次启动自动开启", en: "Virtual HiDPI kept; it comes back on next launch"))
    }

    public func disableVirtualHiDPI() {
        stopVirtualHiDPI(message: L10n.tr(zh: "已关闭虚拟屏，回到原生模式", en: "Virtual display off, back to native modes"))
    }

    /// Leaves the fallback for one of the panel's own HiDPI modes (#8): unmirror, release the virtual display, then
    /// switch the panel to `mode`.
    public func returnToNativeMode(_ mode: DisplayModeItem) {
        stopVirtualHiDPI(
            message: L10n.tr(
                zh: "已关闭虚拟屏，切换到原生 \(mode.width)×\(mode.height) HiDPI",
                en: "Virtual display off; switched to native \(mode.width)×\(mode.height) HiDPI"
            ),
            thenApply: mode.modeNumber
        )
    }

    private func stopVirtualHiDPI(message: String, thenApply next: Int32? = nil) {
        guard let s = VirtualDisplayEngine.shared.session else { return }
        cancelVirtualTimer()
        // Tearing the virtual display down ends with a permanent configuration commit, which would also keep an
        // unconfirmed refresh-rate change; undo that first.
        if pendingRevertSeconds > 0 {
            revertRefreshRateChange()
        }
        let kept = (UserDefaults.standard.stringArray(forKey: virtualDisplaysKey) ?? []).filter { $0 != s.physicalKey }
        UserDefaults.standard.set(kept, forKey: virtualDisplaysKey)
        var targets = UserDefaults.standard.dictionary(forKey: virtualTargetsKey) as? [String: String] ?? [:]
        if targets.removeValue(forKey: s.physicalKey) != nil {
            UserDefaults.standard.set(targets, forKey: virtualTargetsKey)
        }
        VirtualDisplayEngine.shared.stop(thenApply: next)
        selectedDisplayID = s.physicalID
        refreshDisplays()
        showFlashMessage(message)
    }

    private func startVirtualCountdown() {
        cancelVirtualTimer()
        virtualConfirmSeconds = 15
        virtualTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                if self.virtualConfirmSeconds > 1 {
                    self.virtualConfirmSeconds -= 1
                } else {
                    self.stopVirtualHiDPI(message: L10n.tr(
                        zh: "未确认，已自动关闭虚拟屏",
                        en: "Not confirmed; virtual display turned off"
                    ))
                }
            }
        }
    }

    private func cancelVirtualTimer() {
        virtualTimer?.invalidate()
        virtualTimer = nil
        virtualConfirmSeconds = 0
    }

    /// Keeps the fallback in step with the hardware. It is torn down when its panel goes away or stops mirroring
    /// (the virtual display would otherwise be an invisible extended desktop), and it comes back, once per
    /// connection, for a panel the user kept it on that is connected and still has no native fractional HiDPI mode.
    private func syncVirtualHiDPI() {
        if let s = VirtualDisplayEngine.shared.session {
            if Self.fallbackGone(s) {
                scheduleMirrorCheck()
            }
            return
        }
        guard VirtualDisplayEngine.shared.isAvailable, !virtualBusy else { return }
        VirtualDisplayEngine.shared.sweepLeftovers()
        let kept = UserDefaults.standard.stringArray(forKey: virtualDisplaysKey) ?? []
        let targets = UserDefaults.standard.dictionary(forKey: virtualTargetsKey) as? [String: String] ?? [:]
        let panels = displays.filter { !$0.isBuiltIn && !$0.virtualHiDPI }
        virtualRestoreTried.formIntersection(panels.map { VirtualDisplayEngine.key(for: $0.id) })
        // A kept #8 size comes back only while the panel still lacks it natively.
        func missingTarget(_ d: DisplayDevice) -> (width: Int, height: Int)? {
            guard let text = targets[VirtualDisplayEngine.key(for: d.id)],
                  let (w, h) = VirtualDisplayStore.parseSize(text),
                  !d.safeModes.contains(where: { $0.isHiDPI && $0.width == w && $0.height == h }) else { return nil }
            return (w, h)
        }
        guard let disp = panels.first(where: {
            let key = VirtualDisplayEngine.key(for: $0.id)
            guard !virtualRestoreTried.contains(key), VirtualDisplayEngine.shared.mirrors[$0.id] == nil else { return false }
            return (kept.contains(key) && $0.fractionalHiDPIModes.isEmpty) || missingTarget($0) != nil
        }) else { return }
        virtualRestoreTried.insert(VirtualDisplayEngine.key(for: disp.id))
        virtualBusy = true
        let target = missingTarget(disp)
        Task { @MainActor in
            let result = await VirtualDisplayEngine.shared.start(for: disp, target: target)
            self.virtualBusy = false
            if case .success(let virtualID) = result, self.selectedDisplayID == disp.id {
                self.selectedDisplayID = virtualID
            }
            self.refreshDisplays()
        }
    }

    private static func fallbackGone(_ s: VirtualDisplayEngine.Session) -> Bool {
        CGDisplayIsOnline(s.physicalID) == 0 || CGDisplayMirrorsDisplay(s.physicalID) != s.virtualID
    }

    /// Tears the fallback down if its panel went away or stopped mirroring; the virtual display would otherwise be an
    /// invisible extended desktop. Runs once the screens have settled, since a panel can drop offline for a few
    /// seconds while it re-syncs to a mirror.
    func tearDownGoneFallback() {
        guard let s = VirtualDisplayEngine.shared.session, Self.fallbackGone(s) else { return }
        cancelVirtualTimer()
        if pendingRevertSeconds > 0 {
            revertRefreshRateChange()
        }
        VirtualDisplayEngine.shared.stop()
        if selectedDisplayID == s.virtualID {
            selectedDisplayID = s.physicalID
        }
        refreshDisplays()
    }

    public func selectMode(_ mode: DisplayModeItem, requireConfirmIfHzChanges: Bool = true) {
        guard let disp = selectedDisplay else { return }
        let oldMode = disp.currentMode

        if oldMode?.modeNumber == mode.modeNumber {
            return
        }

        let hzChanged = (oldMode != nil && oldMode!.refreshRate != mode.refreshRate)
        if hzChanged && requireConfirmIfHzChanges, let prev = oldMode {
            cancelRevertTimer()
            let ok = SkyLightEngine.shared.applyMode(mode.modeNumber, to: disp.id, permanently: false)
            if ok {
                previousModeForRevert = (disp.id, prev.modeNumber, mode.modeNumber)
                pendingRevertSeconds = 10
                revertTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self = self else { return }
                        if self.pendingRevertSeconds > 1 {
                            self.pendingRevertSeconds -= 1
                        } else {
                            self.revertRefreshRateChange()
                        }
                    }
                }
                refreshDisplays()
            } else {
                showFlashMessage(L10n.tr(zh: "切换显示模式失败", en: "Failed to switch display mode"))
            }
        } else {
            cancelRevertTimer()
            let ok = SkyLightEngine.shared.applyMode(mode.modeNumber, to: disp.id, permanently: true)
            if ok {
                refreshDisplays()
                let tag = mode.isHiDPI ? " HiDPI" : ""
                showFlashMessage(L10n.tr(
                    zh: "已切换至 \(mode.width)×\(mode.height)\(tag) @ \(mode.refreshRate)Hz",
                    en: "Switched to \(mode.width)×\(mode.height)\(tag) @ \(mode.refreshRate)Hz"
                ))
            } else {
                showFlashMessage(L10n.tr(zh: "切换显示模式失败", en: "Failed to switch display mode"))
            }
        }
    }

    public func confirmRefreshRateChange() {
        guard let info = previousModeForRevert else { return }
        cancelRevertTimer()
        _ = SkyLightEngine.shared.applyMode(info.targetModeNumber, to: info.displayID, permanently: true)
        previousModeForRevert = nil
        refreshDisplays()
        showFlashMessage(L10n.tr(zh: "已永久保存新刷新率设置", en: "Refresh rate saved permanently"))
    }

    public func revertRefreshRateChange() {
        guard let info = previousModeForRevert else { return }
        cancelRevertTimer()
        _ = SkyLightEngine.shared.applyMode(info.modeNumber, to: info.displayID, permanently: true)
        previousModeForRevert = nil
        refreshDisplays()
        showFlashMessage(L10n.tr(zh: "已自动还原至原先的显示模式", en: "Reverted to previous display mode"))
    }

    private func cancelRevertTimer() {
        revertTimer?.invalidate()
        revertTimer = nil
        pendingRevertSeconds = 0
    }

    public func toggleHiDPI(_ enable: Bool) {
        guard let disp = selectedDisplay, let cur = disp.currentMode else { return }
        if let match = disp.findBestMode(width: cur.width, height: cur.height, hiDPI: enable, preferredHz: cur.refreshRate) {
            selectMode(match, requireConfirmIfHzChanges: false)
        } else if enable {
            if let fallback = disp.sliderModes(hiDPI: true, refreshRate: cur.refreshRate).last {
                selectMode(fallback, requireConfirmIfHzChanges: false)
            }
        }
    }

    public func selectRefreshRate(_ hz: Int) {
        guard let disp = selectedDisplay, let cur = disp.currentMode else { return }
        if let match = disp.findBestMode(width: cur.width, height: cur.height, hiDPI: cur.isHiDPI, preferredHz: hz) {
            selectMode(match, requireConfirmIfHzChanges: true)
        } else if let anyMode = disp.safeModes.first(where: { $0.refreshRate == hz && $0.isHiDPI == cur.isHiDPI }) {
            selectMode(anyMode, requireConfirmIfHzChanges: true)
        }
    }

    public func updateBrightness(_ newVal: Double) {
        brightness = newVal
        BrightnessController.shared.set(.init(brightness: brightness, warmth: warmth), for: colorTargetID)
    }

    public func updateWarmth(_ newVal: Double) {
        warmth = newVal
        BrightnessController.shared.set(.init(brightness: brightness, warmth: warmth), for: colorTargetID)
    }

    public func resetColorAdjustments() {
        brightness = 100.0
        warmth = 0.0
        BrightnessController.shared.reset(colorTargetID)
        showFlashMessage(L10n.tr(zh: "已恢复默认亮度与色彩", en: "Brightness & color reset to default"))
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            showFlashMessage(launchAtLogin
                ? L10n.tr(zh: "已开启开机自动启动", en: "Launch at login enabled")
                : L10n.tr(zh: "已关闭开机自动启动", en: "Launch at login disabled")
            )
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            showFlashMessage(L10n.tr(
                zh: "登录项设置提示：请在系统设置 → 登录项中允许",
                en: "Please allow in System Settings → Login Items"
            ))
        }
    }

    public func openSystemDisplaySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Streaming

    public var streamSources: [StreamEngine.Endpoint] { StreamEngine.sources() }

    public var streamTargets: [StreamEngine.Endpoint] { StreamEngine.targets(excluding: streamSourceID) }

    /// Starts streaming the chosen (or first) virtual display to the chosen (or first) other display.
    public func startStream() {
        guard streamState == .idle,
              let source = streamSources.first(where: { $0.id == streamSourceID }) ?? streamSources.first else { return }
        streamSourceID = source.id
        guard let target = streamTargets.first(where: { $0.id == streamTargetID }) ?? streamTargets.first else {
            showFlashMessage(L10n.tr(zh: "没有可以显示串流的其他显示器", en: "No other display to show the stream on"))
            return
        }
        streamTargetID = target.id
        streamNotice = nil
        streamNeedsPermission = false
        Task { @MainActor in
            if case .failure(let error) = await StreamEngine.shared.start(source: source.id, target: target.id) {
                self.streamNeedsPermission = error == .permissionDenied
                self.streamNotice = L10n.tr(zh: "串流失败：\(error.message)", en: "Streaming failed: \(error.message)")
            }
        }
    }

    public func stopStream() {
        StreamEngine.shared.stop()
    }

    public func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func showFlashMessage(_ msg: String) {
        statusMessage = msg
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if self.statusMessage == msg {
                self.statusMessage = nil
            }
        }
    }
}
