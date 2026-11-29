import AppKit
import CoreGraphics

// Custom HiDPI sizes (#3), Flexible Scaling (#4) and "Activate now" (#5) for the selected physical display. The
// override file is HiDPIOverrideEngine's; the reconnect is DisplayReconnector's.
extension DisplayViewModel {
    private var overrides: HiDPIOverrideEngine { HiDPIOverrideEngine.shared }

    public func customHiDPIStates(for disp: DisplayDevice) -> [HiDPIOverrideEngine.SizeState] {
        overrides.states(for: disp)
    }

    public func flexibleStep(for disp: DisplayDevice) -> Int? {
        overrides.flexibleStep(HiDPIOverrideEngine.Model(disp.id))
    }

    /// Adds a looks-like size; returns why it was refused, or nil.
    @discardableResult
    public func addCustomHiDPI(_ size: ScaledSize) -> String? {
        guard let disp = selectedDisplay, HiDPIOverrideEngine.supports(disp) else { return nil }
        if let problem = HiDPIOverrideEngine.validate(size, for: disp) { return problem }
        return change(disp, sizes: [size]) {
            try self.overrides.addManual([size], model: HiDPIOverrideEngine.Model(disp.id))
        }
    }

    public func removeCustomHiDPI(_ size: ScaledSize) {
        guard let disp = selectedDisplay else { return }
        _ = change(disp, sizes: []) {
            try self.overrides.removeManual([size], model: HiDPIOverrideEngine.Model(disp.id))
        }
    }

    public func setFlexibleScaling(step: Int?) {
        guard let disp = selectedDisplay, HiDPIOverrideEngine.supports(disp) else { return }
        _ = change(disp, sizes: nil) {
            try self.overrides.setFlexible(step: step, display: disp)
        }
    }

    /// Runs one override change. On success says it was written and, when sizes were added, offers to activate them.
    private func change(_ disp: DisplayDevice, sizes: [ScaledSize]?, _ body: () throws -> Void) -> String? {
        do {
            try body()
        } catch let error as HiDPIOverrideEngine.OverrideError {
            hiDPINotice = error.message
            return error == .cancelled ? nil : error.message
        } catch {
            hiDPINotice = error.localizedDescription
            return error.localizedDescription
        }
        refreshDisplays()
        let pending = pendingHiDPISizes(disp)
        hiDPINotice = pending.isEmpty
            ? L10n.tr(zh: "已写入覆盖文件。", en: "Written to the override file.")
            : L10n.tr(
                zh: "已写入 \(pending.count) 个档位，macOS 还未提供。点「立即激活」让显示器重新读取，或拔插一次线缆。",
                en: "Wrote \(pending.count) size(s) macOS doesn't offer yet. Click Activate Now to have the display re-read them, or replug the cable."
            )
        return nil
    }

    /// Sizes in the override that macOS doesn't offer yet.
    public func pendingHiDPISizes(_ disp: DisplayDevice) -> [ScaledSize] {
        customHiDPIStates(for: disp).filter { $0.written && $0.offered == nil }.map { $0.size }
    }

    public func activateHiDPI() {
        guard let disp = selectedDisplay, !hiDPIActivating else { return }
        let expected = pendingHiDPISizes(disp)
        hiDPIActivating = true
        hiDPINotice = L10n.tr(zh: "正在让显示器重新读取档位…", en: "Having the display re-read its sizes…")
        Task { @MainActor in
            let outcome = await DisplayReconnector.shared.activate(disp, expecting: expected)
            self.hiDPIActivating = false
            self.refreshDisplays()
            switch outcome {
            case .activated(let id):
                self.selectedDisplayID = id
                self.hiDPINotice = L10n.tr(
                    zh: "已激活：macOS 现在提供 \(expected.count) 个新档位。",
                    en: "Activated: macOS now offers \(expected.count) new size(s)."
                )
            case .missing(let id, _):
                self.selectedDisplayID = id
                self.hiDPINotice = outcome.hint
            case .lost:
                self.hiDPINotice = outcome.hint
            }
        }
    }

    /// Switches to a custom size macOS offers, keeping the refresh rate when it can.
    public func useCustomHiDPI(_ state: HiDPIOverrideEngine.SizeState) {
        guard let disp = selectedDisplay, state.offered != nil else { return }
        let hz = disp.currentMode?.refreshRate ?? disp.maxRefreshRate
        guard let mode = disp.findBestMode(width: state.size.width, height: state.size.height, hiDPI: true, preferredHz: hz)
        else { return }
        selectMode(mode, requireConfirmIfHzChanges: false)
    }
}
