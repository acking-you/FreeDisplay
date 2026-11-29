import CoreGraphics
import Foundation
import IOKit

/// "Activate now" for HiDPI sizes just written to a display's override (#5): makes macOS read the override again
/// without unplugging the cable, then checks that the sizes really appeared.
///
/// It first asks the display's framebuffer to probe again (IOServiceRequestProbe). If that doesn't bring the sizes,
/// and another display stays active, it turns the display off and on again with SkyLight's
/// `SLSConfigureDisplayEnabled` (loaded with dlsym; optional), for this session only. It never turns off the only
/// active display: if FreeDisplay stopped before turning it back on, the Mac would be left without a screen.
/// Afterwards the display's position, the main display and the mode (size, HiDPI, refresh rate) are put back; the
/// display is found again by vendor, product and serial, since its ID can change.
@MainActor
public final class DisplayReconnector {
    public static let shared = DisplayReconnector()

    public enum Outcome: Equatable {
        /// The display is back with every expected size; its ID now.
        case activated(CGDirectDisplayID)
        /// The display came back but some sizes are still missing.
        case missing(CGDirectDisplayID, [ScaledSize])
        /// The display didn't come back in time (after being turned off, it is turned on again in any case).
        case lost

        public var hint: String? {
            switch self {
            case .activated: return nil
            case .missing, .lost:
                return L10n.tr(
                    zh: "已写入，但 macOS 还没读到新档位。请拔插一次显示器线缆，或重启 Mac。",
                    en: "Written, but macOS hasn't read the new sizes yet. Unplug and replug the display cable, or restart your Mac."
                )
            }
        }
    }

    private typealias EnableFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private let configureEnabled: EnableFn?
    private let displayInfo: (@convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?)?
    public private(set) var busy = false
    /// A display this process turned off and has not turned on yet; `restoreIfNeeded()` turns it back on at quit.
    private var disabled: CGDirectDisplayID?

