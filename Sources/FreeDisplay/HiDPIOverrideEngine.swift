import AppKit
import CoreGraphics
import Foundation

/// A HiDPI "looks like" size; macOS renders it on a canvas twice as wide and tall (the backing).
public struct ScaledSize: Hashable, Comparable, Codable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public init?(_ text: String) {
        let parts = text.lowercased().replacingOccurrences(of: "×", with: "x").split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0].trimmingCharacters(in: .whitespaces)),
              let h = Int(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
        self.init(width: w, height: h)
    }

    public var text: String { "\(width)x\(height)" }
    public var sizeText: String { "\(width) × \(height)" }
    public var canvasText: String { "\(width * 2) × \(height * 2)" }

    public static func < (a: ScaledSize, b: ScaledSize) -> Bool {
        a.width != b.width ? a.width > b.width : a.height > b.height
    }
}

/// Custom HiDPI sizes for a physical display (#3, #4), written to the model's display override:
/// `/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-<hex>/DisplayProductID-<hex>`, key
/// `scale-resolutions`, each entry the backing size as two big-endian 32-bit integers. macOS reads the file when the
/// display connects, so a change takes effect after a reconnect (DisplayReconnector) or a restart.
///
/// The file is shared by every display of the same model. FreeDisplay merges into it: other keys and entries stay,
/// and `FreeDisplay.customHiDPI` records which entries FreeDisplay added, so removing only takes those out. Writing
/// needs an administrator, since the folder belongs to root.
public final class HiDPIOverrideEngine {
    public static let shared = HiDPIOverrideEngine()

    public enum Kind: String { case manual, flexible }

    public enum OverrideError: Error, Equatable {
        case cancelled
        case failed(String)
        case invalid(String)

        public var message: String {
            switch self {
            case .cancelled: return L10n.tr(zh: "已取消管理员授权", en: "Administrator authorization was cancelled")
            case .failed(let detail): return L10n.tr(zh: "写入显示器覆盖文件失败：\(detail)", en: "Couldn't write the display override: \(detail)")
            case .invalid(let detail): return detail
            }
        }
    }

    struct Record: Codable, Equatable {
        var manual: [ScaledSize] = []
        var flexible: [ScaledSize] = []
        var flexibleStep: Int?
        /// FreeDisplay created the file in /Library, so it may delete it once nothing else is in it.
        var createdFile = false
    }

    /// Where overrides live; a harness points these at a temporary folder.
    var overridesRoot = URL(fileURLWithPath: "/Library/Displays/Contents/Resources/Overrides")
    var systemOverridesRoot = URL(fileURLWithPath: "/System/Library/Displays/Contents/Resources/Overrides")
    var defaults = UserDefaults.standard
    static let recordsKey = "FreeDisplay.customHiDPI"
    static let scaleKey = "scale-resolutions"

    public static let flexibleSteps = [8, 16, 32, 64]
    public static let defaultFlexibleStep = 16

    // MARK: Identity and paths

    public struct Model: Hashable {
        public let vendor: UInt32
        public let product: UInt32
        public init(vendor: UInt32, product: UInt32) {
            self.vendor = vendor
            self.product = product
        }
        public init(_ id: CGDirectDisplayID) {
            self.init(vendor: CGDisplayVendorNumber(id), product: CGDisplayModelNumber(id))
        }
        var key: String { String(format: "%x-%x", vendor, product) }
        var relativePath: String { String(format: "DisplayVendorID-%x/DisplayProductID-%x", vendor, product) }
    }

    public func overrideURL(_ model: Model) -> URL { overridesRoot.appendingPathComponent(model.relativePath) }
    private func systemOverrideURL(_ model: Model) -> URL { systemOverridesRoot.appendingPathComponent(model.relativePath) }

    /// Whether FreeDisplay can add HiDPI sizes for this display: a real external panel. EDID vendor and product IDs
    /// are 16-bit; the placeholder macOS shows while displays sleep reports four-character codes ('unkn', 'virt').
    public static func supports(_ display: DisplayDevice) -> Bool {
        let vendor = CGDisplayVendorNumber(display.id), product = CGDisplayModelNumber(display.id)
        return !display.isBuiltIn && !display.virtualHiDPI && vendor != VirtualDisplayEngine.vendorID
            && vendor != 0 && vendor <= 0xFFFF && product <= 0xFFFF
    }

