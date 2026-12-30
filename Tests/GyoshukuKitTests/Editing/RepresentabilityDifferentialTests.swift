import Foundation
@_spi(SevenZipEditLayout) import KaitoKit
import Synchronization
import XCTest
@_spi(Testing) @testable import GyoshukuKit

/// 編集可否の検査（ArchiveRepresentability と SevenZipUpdater.assess）を、速くする前の実装の写しと照合する。
/// 受理した名前と hard link の表、拒否の error・最初に拒否する項目・理由の byte 列、書庫の読取の順が同じことを確かめる。
final class RepresentabilityDifferentialTests: XCTestCase {
    private typealias Format = GyoshukuKit.ArchiveFormat
    private static let formats: [Format] = [
        .zip, .tar, .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLZMA, .tarLzip, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress,
        .appleArchive, .sevenZip, .lha
    ]
    /// 名前・日時・種別の規則が互いに異なる形式の代表。
    private static let distinctFormats: [Format] = [.zip, .tar, .appleArchive, .sevenZip, .lha]

    // MARK: 一覧の組立てと比較

    private struct Item {
        var path: [String]
        var kind = EntryKind.file
        var date: Date? = TestSupport.date
        var size: UInt64? = 1
        var permissions: UInt16? = 0o644
        var method = "stored"
        var specific: [String: String] = [:]
        /// 既定は path を / でつないだもの。検査は name を拒否の表示にだけ使う。
        var name: String?
        /// 既定は一覧の位置。
        var index: Int?
    }

    private static func entries(_ items: [Item]) -> [ArchiveEntry] {
        items.enumerated().map { position, item in
            let name = item.name ?? item.path.joined(separator: "/")
            return ArchiveEntry(index: item.index ?? position, rawName: RawName(bytes: Array(name.utf8)), name: name,
                                pathComponents: item.path, kind: item.kind, uncompressedSize: item.size, compressedSize: item.size,
                                modificationDate: item.date, posixPermissions: item.permissions, isEncrypted: false,
                                solidGroup: -1, crc32: nil, methodDescription: item.method, formatSpecific: item.specific)
        }
    }

    private struct Outcome: Equatable, CustomStringConvertible {
        var names: [[UInt8]] = []
        var hardLinkTargets: [Int: Int] = [:]
        var dataTargets: [Int: Int] = [:]
        /// 型と payload の byte 列。String の == は正準等価を同じと見なすので使わない。
        var error: [UInt8]?
        var description: String {
            error.map { String(decoding: $0, as: UTF8.self) }
                ?? "accepted \(names.map { String(decoding: $0, as: UTF8.self) }) \(hardLinkTargets) \(dataTargets)"
        }
    }

    private typealias Represented = (names: [String], hardLinkTargets: [Int: Int], dataTargets: [Int: Int])
    private static func outcome(_ body: () throws -> Represented) -> Outcome {
        do {
            let result = try body()
            return Outcome(names: result.names.map { Array($0.utf8) }, hardLinkTargets: result.hardLinkTargets,
                           dataTargets: result.dataTargets)
        } catch { return Outcome(error: Array("\(type(of: error)) \(error)".utf8)) }
    }

    /// 写しと製品（結果を返す検査と、結果を捨てる公開の probe）を比べ、写しの結果を返す。
    @discardableResult
    private func check(_ items: [Item], _ formats: [Format] = distinctFormats, _ label: @autoclosure () -> String = "",
                       file: StaticString = #filePath, line: UInt = #line) -> [Outcome] {
        let entries = Self.entries(items)
        return formats.map { format in
            let expected = Self.outcome { try ReferenceRepresentability.validate(entries: entries, format: format) }
            let actual = Self.outcome { try ArchiveRepresentability.validateRepresentability(entries: entries, format: format) }
            if actual != expected {
                XCTFail("\(format) \(label()) \(items.map(\.path)): \(actual) != \(expected)", file: file, line: line)
            }
            let probed = Self.outcome { try ArchiveRewriter.probe(entries: entries, format: format); return ([], [:], [:]) }
            if probed.error != expected.error {
                XCTFail("probe \(format) \(label()) \(items.map(\.path)): \(probed) != \(expected)", file: file, line: line)
            }
            return expected
        }
    }

    // MARK: 名前

