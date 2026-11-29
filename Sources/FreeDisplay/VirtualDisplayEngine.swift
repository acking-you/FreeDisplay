import AppKit
import CoreGraphics
import ObjectiveC

// The private CoreGraphics classes behind the virtual-display HiDPI fallback, reached through @objc protocols so that
// no header and no linking is needed. VirtualDisplayEngine checks that every selector it sends exists before using
// them, so a macOS that drops or renames one gets "unavailable", never an unrecognized-selector crash.
@objc private protocol VirtualDisplayDescriptorAPI: NSObjectProtocol {
    init()
    func setDispatchQueue(_ queue: DispatchQueue)
    func setName(_ name: NSString)
    func setMaxPixelsWide(_ value: UInt32)
    func setMaxPixelsHigh(_ value: UInt32)
    func setSizeInMillimeters(_ size: CGSize)
    func setVendorID(_ value: UInt32)
    func setProductID(_ value: UInt32)
    func setSerialNum(_ value: UInt32)
    func setRedPrimary(_ point: CGPoint)
    func setGreenPrimary(_ point: CGPoint)
    func setBluePrimary(_ point: CGPoint)
    func setWhitePoint(_ point: CGPoint)
}

@objc private protocol VirtualDisplayModeAPI: NSObjectProtocol {
    init(width: UInt32, height: UInt32, refreshRate: Double)
}

@objc private protocol VirtualDisplaySettingsAPI: NSObjectProtocol {
    init()
    func setModes(_ modes: NSArray)
    func setHiDPI(_ value: UInt32)
}

@objc private protocol VirtualDisplayAPI: NSObjectProtocol {
    init(descriptor: AnyObject)
    func applySettings(_ settings: AnyObject) -> Bool
    var displayID: UInt32 { get }
}

/// HiDPI fallback for an external display that macOS gives no HiDPI mode between 2× and native (only 1280 × 720 HiDPI
/// on a 2560 × 1440 panel): a virtual display with HiDPI modes up to twice the panel's size, which the real display
/// mirrors, so macOS renders at, say, 4096 × 2304 and the panel shows it scaled to 2560 × 1440.
///
/// The virtual display exists only while FreeDisplay runs. It costs HDR and some GPU time, which is why it is offered
/// only when no native fractional HiDPI mode exists and only when the user turns it on.
@MainActor
public final class VirtualDisplayEngine {
    public static let shared = VirtualDisplayEngine()

    public struct Session {
        public let physicalID: CGDirectDisplayID
        public let virtualID: CGDirectDisplayID
        public let physicalKey: String
        public let physicalName: String
        public let nativeWidth: Int
        public let nativeHeight: Int
        public let diagonalInches: Double
        public let nativePPI: Int
        /// The looks-like size this session was made for (a size macOS can't give the panel itself, #8), or nil for
        /// the fallback's usual 125–160% ladder.
        public let targetWidth: Int?
        public let targetHeight: Int?
        let previousPhysicalMode: Int32
        let display: AnyObject // keeps the virtual display alive; releasing it removes the display
    }

    /// A standalone virtual display created from a saved configuration (#6).
    public struct CustomDisplay {
        public let config: VirtualDisplayConfig
        public let displayID: CGDirectDisplayID
        let display: AnyObject // the only reference; releasing it removes the display
    }

    /// A physical display mirroring one of the custom virtual displays (#7).
    public struct Mirror {
        public let physicalID: CGDirectDisplayID
        public let physicalKey: String
        public let physicalName: String
        public let virtualID: CGDirectDisplayID
        public let configID: UUID
        let previousPhysicalMode: Int32
    }

    public enum StartError: Error {
        case unavailable, createFailed, noHiDPIModes, mirrorFailed, switchFailed, invalidConfig, busy

