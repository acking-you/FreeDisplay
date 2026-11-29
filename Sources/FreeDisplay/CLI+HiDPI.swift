import AppKit
import Foundation

// `freedisplay hidpi ...` (#3–#5): custom HiDPI sizes in the display override of the main display's model.
extension CLIRunner {
    static func cmdHiDPI(args: [String]) -> Int32 {
        let sub = args.first?.lowercased() ?? "list"
        let rest = Array(args.dropFirst())
        guard let d = SkyLightEngine.shared.queryDisplays().first(where: { HiDPIOverrideEngine.supports($0) }) else {
            fputs(L10n.tr(zh: "没有可添加 HiDPI 档位的外接显示器。\n", en: "No external display to add HiDPI sizes to.\n"), stderr)
            return 1
        }
        let engine = HiDPIOverrideEngine.shared
        let model = HiDPIOverrideEngine.Model(d.id)
        do {
            switch sub {
            case "list":
                print(L10n.tr(
                    zh: "\(d.name) 的自定义 HiDPI 档位（覆盖文件 \(engine.overrideURL(model).path)，同型号显示器共用）:",
                    en: "Custom HiDPI sizes for \(d.name) (override \(engine.overrideURL(model).path), shared by displays of this model):"
                ))
                let states = engine.states(for: d)
                if states.isEmpty { print(L10n.tr(zh: "  （无）", en: "  (none)")) }
                for s in states {
                    let kind = s.kind == .manual ? L10n.tr(zh: "手动", en: "manual") : L10n.tr(zh: "细分", en: "flexible")
                    print("  \(s.size.text.padding(toLength: 11, withPad: " ", startingAt: 0)) \(L10n.tr(zh: "画布", en: "canvas")) \(s.size.width * 2)x\(s.size.height * 2)  [\(kind)] \(CustomHiDPISection.stateLabel(s))")
                }
                if let step = engine.flexibleStep(model) {
                    print(L10n.tr(zh: "  细分缩放: 开（步长 \(step) 点）", en: "  Flexible Scaling: on (step \(step) pt)"))
                }
                return 0
            case "add", "remove":
                let sizes = rest.compactMap(ScaledSize.init)
                guard !sizes.isEmpty, sizes.count == rest.count else {
                    fputs(usageHiDPI, stderr)
                    return 1
                }
                if sub == "add" {
                    for s in sizes {
                        if let problem = HiDPIOverrideEngine.validate(s, for: d) {
                            fputs("\(s.text): \(problem)\n", stderr)
                            return 1
                        }
                    }
                    try engine.addManual(sizes, model: model)
                } else {
                    try engine.removeManual(sizes, model: model)
                }
            case "flexible":
                guard let state = rest.first?.lowercased(), state == "on" || state == "off" else {
                    fputs(usageHiDPI, stderr)
                    return 1
                }
                var step = HiDPIOverrideEngine.defaultFlexibleStep
                if let i = rest.firstIndex(of: "--step"), i + 1 < rest.count {
                    guard let value = Int(rest[i + 1]), HiDPIOverrideEngine.flexibleSteps.contains(value) else {
                        fputs(L10n.tr(zh: "步长可选: 8, 16, 32, 64\n", en: "Step must be 8, 16, 32 or 64\n"), stderr)
                        return 1
                    }
                    step = value
                }
                try engine.setFlexible(step: state == "on" ? step : nil, display: d)
            case "activate":
                return activate(d)
            default:
                fputs(usageHiDPI, stderr)
                return 1
            }
        } catch let error as HiDPIOverrideEngine.OverrideError {
            fputs("\(error.message)\n", stderr)
            return 1
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return 1
        }
        let pending = engine.states(for: d).filter { $0.written && $0.offered == nil }
        print(pending.isEmpty
            ? L10n.tr(zh: "已写入覆盖文件。", en: "Written to the override file.")
            : L10n.tr(
                zh: "已写入；\(pending.count) 个档位 macOS 还未提供。运行 `freedisplay hidpi activate`，或拔插一次线缆。",
                en: "Written; macOS doesn't offer \(pending.count) size(s) yet. Run `freedisplay hidpi activate`, or replug the cable."
            ))
        return 0
    }

    private static var usageHiDPI: String {
        L10n.tr(
            zh: "用法: freedisplay hidpi list | add <宽x高>... | remove <宽x高>... | flexible on|off [--step 8|16|32|64] | activate\n",
            en: "Usage: freedisplay hidpi list | add <WxH>... | remove <WxH>... | flexible on|off [--step 8|16|32|64] | activate\n"
        )
    }

    private static func activate(_ d: DisplayDevice) -> Int32 {
        let expected = HiDPIOverrideEngine.shared.states(for: d).filter { $0.written && $0.offered == nil }.map { $0.size }
        guard !expected.isEmpty else {
            print(L10n.tr(
                zh: "没有待激活的档位：写入的档位 macOS 都已提供。",
                en: "Nothing to activate: macOS already offers every size that is written."
            ))
            return 0
        }
        var outcome: DisplayReconnector.Outcome?
        Task { @MainActor in
            outcome = await DisplayReconnector.shared.activate(d, expecting: expected)
        }
        // The reconnect runs on the main actor; keep the run loop turning until it is done.
        while outcome == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        switch outcome! {
        case .activated:
            print(L10n.tr(zh: "已激活：macOS 现在提供 \(expected.count) 个新档位。", en: "Activated: macOS now offers \(expected.count) new size(s)."))
            return 0
        case .missing, .lost:
            print(outcome!.hint ?? "")
            return 2
        }
    }
}
