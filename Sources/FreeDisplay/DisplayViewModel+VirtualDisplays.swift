import AppKit
import CoreGraphics

// Standalone virtual displays (#6), mirroring one onto a chosen panel (#7) and HiDPI sizes past a panel's canvas
// cap (#8). The state lives in DisplayViewModel; VirtualDisplayEngine owns the displays themselves.
extension DisplayViewModel {
    private var engine: VirtualDisplayEngine { VirtualDisplayEngine.shared }

    /// Called once from init: creates the configurations marked "create at launch" and listens for the CLI and for
    /// wake.
    func setUpVirtualDisplays() {
        virtualObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: VirtualDisplayStore.changedNotification, object: nil, queue: .main
        ) { [weak self] note in
            let action = note.userInfo?["action"] as? String
            let id = (note.userInfo?["id"] as? String).flatMap(UUID.init(uuidString:))
            Task { @MainActor in self?.handleVirtualDisplayRequest(action: action, id: id) }
        })
        virtualObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // The displays come back over a few seconds after a wake.
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self = self else { return }
                self.refreshDisplays()
                self.scheduleMirrorCheck()
            }
        })
        guard engine.isAvailable else { return }
        let atLaunch = virtualConfigs.filter { $0.createAtLaunch }
        guard !atLaunch.isEmpty else { return }
        Task { @MainActor in
            for config in atLaunch {
                await self.create(config, quietly: true)
            }
            self.checkMirrors()
        }
    }

    public func isCreated(_ config: VirtualDisplayConfig) -> Bool { engine.customDisplays[config.id] != nil }

    public func virtualDisplayID(_ config: VirtualDisplayConfig) -> CGDirectDisplayID? {
        engine.customDisplays[config.id]?.displayID
    }

    /// The panel mirroring this configuration's display, if any.
    public func mirrorPanel(of config: VirtualDisplayConfig) -> VirtualDisplayEngine.Mirror? {
        engine.mirrors.values.first { $0.configID == config.id }
    }

    /// Physical displays a virtual display can be mirrored onto: real panels that mirror nothing and aren't in use
    /// by the HiDPI fallback. From `displays`, so the panel's views don't query the hardware on every redraw.
    public var mirrorTargets: [DisplayDevice] {
        displays.filter {
            !$0.virtualHiDPI && CGDisplayVendorNumber($0.id) != VirtualDisplayEngine.vendorID
                && engine.session?.physicalID != $0.id && engine.mirrors[$0.id] == nil
                && CGDisplayMirrorsDisplay($0.id) == kCGNullDirectDisplay
        }
    }

    public func savedTargetName(_ config: VirtualDisplayConfig) -> String? {
        guard let key = config.mirrorTargetKey else { return nil }
        return displays.first { VirtualDisplayEngine.key(for: $0.id) == key }?.name
            ?? L10n.tr(zh: "未连接的显示器", en: "a display that isn't connected")
    }

    // MARK: Configurations

    /// Adds or replaces a configuration; returns why it was refused, or nil. A display that is on keeps its old
    /// settings until it is turned off and on again.
    @discardableResult
    public func saveVirtualConfig(_ config: VirtualDisplayConfig) -> String? {
        if let error = config.validationError { return error }
        if virtualConfigs.contains(where: { $0.id != config.id && $0.name == config.name }) {
            return L10n.tr(zh: "已有同名虚拟屏", en: "A virtual display with that name exists")
        }
        if let i = virtualConfigs.firstIndex(where: { $0.id == config.id }) {
            virtualConfigs[i] = config
        } else {
            virtualConfigs.append(config)
        }
        VirtualDisplayStore.save(virtualConfigs)
        return nil
    }

    public func deleteVirtualConfig(_ config: VirtualDisplayConfig) {
        destroy(config)
        virtualConfigs.removeAll { $0.id == config.id }
        VirtualDisplayStore.save(virtualConfigs)
    }

    public func setCreateAtLaunch(_ config: VirtualDisplayConfig, _ on: Bool) {
        var c = config
        c.createAtLaunch = on
        saveVirtualConfig(c)
    }

    // MARK: Create and destroy

    public func toggleCreated(_ config: VirtualDisplayConfig) {
        if isCreated(config) {
            destroy(config)
        } else {
            Task { @MainActor in await self.create(config, quietly: false) }
        }
    }

    func create(_ config: VirtualDisplayConfig, quietly: Bool) async {
        guard !customBusy.contains(config.id) else { return }
        customBusy.insert(config.id)
        let result = await engine.createCustom(config)
        customBusy.remove(config.id)
        refreshDisplays()
        switch result {
        case .success:
            if !quietly {
                showFlashMessage(L10n.tr(
                    zh: "已创建虚拟屏「\(config.name)」：看起来像 \(config.sizeText)，画布 \(config.canvasText)",
                    en: "Created \"\(config.name)\": looks like \(config.sizeText), canvas \(config.canvasText)"
                ))
            }
        case .failure(let error):
            showFlashMessage(L10n.tr(
                zh: "创建虚拟屏「\(config.name)」失败：\(error.message)",
                en: "Couldn't create \"\(config.name)\": \(error.message)"
            ))
        }
    }

    func destroy(_ config: VirtualDisplayConfig) {
        if let m = mirrorPanel(of: config), m.physicalID == pendingMirrorPanel {
            cancelMirrorTimer()
        }
        if let id = virtualDisplayID(config), selectedDisplayID == id {
            selectedDisplayID = mirrorPanel(of: config)?.physicalID ?? CGMainDisplayID()
        }
        engine.destroyCustom(config.id)
        refreshDisplays()
    }

    private func handleVirtualDisplayRequest(action: String?, id: UUID?) {
        virtualConfigs = VirtualDisplayStore.load()
        // A configuration removed from the CLI takes its display with it.
        for configID in Array(engine.customDisplays.keys) where !virtualConfigs.contains(where: { $0.id == configID }) {
            engine.destroyCustom(configID)
        }
        if let id = id, let config = virtualConfigs.first(where: { $0.id == id }) {
            switch action {
            case "create": Task { @MainActor in await self.create(config, quietly: false) }
            case "destroy": destroy(config)
            default: break
            }
        }
        refreshDisplays()
    }

    // MARK: Mirroring (#7)

    /// Has `physicalID` mirror the configuration's virtual display, creating it first if needed. Undone after 15
    /// seconds unless the user keeps it.
    public func startMirror(_ config: VirtualDisplayConfig, onto physicalID: CGDirectDisplayID) {
        guard pendingMirrorPanel == nil,
              let panel = mirrorTargets.first(where: { $0.id == physicalID }) else { return }
        Task { @MainActor in
            if !self.isCreated(config) {
                await self.create(config, quietly: true)
                guard self.isCreated(config) else { return }
            }
            // Mirroring commits the configuration, which would also keep an unconfirmed refresh-rate change.
            if self.pendingRevertSeconds > 0 {
                self.revertRefreshRateChange()
            }
            switch self.engine.mirror(panel, toCustom: config.id) {
            case .success:
                self.refreshDisplays()
                self.startMirrorCountdown(physicalID)
            case .failure(let error):
                self.showFlashMessage(L10n.tr(zh: "镜像失败：\(error.message)", en: "Mirroring failed: \(error.message)"))
            }
        }
    }

    /// Keeps the pending mirror; with `remember`, it comes back whenever this panel and the virtual display are
    /// both online.
    public func confirmMirror(remember: Bool) {
        guard let panel = pendingMirrorPanel, let m = engine.mirrors[panel] else { return }
        cancelMirrorTimer()
        if remember, var config = virtualConfigs.first(where: { $0.id == m.configID }) {
            config.mirrorTargetKey = m.physicalKey
            saveVirtualConfig(config)
        }
        showFlashMessage(remember
            ? L10n.tr(zh: "已保留镜像，重新连接时自动恢复", en: "Mirror kept; it comes back on reconnect")
            : L10n.tr(zh: "已保留镜像", en: "Mirror kept"))
    }

    /// Ends a mirror; the panel goes back to the mode it had. With `forget`, also drops a saved association with
    /// that panel.
    public func stopMirror(_ physicalID: CGDirectDisplayID, forget: Bool = true) {
        if pendingMirrorPanel == physicalID {
            cancelMirrorTimer()
        }
        if forget, let m = engine.mirrors[physicalID],
           var config = virtualConfigs.first(where: { $0.id == m.configID }), config.mirrorTargetKey == m.physicalKey {
            config.mirrorTargetKey = nil
            saveVirtualConfig(config)
        }
        if let m = engine.mirrors[physicalID], selectedDisplayID == m.virtualID {
            selectedDisplayID = physicalID
        }
        // Not put back by itself during this connection; a saved association comes back on the next one.
        if let key = engine.mirrors[physicalID]?.physicalKey {
            mirrorRestoreTried.insert(key)
        }
        engine.unmirror(physicalID)
        refreshDisplays()
    }

    public func forgetMirrorTarget(_ config: VirtualDisplayConfig) {
        var c = config
        c.mirrorTargetKey = nil
        saveVirtualConfig(c)
    }

    private func startMirrorCountdown(_ physicalID: CGDirectDisplayID) {
        cancelMirrorTimer()
        pendingMirrorPanel = physicalID
        mirrorConfirmSeconds = 15
        mirrorTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                if self.mirrorConfirmSeconds > 1 {
                    self.mirrorConfirmSeconds -= 1
                } else {
                    self.stopMirror(physicalID, forget: false)
                    self.showFlashMessage(L10n.tr(zh: "未确认，已解除镜像", en: "Not confirmed; mirroring stopped"))
                }
            }
        }
    }

    private func cancelMirrorTimer() {
        mirrorTimer?.invalidate()
        mirrorTimer = nil
        mirrorConfirmSeconds = 0
        pendingMirrorPanel = nil
    }

    /// Called on every screen change.
    func syncCustomVirtualDisplays() {
        scheduleMirrorCheck()
    }

    /// Runs checkMirrors once the screens have been quiet for 6 seconds. A panel can drop offline for a few seconds
    /// while it re-syncs to a new mirror (3.4 s measured on a G24H2 with macOS 27); judged during that, a working
    /// mirror would look gone.
    func scheduleMirrorCheck() {
        mirrorCheck?.cancel()
        mirrorCheck = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            self.tearDownGoneFallback()
            self.checkMirrors()
        }
    }

    /// Keeps the mirrors in step with the hardware: drops one whose panel went away or stopped mirroring, and puts a
    /// saved one back, once per connection, onto its own panel only.
    func checkMirrors() {
        refreshDisplays()
        let dropped = engine.dropStaleMirrors()
        if let pending = pendingMirrorPanel, dropped.contains(where: { $0.physicalID == pending }) {
            cancelMirrorTimer()
        }
        // A panel that is gone once the screens settled was disconnected: its saved mirror may come back next time.
        let online = Set(Self.onlineDisplays().map { VirtualDisplayEngine.key(for: $0) })
        mirrorRestoreTried.formIntersection(online)
        // One that is still here was unmirrored by someone else (System Settings): don't fight it.
        for m in dropped where online.contains(m.physicalKey) {
            mirrorRestoreTried.insert(m.physicalKey)
        }
        let targets = mirrorTargets
        var restored = false
        for config in virtualConfigs {
            guard let key = config.mirrorTargetKey, isCreated(config), mirrorPanel(of: config) == nil,
                  !mirrorRestoreTried.contains(key),
                  let panel = targets.first(where: { VirtualDisplayEngine.key(for: $0.id) == key }) else { continue }
            mirrorRestoreTried.insert(key)
            if case .success = engine.mirror(panel, toCustom: config.id) { restored = true }
        }
        if !dropped.isEmpty || restored {
            refreshDisplays()
        }
    }

    private static func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    // MARK: HiDPI past the canvas cap (#8)

    public func hiDPITargets(for disp: DisplayDevice) -> [HiDPITarget] {
        disp.beyondCapTargets(unswitchable: unswitchableSizes[disp.id] ?? [])
    }

    /// Switches to a looks-like size: the panel's own mode when macOS offers one that works, a mirrored virtual
    /// display otherwise. A listed mode counts only once it is current.
    public func applyHiDPITarget(_ target: HiDPITarget, on disp: DisplayDevice) {
        switch target.kind {
        case .native(let listed):
            let hz = disp.currentMode?.refreshRate ?? disp.maxRefreshRate
            let mode = disp.findBestMode(width: listed.width, height: listed.height, hiDPI: true, preferredHz: hz) ?? listed
            selectMode(mode, requireConfirmIfHzChanges: false)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if SkyLightEngine.shared.fetchCurrentModeNumber(for: disp.id) != mode.modeNumber {
                    self.unswitchableSizes[disp.id, default: []].insert(target.id)
                    self.showFlashMessage(L10n.tr(
                        zh: "macOS 列出了 \(target.width)×\(target.height)，但没能切换过去；可以改用虚拟屏镜像",
                        en: "macOS lists \(target.width)×\(target.height) but didn't switch to it; try the mirrored virtual display"
                    ))
                }
            }
        case .listedNotSwitchable, .needsVirtual:
            enableVirtualHiDPI(target: (target.width, target.height))
        }
    }
}