    // MARK: Entries

    static func encode(_ size: ScaledSize) -> Data {
        var bytes = [UInt8]()
        for value in [UInt32(size.width * 2), UInt32(size.height * 2)] {
            bytes += [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
        }
        return Data(bytes)
    }

    /// The looks-like size of an entry. Other tools write 16-byte entries (with flags after the size); the size is
    /// always the first 8 bytes.
    static func decode(_ data: Data) -> ScaledSize? {
        guard data.count >= 8 else { return nil }
        let b = [UInt8](data.prefix(8))
        let w = Int(b[0]) << 24 | Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
        let h = Int(b[4]) << 24 | Int(b[5]) << 16 | Int(b[6]) << 8 | Int(b[7])
        guard w > 0, h > 0, w % 2 == 0, h % 2 == 0 else { return nil }
        return ScaledSize(width: w / 2, height: h / 2)
    }

    private func readPlist(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else { return nil }
        return obj as? [String: Any]
    }

    /// What the file starts from when FreeDisplay creates it: the override macOS ships for the model, if any (an
    /// override in /Library replaces it), or just the model's IDs.
    private func seed(_ model: Model) -> [String: Any] {
        readPlist(systemOverrideURL(model))
            ?? ["DisplayVendorID": Int(model.vendor), "DisplayProductID": Int(model.product)]
    }

    private var writtenCache: [URL: (modified: Date?, sizes: Set<ScaledSize>)] = [:]

    /// Every size in the model's override file, whoever added it. Read again only when the file changes, since the
    /// panel asks on every redraw.
    public func writtenSizes(_ model: Model) -> Set<ScaledSize> {
        let url = overrideURL(model)
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let cached = writtenCache[url], cached.modified == modified, modified != nil {
            return cached.sizes
        }
        let entries = readPlist(url)?[Self.scaleKey] as? [Data] ?? []
        let sizes = Set(entries.compactMap(Self.decode))
        writtenCache[url] = (modified, sizes)
        return sizes
    }

    func record(_ model: Model) -> Record {
        guard let all = defaults.dictionary(forKey: Self.recordsKey) as? [String: Data],
              let data = all[model.key], let record = try? JSONDecoder().decode(Record.self, from: data) else { return Record() }
        return record
    }

    private func saveRecord(_ record: Record, _ model: Model) {
        var all = defaults.dictionary(forKey: Self.recordsKey) as? [String: Data] ?? [:]
        if record.manual.isEmpty && record.flexible.isEmpty {
            all[model.key] = nil
        } else if let data = try? JSONEncoder().encode(record) {
            all[model.key] = data
        }
        defaults.set(all, forKey: Self.recordsKey)
    }

    public func manualSizes(_ model: Model) -> [ScaledSize] { record(model).manual.sorted() }
    public func flexibleSizes(_ model: Model) -> [ScaledSize] { record(model).flexible.sorted() }
    public func flexibleStep(_ model: Model) -> Int? { record(model).flexible.isEmpty ? nil : record(model).flexibleStep }

    // MARK: Changes

    public static func validate(_ size: ScaledSize, for display: DisplayDevice) -> String? {
        if size.width < 640 || size.height < 480 || size.width > 8192 || size.height > 8192 {
            return L10n.tr(zh: "尺寸须在 640×480 到 8192×8192 之间", en: "The size must be between 640×480 and 8192×8192")
        }
        if size.width % 2 != 0 || size.height % 2 != 0 {
            return L10n.tr(zh: "宽和高须为偶数", en: "Width and height must be even")
        }
        // A size macOS offers by itself needs no entry (one FreeDisplay wrote is fine to add again: nothing changes).
        let ours = Set(shared.record(Model(display.id)).manual + shared.record(Model(display.id)).flexible)
        if !ours.contains(size), display.safeModes.contains(where: { $0.isHiDPI && $0.width == size.width && $0.height == size.height }) {
            return L10n.tr(
                zh: "macOS 已为这台显示器提供 \(size.sizeText) HiDPI，无需添加",
                en: "macOS already offers \(size.sizeText) HiDPI on this display"
            )
        }
        return nil
    }

    /// Adds manual sizes to the model's override. A size already in the file is left as it is and not recorded as
    /// FreeDisplay's, so removing it later leaves it there.
    public func addManual(_ sizes: [ScaledSize], model: Model) throws {
        try update(model) { record, present in
            for size in sizes where !present.contains(size) && !record.manual.contains(size) {
                record.manual.append(size)
            }
            // A size the user asks for by hand stays when Flexible Scaling is turned off.
            for size in sizes where record.flexible.contains(size) {
                record.flexible.removeAll { $0 == size }
                if !record.manual.contains(size) { record.manual.append(size) }
            }
        }
    }

    public func removeManual(_ sizes: [ScaledSize], model: Model) throws {
        try update(model) { record, _ in record.manual.removeAll { sizes.contains($0) } }
    }

    /// Turns Flexible Scaling on (replacing an earlier ladder) or, with `step` nil, off. Off removes only the
    /// generated sizes.
    public func setFlexible(step: Int?, display: DisplayDevice) throws {
        let model = Model(display.id)
        let ladder: [ScaledSize]
        if let step = step {
            // Sizes macOS already offers on its own: HiDPI modes that are not from our entries.
            let ours = Set(record(model).manual + record(model).flexible)
            let offered = Set(display.safeModes.filter { $0.isHiDPI }.map { ScaledSize(width: $0.width, height: $0.height) })
                .subtracting(ours)
            ladder = Self.flexibleLadder(nativeWidth: display.nativeWidth, nativeHeight: display.nativeHeight, step: step)
                .filter { !offered.contains($0) }
        } else {
            ladder = []
        }
        try update(model) { record, present in
            let previous = Set(record.flexible)
            record.flexible = ladder.filter { !record.manual.contains($0) && (!present.contains($0) || previous.contains($0)) }
            record.flexibleStep = step
        }
    }

    /// Looks-like sizes at the panel's aspect ratio, from just under native down to half of it, every `step` points
    /// of width, with the height rounded to an even number (and skipped where that bends the ratio by more than 0.5%).
    public static func flexibleLadder(nativeWidth: Int, nativeHeight: Int, step: Int) -> [ScaledSize] {
        guard nativeWidth > 0, nativeHeight > 0, step >= 2 else { return [] }
        let ratio = Double(nativeWidth) / Double(nativeHeight)
        var sizes: [ScaledSize] = []
        var w = (nativeWidth - 1) / step * step
        while w * 2 >= nativeWidth && w >= 640 {
            let h = Int((Double(w) / ratio / 2).rounded()) * 2
            if h >= 480, abs(Double(w) / Double(h) - ratio) / ratio < 0.005 {
                sizes.append(ScaledSize(width: w, height: h))
            }
            w -= step
        }
        return sizes
    }

    /// Applies `change` to the record, then rewrites the file: FreeDisplay's entries per the new record, everything
    /// else as it was. `present` holds the sizes in the file that FreeDisplay didn't add.
    private func update(_ model: Model, _ change: (inout Record, Set<ScaledSize>) -> Void) throws {
        let url = overrideURL(model)
        let existing = readPlist(url)
        var record = self.record(model)
        if existing == nil { record.createdFile = true }
        var dict = existing ?? seed(model)
        let before = Set(record.manual + record.flexible)
        let entries = dict[Self.scaleKey] as? [Data] ?? []
        // Entries FreeDisplay didn't add, in their original order and encoding.
        let foreign = entries.filter { data in Self.decode(data).map { !before.contains($0) } ?? true }
        let present = Set(foreign.compactMap(Self.decode))
        change(&record, present)
        let ours = (record.manual + record.flexible).filter { !present.contains($0) }
        let newEntries = foreign + ours.sorted().map(Self.encode)
        if newEntries.isEmpty {
            dict[Self.scaleKey] = nil
        } else {
            dict[Self.scaleKey] = newEntries
        }

        if record.createdFile && ours.isEmpty && NSDictionary(dictionary: dict).isEqual(to: seed(model)) {
            // Nothing of the user's or anyone else's is left in a file FreeDisplay made: take it away.
            if existing != nil { try remove(url) }
            record.createdFile = false
        } else if existing.map({ NSDictionary(dictionary: $0).isEqual(to: dict) }) != true {
            let data: Data
            do {
                data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            } catch {
                throw OverrideError.failed(error.localizedDescription)
            }
            try install(data, at: url)
        }
        saveRecord(record, model)
    }

    // MARK: Writing

    private static func isWritable(_ url: URL) -> Bool {
        var dir = url.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.path) && dir.path != "/" {
            dir = dir.deletingLastPathComponent()
        }
        return FileManager.default.isWritableFile(atPath: dir.path)
            && (!FileManager.default.fileExists(atPath: url.path) || FileManager.default.isWritableFile(atPath: url.path))
    }