        public var message: String {
            switch self {
            case .unavailable:
                return L10n.tr(zh: "这台 Mac 的 macOS 不支持虚拟屏", en: "this macOS has no virtual display support")
            case .createFailed:
                return L10n.tr(zh: "macOS 拒绝创建虚拟屏", en: "macOS refused to create the virtual display")
            case .noHiDPIModes:
                return L10n.tr(zh: "macOS 没有给虚拟屏更大的 HiDPI 画布", en: "macOS gave the virtual display no larger HiDPI canvas")
            case .mirrorFailed:
                return L10n.tr(zh: "无法让显示器镜像虚拟屏", en: "the display could not mirror the virtual display")
            case .switchFailed:
                return L10n.tr(zh: "macOS 列出了这个档位，但无法切换过去", en: "macOS lists the size but would not switch to it")
            case .invalidConfig:
                return L10n.tr(zh: "虚拟屏配置无效", en: "the virtual display settings are invalid")
            case .busy:
                return L10n.tr(zh: "这台显示器已在镜像其他显示器", en: "that display already mirrors another display")
            }
        }
    }

    public private(set) var session: Session?
    public private(set) var customDisplays: [UUID: CustomDisplay] = [:]
    /// Keyed by the physical display's ID.
    public private(set) var mirrors: [CGDirectDisplayID: Mirror] = [:]

    /// Every virtual display this process owns: the fallback's and the custom ones.
    public var ownedDisplayIDs: Set<CGDirectDisplayID> {
        var ids = Set(customDisplays.values.map { $0.displayID })
        if let s = session { ids.insert(s.virtualID) }
        return ids
    }

    /// The virtual displays FreeDisplay has online, with their names: what a stream (#9) or a mirror can use as a
    /// source. The fallback's display is listed under the panel it serves.
    public func onlineVirtualDisplays() -> [(id: CGDirectDisplayID, name: String)] {
        var list = customDisplays.values
            .sorted { $0.config.name < $1.config.name }
            .map { (id: $0.displayID, name: $0.config.name) }
        if let s = session { list.append((id: s.virtualID, name: "\(s.physicalName) HiDPI")) }
        return list.filter { CGDisplayIsOnline($0.id) != 0 }
    }

    public var isAvailable: Bool { api != nil }

    private struct API {
        let descriptor: VirtualDisplayDescriptorAPI.Type
        let mode: VirtualDisplayModeAPI.Type
        let settings: VirtualDisplaySettingsAPI.Type
        let display: VirtualDisplayAPI.Type
    }

    private let api: API?

    private init() {
        api = Self.loadAPI()
    }

    private static func loadAPI() -> API? {
        guard let descriptor = NSClassFromString("CGVirtualDisplayDescriptor"),
              let mode = NSClassFromString("CGVirtualDisplayMode"),
              let settings = NSClassFromString("CGVirtualDisplaySettings"),
              let display = NSClassFromString("CGVirtualDisplay") else {
            return nil
        }
        let needed: [(AnyClass, [String])] = [
            (descriptor, ["init", "setDispatchQueue:", "setName:", "setMaxPixelsWide:", "setMaxPixelsHigh:",
                          "setSizeInMillimeters:", "setVendorID:", "setProductID:", "setSerialNum:",
                          "setRedPrimary:", "setGreenPrimary:", "setBluePrimary:", "setWhitePoint:"]),
            (mode, ["initWithWidth:height:refreshRate:"]),
            (settings, ["init", "setModes:", "setHiDPI:"]),
            (display, ["initWithDescriptor:", "applySettings:", "displayID"]),
        ]
        for entry in needed {
            let cls: AnyClass = entry.0
            for name in entry.1 where !class_respondsToSelector(cls, NSSelectorFromString(name)) {
                return nil
            }
        }
        return API(
            descriptor: unsafeBitCast(descriptor, to: VirtualDisplayDescriptorAPI.Type.self),
            mode: unsafeBitCast(mode, to: VirtualDisplayModeAPI.Type.self),
            settings: unsafeBitCast(settings, to: VirtualDisplaySettingsAPI.Type.self),
            display: unsafeBitCast(display, to: VirtualDisplayAPI.Type.self)
        )
    }

    /// A physical display's identity across reconnects and relaunches.
    public nonisolated static func key(for id: CGDirectDisplayID) -> String {
        "\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(CGDisplaySerialNumber(id))"
    }