    private init() {
        let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        configureEnabled = skyLight.flatMap { dlsym($0, "SLSConfigureDisplayEnabled") }.map { unsafeBitCast($0, to: EnableFn.self) }
        let coreDisplay = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)
        displayInfo = coreDisplay.flatMap { dlsym($0, "CoreDisplay_DisplayCreateInfoDictionary") }
            .map { unsafeBitCast($0, to: (@convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?).self) }
    }

    private struct Snapshot {
        let id: CGDirectDisplayID
        let key: String
        let origin: CGPoint
        let wasMain: Bool
        let mode: DisplayModeItem?
    }

    /// Whether turning the display off and on is possible right now: SkyLight has the call, and another display
    /// stays active meanwhile.
    public func canPowerCycle(_ id: CGDirectDisplayID) -> Bool {
        configureEnabled != nil && Self.activeDisplays().contains { $0 != id }
    }

    public func activate(_ display: DisplayDevice, expecting sizes: [ScaledSize]) async -> Outcome {
        guard !busy else { return .lost }
        busy = true
        defer { busy = false }
        let snap = Snapshot(
            id: display.id,
            key: VirtualDisplayEngine.key(for: display.id),
            origin: CGDisplayBounds(display.id).origin,
            wasMain: CGDisplayIsMain(display.id) != 0,
            mode: display.currentMode
        )

        // 1. Ask the framebuffer to probe the display again. On Apple silicon that re-links the display: it can drop
        // out of the active list for a few seconds before it comes back with its modes read again.
        probe(display.id)
        let probed = await waitForSizes(snap, sizes, seconds: 10)
        if let id = probed, missingSizes(id, sizes).isEmpty {
            restore(snap, as: id)
            return .activated(id)
        }

        // 2. Turn it off and on again, only while another display stays active.
        guard canPowerCycle(display.id), let setEnabled = configureEnabled else {
            guard let id = probed ?? find(snap) else { return .lost }
            restore(snap, as: id)
            let missing = missingSizes(id, sizes)
            return missing.isEmpty ? .activated(id) : .missing(id, missing)
        }
        guard Self.commit({ setEnabled($0, display.id, false) }) else {
            return .missing(display.id, missingSizes(display.id, sizes))
        }
        disabled = display.id
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        var back: CGDirectDisplayID?
        for attempt in 0..<3 where back == nil {
            _ = Self.commit({ setEnabled($0, display.id, true) })
            back = await waitForDisplay(snap, seconds: attempt == 2 ? 8 : 4)
        }
        disabled = nil
        guard let id = back else { return .lost }
        let appeared = await waitForSizes(snap, sizes, seconds: 3) ?? id
        restore(snap, as: appeared)
        let missing = missingSizes(appeared, sizes)
        return missing.isEmpty ? .activated(appeared) : .missing(appeared, missing)
    }

    /// Turns back on a display left off by an interrupted activation; called when the app quits.
    public func restoreIfNeeded() {
        guard let id = disabled, let setEnabled = configureEnabled else { return }
        _ = Self.commit({ setEnabled($0, id, true) })
        disabled = nil
    }

    // MARK: Steps

    /// IOServiceRequestProbe on the framebuffer behind the display (its IODisplayLocation from CoreDisplay).
    private func probe(_ id: CGDirectDisplayID) {
        guard let info = displayInfo?(id)?.takeRetainedValue() as? [String: Any],
              let location = info["IODisplayLocation"] as? String else { return }
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, location)
        guard entry != 0 else { return }
        defer { IOObjectRelease(entry) }
        IOServiceRequestProbe(entry, 0)
    }

    private static func commit(_ change: (CGDisplayConfigRef?) -> CGError) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        guard change(config) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    static func activeDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// The display again, by identity: the same ID if it kept it, else the one display with the same vendor,
    /// product and serial (two identical panels without serials are ambiguous, so neither is picked).
    private func find(_ snap: Snapshot) -> CGDirectDisplayID? {
        let active = Self.activeDisplays()
        if active.contains(snap.id), VirtualDisplayEngine.key(for: snap.id) == snap.key { return snap.id }
        let matches = active.filter { VirtualDisplayEngine.key(for: $0) == snap.key }
        return matches.count == 1 ? matches[0] : nil
    }

    private func waitForDisplay(_ snap: Snapshot, seconds: Double) async -> CGDirectDisplayID? {
        for _ in 0..<Int(seconds * 4) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if let id = find(snap) { return id }
        }
        return nil
    }

    private func waitForSizes(_ snap: Snapshot, _ sizes: [ScaledSize], seconds: Double) async -> CGDirectDisplayID? {
        var last: CGDirectDisplayID?
        for _ in 0..<Int(seconds * 4) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let id = find(snap) else { continue }
            last = id
            if missingSizes(id, sizes).isEmpty { return id }
        }
        return last
    }

    func missingSizes(_ id: CGDirectDisplayID, _ sizes: [ScaledSize]) -> [ScaledSize] {
        let offered = Set(SkyLightEngine.shared.fetchAllModes(for: id)
            .filter { $0.isHiDPI && $0.isSafe }
            .map { ScaledSize(width: $0.width, height: $0.height) })
        return sizes.filter { !offered.contains($0) }
    }

    /// Puts back the mode (matched by size, HiDPI and refresh rate, since mode numbers change when the list is
    /// rebuilt), the position and the main display.
    private func restore(_ snap: Snapshot, as id: CGDirectDisplayID) {
        if let old = snap.mode {
            let modes = SkyLightEngine.shared.fetchAllModes(for: id).filter {
                $0.isSafe && $0.width == old.width && $0.height == old.height && $0.isHiDPI == old.isHiDPI
            }
            if let m = modes.first(where: { $0.refreshRate == old.refreshRate }) ?? modes.max(by: { $0.refreshRate < $1.refreshRate }),
               m.modeNumber != SkyLightEngine.shared.fetchCurrentModeNumber(for: id) {
                SkyLightEngine.shared.applyMode(m.modeNumber, to: id, permanently: true)
            }
        }
        let now = CGDisplayBounds(id).origin
        let isMain = CGDisplayIsMain(id) != 0
        guard now != snap.origin || isMain != snap.wasMain else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        if snap.wasMain {
            // The main display is the one at (0, 0): move every display so this one is there again.
            for other in Self.activeDisplays() where CGDisplayMirrorsDisplay(other) == kCGNullDirectDisplay {
                let o = CGDisplayBounds(other).origin
                CGConfigureDisplayOrigin(config, other, Int32(o.x - now.x), Int32(o.y - now.y))
            }
        } else {
            CGConfigureDisplayOrigin(config, id, Int32(snap.origin.x), Int32(snap.origin.y))
        }
        CGCompleteDisplayConfiguration(config, .permanently)
    }
}