    private func install(_ data: Data, at url: URL) throws {
        if Self.isWritable(url) {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                throw OverrideError.failed(error.localizedDescription)
            }
            return
        }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("FreeDisplay-override-\(UUID().uuidString).plist")
        do {
            try data.write(to: temp, options: .atomic)
        } catch {
            throw OverrideError.failed(error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: temp) }
        try Self.runAsAdministrator(
            "/bin/mkdir -p \(Self.shellQuoted(url.deletingLastPathComponent().path))"
                + " && /usr/bin/install -m 644 -o root -g wheel \(Self.shellQuoted(temp.path)) \(Self.shellQuoted(url.path))"
        )
    }

    private func remove(_ url: URL) throws {
        if Self.isWritable(url) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                throw OverrideError.failed(error.localizedDescription)
            }
            return
        }
        try Self.runAsAdministrator("/bin/rm -f \(Self.shellQuoted(url.path))")
    }

    static func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScriptLiteral(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Runs one shell command as root, after macOS asks for an administrator's password.
    private static func runAsAdministrator(_ command: String) throws {
        let prompt = L10n.tr(
            zh: "FreeDisplay 要为这台显示器的型号写入 HiDPI 档位。",
            en: "FreeDisplay wants to write HiDPI sizes for this display model."
        )
        let source = "do shell script \(appleScriptLiteral(command)) with prompt \(appleScriptLiteral(prompt)) with administrator privileges"
        guard let script = NSAppleScript(source: source) else { throw OverrideError.failed("AppleScript") }
        var info: NSDictionary?
        script.executeAndReturnError(&info)
        if let info = info {
            if (info[NSAppleScript.errorNumber] as? Int) == -128 { throw OverrideError.cancelled }
            throw OverrideError.failed(info[NSAppleScript.errorMessage] as? String ?? "\(info)")
        }
    }

    // MARK: State

    public struct SizeState: Identifiable {
        public let size: ScaledSize
        public let kind: Kind
        /// In the override file.
        public let written: Bool
        /// The HiDPI mode macOS offers for it, after the display re-read the file.
        public let offered: DisplayModeItem?
        public let current: Bool
        public var id: String { "\(kind.rawValue)-\(size.text)" }
    }

    /// FreeDisplay's sizes for a display, each with where it stands: written, offered by macOS, in use.
    public func states(for display: DisplayDevice) -> [SizeState] {
        let model = Model(display.id)
        let record = self.record(model)
        let written = writtenSizes(model)
        let hz = display.currentMode?.refreshRate ?? display.maxRefreshRate
        func state(_ size: ScaledSize, _ kind: Kind) -> SizeState {
            let offered = display.findBestMode(width: size.width, height: size.height, hiDPI: true, preferredHz: hz)
            let current = display.currentMode.map { $0.isHiDPI && $0.width == size.width && $0.height == size.height } ?? false
            return SizeState(size: size, kind: kind, written: written.contains(size), offered: offered, current: current)
        }
        return record.manual.sorted().map { state($0, .manual) } + record.flexible.sorted().map { state($0, .flexible) }
    }
}
