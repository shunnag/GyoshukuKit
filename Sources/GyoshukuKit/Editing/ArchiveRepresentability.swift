import Foundation
internal import KaitoKit

/// 全 entry を出力形式で表現できるかを検査する門番。ArchiveRewriter の open / probe と、
/// tar・圧縮 tar・7z・LHA の updater の open が同じ検査順と拒否理由を共有する。
/// 未対応の LHA method・7z coder と、出力名・種別・日時・サイズの表現範囲を検査し、
/// 全 entry の復号可否（password）、`WriterOptions`、原本の同一性は検査しない。
enum ArchiveRepresentability {
    /// 入力形式の制限は、空書庫や root だけの書庫にも適用する。
    static func validateRewriteFormat(source: KaitoKit.ArchiveFormat?) throws {
        if source == .appleArchive {
            throw RewriterError.unsupportedFormat(reason: "Apple Archive は編集・変換の入力に使えません。再構築ではファイルフラグ（FLG）、作成日時（CTM）、拡張属性（XAT）、ACL、hard link の関係（HLC）を保持できません")
        }
    }

    /// reader を渡すと MacLHA の envelope と、Apple Archive 出力で本文に格納された symlink の参照先も検査する。
    /// 返す names は正規化した出力名（root directory は空文字列）。hard link は参照先 index と、
    /// その内容を持つ通常ファイルの index を返す。
    static func validateRepresentability(entries: [ArchiveEntry], format: ArchiveFormat,
                                         reader: ArchiveReader? = nil) throws
        -> (names: [String], hardLinkTargets: [Int: Int], dataTargets: [Int: Int]) {
        var names: [String] = []
        names.reserveCapacity(entries.count)
        let links = try inspect(entries, format: format, reader: reader) { names.append($0.name) }
        return (names, links.hardLinkTargets, links.dataTargets)
    }

    /// validateRepresentability と同じ検査。結果を使わない probe のために、出力名を作らない。
    static func checkRepresentability(entries: [ArchiveEntry], format: ArchiveFormat, reader: ArchiveReader? = nil) throws {
        _ = try inspect(entries, format: format, reader: reader) { _ in }
    }

    /// 一覧の順に検査し、受理した名前を一つずつ渡す。
    private static func inspect(_ entries: [ArchiveEntry], format: ArchiveFormat, reader: ArchiveReader?,
                                accepted: (CarriedPaths.Path) -> Void) throws -> (hardLinkTargets: [Int: Int], dataTargets: [Int: Int]) {
        try validateRewriteFormat(source: reader?.format)
        var carriedPaths = CarriedPaths(entries: entries, format: format)
        var hardLinkTargets: [Int: Int] = [:]
        var dataTargets: [Int: Int] = [:]
        var lhaNames = LHANames()
        // 直前の項目と同じ方式は調べ直さない。
        var acceptedMethod: String?
        for (position, entry) in entries.enumerated() {
            func refuse(_ reason: String) -> RewriterError {
                .unrepresentable(entry: entry.name, reason: reason)
            }
            guard entry.formatSpecific["fork"] != "resource" else {
                throw refuse("resource fork の擬似 entry は書き込めません。reader を appleDoublePolicy .expose で開いてください")
            }
            try validateSource(entry, reader: reader, acceptedMethod: &acceptedMethod)
            let path: CarriedPaths.Path
            do { path = try carriedPaths.path(of: entry) }
            catch { throw refuse("出力名に空の要素・禁止文字・不正な相対パスが含まれています") }
            guard entry.kind != .other else { throw refuse("この entry 種別は書き込めません") }
            if entry.kind == .symlink, format == .lha { throw refuse("LHA は symlink を保存できません") }
            if entry.kind == .symlink, format == .appleArchive {
                try validateAppleArchiveSymlink(entry, reader: reader)
            }
            if entry.kind == .hardlink {
                guard let text = entry.formatSpecific["hardLinkTargetIndex"], let index = Int(text),
                      index >= 0, index < entry.index, entries.indices.contains(index),
                      entries[index].kind == .file || dataTargets[index] != nil else {
                    throw refuse("hard link の参照先が欠けているか、先行する通常ファイルではありません")
                }
                hardLinkTargets[entry.index] = index
                dataTargets[entry.index] = dataTargets[index] ?? index
            }
            let date = entry.modificationDate ?? Date()
            do {
                switch format {
                case .zip: _ = try ZipRecords.timestamp(date)
                case .sevenZip: _ = try SevenZipRecords.timestamp(date)
                case .lha: _ = try LHARecords.timestamp(date)
                case .tar, .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLZMA, .tarLzip, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive:
                    _ = try TarRecords.timestamp(date)
                }
            } catch { throw refuse("更新日時が出力形式の表現範囲外です") }
            if format == .lha {
                // writer と同じ CP932 往復・header 長・サイズの検査を、出力作成前に行う。
                let size = dataTargets[entry.index].map { entries[$0].uncompressedSize }
                    ?? entry.uncompressedSize
                if size ?? 0 > UInt64(UInt32.max) || !path.isShortASCII && !lhaNames.accept(path, date: date) {
                    do {
                        _ = try LHARecords.Entry(name: path.name, mode: mode(for: entry), size: size ?? 0, date: date)
                    } catch { throw refuse("LHA の CP932 名・header 長・32 bit サイズで表現できません") }
                }
            }
            do { try carriedPaths.reserve(path, at: position) }
            catch { throw refuse("正規化した出力名が他の entry と衝突しています: \(path.name)") }
            accepted(path)
        }
        return (hardLinkTargets, dataTargets)
    }

