import SwiftUI
import AppKit

// The panel's virtual display section (#6, #7) and the beyond-canvas-cap sizes (#8).
struct VirtualDisplaysSection: View {
    @ObservedObject var vm: DisplayViewModel
    @State private var expanded = false
    @State private var editing = false
    @State private var name = ""
    @State private var width = "1920"
    @State private var height = "1080"
    @State private var hiDPI = true
    @State private var hz = "60"
    @State private var atLaunch = false
    @State private var error: String?
    @State private var mirrorTarget: [UUID: CGDirectDisplayID] = [:]

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.tr(
                    zh: "独立的虚拟屏，不依赖实体屏，适合无头 Mac 和远程桌面。需要 FreeDisplay 保持运行，不支持 HDR。",
                    en: "Standalone displays that need no physical panel, for headless Macs and remote desktops. FreeDisplay has to keep running; no HDR."
                ))
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                ForEach(vm.virtualConfigs) { config in
                    row(config)
                }

                if editing {
                    form
                } else {
                    Button(L10n.tr(zh: "新建虚拟屏…", en: "New Virtual Display…")) {
                        name = L10n.tr(zh: "虚拟屏 \(vm.virtualConfigs.count + 1)", en: "Virtual \(vm.virtualConfigs.count + 1)")
                        error = nil
                        editing = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!vm.virtualHiDPIAvailable)
                }
            }
            .padding(.top, 4)
        } label: {
            Text(L10n.tr(zh: "虚拟屏（\(vm.virtualConfigs.count) 个）", en: "Virtual Displays (\(vm.virtualConfigs.count))"))
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }

    private func row(_ config: VirtualDisplayConfig) -> some View {
        let created = vm.isCreated(config)
        let mirror = vm.mirrorPanel(of: config)
        let targets = vm.mirrorTargets
        let chosen = mirrorTarget[config.id].flatMap { id in targets.first { $0.id == id }?.id } ?? targets.first?.id
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(config.name).font(.system(size: 11.5, weight: .semibold))
                    Text(config.hiDPI
                        ? L10n.tr(zh: "看起来像 \(config.sizeText) · HiDPI 画布 \(config.canvasText) · \(config.refreshRate)Hz",
                                  en: "Looks like \(config.sizeText) · HiDPI canvas \(config.canvasText) · \(config.refreshRate)Hz")
                        : L10n.tr(zh: "\(config.sizeText) · 1× · \(config.refreshRate)Hz",
                                  en: "\(config.sizeText) · 1× · \(config.refreshRate)Hz"))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                Spacer()
                if vm.customBusy.contains(config.id) {
                    ProgressView().controlSize(.small)
                }
                Button(created ? L10n.tr(zh: "关闭", en: "Turn Off") : L10n.tr(zh: "开启", en: "Turn On")) {
                    vm.toggleCreated(config)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(vm.customBusy.contains(config.id))
                Button {
                    vm.deleteVirtualConfig(config)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help(L10n.tr(zh: "删除这个配置", en: "Delete this configuration"))
            }
            Toggle(L10n.tr(zh: "启动 FreeDisplay 时创建", en: "Create when FreeDisplay starts"), isOn: Binding(
                get: { config.createAtLaunch },
                set: { vm.setCreateAtLaunch(config, $0) }
            ))
            .font(.system(size: 10.5))
            .toggleStyle(.checkbox)

            if let m = mirror {
                HStack {
                    Text(L10n.tr(zh: "\(m.physicalName) 正在镜像它", en: "\(m.physicalName) mirrors it"))
                        .font(.system(size: 10.5))
                        .foregroundColor(.accentColor)
                    Spacer()
                    Button(L10n.tr(zh: "解除镜像", en: "Stop Mirroring")) {
                        vm.stopMirror(m.physicalID)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else if !targets.isEmpty {
                HStack {
                    Picker(L10n.tr(zh: "镜像到", en: "Mirror onto"), selection: Binding(
                        get: { chosen ?? 0 },
                        set: { mirrorTarget[config.id] = $0 }
                    )) {
                        ForEach(targets) { Text($0.name).tag($0.id) }
                    }
                    .font(.system(size: 10.5))
                    Button(L10n.tr(zh: "镜像", en: "Mirror")) {
                        if let target = chosen { vm.startMirror(config, onto: target) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(chosen == nil || vm.pendingMirrorPanel != nil)
                }
                .help(L10n.tr(
                    zh: "所选显示器会改为显示这块虚拟屏的画面（系统镜像），15 秒内不确认会自动还原。",
                    en: "The chosen display shows this virtual display instead (system mirroring); unless you confirm within 15 seconds, it switches back."
                ))
            }
            if mirror == nil, let saved = vm.savedTargetName(config) {
                HStack {
                    Text(L10n.tr(zh: "重新连接时自动镜像到 \(saved)", en: "Mirrors onto \(saved) when it connects"))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    Button(L10n.tr(zh: "取消关联", en: "Forget")) { vm.forgetMirrorTarget(config) }
                        .buttonStyle(.borderless)
                        .font(.system(size: 10))
                }
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.04))
        .cornerRadius(6)
    }

    private var form: some View {
        let w = Int(width) ?? 0, h = Int(height) ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            TextField(L10n.tr(zh: "名称", en: "Name"), text: $name)
            HStack(spacing: 4) {
                Text(L10n.tr(zh: "看起来像", en: "Looks like")).font(.system(size: 10.5))
                TextField("W", text: $width).frame(width: 56)
                Text("×")
                TextField("H", text: $height).frame(width: 56)
                TextField("Hz", text: $hz).frame(width: 40)
                Text("Hz").font(.system(size: 10.5))
            }
            Toggle(L10n.tr(zh: "HiDPI（2× 画布）", en: "HiDPI (2× canvas)"), isOn: $hiDPI)
                .toggleStyle(.checkbox)
            Text(hiDPI
                ? L10n.tr(zh: "界面大小同 \(w) × \(h)，以 \(w * 2) × \(h * 2) 画布渲染", en: "UI sized like \(w) × \(h), rendered on a \(w * 2) × \(h * 2) canvas")
                : L10n.tr(zh: "以 \(w) × \(h) 像素 1× 渲染", en: "Rendered 1× at \(w) × \(h) pixels"))
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            Toggle(L10n.tr(zh: "启动 FreeDisplay 时创建", en: "Create when FreeDisplay starts"), isOn: $atLaunch)
                .toggleStyle(.checkbox)
            if let error = error {
                Text(error).font(.system(size: 10.5)).foregroundColor(.red)
            }
            HStack {
                Button(L10n.tr(zh: "保存并开启", en: "Save and Turn On")) {
                    let config = VirtualDisplayConfig(
                        name: name.trimmingCharacters(in: .whitespaces), width: w, height: h, hiDPI: hiDPI,
                        refreshRate: Int(hz) ?? 0, createAtLaunch: atLaunch
                    )
                    if let problem = vm.saveVirtualConfig(config) {
                        error = problem
                    } else {
                        editing = false
                        vm.toggleCreated(config)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button(L10n.tr(zh: "取消", en: "Cancel")) { editing = false }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .font(.system(size: 11))
        .textFieldStyle(.roundedBorder)
        .padding(8)
        .background(Color.accentColor.opacity(0.06))
        .cornerRadius(6)
    }
}

/// Confirmation for a new mirror (#7), the same 15-second safety net as the HiDPI fallback.
struct MirrorConfirmBanner: View {
    @ObservedObject var vm: DisplayViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.tr(
                zh: "显示器正在镜像虚拟屏，画面正常吗？（\(vm.mirrorConfirmSeconds) 秒后自动还原）",
                en: "The display now mirrors the virtual display. Does it look right? (Reverting in \(vm.mirrorConfirmSeconds)s)"
            ))
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(.orange)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(L10n.tr(zh: "保留并记住", en: "Keep and Remember")) { vm.confirmMirror(remember: true) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help(L10n.tr(zh: "这台显示器重新连接时自动恢复镜像", en: "Mirror again whenever this display reconnects"))
                Button(L10n.tr(zh: "仅本次", en: "Just This Time")) { vm.confirmMirror(remember: false) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button(L10n.tr(zh: "还原", en: "Revert")) {
                    if let panel = vm.pendingMirrorPanel { vm.stopMirror(panel, forget: false) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .cornerRadius(8)
    }
}

/// Looks-like sizes macOS lists for the panel, and the ones past its HiDPI canvas cap that only a mirrored virtual
/// display can give (#8). Shown only when some size is missing.
struct BeyondCapCard: View {
    @ObservedObject var vm: DisplayViewModel
    let display: DisplayDevice

    var body: some View {
        let targets = vm.hiDPITargets(for: display)
        let cap = display.hiDPICanvasCap
        return VStack(alignment: .leading, spacing: 5) {
            Text(L10n.tr(zh: "更多 HiDPI 档位", en: "More HiDPI Sizes"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
            if let cap = cap {
                Text(L10n.tr(
                    zh: "macOS 给这台显示器的 HiDPI 画布最大 \(cap.width) × \(cap.height)，更大的逻辑尺寸只能用虚拟屏镜像（不支持 HDR，15 秒内不确认会还原）。",
                    en: "macOS gives this display HiDPI canvases up to \(cap.width) × \(cap.height); larger looks-like sizes need a mirrored virtual display (no HDR; reverts unless confirmed within 15 seconds)."
                ))
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(targets) { t in
                HStack {
                    Text(verbatim: "\(t.width) × \(t.height)").font(.system(size: 11, design: .monospaced))
                    Text(Self.label(t.kind))
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(Self.isNative(t.kind) ? .accentColor : .orange)
                    Spacer()
                    Text(L10n.tr(zh: "画布 \(t.canvasText)", en: "Canvas \(t.canvasText)"))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    Button(L10n.tr(zh: "使用", en: "Use")) { vm.applyHiDPITarget(t, on: display) }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(vm.virtualBusy || display.currentMode?.width == t.width && display.currentMode?.isHiDPI == true)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04))
        .cornerRadius(8)
    }

    static func isNative(_ kind: HiDPITargetKind) -> Bool {
        if case .native = kind { return true }
        return false
    }

    static func label(_ kind: HiDPITargetKind) -> String {
        switch kind {
        case .native: return L10n.tr(zh: "原生", en: "Native")
        case .listedNotSwitchable: return L10n.tr(zh: "已列出但无法切换 · 用镜像", en: "Listed, won't switch · mirror")
        case .needsVirtual: return L10n.tr(zh: "需虚拟屏镜像", en: "Mirrored")
        }
    }
}

/// While the fallback mirrors a #8 size: the panel's own HiDPI sizes, to go back to (unmirror first, then release).
struct NativeReturnRow: View {
    @ObservedObject var vm: DisplayViewModel

    var body: some View {
        if !vm.mirroredPanelNativeModes.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.tr(zh: "回到原生 HiDPI（先解除镜像，再回收虚拟屏）", en: "Back to a native HiDPI size (unmirrors, then releases the virtual display)"))
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    ForEach(vm.mirroredPanelNativeModes.prefix(4)) { m in
                        Button(String("\(m.width)×\(m.height)")) { vm.returnToNativeMode(m) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
            }
        }
    }
}
