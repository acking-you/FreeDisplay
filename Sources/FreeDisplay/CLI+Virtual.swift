import AppKit
import Foundation

// `freedisplay virtual ...` (#6). A virtual display lives only as long as the process that made it, and a CLI
// command exits at once, so these commands edit the saved configurations and ask the running app (over a
// distributed notification) to create or remove the display.
extension CLIRunner {
    static func cmdVirtual(args: [String]) -> Int32 {
        let sub = args.first?.lowercased() ?? "list"
        let rest = Array(args.dropFirst())
        var configs = VirtualDisplayStore.load()
        switch sub {
        case "list":
            if configs.isEmpty {
                print(L10n.tr(zh: "还没有保存的虚拟屏。", en: "No saved virtual displays."))
            }
            let online = onlineVirtualIDs()
            for c in configs {
                let state = online.contains { CGDisplayModelNumber($0) == c.productID && CGDisplaySerialNumber($0) == c.serialNumber }
                    ? L10n.tr(zh: "已开启", en: "on") : L10n.tr(zh: "未开启", en: "off")
                let kind = c.hiDPI
                    ? L10n.tr(zh: "HiDPI 画布 \(c.canvasWidth)x\(c.canvasHeight)", en: "HiDPI canvas \(c.canvasWidth)x\(c.canvasHeight)")
                    : "1x"
                let launch = c.createAtLaunch ? L10n.tr(zh: " · 启动时创建", en: " · at launch") : ""
                print("  \(c.name): \(c.width)x\(c.height) \(kind) @ \(c.refreshRate)Hz [\(state)]\(launch)")
            }
            return 0
        case "create":
            guard rest.count >= 2, let (w, h) = VirtualDisplayStore.parseSize(rest[1]) else {
                fputs(usage, stderr)
                return 1
            }
            var hz = 60
            if let i = rest.firstIndex(of: "--hz"), i + 1 < rest.count {
                guard let value = Int(rest[i + 1]) else {
                    fputs(usage, stderr)
                    return 1
                }
                hz = value
            }
            let config = VirtualDisplayConfig(
                name: rest[0], width: w, height: h, hiDPI: !rest.contains("--lodpi"), refreshRate: hz,
                createAtLaunch: rest.contains("--at-launch")
            )
            if let error = config.validationError {
                fputs("\(error)\n", stderr)
                return 1
            }
            guard !configs.contains(where: { $0.name == config.name }) else {
                fputs(L10n.tr(zh: "已有同名虚拟屏: \(config.name)\n", en: "A virtual display named \(config.name) exists\n"), stderr)
                return 1
            }
            configs.append(config)
            VirtualDisplayStore.save(configs)
            print(L10n.tr(
                zh: "已保存虚拟屏 \(config.name)：看起来像 \(config.width)x\(config.height)，画布 \(config.canvasWidth)x\(config.canvasHeight)，\(hz)Hz。",
                en: "Saved virtual display \(config.name): looks like \(config.width)x\(config.height), canvas \(config.canvasWidth)x\(config.canvasHeight), \(hz)Hz."
            ))
            return notifyApp(action: "create", id: config.id)
        case "on", "off":
            guard let name = rest.first, let config = configs.first(where: { $0.name == name }) else {
                fputs(L10n.tr(zh: "找不到虚拟屏: \(rest.first ?? "")\n", en: "No virtual display named \(rest.first ?? "")\n"), stderr)
                return 1
            }
            return notifyApp(action: sub == "on" ? "create" : "destroy", id: config.id)
        case "remove":
            guard let name = rest.first, configs.contains(where: { $0.name == name }) else {
                fputs(L10n.tr(zh: "找不到虚拟屏: \(rest.first ?? "")\n", en: "No virtual display named \(rest.first ?? "")\n"), stderr)
                return 1
            }
            configs.removeAll { $0.name == name }
            VirtualDisplayStore.save(configs)
            print(L10n.tr(zh: "已删除虚拟屏 \(name)。", en: "Removed virtual display \(name)."))
            _ = notifyApp(action: "reload", id: nil)
            return 0
        default:
            fputs(usage, stderr)
            return 1
        }
    }

    private static var usage: String {
        L10n.tr(
            zh: "用法: freedisplay virtual list | create <名称> <宽x高> [--hz <刷新率>] [--lodpi] [--at-launch] | on <名称> | off <名称> | remove <名称>\n",
            en: "Usage: freedisplay virtual list | create <name> <WxH> [--hz <rate>] [--lodpi] [--at-launch] | on <name> | off <name> | remove <name>\n"
        )
    }

    /// Tells the running app to act; without one, says that the display appears when FreeDisplay runs.
    private static func notifyApp(action: String, id: UUID?) -> Int32 {
        let bundleID = Bundle.main.bundleIdentifier ?? "local.opensource.FreeDisplay"
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }.isEmpty
        var info: [String: String] = ["action": action]
        if let id = id { info["id"] = id.uuidString }
        DistributedNotificationCenter.default().postNotificationName(
            VirtualDisplayStore.changedNotification, object: nil, userInfo: info, deliverImmediately: true
        )
        if !running && action != "reload" {
            print(L10n.tr(
                zh: "FreeDisplay 未在运行：虚拟屏只在 FreeDisplay 运行时存在，打开 FreeDisplay 后在面板中开启（或使用 --at-launch）。",
                en: "FreeDisplay isn't running: virtual displays exist only while it runs. Open FreeDisplay and turn it on in the panel (or use --at-launch)."
            ))
        }
        return 0
    }

    private static func onlineVirtualIDs() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).filter { CGDisplayVendorNumber($0) == VirtualDisplayEngine.vendorID }
    }
}