    private static func validateAppleArchiveSymlink(_ entry: ArchiveEntry, reader: ArchiveReader?) throws {
        let limit = AppleArchiveWriter.maximumSymlinkTargetBytes
        let refusal = RewriterError.unrepresentable(entry: entry.name,
            reason: "Apple Archive の symlink の参照先は NUL を含まない UTF-8 で \(limit) byte 以下に限ります")
        if let path = entry.formatSpecific["linkPath"] {
            guard path.utf8.count <= limit, !path.utf8.contains(0) else { throw refusal }
            return
        }
        if let size = entry.uncompressedSize, size > UInt64(limit) { throw refusal }
        guard let reader else { return } // entry 一覧だけでは本文の byte を検査できない。
        guard entry.formatSpecific["linkTargetStoredAsData"] == "true" else {
            throw RewriterError.unrepresentable(entry: entry.name, reason: "symlink の参照先がありません")
        }
        do {
            let bytes = try reader.stream(entry).readFully(upTo: limit + 1)
            _ = try AppleArchiveWriter.decodeSymlinkTarget(bytes, name: entry.name)
        } catch is WriterError {
            throw refusal
        } catch let error as KaitoError {
            throw map(error, entry: entry.name)
        }
    }

    private static func validateSource(_ entry: ArchiveEntry, reader: ArchiveReader?, acceptedMethod: inout String?) throws {
        func refuse(_ reason: String) -> RewriterError {
            .unrepresentable(entry: entry.name, reason: reason)
        }
        if entry.formatSpecific["headerLevel"] != nil {
            let method = entry.formatSpecific["method"] ?? entry.methodDescription
            switch method {
            case "-lh0-", "-lz4-", "-pm0-", "-lhd-", "-lh1-",
                 "-lh4-", "-lh5-", "-lh6-", "-lh7-", "-lhx-", "-lz5-", "-lzs-": break
            default: throw refuse("未対応の LHA 圧縮方式は再圧縮できません: \(method)")
            }
            if let reader, entry.kind != .directory, entry.formatSpecific["osID"] == "m",
               ["1", "2"].contains(entry.formatSpecific["headerLevel"]) {
                do {
                    let stream = try reader.stream(entry)
                    guard let size = entry.uncompressedSize, stream.remaining == size else {
                        throw refuse("MacBinary の envelope・resource fork を保持できないため再圧縮できません")
                    }
                } catch let error as KaitoError {
                    throw map(error, entry: entry.name)
                }
            }
        }
        // KaitoKit は未知の coder ID をこの表記で公開する。既知の coder の allowlist は持たない。
        guard entry.methodDescription != acceptedMethod else { return }
        if let method = entry.methodDescription.split(separator: "+").first(where: { $0.hasPrefix("7z method 0x") }) {
            throw refuse("未対応の 7z 圧縮方式は再圧縮できません: \(method)")
        }
        acceptedMethod = entry.methodDescription
    }

