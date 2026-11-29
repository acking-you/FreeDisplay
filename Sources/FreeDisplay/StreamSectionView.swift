import AppKit
import SwiftUI

// The panel's streaming section (StreamEngine), shown while a FreeDisplay virtual display is online or a stream runs.
extension MenuBarPopoverView {
    var streamSection: some View {
        let sources = vm.streamSources
        let targets = vm.streamTargets
        let source = Binding<CGDirectDisplayID>(
            get: { sources.contains { $0.id == vm.streamSourceID } ? vm.streamSourceID : (sources.first?.id ?? 0) },
            set: { vm.streamSourceID = $0 }
        )
        let target = Binding<CGDirectDisplayID>(
            get: { targets.contains { $0.id == vm.streamTargetID } ? vm.streamTargetID : (targets.first?.id ?? 0) },
            set: { vm.streamTargetID = $0 }
        )
        return VStack(alignment: .leading, spacing: 6) {
            Text(L10n.tr(zh: "串流虚拟屏（实验性）", en: "Stream a Virtual Display (Experimental)"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)

            switch vm.streamState {
            case .streaming(let s, let t):
                Text(L10n.tr(
                    zh: "正在把 \(Self.streamName(s, sources)) 串流到 \(Self.streamName(t, StreamEngine.targets(excluding: s)))。在串流窗口按 Esc 也可停止。",
                    en: "Streaming \(Self.streamName(s, sources)) to \(Self.streamName(t, StreamEngine.targets(excluding: s))). Esc on the stream window also stops it."
                ))
                .font(.system(size: 10.5))
                .fixedSize(horizontal: false, vertical: true)
                Button(L10n.tr(zh: "停止串流", en: "Stop Streaming")) {
                    vm.stopStream()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            case .starting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr(zh: "正在开始串流…", en: "Starting the stream…"))
                        .font(.system(size: 10.5))
                }
                Button(L10n.tr(zh: "取消", en: "Cancel")) {
                    vm.stopStream()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            case .idle:
                Picker(L10n.tr(zh: "源", en: "Source"), selection: source) {
                    ForEach(sources) { Text(verbatim: "\($0.name) (\($0.pixelWidth)×\($0.pixelHeight))").tag($0.id) }
                }
                .font(.system(size: 11))
                Picker(L10n.tr(zh: "目标", en: "Target"), selection: target) {
                    ForEach(targets) { Text(verbatim: "\($0.name) (\($0.pixelWidth)×\($0.pixelHeight))").tag($0.id) }
                }
                .font(.system(size: 11))
                Text(L10n.tr(
                    zh: "在目标屏上用全屏窗口显示源屏画面，目标屏仍是独立桌面，两屏的显示模式都不变。首次使用需要屏幕录制权限；不支持 HDR。",
                    en: "Shows the source in a full-screen window on the target; the target keeps its own desktop and neither display changes mode. Needs Screen Recording permission the first time; no HDR."
                ))
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Button(L10n.tr(zh: "开始串流", en: "Start Streaming")) {
                    vm.startStream()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(sources.isEmpty || targets.isEmpty)
            }

            if let notice = vm.streamNotice {
                Text(notice)
                    .font(.system(size: 10.5))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if vm.streamNeedsPermission {
                    Button(L10n.tr(zh: "打开屏幕录制设置", en: "Open Screen Recording Settings")) {
                        vm.openScreenRecordingSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(8)
    }

    private static func streamName(_ id: CGDirectDisplayID, _ list: [StreamEngine.Endpoint]) -> String {
        list.first { $0.id == id }?.name ?? L10n.tr(zh: "显示器 \(id)", en: "Display \(id)")
    }
}