    private static let paths: [[String]] = [
        ["a"], ["A"], ["b"], ["ab"], ["a", "b"], ["A", "b"], ["a", "b", "c"], ["a."], [".a"], ["..."], [" "], ["a "],
        // 書庫の root と、. を含む path
        [], [""], ["", ""], ["."], [".", "."], [".", "a"], [".", ".", "a", "b"], ["a", "."], ["a", ".", "b"], [".", ""], [".", "", "a"],
        // 空の要素と上位への参照
        ["a", ""], ["", "a"], ["a", "", "b"], [".."], ["..", "a"], ["a", ".."], ["a", "..", "b"], [".", ".."],
        // 区切りを含む要素
        ["a/b"], ["a/"], ["/"], ["/a"], ["a//b"], ["./a"], ["a/.", "b"], ["a/..", "b"], ["a", "b/c"], ["../a"],
        // 制御文字と、形式によって拒む文字
        ["\0"], ["a\0b"], ["a", "\0"], ["a\u{1}"], ["\n"], ["\r\n"], ["a", "\r\n"], ["\t"], ["\u{1F}"], ["\u{7F}"], ["~"], ["a", "~"],
        ["a:b"], [":"], ["a\\b"], ["\\"], ["C:", "a"], ["a\\", "b"],
        // 正準等価と、ASCII 一文字に分解する文字
        ["caf\u{E9}"], ["cafe\u{301}"], ["caf\u{E9}", "b"], ["cafe\u{301}", "b"], ["\u{C5}"], ["\u{212B}"], ["A\u{30A}"],
        ["K"], ["\u{212A}"], [";"], ["\u{37E}"], ["`"], ["\u{1FEF}"], ["\u{3A9}"], ["\u{2126}"], ["\u{2000}"], ["\u{2002}"],
        ["\u{344}"], ["\u{308}\u{301}"], ["\u{1E69}"], ["s\u{307}\u{323}"], ["s\u{323}\u{307}"], ["\u{1F71}"], ["\u{3AC}"],
        ["\u{439}"], ["\u{438}\u{306}"], ["\u{401}"], ["\u{130}"], ["\u{131}"], ["\u{DF}"], ["\u{FB00}"], ["\u{17F}"],
        // 結合文字と結合する前置文字。区切り・. ・禁止文字と同じ書記素に入る
        ["\u{301}"], ["a", "\u{301}b"], ["a\u{301}", "b"], ["\u{338}"], ["a", "\u{338}"], [".\u{301}"], ["..\u{301}"], ["a/\u{301}b"],
        [":\u{301}"], ["\\\u{301}"], ["a\u{600}"], ["\u{600}"], ["a\u{600}", "b"], ["a", "\u{200D}"], ["a\u{200D}"], ["\u{FE0F}"],
        // 日本語。CP932 で往復しない文字と、後続 byte が 0x5C の文字を含む
        ["ガイド"], ["カ\u{3099}イト\u{3099}"], ["ｶﾞ"], ["書類", "図版"], ["\u{301C}"], ["\u{FF5E}"], ["①"], ["\u{2212}"], ["\u{FF0D}"],
        ["表"], ["ソ"], ["能", "表"], ["\u{A5}"], ["\u{203E}"], ["\u{2225}"], ["\u{2252}"], ["\u{222A}"], ["\u{FFE2}"], ["髙"], ["﨑"], ["黑"],
        ["\u{FA0E}"], ["\u{F900}"], ["\u{8C48}"], ["\u{2F800}"], ["\u{3000}"], ["\u{302A}"], ["\u{309B}"], ["\u{3099}"],
        // ハングルの合成と、合成されない組
        ["한글"], ["\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}"], ["\u{AC00}"], ["\u{AC00}\u{11A8}"], ["\u{AC01}"], ["\u{1100}"],
        // 合成除外・他の文字体系・絵文字・私用領域
        ["\u{958}"], ["\u{915}\u{93C}"], ["\u{FB1D}"], ["\u{5D9}\u{5B4}"], ["\u{E17}\u{E35}\u{E48}"], ["\u{645}\u{64F}\u{62D}\u{64E}"],
        ["\u{1F600}"], ["\u{1F468}\u{200D}\u{1F469}"], ["\u{1F1EF}\u{1F1F5}"], ["1\u{FE0F}\u{20E3}"], ["\u{1D15E}"], ["\u{1109A}"],
        ["\u{FFFD}"], ["\u{FFFE}"], ["\u{FEFF}"], ["\u{E000}"], ["\u{10FFFF}"], ["\u{85}"], ["\u{A0}"], ["\u{2028}"],
        // 正規化では変わらないが、前の / と一つの書記素になる文字で始まる要素。Character の / では分かれない
        ["x", "\u{FF9E}y"], ["x", "\u{FF9F}"], ["\u{FF9E}"], ["x", "\u{1F3FB}y"]
    ]

    func testEveryPathAlone() {
        var accepted = 0, refused = 0
        for path in Self.paths {
            for kind in EntryKind.allCases {
                for outcome in check([Item(path: path, kind: kind)], Self.formats, "\(kind)") {
                    if outcome.error == nil { accepted += 1 } else { refused += 1 }
                }
                // 拒否の表示は name、検査は pathComponents から作る。
                check([Item(path: path, kind: kind, name: "shown name")], Self.distinctFormats, "\(kind)")
            }
        }
        XCTAssertGreaterThan(accepted, 1000)
        XCTAssertGreaterThan(refused, 1000)
    }

    func testCollisionsBetweenEveryPairOfPaths() {
        var collisions = 0
        let combinations: [(EntryKind, EntryKind)] = [(.file, .file), (.file, .directory), (.directory, .file), (.directory, .directory)]
        func head(_ path: [String]) -> String { (path.first { $0 != "." } ?? "").precomposedStringWithCanonicalMapping.lowercased() }
        for (row, first) in Self.paths.enumerated() {
            for (column, second) in Self.paths.enumerated() {
                // 先頭の要素が近い組は種別の全ての組合せで、離れた組は一つの組合せで比べる。
                let kinds = head(first) == head(second) ? combinations : [combinations[(row + column) % 4]]
                for (left, right) in kinds {
                    let items = [Item(path: first, kind: left), Item(path: second, kind: right)]
                    for outcome in check(items, [.tar], "\(left) \(right)") where outcome.description.contains("衝突") { collisions += 1 }
                }
            }
        }
        XCTAssertGreaterThan(collisions, 400)
    }

    func testCollisionsAcrossDepthsAndOrders() {
        let trees: [[String]] = [["a"], ["a", "b"], ["a", "b", "c"], ["a", "b", "c", "d"], ["a", "c"], ["b"], ["a", "b"], ["ガ", "b"],
                                 ["カ\u{3099}"], ["a", "b", "c"]]
        let kinds: [EntryKind] = [.file, .directory]
        for first in trees {
            for second in trees {
                for third in trees {
                    for mask in 0..<8 {
                        check([Item(path: first, kind: kinds[mask & 1]), Item(path: second, kind: kinds[mask >> 1 & 1]),
                               Item(path: third, kind: kinds[mask >> 2])], [.tar])
                    }
                }
            }
        }
    }

    func testComponentCountAndNameLengthLimits() {
        for count in [1_023, 1_024, 1_025, 1_026] {
            for kind in [EntryKind.file, .directory] {
                check([Item(path: Array(repeating: "a", count: count), kind: kind)])
                check([Item(path: ["."] + Array(repeating: "a", count: count), kind: kind)])
                check([Item(path: [Array(repeating: "a", count: count).joined(separator: "/")], kind: kind)])
                check([Item(path: Array(repeating: "é", count: count), kind: kind)])
            }
        }
        for length in 65_533...65_537 {
            for kind in [EntryKind.file, .directory] {
                check([Item(path: [String(repeating: "a", count: length)], kind: kind)])
                check([Item(path: [String(repeating: "a", count: 40_000), String(repeating: "b", count: length - 40_001)], kind: kind)])
                check([Item(path: [String(repeating: "é", count: 32_766) + String(repeating: "a", count: length - 65_532)], kind: kind)])
            }
        }
        // NFC で短くなる名前と、合成除外のため長くなる名前。
        for count in [21_845, 21_846, 32_766, 32_767, 32_768] {
            check([Item(path: [String(repeating: "e\u{301}", count: count)])])
        }
        for count in [10_922, 10_923, 21_845] { check([Item(path: [String(repeating: "\u{958}", count: count)])]) }
    }

    func testLHAHeaderLengthLimits() {
        var accepted = 0, refused = 0
        for length in [32_767, 60_000] + Array(65_470...65_495) + Array(65_530...65_535) {
            let split = [String(repeating: "a", count: 30_000), String(repeating: "b", count: length - 30_001 - 9), "leaf.txt"]
            for path in [[String(repeating: "a", count: length)], split] {
                for kind in [EntryKind.file, .directory] {
                    for outcome in check([Item(path: path, kind: kind)], [.lha], "\(length)") {
                        if outcome.error == nil { accepted += 1 } else { refused += 1 }
                    }
                }
            }
        }
        XCTAssertGreaterThan(accepted, 30)
        XCTAssertGreaterThan(refused, 30)
        for count in [1_000, 21_844] {
            check([Item(path: [String(repeating: "表", count: count)])], [.lha])
            check([Item(path: [String(repeating: "表", count: count)], kind: .directory)], [.lha])
        }
    }