    /// NFC で変わらず、前後のどの文字とも合成されず、続く / と一つの書記素にもならない scalar。
    /// この文字だけの名前は正規化済みで、byte 列が違えば正準等価でもない。よく使う範囲だけを挙げ、結合文字と、
    /// NFC で別の文字になる正準分解を持つ文字を除く。
    static func isNormalizationStable(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x2FF, 0x388...0x3FF, 0x400...0x482, 0x48A...0x52F, // Latin・ギリシャ・キリル
             0x2010...0x2027, 0x2030...0x205E, 0x2460...0x27BF, // 約物・囲み文字・記号
             0x3000...0x3029, 0x3030...0x3096, 0x309B...0x9FFF, 0xAC00...0xD7A3, 0xFF00...0xFFEF, // かな・漢字・ハングル・全角
             0x1F000...0x1FAFF: true // 絵文字
        default: false
        }
    }

    /// 運ぶ entry の mode 欄。種別は kind から、許可 bit は posixPermissions（無ければ 755 / 644）から作る。
    static func mode(for entry: ArchiveEntry) -> UInt16 {
        let type: UInt16 = entry.kind == .directory ? FileMode.directory : entry.kind == .symlink ? FileMode.symlink : FileMode.regular
        return type | ((entry.posixPermissions ?? (entry.kind == .directory ? 0o755 : 0o644)) & 0o7777)
    }

    /// KaitoKit の読取 error を rewriter の error に写す。password 系だけを区別し、他は不正な書庫とする。
    static func map(_ error: KaitoError, entry: String?) -> RewriterError {
        switch error {
        case .passwordRequired, .wrongPassword: .password(entry: entry)
        default: .invalidArchive(String(describing: error))
        }
    }
}

/// 運ぶ entry の出力名と、それらの衝突の検査。
/// 普通の名前（つないで正規化しても変わらず、byte 列が違えば正準等価でもない相対 path）は、path の 64 bit の値だけを
/// 覚える。値が重なったときと普通でない名前が現れたときは、それまでの名前から EditPathReservations を作り、以後はその木で調べる。
/// 値の重なりは調べ直すきっかけで、それだけで衝突とは見なさない。
private struct CarriedPaths {
    struct Path {
        fileprivate let components: ArraySlice<String>
        /// 正規化して作った名前。普通の名前では nil で、要素をつなぐと出力名になる。
        fileprivate let normalized: String?
        fileprivate let directory: Bool
        /// 値だけでは衝突しないと言えず、木で調べる。
        fileprivate let needsReservation: Bool

        /// 短い普通の名前。要素が全て CP932 で往復すれば、LHA の header の 16 bit 長にも必ず収まる。
        fileprivate(set) var isShort = false
        fileprivate(set) var isASCII = false
        /// ASCII だけの要素は必ず CP932 で往復する。
        var isShortASCII: Bool { isShort && isASCII }

        /// 出力名。directory は / で終わり、書庫の root は空文字列。
        var name: String { normalized ?? components.joined(separator: "/") + (directory ? "/" : "") }
    }
    /// 一つの path の値に付ける印。
    private enum Mark {
        static let entry: UInt8 = 1, file: UInt8 = 2, ancestor: UInt8 = 4
    }
    private static let maximumComponentCount = ReadLimits().maxPathComponentCount

    private let entries: [ArchiveEntry]
    private let format: ArchiveFormat
    private var marks: [UInt64: UInt8] = [:]
    /// 直前の path の祖先の値。どれも marks に祖先の印があり、同じ directory の項目が続く間は印を付け直さない。
    private var ancestors: [UInt64] = []
    private var reservations: EditPathReservations?

    init(entries: [ArchiveEntry], format: ArchiveFormat) {
        self.entries = entries
        self.format = format
        marks.reserveCapacity(entries.count)
    }

    /// 出力名を検査する。普通の名前はここで印も付けるが、衝突は reserve まで報告しない。
    mutating func path(of entry: ArchiveEntry) throws -> Path {
        let directory = entry.kind == .directory
        let components = entry.pathComponents.drop(while: { $0 == "." })
        if reservations == nil, let path = ordinaryPath(components, directory: directory) { return path }
        // NFD の名前なども、正規化した後は普通の名前になる。
        if reservations == nil {
            let composed = components.joined(separator: "/").precomposedStringWithCanonicalMapping
            if let path = ordinaryPath(ArchiveWriter.pathComponents(composed, omittingEmptySubsequences: false)[...],
                                       directory: directory) { return path }
        }
        let name = try normalizedName(components, directory: directory)
        return Path(components: components, normalized: name, directory: directory, needsReservation: !name.isEmpty)
    }

    /// 他の entry と衝突すれば throw する。position より前の entry は、全て受理したもの。
    mutating func reserve(_ path: Path, at position: Int) throws {
        guard path.needsReservation else { return }
        let reservations = try reservations ?? makeReservations(before: position)
        self.reservations = reservations
        try reservations.validate(path.name, directory: path.directory)
        reservations.insert(path.name, directory: path.directory)
    }

    private mutating func makeReservations(before position: Int) throws -> EditPathReservations {
        marks = [:]
        let reservations = EditPathReservations([])
        for entry in entries[..<position] {
            let directory = entry.kind == .directory
            let name = try normalizedName(entry.pathComponents.drop(while: { $0 == "." }), directory: directory)
            if !name.isEmpty { reservations.insert(name, directory: directory) }
        }
        return reservations
    }

