import Foundation
import CoreGraphics

/// A saved standalone virtual display (#6): what VirtualDisplayEngine.createCustom builds. The looks-like size is in
/// points; with HiDPI the display renders a canvas twice as wide and tall.
public struct VirtualDisplayConfig: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var width: Int
    public var height: Int
    public var hiDPI: Bool
    public var refreshRate: Int
    /// Created when FreeDisplay starts (and when the configuration is saved with it on).
    public var createAtLaunch: Bool
    /// The physical display (VirtualDisplayEngine.key) this one is mirrored onto whenever both are online (#7).
    public var mirrorTargetKey: String?

    public init(id: UUID = UUID(), name: String, width: Int, height: Int, hiDPI: Bool = true, refreshRate: Int = 60,
                createAtLaunch: Bool = false, mirrorTargetKey: String? = nil) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.hiDPI = hiDPI
        self.refreshRate = refreshRate
        self.createAtLaunch = createAtLaunch
        self.mirrorTargetKey = mirrorTargetKey
    }

    public var canvasWidth: Int { hiDPI ? width * 2 : width }
    public var canvasHeight: Int { hiDPI ? height * 2 : height }
    public var sizeText: String { "\(width) × \(height)" }
    public var canvasText: String { "\(canvasWidth) × \(canvasHeight)" }

    /// Product ID and serial number from the configuration's UUID: stable across relaunches, so macOS keeps this
    /// display's arrangement and settings, and different for each configuration, so two never collide. The product
    /// IDs start at 0x8000, away from the model numbers the HiDPI fallback copies from real panels.
    public var productID: UInt32 {
        let b = id.uuid
        return 0x8000 | ((UInt32(b.0) << 8 | UInt32(b.1)) & 0x7FFF)
    }

    public var serialNumber: UInt32 {
        let b = id.uuid
        let s = UInt32(b.2) << 24 | UInt32(b.3) << 16 | UInt32(b.4) << 8 | UInt32(b.5)
        return s == 0 ? 1 : s
    }

    public static let sizeRange = 640...8192
    public static let canvasLimit = 16384
    public static let refreshRange = 24...240

    /// Why this configuration can't be built, or nil.
    public var validationError: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty {
            return L10n.tr(zh: "名称不能为空", en: "The name can't be empty")
        }
        if !Self.sizeRange.contains(width) || !Self.sizeRange.contains(height) {
            return L10n.tr(
                zh: "宽和高须在 \(Self.sizeRange.lowerBound) 到 \(Self.sizeRange.upperBound) 之间",
                en: "Width and height must be between \(Self.sizeRange.lowerBound) and \(Self.sizeRange.upperBound)"
            )
        }
        if width % 2 != 0 || height % 2 != 0 {
            return L10n.tr(zh: "宽和高须为偶数", en: "Width and height must be even")
        }
        if canvasWidth > Self.canvasLimit || canvasHeight > Self.canvasLimit {
            return L10n.tr(
                zh: "画布 \(canvasText) 超过 \(Self.canvasLimit) 像素上限",
                en: "The canvas \(canvasText) is over the \(Self.canvasLimit)-pixel limit"
            )
        }
        if !Self.refreshRange.contains(refreshRate) {
            return L10n.tr(
                zh: "刷新率须在 \(Self.refreshRange.lowerBound) 到 \(Self.refreshRange.upperBound) Hz 之间",
                en: "The refresh rate must be between \(Self.refreshRange.lowerBound) and \(Self.refreshRange.upperBound) Hz"
            )
        }
        return nil
    }
}

/// The saved virtual display configurations, in UserDefaults. The CLI edits them and tells the running app with a
/// distributed notification, since a virtual display lives only as long as the process that made it.
public enum VirtualDisplayStore {
    public static let key = "FreeDisplay.virtualDisplayConfigs"
    public static let changedNotification = Notification.Name("local.opensource.FreeDisplay.virtualDisplaysChanged")