    func testEveryASCIIByteInEveryPosition() {
        for value in UInt8(0)..<0x80 {
            let character = String(UnicodeScalar(value))
            for path in [[character], ["a" + character + "b"], [character, "x"], ["x", character], ["x", "y" + character]] {
                for kind in [EntryKind.file, .directory] { check([Item(path: path, kind: kind)], Self.distinctFormats, "\(value)") }
            }
        }
    }

    // MARK: 名前以外

    func testDatesAtEveryFormatBoundary() {
        let seconds: [Double] = [
            0, -1, -0.5, 0.5, 1_700_000_001.9, Double(Int32.max), Double(Int32.max) + 0.5, Double(Int32.max) + 1, Double(Int32.min),
            Double(Int32.min) - 1, Double(UInt32.max), Double(UInt32.max) + 0.5, Double(UInt32.max) + 1, -11_644_473_600, -11_644_473_600.5,
            -11_644_473_601, 1.8e12, 1.85e12, 2e12, Double(Int64.max), -Double(Int64.max), 1e19, -1e19, .infinity, -.infinity, .nan
        ]
        for value in seconds {
            check([Item(path: ["a"], date: Date(timeIntervalSince1970: value))], Self.formats, "\(value)")
            check([Item(path: ["."], kind: .directory, date: Date(timeIntervalSince1970: value))], Self.formats, "\(value)")
        }
        check([Item(path: ["a"], date: nil), Item(path: ["b"], date: nil)], Self.formats)
    }

    func testMethodsForkAndSizes() {
        let methods = ["stored", "", "+", "LZMA2", "LZMA2+BCJ", "7z method 0x", "7z method 0x0A", "7z method 0A", "LZMA2+7z method 0xFF",
                       "7zAES+7z method 0x1+7z method 0x2", "+7z method 0x1", "LZMA2+", "x7z method 0x1", " 7z method 0x1",
                       "LZMA+ 7z method 0x1", "7z method 0x\u{301}", "7z method 0\u{301}x", "a+\u{301}7z method 0x1",
                       "-lh0-", "-lz4-", "-pm0-", "-lhd-", "-lh1-", "-lh2-", "-lh3-", "-lh4-", "-lh5-", "-lh6-", "-lh7-", "-lhx-", "-lz5-",
                       "-lzs-", "-lz7-", "-pm1-", "-pm2-", "-lh9-", "-LH5-", "-lh5-\u{301}"]
        for method in methods {
            for kind in [EntryKind.file, .directory] {
                check([Item(path: ["a"], kind: kind, method: method)], Self.formats, method)
                for level in ["0", "1", "2", "3", ""] {
                    check([Item(path: ["a"], kind: kind, method: method, specific: ["headerLevel": level])], Self.distinctFormats, method)
                    check([Item(path: ["a"], kind: kind, specific: ["headerLevel": level, "method": method, "osID": "m"])], Self.distinctFormats, method)
                }
                check([Item(path: ["a"], kind: kind, specific: ["method": method, "osID": "m"])], Self.distinctFormats, method)
            }
            // 同じ方式が続いた後の、違う方式。
            for next in ["stored", "7z method 0x1", method] {
                check([Item(path: ["a"], method: method), Item(path: ["b"], method: method), Item(path: ["c"], method: next)],
                      [.tar], "\(method) \(next)")
            }
        }
        for fork in ["resource", "data", "", "Resource", "resource\u{301}"] {
            check([Item(path: ["a"], specific: ["fork": fork]), Item(path: ["b"], specific: ["fork": fork, "x": "y"])], Self.formats, fork)
        }
        for size in [nil, 0, 1, UInt64(UInt32.max), UInt64(UInt32.max) + 1, .max] as [UInt64?] {
            for kind in [EntryKind.file, .directory, .symlink] { check([Item(path: ["a"], kind: kind, size: size)], Self.formats, "\(kind)") }
        }
        for permissions in [nil, 0, 0o777, 0o7777, 0o100644, 0o120777, .max] as [UInt16?] {
            for kind in EntryKind.allCases { check([Item(path: ["a"], kind: kind, permissions: permissions)], Self.formats, "\(kind)") }
        }
        // 一覧だけでは、本文に参照先を持つ symlink の宣言サイズまでを検査する。
        let limit = AppleArchiveWriter.maximumSymlinkTargetBytes
        for target in ["", "x", "a\0b", String(repeating: "a", count: limit), String(repeating: "a", count: limit + 1), "é"] {
            for size in [nil, 0, UInt64(limit) + 1] as [UInt64?] {
                check([Item(path: ["a"], kind: .symlink, size: size, specific: ["linkPath": target])], Self.formats)
            }
        }
        for size in [UInt64(limit), UInt64(limit) + 1] {
            check([Item(path: ["a"], kind: .symlink, size: size, specific: ["linkTargetStoredAsData": "true"])], Self.formats)
        }
    }

    func testHardLinks() {
        func link(_ name: String, _ target: String?, index: Int? = nil, size: UInt64? = 0, date: Date? = TestSupport.date) -> Item {
            Item(path: [name], kind: .hardlink, date: date, size: size, specific: target.map { ["hardLinkTargetIndex": $0] } ?? [:], index: index)
        }
        let huge = UInt64(UInt32.max) + 1
        let lists: [[Item]] = [
            [Item(path: ["f"]), link("a", "0")], [Item(path: ["f"]), link("a", "0"), link("b", "1"), link("c", "2")],
            [Item(path: ["f"]), link("a", nil)], [Item(path: ["f"]), link("a", "1")], [Item(path: ["f"]), link("a", "2"), Item(path: ["g"])],
            [Item(path: ["f"]), link("a", "-1")], [Item(path: ["f"]), link("a", "+0")], [Item(path: ["f"]), link("a", "00")],
            [Item(path: ["f"]), link("a", "")], [Item(path: ["f"]), link("a", " 0")], [Item(path: ["f"]), link("a", "0x0")],
            [Item(path: ["f"]), link("a", "99999999999999999999")], [Item(path: ["d"], kind: .directory), link("a", "0")],
            [Item(path: ["l"], kind: .symlink), link("a", "0")], [Item(path: ["f"], kind: .other), link("a", "0")], [link("a", "0")],
            // 項目の index が一覧の位置と違う一覧。参照先は位置で、表は index で引く。
            [Item(path: ["f"], index: 5), link("a", "0", index: 7), link("b", "1", index: 8)],
            [Item(path: ["f"], index: 5), link("a", "0", index: 1), link("b", "1", index: 9)],
            [Item(path: ["f"], index: 5), link("a", "0", index: 0)], [Item(path: ["f"]), link("a", "0", index: 3), link("b", "1", index: 3)],
            [Item(path: ["f"]), link("a", "0", index: -1)], [Item(path: ["f"]), link("a", "5", index: 9)],
            // LHA は参照先の大きさを検査する。
            [Item(path: ["f"], size: huge), link("a", "0")], [Item(path: ["f"], size: nil), link("a", "0", size: huge)],
            [Item(path: ["f"], size: 1), link("a", "0", size: huge), link("b", "1", size: nil)],
            [link("a", "0", index: 4), Item(path: ["a"])], [Item(path: ["f"]), link("f", "0")], [Item(path: ["f"]), link("f", "0", date: .distantPast)]
        ]
        for items in lists { check(items, Self.formats) }
    }

