import SwiftUI
import AppKit

/// Custom HiDPI sizes for the selected physical display (#3), Flexible Scaling (#4) and Activate Now (#5).
struct CustomHiDPISection: View {
    @ObservedObject var vm: DisplayViewModel
    let display: DisplayDevice
    @State private var expanded = false
    @State private var width = ""
    @State private var height = ""
    @State private var error: String?

    var body: some View {
        let states = vm.customHiDPIStates(for: display)
        let manual = states.filter { $0.kind == .manual }
        let flexible = states.filter { $0.kind == .flexible }
        let step = vm.flexibleStep(for: display)
        let pending = vm.pendingHiDPISizes(display)
        return DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 7) {
                Text(L10n.tr(
                    zh: "把档位写入 macOS 的显示器覆盖文件，实体屏直接获得新的 HiDPI 模式，无需虚拟屏。同型号的显示器共用这个文件；写入需要管理员密码，并在显示器重新连接后生效。",
                    en: "Writes sizes into macOS's display override file, so the panel itself gets new HiDPI modes, no virtual display needed. Displays of the same model share the file; writing asks for an administrator password and takes effect once the display reconnects."
                ))
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                ForEach(manual) { s in
                    row(s)
                }

                HStack(spacing: 4) {
                    Text(L10n.tr(zh: "看起来像", en: "Looks like")).font(.system(size: 10.5))
                    TextField("W", text: $width).frame(width: 54)
                    Text("×")
                    TextField("H", text: $height).frame(width: 54)
                    if let w = Int(width), let h = Int(height) {
                        Text(L10n.tr(zh: "画布 \(w * 2)×\(h * 2)", en: "Canvas \(w * 2)×\(h * 2)"))
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(L10n.tr(zh: "添加", en: "Add")) {
                        guard let w = Int(width), let h = Int(height) else {
                            error = L10n.tr(zh: "请输入宽和高", en: "Enter a width and a height")
                            return
                        }
                        error = vm.addCustomHiDPI(ScaledSize(width: w, height: h))
                        if error == nil {
                            width = ""
                            height = ""
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
                if let error = error {
                    Text(error).font(.system(size: 10.5)).foregroundColor(.red)
                }

                Divider()
                HStack {
                    Toggle(L10n.tr(zh: "细分缩放（Flexible Scaling）", en: "Flexible Scaling"), isOn: Binding(
                        get: { step != nil },
                        set: { vm.setFlexibleScaling(step: $0 ? HiDPIOverrideEngine.defaultFlexibleStep : nil) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 11))
                    Spacer()
                    if let step = step {
                        Picker("", selection: Binding(
                            get: { step },
                            set: { vm.setFlexibleScaling(step: $0) }
                        )) {
                            ForEach(HiDPIOverrideEngine.flexibleSteps, id: \.self) {
                                Text(L10n.tr(zh: "步长 \($0) 点", en: "Step \($0) pt")).tag($0)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 100)
                        .controlSize(.small)
                    }
                }
                Text(step == nil
                    ? L10n.tr(
                        zh: "按面板比例，在原生和 2× 之间每隔固定步长生成一组档位，让缩放滑块可以细调。",
                        en: "Adds sizes at the panel's aspect ratio every few points between native and 2×, so the scale slider moves in fine steps.")
                    : L10n.tr(
                        zh: "已写入 \(flexible.filter { $0.written }.count) 个档位，macOS 提供了其中 \(flexible.filter { $0.offered != nil }.count) 个。关闭只移除自动生成的档位。",
                        en: "\(flexible.filter { $0.written }.count) sizes written; macOS offers \(flexible.filter { $0.offered != nil }.count) of them. Turning it off removes only the generated sizes."))
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !pending.isEmpty || vm.hiDPIActivating {
                    HStack {
                        Button(L10n.tr(zh: "立即激活", en: "Activate Now")) { vm.activateHiDPI() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(vm.hiDPIActivating)
                        if vm.hiDPIActivating {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .help(L10n.tr(
                        zh: "让这台显示器重新连接一次（屏幕会黑一下），以读取新档位；之后恢复原来的模式、位置和主屏。",
                        en: "Reconnects this display once (the screen blanks briefly) so it reads the new sizes, then puts its mode, position and main-display role back."
                    ))
                }
                if let notice = vm.hiDPINotice {
                    Text(notice)
                        .font(.system(size: 10.5))
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 4)
        } label: {
            Text(L10n.tr(zh: "自定义 HiDPI 档位（\(manual.count) 个）", en: "Custom HiDPI Sizes (\(manual.count))"))
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }

    private func row(_ s: HiDPIOverrideEngine.SizeState) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(s.size.sizeText).font(.system(size: 11.5, weight: .medium))
                HStack(spacing: 4) {
                    Text(L10n.tr(zh: "画布 \(s.size.canvasText)", en: "Canvas \(s.size.canvasText)"))
                        .foregroundColor(.secondary)
                    Text(Self.stateLabel(s))
                        .fontWeight(.semibold)
                        .foregroundColor(s.offered != nil ? .accentColor : .orange)
                }
                .font(.system(size: 10))
                .lineLimit(1)
            }
            Spacer()
            if s.offered != nil && !s.current {
                Button(L10n.tr(zh: "使用", en: "Use")) { vm.useCustomHiDPI(s) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            Button {
                vm.removeCustomHiDPI(s.size)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help(L10n.tr(zh: "从覆盖文件中移除", en: "Remove from the override file"))
        }
    }

    static func stateLabel(_ s: HiDPIOverrideEngine.SizeState) -> String {
        if s.current {
            return L10n.tr(zh: "使用中 · \(s.offered?.refreshRate ?? 0)Hz", en: "In use · \(s.offered?.refreshRate ?? 0)Hz")
        }
        if let m = s.offered {
            return L10n.tr(zh: "macOS 已提供 · \(m.refreshRate)Hz", en: "Offered · \(m.refreshRate)Hz")
        }
        return s.written ? L10n.tr(zh: "已写入，待激活", en: "Written, not active") : L10n.tr(zh: "未写入", en: "Not written")
    }
}