    // ./ や . の directory は書庫の root。改名された時だけ通常の directory として運ぶ。
    private func normalizedName(_ components: ArraySlice<String>, directory: Bool) throws -> String {
        let carried = components.joined(separator: "/")
        return carried.isEmpty && directory ? ""
            : try ArchiveWriter.normalizedPath(carried, directory: directory, format: format)
    }

    /// 普通の名前でなければ nil。normalizedPath が受理して値を変えない名前だけを認める。
    private mutating func ordinaryPath(_ components: ArraySlice<String>, directory: Bool) -> Path? {
        guard let last = components.indices.last, components.count <= Self.maximumComponentCount else { return nil }
        let refusesWindowsBytes = !(format.isTar || format == .appleArchive)
        var hash = Self.emptyHash, length = directory ? 1 : 0, collides = false, depth = 0, isASCII = true
        for index in components.indices {
            var component = components[index]
            let bytes = component.withUTF8 { Self.append($0, to: &hash, refusesWindowsBytes: refusesWindowsBytes) }
            guard bytes == .ascii
                || bytes == .other && component.unicodeScalars.allSatisfy(ArchiveRepresentability.isNormalizationStable) else {
                // 正規化してからもう一度調べるときに、祖先の衝突を見落とさない。
                ancestors.removeAll(keepingCapacity: true)
                return nil
            }
            if bytes != .ascii { isASCII = false }
            length += component.utf8.count
            if index == last { break }
            if depth == ancestors.count || ancestors[depth] != hash {
                ancestors.removeSubrange(depth...)
                ancestors.append(hash)
                collides = mark(hash, Mark.ancestor, conflicting: Mark.file) || collides
            }
            depth += 1
            length += 1
            hash = Self.append(UInt8(ascii: "/"), to: hash)
        }
        guard length <= Int(UInt16.max) else { return nil }
        // 明示した directory は、先に現れた子の祖先と同じ path でよい。
        collides = mark(hash, directory ? Mark.entry : Mark.entry | Mark.file,
                        conflicting: directory ? Mark.entry : Mark.entry | Mark.ancestor) || collides
        return Path(components: components, normalized: nil, directory: directory, needsReservation: collides,
                    isShort: length <= 0x8000, isASCII: isASCII)
    }

    /// 印を加え、既に付いていた印が conflicting と重なるかを返す。
    private mutating func mark(_ hash: UInt64, _ bits: UInt8, conflicting: UInt8) -> Bool {
        func add(to mark: inout UInt8) -> Bool {
            defer { mark |= bits }
            return mark & conflicting != 0
        }
        return add(to: &marks[hash, default: 0])
    }

    // FNV-1a。値の質は速さにだけ関わる。
    private static let emptyHash: UInt64 = 0xCBF2_9CE4_8422_2325
    @inline(__always)
    private static func append(_ byte: UInt8, to hash: UInt64) -> UInt64 { (hash ^ UInt64(byte)) &* 0x100_0000_01B3 }

    /// 要素の byte 列の区分。refused は、空・.・.. と、区切りか形式が拒む文字を含むもの。
    private enum Bytes { case refused, ascii, other }

    /// 要素を hash に加え、byte 列の区分を返す。
    @inline(__always)
    private static func append(_ component: UnsafeBufferPointer<UInt8>, to hash: inout UInt64, refusesWindowsBytes: Bool) -> Bytes {
        let dot = UInt8(ascii: ".")
        guard let first = component.first,
              first != dot || component.count > 2 || (component.count == 2 && component[1] != dot) else { return .refused }
        var isOrdinary = true, highest: UInt8 = 0
        for byte in component {
            if byte == 0 || byte == UInt8(ascii: "/")
                || (refusesWindowsBytes && (byte == UInt8(ascii: "\\") || byte == UInt8(ascii: ":"))) { isOrdinary = false }
            highest |= byte
            hash = append(byte, to: hash)
        }
        return !isOrdinary ? .refused : highest < 0x80 ? .ascii : .other
    }
}

/// 短い普通の名前を、LHA の header を作らずに要素ごとに調べる。直前の名前と共通する directory は調べ直さない。
private struct LHANames {
    private var accepted: ArraySlice<String> = []

    /// 表現できると言い切れなければ false。その名前は header を作って調べ、拒否もそこで決める。
    mutating func accept(_ path: CarriedPaths.Path, date: Date) -> Bool {
        guard path.isShort else { return false }
        let known = zip(accepted, path.components).prefix { $0 == $1 }.count
        for component in path.components.dropFirst(known) {
            guard (try? LHARecords.Entry(name: component, mode: FileMode.regular, size: 0, date: date)) != nil else { return false }
        }
        accepted = path.components
        return true
    }
}