    // MARK: 複数の欠陥

    /// 一つの項目に加える欠陥。後の欠陥は前の欠陥と重なり、検査の順が error を決める。
    private static let faults: [(name: String, apply: @Sendable (inout Item) -> Void)] = [
        ("fork", { $0.specific["fork"] = "resource" }),
        ("LHA method", { $0.specific["headerLevel"] = "2"; $0.specific["method"] = "-lh9-" }),
        ("7z method", { $0.method = "LZMA2+7z method 0x0A" }),
        ("parent reference", { $0.path.append("..") }),
        ("empty component", { $0.path.append("") }),
        ("file at the root", { $0.path = ["."] }),
        ("colon", { $0.path.append("a:b") }),
        ("NUL", { $0.path.append("a\0") }),
        ("other kind", { $0.kind = .other }),
        ("symlink", { $0.kind = .symlink }),
        ("long symlink target", { $0.kind = .symlink; $0.specific["linkPath"] = String(repeating: "a", count: 2_000) }),
        ("hard link without a target", { $0.kind = .hardlink }),
        ("dangling hard link", { $0.kind = .hardlink; $0.specific["hardLinkTargetIndex"] = "99" }),
        ("hard link", { $0.kind = .hardlink; $0.specific["hardLinkTargetIndex"] = "0" }),
        ("infinite date", { $0.date = Date(timeIntervalSince1970: .infinity) }),
        ("negative date", { $0.date = Date(timeIntervalSince1970: -1) }),
        ("date after 2038", { $0.date = Date(timeIntervalSince1970: Double(Int32.max) + 1) }),
        ("size over 4 GiB", { $0.size = UInt64(UInt32.max) + 1 }),
        ("name outside CP932", { $0.path.append("\u{1F600}") }),
        ("unnormalized name", { $0.path.append("cafe\u{301}") }),
        ("directory", { $0.kind = .directory }),
        ("duplicate", { $0.path = ["base"] }),
        ("child of a file", { $0.path = ["base", "child"] })
    ]

    func testFaultCombinationsKeepTheFirstRefusal() {
        var reasons: Set<String> = []
        func record(_ outcomes: [Outcome]) {
            for outcome in outcomes where outcome.error != nil {
                reasons.insert(String(outcome.description.split(separator: "reason: ").last ?? "").prefix(12).description)
            }
        }
        for first in Self.faults {
            var single = Item(path: ["item"])
            first.apply(&single)
            record(check([Item(path: ["base"]), single], Self.formats, first.name))
            for second in Self.faults {
                var both = single
                second.apply(&both)
                record(check([Item(path: ["base"]), both], Self.distinctFormats, "\(first.name) + \(second.name)"))
                // 別の項目にある二つの欠陥。先の項目を拒む。
                var other = Item(path: ["other"])
                second.apply(&other)
                record(check([Item(path: ["base"]), single, Item(path: ["between"]), other], Self.distinctFormats,
                             "\(first.name), \(second.name)"))
            }
        }
        // 写しにある拒否の理由を、全て一度は通る（LHA の symlink、Apple Archive の参照先を含む）。
        XCTAssertEqual(reasons.count, 11, "\(reasons.sorted())")
    }

    func testRandomListsAgree() {
        var state: UInt64 = 0x5EED_CAFE
        func next(_ upper: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Int((state >> 32) % UInt64(upper))
        }
        let common = ["a", "b", "c", "dir", "file.txt", "readme", "書類", "ガイド", "カ\u{3099}イト\u{3099}", "é", "e\u{301}"]
        let rare = Self.paths.flatMap { $0 }
        var accepted = 0, refused = 0
        for iteration in 0..<4_000 {
            var items: [Item] = []
            for _ in 0..<(1 + next(14)) {
                var path = next(8) == 0 ? ["."] : []
                for _ in 0..<(1 + next(4)) { path.append(next(60) == 0 ? rare[next(rare.count)] : common[next(common.count)]) }
                // 大半は衝突しない葉にして、長い一覧の途中まで進ませる。
                if next(5) != 0 { path.append("leaf\(items.count)") }
                var item = Item(path: path, kind: next(4) == 0 ? .directory : .file)
                if next(6) == 0 { item.kind = .hardlink; item.specific["hardLinkTargetIndex"] = "\(next(items.count + 2))" }
                if next(40) == 0 { Self.faults[next(Self.faults.count)].apply(&item) }
                if next(10) == 0 { item.date = nil }
                items.append(item)
            }
            for outcome in check(items, Self.distinctFormats, "iteration \(iteration)") {
                if outcome.error == nil { accepted += 1 } else { refused += 1 }
            }
        }
        XCTAssertGreaterThan(accepted, 2_000)
        XCTAssertGreaterThan(refused, 2_000)
    }

    // MARK: 名前の部品

    func testNormalizedPathAgreesForEveryJoinedPath() {
        func result(_ body: () throws -> String) -> [UInt8] {
            do { return Array(try body().utf8) } catch { return [0xFF] + Array("\(type(of: error)) \(error)".utf8) }
        }
        var paths = Self.paths.map { $0.joined(separator: "/") }
        paths += paths.map { $0 + "/" } + paths.map { "dir/" + $0 }
        paths += [1_023, 1_024, 1_025].map { Array(repeating: "a", count: $0).joined(separator: "/") }
        paths += (65_533...65_537).map { String(repeating: "a", count: $0) }
        for path in paths {
            for directory in [false, true] {
                for format in Self.formats {
                    XCTAssertEqual(result { try ArchiveWriter.normalizedPath(path, directory: directory, format: format) },
                                   result { try ReferenceRepresentability.normalizedPath(path, directory: directory, format: format) },
                                   "\(format) \(directory) \(path.prefix(40))")
                }
            }
        }
    }