    /// Vendor ID of the virtual displays FreeDisplay creates, so a leftover one can be told apart from real panels.
    public nonisolated static let vendorID: UInt32 = 0xF0D1

    /// HiDPI sizes for the virtual display at the panel's aspect ratio: native, ~125%, ~133%, ~160% and 2×, the same
    /// steps as the presets. macOS adds its usual list of smaller sizes on top.
    nonisolated static func logicalSizes(nativeWidth w: Int, nativeHeight h: Int) -> [(Int, Int)] {
        let even = { (x: Double) -> Int in Int((x / 2).rounded()) * 2 }
        return [1.0, 1.25, 4.0 / 3.0, 1.6, 2.0].map { (even(Double(w) / $0), even(Double(h) / $0)) }
    }

    /// Creates the virtual display and mirrors `physical` onto it, starting at the ~125% size, or at `target` when
    /// one is given (a looks-like size the panel can't get natively, #8). Returns the virtual display's ID. On failure
    /// nothing is left behind.
    public func start(for physical: DisplayDevice, target: (width: Int, height: Int)? = nil) async
        -> Result<CGDirectDisplayID, StartError> {
        guard let api = api else { return .failure(.unavailable) }
        guard mirrors[physical.id] == nil, CGDisplayMirrorsDisplay(physical.id) == kCGNullDirectDisplay
            || CGDisplayMirrorsDisplay(physical.id) == session?.virtualID else { return .failure(.busy) }
        stop()
        // A virtual display released moments ago can still be online for a fraction of a second; let it go first
        // (up to 3 s, with the fallback commit after 1 s).
        await waitForReleasedDisplays()

        let w = physical.nativeWidth, h = physical.nativeHeight
        let hz = Double(physical.currentMode?.refreshRate ?? physical.maxRefreshRate)
        let serial = CGDisplaySerialNumber(physical.id)
        // For a target, declare only what it needs, at the panel's own rate: the 2× backing and the half-size pixel
        // mode. With the backing alone, macOS lists a looks-like twin that never applies (Crisp's 5K2K finding).
        let declared: [(Int, Int)] = target.map { [($0.width * 2, $0.height * 2), ($0.width, $0.height)] }
            ?? Self.logicalSizes(nativeWidth: w, nativeHeight: h)
        let maxW = max(w * 2, (target?.width ?? 0) * 2), maxH = max(h * 2, (target?.height ?? 0) * 2)

        // CoreGraphics autoreleases the new virtual display during setup. Drain that here, so that our reference is
        // the only one and releasing it removes the display at once (Swift tasks don't drain the pool promptly).
        var display: VirtualDisplayAPI? = autoreleasepool {
            let descriptor = api.descriptor.init()
            descriptor.setDispatchQueue(DispatchQueue.main)
            descriptor.setName("\(physical.name) HiDPI" as NSString)
            descriptor.setMaxPixelsWide(UInt32(maxW))
            descriptor.setMaxPixelsHigh(UInt32(maxH))
            descriptor.setSizeInMillimeters(CGDisplayScreenSize(physical.id))
            descriptor.setVendorID(Self.vendorID)
            descriptor.setProductID(CGDisplayModelNumber(physical.id) & 0xFFFF)
            descriptor.setSerialNum(serial == 0 ? 1 : serial)
            Self.setSRGB(descriptor)

            let display = api.display.init(descriptor: descriptor)
            let settings = api.settings.init()
            settings.setHiDPI(1)
            let modes = declared.map {
                api.mode.init(width: UInt32($0.0), height: UInt32($0.1), refreshRate: hz)
            }
            settings.setModes(modes as NSArray)
            guard display.applySettings(settings), display.displayID != 0 else { return nil }
            return display
        }
        guard let virtualID = display?.displayID else {
            sweepLeftovers()
            return .failure(.createFailed)
        }

        // The virtual display comes online asynchronously; wait up to 3 s for its fractional HiDPI modes (or for the
        // target's HiDPI mode).
        var fractional: [DisplayModeItem] = []
        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            fractional = SkyLightEngine.shared.fetchAllModes(for: virtualID).filter {
                guard $0.isHiDPI && $0.isSafe else { return false }
                if let t = target {
                    return $0.width == t.width && $0.height == t.height && $0.pixelsWide == t.width * 2
                }
                return $0.width * 2 > w + 8 && $0.width < w - 8
            }
            if !fractional.isEmpty { break }
        }
        guard !fractional.isEmpty else {
            Self.discard(&display)
            sweepLeftovers()
            return .failure(.noHiDPIModes)
        }