    public static func load() -> [VirtualDisplayConfig] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([VirtualDisplayConfig].self, from: data) else { return [] }
        return list
    }

    public static func save(_ list: [VirtualDisplayConfig]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    public static func postChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            changedNotification, object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    /// Parses "1920x1080" (also with × or *).
    public static func parseSize(_ text: String) -> (Int, Int)? {
        let parts = text.lowercased().replacingOccurrences(of: "×", with: "x").replacingOccurrences(of: "*", with: "x")
            .split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return nil }
        return (w, h)
    }
}

/// How a display can get a HiDPI looks-like size (#8).
public enum HiDPITargetKind: Equatable {
    /// macOS offers it as a HiDPI mode of the display itself.
    case native(DisplayModeItem)
    /// macOS lists it, but switching to it failed here.
    case listedNotSwitchable(DisplayModeItem)
    /// Its 2× canvas is wider or taller than any HiDPI canvas the display gets, so only a mirrored virtual display
    /// can give it.
    case needsVirtual
}

public struct HiDPITarget: Identifiable, Equatable {
    public let width: Int
    public let height: Int
    public let kind: HiDPITargetKind
    public var id: String { "\(width)x\(height)" }
    public var canvasText: String { "\(width * 2) × \(height * 2)" }
}

extension DisplayDevice {
    /// The largest HiDPI canvas macOS gives this display, measured rather than assumed: the cap differs by GPU and
    /// connection (about 6720 px wide for 5K2K ultrawides on Apple Silicon, per Crisp's notes).
    public var hiDPICanvasCap: (width: Int, height: Int)? {
        let modes = safeModes.filter { $0.isHiDPI }
        guard let w = modes.map({ $0.pixelsWide }).max(), let h = modes.map({ $0.pixelsHigh }).max() else { return nil }
        return (w, h)
    }

    /// Looks-like sizes at the panel's aspect ratio between the largest HiDPI size macOS offers and native (the 110%,
    /// 120%, 125% and 133% steps and the presets' 160%), classified. It is empty on a display whose HiDPI canvas
    /// already reaches twice the panel, and on one with no fractional HiDPI mode at all (the plain fallback covers
    /// that case). `unswitchable` holds the "WxH" sizes that failed to switch.
    public func beyondCapTargets(unswitchable: Set<String> = []) -> [HiDPITarget] {
        guard !isBuiltIn, !virtualHiDPI, !fractionalHiDPIModes.isEmpty, let cap = hiDPICanvasCap,
              cap.width < nativeWidth * 2 - 16 || cap.height < nativeHeight * 2 - 16 else { return [] }
        let even = { (x: Double) -> Int in Int((x / 2).rounded()) * 2 }
        var seen = Set<Int>()
        var targets: [HiDPITarget] = []
        for ratio in [1.1, 1.2, 1.25, 4.0 / 3.0, 1.5, 1.6] {
            let w = even(Double(nativeWidth) / ratio), h = even(Double(nativeHeight) / ratio)
            guard w >= 1024, seen.insert(w).inserted else { continue }
            let listed = safeModes
                .filter { $0.isHiDPI && abs($0.width - w) <= 16 && abs($0.aspectRatio - nativeAspectRatio) < 0.04 }
                .min { abs($0.width - w) < abs($1.width - w) }
            if let m = listed {
                let kind: HiDPITargetKind = unswitchable.contains("\(m.width)x\(m.height)")
                    ? .listedNotSwitchable(m) : .native(m)
                targets.append(HiDPITarget(width: m.width, height: m.height, kind: kind))
            } else if w * 2 > cap.width || h * 2 > cap.height {
                targets.append(HiDPITarget(width: w, height: h, kind: .needsVirtual))
            }
        }
        // Only worth showing when something is missing.
        return targets.contains { if case .native = $0.kind { return false } else { return true } } ? targets : []
    }
}