    /// 値だけで衝突を調べる文字は、正規化で変わらず、前後のどの文字とも合成されない。
    func testStableScalarsNeverChangeUnderNormalization() {
        var trailing: Set<Unicode.Scalar> = [], stable: [Unicode.Scalar] = []
        for value in UInt32(0)...0x10FFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            // 合成の後ろ側になる文字は、どれかの正準分解の二文字目以後に現れる。
            trailing.formUnion(String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars.dropFirst())
            if ArchiveRepresentability.isNormalizationStable(scalar) { stable.append(scalar) }
        }
        XCTAssertGreaterThan(trailing.count, 100)
        XCTAssertGreaterThan(stable.count, 40_000)
        XCTAssertEqual(stable.filter(trailing.contains), [])
        XCTAssertEqual(stable.filter { $0.properties.canonicalCombiningClass != .notReordered }, [])
        XCTAssertEqual(stable.filter { Array(String($0).precomposedStringWithCanonicalMapping.unicodeScalars) != [$0] }, [])
        // / の前後に置いても、名前の終わりの / は一つの書記素のまま残る。
        XCTAssertEqual(stable.filter { !(String($0) + "/").hasSuffix("/") || (String($0) + "/").dropLast().unicodeScalars.count != 1 }, [])
        var text = String.UnicodeScalarView()
        for (index, scalar) in stable.enumerated() { text.append(scalar); text.append(stable[(index &* 7_919) % stable.count]) }
        XCTAssertTrue(String(text).precomposedStringWithCanonicalMapping.utf8.elementsEqual(String(text).utf8))
    }

    // MARK: 書庫を読む検査

    /// 読取の位置と量を記録する source。
    private final class RecordingSource: ByteSource {
        struct Request: Equatable { let offset: UInt64, count: Int }
        private let data: Data
        private let log = Mutex<[Request]>([])
        init(_ data: Data) { self.data = data }
        var length: UInt64 { UInt64(data.count) }
        var requests: [Request] { log.withLock { $0 } }
        func reset() { log.withLock { $0.removeAll() } }
        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            log.withLock { $0.append(Request(offset: offset, count: buffer.count)) }
            guard offset < length else { return 0 }
            let count = min(buffer.count, data.count - Int(offset))
            data.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[Int(offset)..<(Int(offset) + count)])) }
            return count
        }
    }

    /// 同じ書庫を別々の reader で開き、写しと製品の結果と読取の列を比べる。読取のあった形式の数を返す。
    @discardableResult
    private func check(_ data: Data, password: String? = nil, policy: AppleDoublePolicy = .expose, formats: [Format] = formats,
                       _ label: String, file: StaticString = #filePath, line: UInt = #line) throws -> (reads: Int, outcomes: [Outcome]) {
        func run(_ body: (ArchiveReader) throws -> Represented) throws -> (Outcome, [RecordingSource.Request]) {
            let source = RecordingSource(data)
            var options = ReaderOptions(password: password, appleDoublePolicy: policy)
            options.decodeThreads = 1 // 先行復号の worker が読む順は決まらない。
            let reader = try ArchiveReader.open(source: source, options: options)
            source.reset()
            return (Self.outcome { try body(reader) }, source.requests)
        }
        var reads = 0, outcomes: [Outcome] = []
        for format in formats {
            let expected = try run { try ReferenceRepresentability.validate(entries: $0.entries, format: format, reader: $0) }
            let actual = try run { try ArchiveRepresentability.validateRepresentability(entries: $0.entries, format: format, reader: $0) }
            let probed = try run { try ArchiveRewriter.probe(reader: $0, format: format); return ([], [:], [:]) }
            XCTAssertEqual(actual.0, expected.0, "\(label) \(format)", file: file, line: line)
            XCTAssertEqual(probed.0.error, expected.0.error, "probe \(label) \(format)", file: file, line: line)
            XCTAssertEqual(actual.1, expected.1, "reads \(label) \(format)", file: file, line: line)
            XCTAssertEqual(probed.1, expected.1, "probe reads \(label) \(format)", file: file, line: line)
            if !expected.1.isEmpty { reads += 1 }
            outcomes.append(expected.0)
        }
        return (reads, outcomes)
    }

    func testFixtureArchivesAgreeWithReaders() throws {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: TestPaths.fixtures, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.sorted { $0.path < $1.path }
        var checked = 0
        for file in files where !["json", "md", "txt", ""].contains(file.pathExtension) {
            var data = try Data(contentsOf: file)
            if file.pathExtension == "b64" { data = try XCTUnwrap(Data(base64Encoded: data, options: .ignoreUnknownCharacters)) }
            for password in [nil, "secret"] {
                for policy in file.path.contains("appledouble") ? [AppleDoublePolicy.expose, .merge] : [.expose] {
                    guard (try? ArchiveReader.open(data: data, options: ReaderOptions(password: password, appleDoublePolicy: policy))) != nil else { continue }
                    try check(data, password: password, policy: policy, formats: Self.distinctFormats, file.lastPathComponent)
                    checked += 1
                }
            }
        }
        XCTAssertGreaterThan(checked, 100)
    }

    func testMacLHAMembersAreReadInTheSameOrder() throws {
        func member(_ name: String, _ payload: Data, level: UInt8 = 2, method: String = "-lh0-", os: UInt8 = 0x6D) -> Data {
            LHAHeaderBuilder.header(level: level, name: Data(name.utf8), packed: UInt64(payload.count), original: UInt64(payload.count),
                                    crc: LHATestSupport.crc(payload), method: method, os: os) + payload
        }
        func macBinary(_ name: String, dataFork: Data, resourceFork: Data) -> Data {
            var result = Data(count: 128)
            result[1] = UInt8(name.utf8.count)
            result.replaceSubrange(2..<(2 + name.utf8.count), with: name.utf8)
            result.replaceSubrange(65..<73, with: "BINATEST".utf8)
            for (offset, count) in [(83, dataFork.count), (87, resourceFork.count)] {
                for byte in 0..<4 { result[offset + byte] = UInt8(truncatingIfNeeded: count >> (24 - byte * 8)) }
            }
            for fork in [dataFork, resourceFork] { result += fork + Data(count: (128 - fork.count % 128) % 128) }
            return result
        }
        let plain = Data(repeating: 0x5A, count: 300)
        let envelope = macBinary("m", dataFork: Data("data".utf8), resourceFork: Data("resource".utf8))
        let end = Data([0])
        let archives: [(String, Data, Bool)] = [
            ("plain", member("a", plain) + member("b", plain, level: 1) + end, true),
            ("envelope last", member("a", plain) + member("b", plain) + member("m", envelope) + end, true),
            ("envelope first", member("m", envelope) + member("a", plain) + end, true),
            ("unsupported after mac", member("a", plain) + member("b", plain, method: "-lh9-") + member("m", envelope) + end, true),
            ("collision after mac", member("a", plain) + member("a", plain) + member("m", envelope) + end, true),
            ("unix then mac", member("a", plain, os: 0x55) + member("b", plain, level: 0) + member("c", plain) + end, true),
            ("unix only", member("a", plain, os: 0x55) + member("b", envelope, os: 0x55) + end, false)
        ]
        for (label, data, reads) in archives {
            let result = try check(data, label)
            if !reads { XCTAssertEqual(result.reads, 0, label) }
        }
    }

    func testStoredSymlinkTargetsAreReadInTheSameOrder() throws {
        let root = try TestSupport.directory("representability-symlinks")
        let long = Data(repeating: 0x61, count: AppleArchiveWriter.maximumSymlinkTargetBytes + 1)
        let targets: [(String, [Data])] = [
            ("valid", [Data("a".utf8), Data("../b".utf8), long.dropLast()]), ("long", [Data("a".utf8), long]),
            ("nul", [Data("a".utf8), Data("a\0b".utf8), Data("c".utf8)]), ("invalid UTF-8", [Data([0xFF, 0xFE]), Data("a".utf8)]),
            ("empty", [Data(), Data("a".utf8)])
        ]
        var reads = 0, refused = 0
        for format in [Format.zip, .sevenZip] {
            for password in [nil, "secret"] {
                for (label, links) in targets {
                    let url = root.appendingPathComponent("\(label)-\(password ?? "plain").\(format.testFileExtension)")
                    let writer = try ArchiveWriter.create(url: url, format: format, options: .init(password: password, compressionThreads: 1))
                    try writer.add(data: Data("body".utf8), as: "file", modificationDate: TestSupport.date)
                    for (index, target) in links.enumerated() {
                        var offset = 0
                        try writer.addEntry(path: "link\(index)", mode: FileMode.defaultSymlink, size: UInt64(target.count),
                                            date: TestSupport.date, atime: nil, owners: nil) { count in
                            let bytes = Data(target).dropFirst(offset).prefix(count)
                            offset += bytes.count
                            return Data(bytes)
                        }
                    }
                    try writer.finish()
                    let data = try Data(contentsOf: url)
                    // 暗号化した参照先を password なしで読むと、password の拒否になる。
                    for supplied in Set([password, nil]) {
                        let result = try check(data, password: supplied, "\(format) \(label) \(supplied ?? "no password")")
                        reads += result.reads
                        refused += result.outcomes.filter { $0.error != nil }.count
                    }
                }
            }
        }
        XCTAssertGreaterThan(reads, 5)
        XCTAssertGreaterThan(refused, 5)
    }

    // MARK: 7z の判定

    func testAssessmentAgreesForEveryEditFixture() throws {
        let root = try TestSupport.directory("assessment-differential")
        var archives = try FileManager.default.contentsOfDirectory(at: SevenZipEditSupport.fixtures, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "7z" }.sorted { $0.path < $1.path }
        XCTAssertGreaterThanOrEqual(archives.count, 33)
        for (label, options) in [
            ("plain", WriterOptions(sevenZipMethod: .copy, compressionThreads: 1)),
            ("solid", WriterOptions(sevenZipMethod: .lzma2, sevenZipSolid: .on(), compressionThreads: 1)),
            ("encrypted", WriterOptions(sevenZipMethod: .lzma2, password: "secret", compressionThreads: 1)),
            ("encrypted-headers", WriterOptions(sevenZipMethod: .copy, sevenZipSolid: .on(), password: "secret",
                                                encryptsSevenZipHeaders: true, compressionThreads: 1))
        ] {
            for count in [0, 1, 5] {
                let url = root.appendingPathComponent("\(label)-\(count).7z")
                let writer = try ArchiveWriter.create(url: url, format: .sevenZip, options: options)
                for index in 0..<count { try writer.add(data: Data(repeating: 1, count: index * 10), as: "f\(index)", modificationDate: TestSupport.date) }
                try writer.finish()
                archives.append(url)
            }
        }
        var reasons: Set<String> = [], flags: Set<[Bool]> = []
        for archive in archives {
            for password in [nil, "secret", "secret2"] {
                guard let reader = try? SevenZipEditSupport.reader(archive, password: password) else { continue }
                for mismatch in [false, true] {
                    SevenZipUpdater.$testingLayoutMismatch.withValue(mismatch) {
                        let expected = ReferenceSevenZipAssessment.assess(reader)
                        XCTAssertNotNil(expected, archive.lastPathComponent)
                        XCTAssertEqual(SevenZipUpdater.assess(reader: reader), expected, archive.lastPathComponent)
                        reasons.insert(expected?.reason ?? "")
                        if let expected { flags.insert([expected.updatable, expected.hasSolidFolders, expected.canReencrypt]) }
                    }
                }
            }
            // 編集用の生値を残さずに開いた reader は判定できない。
            if let reader = try? ArchiveReader.open(url: archive, options: ReaderOptions(password: "secret")) {
                XCTAssertNil(ReferenceSevenZipAssessment.assess(reader))
                XCTAssertNil(SevenZipUpdater.assess(reader: reader), archive.lastPathComponent)
            }
        }
        XCTAssertTrue(reasons.isSuperset(of: ["", "sfx prefix", "pack position gap", "layout mismatch", "header: archiveProperties",
                                              "header: additionalStreams", "header: unknownFileProperty(0x16)"]), "\(reasons)")
        XCTAssertTrue(flags.isSuperset(of: [[true, false, true], [true, true, true], [true, true, false], [false, false, false]]), "\(flags)")
    }

    /// KaitoKit が開く書庫の配置は常に整合するので、配置の検査が拒む値は model を壊して作る。
    func testRewriteReasonAgreesForDamagedModels() throws {
        typealias Damage = (inout SevenZipEditModel) -> Void
        let damages: [(String, Damage)] = [
            ("none", { _ in }), ("base offset", { $0.baseOffset = 1 }), ("reason", { $0.unrepresentedReason = "header: test" }),
            ("pack position", { $0.packPosition = 1 }), ("pack position overflow", { $0.packPosition = .max }),
            ("pack start", { if !$0.packs.isEmpty { $0.packs[0].range = 33..<$0.packs[0].range.upperBound + 1 } }),
            ("pack end", { $0.mainPackEnd += 1 }), ("no packs", { $0.packs = [] }), ("no folders", { $0.folders = [] }),
            ("extra pack", { $0.packs.append(.init(range: $0.mainPackEnd..<$0.mainPackEnd)) }),
            ("pack indices start", { if let last = $0.folders.indices.last { $0.folders[last].packIndices = 7..<8 } }),
            ("pack indices end", { if let last = $0.folders.indices.last { $0.folders[last].packIndices = $0.folders[last].packIndices.lowerBound..<99 } }),
            ("packed inputs", { if let last = $0.folders.indices.last { $0.folders[last].packedInputs.append(3) } }),
            ("substream indices start", { if let last = $0.folders.indices.last { $0.folders[last].substreamIndices = 7..<8 } }),
            ("substream indices end", { if let last = $0.folders.indices.last { $0.folders[last].substreamIndices = $0.folders[last].substreamIndices.lowerBound..<99 } }),
            ("final output", { if let last = $0.folders.indices.last { $0.folders[last].finalOutput = 9 } }),
            ("negative final output", { if let last = $0.folders.indices.last { $0.folders[last].finalOutput = -1 } }),
            ("unpack sizes", { if let last = $0.folders.indices.last { $0.folders[last].unpackSizes.append(1) } }),
            ("folder size", { if let last = $0.folders.indices.last { $0.folders[last].unpackSizes[0] &+= 1 } }),
            ("output count", { if let last = $0.folders.indices.last { $0.folders[last].coders[0].outputCount += 1 } }),
            ("substream folder", { if let last = $0.substreams.indices.last { $0.substreams[last].folderIndex += 1 } }),
            ("substream offset", { if let last = $0.substreams.indices.last { $0.substreams[last].offset += 1 } }),
            ("substream size", { if let last = $0.substreams.indices.last { $0.substreams[last].size &+= 1 } }),
            ("substream overflow", { if let last = $0.substreams.indices.last { $0.substreams[last].size = .max } }),
            ("no substreams", { $0.substreams = [] }), ("fewer files", { $0.files = Array($0.files.dropLast()) }),
            ("extra file", { $0.files.append(.init(rawName: [0x41, 0], isEmptyFile: true)) }),
            ("raw name", { if let last = $0.files.indices.last { $0.files[last].rawName.append(0) } }),
            ("file substream", { if let at = $0.files.lastIndex(where: \.hasStream) { $0.files[at].substreamIndex! += 1 } }),
            ("file without its substream", { if let at = $0.files.lastIndex(where: \.hasStream) { $0.files[at].substreamIndex = nil } }),
            ("swapped names", { if $0.files.count > 1 { $0.files.swapAt(0, 1) } })
        ]
        var refused = 0
        for name in ["m", "z_default", "z_nonsolid", "bcj2", "g_aes", "anti", "empty_gk", "z_special"] {
            let reader = try SevenZipEditSupport.reader(SevenZipEditSupport.fixture(name))
            let model = try XCTUnwrap(SevenZipEditModel.read(reader), name)
            for (first, damage) in damages {
                for (second, other) in damages {
                    var damaged = model
                    damage(&damaged)
                    other(&damaged)
                    let expected = ReferenceSevenZipAssessment.rewriteReason(damaged, entries: reader.entries)
                    XCTAssertEqual(damaged.rewriteReason(entries: reader.entries), expected, "\(name) \(first) \(second)")
                    XCTAssertEqual(damaged.validLayout(), ReferenceSevenZipAssessment.validLayout(damaged), "\(name) \(first) \(second)")
                    if expected != nil { refused += 1 }
                }
            }
        }
        XCTAssertGreaterThan(refused, 1_000)
    }
}