        let previous = SkyLightEngine.shared.fetchCurrentModeNumber(for: physical.id)
        guard Self.mirror(physical.id, onto: virtualID), let created = display else {
            Self.discard(&display)
            sweepLeftovers()
            return .failure(.mirrorFailed)
        }
        session = Session(
            physicalID: physical.id,
            virtualID: virtualID,
            physicalKey: Self.key(for: physical.id),
            physicalName: physical.name,
            nativeWidth: w,
            nativeHeight: h,
            diagonalInches: physical.diagonalInches,
            nativePPI: physical.nativePPI,
            targetWidth: target?.width,
            targetHeight: target?.height,
            previousPhysicalMode: previous,
            display: created
        )
        display = nil // the session now holds the only reference

        let wantedWidth = target?.width ?? Int((Double(w) / 1.25).rounded())
        if let first = fractional.min(by: { abs($0.width - wantedWidth) < abs($1.width - wantedWidth) }) {
            // Listing a mode is not switching to it: check that it became current before calling this a success.
            if !(await Self.applyAndConfirm(first, to: virtualID)) && target != nil {
                stop()
                return .failure(.switchFailed)
            }
        }
        return .success(virtualID)
    }

    /// Applies `mode` and waits up to 2 s for it to be the display's current mode, applying it once more half way.
    private static func applyAndConfirm(_ mode: DisplayModeItem, to id: CGDirectDisplayID) async -> Bool {
        SkyLightEngine.shared.applyMode(mode.modeNumber, to: id, permanently: true)
        for attempt in 0..<20 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if SkyLightEngine.shared.fetchCurrentModeNumber(for: id) == mode.modeNumber { return true }
            if attempt == 10 { SkyLightEngine.shared.applyMode(mode.modeNumber, to: id, permanently: true) }
        }
        return false
    }

    private func waitForReleasedDisplays() async {
        for attempt in 0..<30 {
            if Self.leftoverVirtualDisplays(except: ownedDisplayIDs).isEmpty { break }
            if attempt == 10 { Self.flushReleasedDisplays() }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private static func setSRGB(_ descriptor: VirtualDisplayDescriptorAPI) {
        // sRGB / Rec. 709 primaries and D65 white
        descriptor.setRedPrimary(CGPoint(x: 0.640, y: 0.330))
        descriptor.setGreenPrimary(CGPoint(x: 0.300, y: 0.600))
        descriptor.setBluePrimary(CGPoint(x: 0.150, y: 0.060))
        descriptor.setWhitePoint(CGPoint(x: 0.3127, y: 0.3290))
    }

    // MARK: - Custom virtual displays (#6)

    /// Creates the virtual display a configuration describes and puts it in the configured mode: the looks-like
    /// size in HiDPI (a 2× canvas) or 1×, at the configured refresh rate. Works with no physical display attached.
    public func createCustom(_ config: VirtualDisplayConfig) async -> Result<CGDirectDisplayID, StartError> {
        guard let api = api else { return .failure(.unavailable) }
        if let existing = customDisplays[config.id] { return .success(existing.displayID) }
        guard config.validationError == nil else { return .failure(.invalidConfig) }
        await waitForReleasedDisplays()
        if let existing = customDisplays[config.id] { return .success(existing.displayID) } // created meanwhile

        let w = config.width, h = config.height
        let pw = config.hiDPI ? w * 2 : w, ph = config.hiDPI ? h * 2 : h
        let hz = Double(config.refreshRate)
        var display: VirtualDisplayAPI? = autoreleasepool {
            let descriptor = api.descriptor.init()
            descriptor.setDispatchQueue(DispatchQueue.main)
            descriptor.setName(config.name as NSString)
            descriptor.setMaxPixelsWide(UInt32(pw))
            descriptor.setMaxPixelsHigh(UInt32(ph))
            // The size of a ~110 PPI panel with this looks-like size, so macOS treats it like a desktop monitor.
            descriptor.setSizeInMillimeters(CGSize(width: Double(w) / 110 * 25.4, height: Double(h) / 110 * 25.4))
            descriptor.setVendorID(Self.vendorID)
            descriptor.setProductID(config.productID)
            descriptor.setSerialNum(config.serialNumber)
            Self.setSRGB(descriptor)

            let display = api.display.init(descriptor: descriptor)
            let settings = api.settings.init()
            settings.setHiDPI(config.hiDPI ? 1 : 0)
            let sizes: [(Int, Int)] = config.hiDPI ? [(pw, ph), (w, h)] : [(w, h)]
            settings.setModes(sizes.map {
                api.mode.init(width: UInt32($0.0), height: UInt32($0.1), refreshRate: hz)
            } as NSArray)
            guard display.applySettings(settings), display.displayID != 0 else { return nil }
            return display
        }
        guard let id = display?.displayID else {
            sweepLeftovers()
            return .failure(.createFailed)
        }

        var wanted: DisplayModeItem?
        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let matching = SkyLightEngine.shared.fetchAllModes(for: id).filter {
                $0.isSafe && $0.width == w && $0.height == h && $0.isHiDPI == config.hiDPI
                    && (!config.hiDPI || ($0.pixelsWide == pw && $0.pixelsHigh == ph))
            }
            wanted = matching.min { abs($0.refreshRate - config.refreshRate) < abs($1.refreshRate - config.refreshRate) }
            if wanted != nil { break }
        }
        guard let mode = wanted, let created = display else {
            Self.discard(&display)
            sweepLeftovers()
            return .failure(.noHiDPIModes)
        }
        customDisplays[config.id] = CustomDisplay(config: config, displayID: id, display: created)
        display = nil
        // macOS gives a new virtual display a default mode of its own choosing; put it in the configured one.
        guard await Self.applyAndConfirm(mode, to: id) else {
            destroyCustom(config.id)
            return .failure(.switchFailed)
        }
        return .success(id)
    }

    /// Removes a custom virtual display. A physical display mirroring it is unmirrored first: destroying the source
    /// of a live mirror is undefined.
    public func destroyCustom(_ configID: UUID) {
        guard let custom = customDisplays[configID] else { return }
        for m in mirrors.values where m.virtualID == custom.displayID {
            unmirror(m.physicalID)
        }
        autoreleasepool {
            customDisplays[configID] = nil
        }
        sweepLeftovers()
    }

    /// Has `physical` mirror the custom virtual display `configID`, remembering the panel's mode to put back.
    public func mirror(_ physical: DisplayDevice, toCustom configID: UUID) -> Result<Void, StartError> {
        guard let custom = customDisplays[configID] else { return .failure(.createFailed) }
        guard physical.id != custom.displayID, !ownedDisplayIDs.contains(physical.id),
              session?.physicalID != physical.id, mirrors[physical.id] == nil,
              CGDisplayMirrorsDisplay(physical.id) == kCGNullDirectDisplay else { return .failure(.busy) }
        let previous = SkyLightEngine.shared.fetchCurrentModeNumber(for: physical.id)
        guard Self.mirror(physical.id, onto: custom.displayID) else { return .failure(.mirrorFailed) }
        mirrors[physical.id] = Mirror(
            physicalID: physical.id,
            physicalKey: Self.key(for: physical.id),
            physicalName: physical.name,
            virtualID: custom.displayID,
            configID: configID,
            previousPhysicalMode: previous
        )
        return .success(())
    }

    /// Ends a mirror started with `mirror(_:toCustom:)` and puts the panel back in its previous mode.
    public func unmirror(_ physicalID: CGDirectDisplayID) {
        guard let m = mirrors.removeValue(forKey: physicalID) else { return }
        if CGDisplayIsOnline(physicalID) != 0 {
            Self.mirror(physicalID, onto: kCGNullDirectDisplay)
        }
        Self.restoreMode(m.previousPhysicalMode, on: physicalID)
    }

    /// Forgets mirrors whose panel went away or stopped mirroring (unplugged, or changed in System Settings).
    /// Returns the ones dropped.
    @discardableResult
    public func dropStaleMirrors() -> [Mirror] {
        let stale = mirrors.values.filter {
            CGDisplayIsOnline($0.physicalID) == 0 || CGDisplayMirrorsDisplay($0.physicalID) != $0.virtualID
        }
        for m in stale {
            mirrors[m.physicalID] = nil
            if CGDisplayIsOnline(m.physicalID) != 0 {
                Self.mirror(m.physicalID, onto: kCGNullDirectDisplay)
                Self.restoreMode(m.previousPhysicalMode, on: m.physicalID)
            }
        }
        return stale
    }

    /// Unmirrors everything, removes every virtual display this process made and ends the fallback: for quitting.
    public func stopAll() {
        for id in Array(mirrors.keys) { unmirror(id) }
        autoreleasepool {
            customDisplays.removeAll()
        }
        stop()
    }

    /// macOS normally restores a panel's mode after unmirroring by itself; check once it has settled.
    private static func restoreMode(_ previous: Int32, on physical: CGDirectDisplayID) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if previous >= 0, CGDisplayIsOnline(physical) != 0,
               CGDisplayMirrorsDisplay(physical) == kCGNullDirectDisplay,
               SkyLightEngine.shared.fetchCurrentModeNumber(for: physical) != previous {
                SkyLightEngine.shared.applyMode(previous, to: physical, permanently: true)
            }
        }
    }

    /// Stops mirroring, removes the virtual display and puts the real display back in the mode it had before, or in
    /// `next` (a native mode the user picked). Unmirroring comes first: the source of a live mirror is never released.
    public func stop(thenApply next: Int32? = nil) {
        guard let physical = session?.physicalID, let saved = session?.previousPhysicalMode else { return }
        let previous = next ?? saved
        Self.mirror(physical, onto: kCGNullDirectDisplay)
        // The session holds the only reference to the virtual display; dropping it releases the display.
        autoreleasepool {
            session = nil
        }
        sweepLeftovers()
        // macOS normally restores the panel's previous mode by itself; check once it has settled.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if previous >= 0, CGDisplayIsOnline(physical) != 0,
               SkyLightEngine.shared.fetchCurrentModeNumber(for: physical) != previous {
                SkyLightEngine.shared.applyMode(previous, to: physical, permanently: true)
            }
        }
    }

    /// Releases a virtual display that never became a session (setup failed part-way).
    private static func discard(_ display: inout VirtualDisplayAPI?) {
        autoreleasepool {
            display = nil
        }
    }

    /// Online FreeDisplay virtual displays this process doesn't own: released ones macOS has not removed yet.
    nonisolated static func leftoverVirtualDisplays(except owned: Set<CGDirectDisplayID> = []) -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).filter { !owned.contains($0) && CGDisplayVendorNumber($0) == vendorID }
    }

    /// Makes sure no released virtual display is left behind as an invisible extended desktop. macOS removes one
    /// within a fraction of a second; if it is still online after a second, the fallback commit makes it go.
    public func sweepLeftovers() {
        Task { @MainActor in
            for attempt in 0..<12 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Self.leftoverVirtualDisplays(except: self.ownedDisplayIDs).isEmpty { return }
                if attempt >= 3 { Self.flushReleasedDisplays() }
            }
        }
    }

    /// Fallback for a released virtual display that stays online: an empty permanent configuration commit makes
    /// WindowServer drop it. Normally not needed; macOS removes the display on release.
    private static func flushReleasedDisplays() {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGCompleteDisplayConfiguration(config, .permanently)
    }

    @discardableResult
    private static func mirror(_ display: CGDirectDisplayID, onto primary: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        guard CGConfigureDisplayMirrorOfDisplay(config, display, primary) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }
}