// MARK: - 速くする前の実装の写し

/// GyoshukuKit c34a5e9 の ArchiveRepresentability・ArchiveWriter.normalizedPath・EditPathReservations の写し。
/// 製品の同じ検査を呼ばず、期待値だけを決める。製品を変えてもここは変えない。
private enum ReferenceRepresentability {
    static func validateRewriteFormat(source: KaitoKit.ArchiveFormat?) throws {
        if source == .appleArchive {
            throw RewriterError.unsupportedFormat(reason: "Apple Archive は編集・変換の入力に使えません。再構築ではファイルフラグ（FLG）、作成日時（CTM）、拡張属性（XAT）、ACL、hard link の関係（HLC）を保持できません")
        }
    }

    static func validate(entries: [ArchiveEntry], format: GyoshukuKit.ArchiveFormat, reader: ArchiveReader? = nil) throws
        -> (names: [String], hardLinkTargets: [Int: Int], dataTargets: [Int: Int]) {
        try validateRewriteFormat(source: reader?.format)
        var names: [String] = []
        let carriedPaths = ReferencePathReservations()
        var hardLinkTargets: [Int: Int] = [:]
        var dataTargets: [Int: Int] = [:]
        for entry in entries {
            func refuse(_ reason: String) -> RewriterError {
                .unrepresentable(entry: entry.name, reason: reason)
            }
            guard entry.formatSpecific["fork"] != "resource" else {
                throw refuse("resource fork の擬似 entry は書き込めません。reader を appleDoublePolicy .expose で開いてください")
            }
            try validateSource(entry, reader: reader)
            let carried = entry.pathComponents.drop(while: { $0 == "." }).joined(separator: "/")
            let name: String
            do {
                name = carried.isEmpty && entry.kind == .directory ? ""
                    : try normalizedPath(carried, directory: entry.kind == .directory, format: format)
            } catch { throw refuse("出力名に空の要素・禁止文字・不正な相対パスが含まれています") }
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
                let size = dataTargets[entry.index].map { entries[$0].uncompressedSize }
                    ?? entry.uncompressedSize
                do {
                    _ = try LHARecords.Entry(name: name, mode: mode(for: entry), size: size ?? 0, date: date)
                } catch { throw refuse("LHA の CP932 名・header 長・32 bit サイズで表現できません") }
            }
            if !name.isEmpty {
                let directory = entry.kind == .directory
                do { try carriedPaths.validate(name, directory: directory) }
                catch { throw refuse("正規化した出力名が他の entry と衝突しています: \(name)") }
                carriedPaths.insert(name, directory: directory)
            }
            names.append(name)
        }
        return (names, hardLinkTargets, dataTargets)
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
        guard let reader else { return }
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

    private static func validateSource(_ entry: ArchiveEntry, reader: ArchiveReader?) throws {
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
        if let method = entry.methodDescription.split(separator: "+").first(where: { $0.hasPrefix("7z method 0x") }) {
            throw refuse("未対応の 7z 圧縮方式は再圧縮できません: \(method)")
        }
    }

    private static func mode(for entry: ArchiveEntry) -> UInt16 {
        let type: UInt16 = entry.kind == .directory ? FileMode.directory : entry.kind == .symlink ? FileMode.symlink : FileMode.regular
        return type | ((entry.posixPermissions ?? (entry.kind == .directory ? 0o755 : 0o644)) & 0o7777)
    }

    private static func map(_ error: KaitoError, entry: String?) -> RewriterError {
        switch error {
        case .passwordRequired, .wrongPassword: .password(entry: entry)
        default: .invalidArchive(String(describing: error))
        }
    }

    static func pathComponents(_ path: String, omittingEmptySubsequences: Bool = true) -> [String] {
        path.utf8.split(separator: 47, omittingEmptySubsequences: omittingEmptySubsequences)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    static func normalizedPath(_ path: String, directory: Bool, format: GyoshukuKit.ArchiveFormat) throws -> String {
        var name = path.precomposedStringWithCanonicalMapping
        if directory && !name.hasSuffix("/") { name += "/" }
        let body = directory ? String(name.dropLast()) : name
        let components = pathComponents(body, omittingEmptySubsequences: false)
        guard !body.isEmpty, !body.utf8.contains(0),
              format.isTar || format == .appleArchive || (!body.utf8.contains(92) && !body.utf8.contains(58)),
              components.count <= ReadLimits().maxPathComponentCount,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              name.utf8.count <= Int(UInt16.max) else { throw WriterError.invalidPath(path) }
        return name
    }
}

private final class ReferencePathReservations {
    private struct Node {
        var children: [String: Int] = [:]
        var entries = 0
        var files = 0
        var total = 0
    }
    private var nodes = [Node()]

    private static func key(_ path: String) -> String {
        path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    func insert(_ path: String, directory: Bool) {
        var branch = [0]
        for part in ReferenceRepresentability.pathComponents(Self.key(path), omittingEmptySubsequences: false) {
            let parent = branch.last!
            let child: Int
            if let existing = nodes[parent].children[part] { child = existing }
            else {
                child = nodes.count
                nodes.append(Node())
                nodes[parent].children[part] = child
            }
            branch.append(child)
        }
        for node in branch { nodes[node].total += 1 }
        nodes[branch.last!].entries += 1
        if !directory { nodes[branch.last!].files += 1 }
    }

    func validate(_ path: String, directory: Bool) throws {
        var node = 0
        for part in ReferenceRepresentability.pathComponents(Self.key(path), omittingEmptySubsequences: false) {
            if nodes[node].files > 0 { throw WriterError.invalidPath(path) }
            guard let child = nodes[node].children[part] else { return }
            node = child
        }
        guard nodes[node].entries == 0 else { throw WriterError.duplicatePath(path) }
        guard directory || nodes[node].total == 0 else { throw WriterError.invalidPath(path) }
    }
}

/// c34a5e9 の SevenZipUpdater.assess と、その判定に使う SevenZipEditModel の検査の写し。
private enum ReferenceSevenZipAssessment {
    static func assess(_ reader: ArchiveReader) -> SevenZipAssessment? {
        guard let model = SevenZipEditModel.read(reader) else { return nil }
        let reason = rewriteReason(model, entries: reader.entries)
            ?? (SevenZipUpdater.testingLayoutMismatch ? "layout mismatch" : nil)
        return SevenZipAssessment(updatable: reason == nil, reason: reason,
            hasSolidFolders: model.folders.contains { $0.substreamIndices.count > 1 },
            canReencrypt: reason == nil && model.folders.allSatisfy(canReencrypt))
    }

    private static func canReencrypt(_ folder: SevenZipEditModel.Folder) -> Bool {
        guard folder.packedInputs.count == 1 else { return false }
        let aes = folder.coders.indices.filter { folder.coders[$0].methodID == [0x06, 0xF1, 0x07, 0x01] }
        guard !aes.isEmpty else { return true }
        guard aes.count == 1, let index = aes.first,
              folder.coders[index].inputCount == 1, folder.coders[index].outputCount == 1 else { return false }
        return folder.coders[..<index].reduce(0) { $0 + $1.inputCount } == folder.packedInputs[0]
    }

    static func rewriteReason(_ model: SevenZipEditModel, entries: [ArchiveEntry]) -> String? {
        if model.baseOffset != 0 { return "sfx prefix" }
        if let unrepresentedReason = model.unrepresentedReason { return unrepresentedReason }
        if model.packPosition != 0 { return "pack position gap" }
        guard validLayout(model), model.files.count == entries.count else { return "layout mismatch" }
        for (file, entry) in zip(model.files, entries) {
            guard file.rawName == entry.rawName.bytes else { return "layout mismatch" }
            if let stream = file.substreamIndex, model.substreams[stream].size != entry.uncompressedSize { return "layout mismatch" }
        }
        return nil
    }

    static func validLayout(_ model: SevenZipEditModel) -> Bool {
        let start = UInt64(32).addingReportingOverflow(model.packPosition)
        guard !start.overflow else { return false }
        var position = start.partialValue
        for pack in model.packs {
            guard pack.range.lowerBound == position else { return false }
            position = pack.range.upperBound
        }
        guard position == model.mainPackEnd else { return false }
        var packIndex = 0, substreamIndex = 0
        for (index, folder) in model.folders.enumerated() {
            guard folder.packIndices.lowerBound == packIndex, folder.packIndices.upperBound <= model.packs.count,
                  folder.packIndices.count == folder.packedInputs.count,
                  folder.substreamIndices.lowerBound == substreamIndex, folder.substreamIndices.upperBound <= model.substreams.count,
                  folder.finalOutput >= 0, folder.finalOutput < folder.unpackSizes.count,
                  folder.unpackSizes.count == folder.coders.reduce(0, { $0 + $1.outputCount }) else { return false }
            var offset: UInt64 = 0
            for stream in model.substreams[folder.substreamIndices] {
                guard stream.folderIndex == index, stream.offset == offset else { return false }
                let sum = offset.addingReportingOverflow(stream.size)
                guard !sum.overflow else { return false }
                offset = sum.partialValue
            }
            guard folder.substreamIndices.isEmpty || offset == folder.size else { return false }
            packIndex = folder.packIndices.upperBound; substreamIndex = folder.substreamIndices.upperBound
        }
        guard packIndex == model.packs.count, substreamIndex == model.substreams.count else { return false }
        var next = 0
        for file in model.files {
            if let index = file.substreamIndex {
                guard index == next, index < model.substreams.count else { return false }
                next += 1
            }
        }
        return next == model.substreams.count
    }
}
