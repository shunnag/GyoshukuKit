import Foundation
import KaitoKit
import XCTest
@testable import GyoshukuKit

/// 名前を UTF-8 の / の byte で分け、file 名（拡張 header 0x01）と directory（0x02）に書き分けることを確かめる。
/// CP932 にある半角の濁点 U+FF9E・半濁点 U+FF9F は、Swift の Character では前の / と一つになる。
/// file 名に / の byte が残っていても KaitoKit が読む path は同じなので、header の byte を直接調べる。
final class LHAEntryNameSplitTests: XCTestCase {
    private struct Item {
        let components: [String]
        var isDirectory = false
        /// 拡張 header 0x01 と 0x02 の中身。0x02 は要素ごとに FF で終わる。
        let filename: String, directory: String
        var name: String { components.joined(separator: "/") + (isDirectory ? "/" : "") }
        var data: Data { isDirectory ? Data() : Data(name.utf8) }
    }

    private static let items = [
        Item(components: ["資料", "\u{FF9E}濁点.txt"], filename: "DE 91 F7 93 5F 2E 74 78 74", directory: "8E 91 97 BF FF"),
        Item(components: ["資料", "\u{FF9F}"], filename: "DF", directory: "8E 91 97 BF FF"),
        Item(components: ["資料", "\u{FF9E}図"], isDirectory: true, filename: "", directory: "8E 91 97 BF FF DE 90 7D FF"),
        Item(components: ["資料", "\u{FF9E}図", "\u{FF9F}絵.txt"], filename: "DF 8A 47 2E 74 78 74", directory: "8E 91 97 BF FF DE 90 7D FF"),
        Item(components: ["資料", "表", "\u{FF9F}"], isDirectory: true, filename: "", directory: "8E 91 97 BF FF 95 5C FF DF FF")
    ]
    private static let renamed = Item(components: ["資料", "\u{FF9E}改名.txt"], filename: "DE 89 FC 96 BC 2E 74 78 74", directory: "8E 91 97 BF FF")

    func testWriterSplitsChildNamesStartingWithSoundMarks() throws {
        try check(archive("lha-name-split-writer"), Self.items)
    }

    func testUpdaterAppendsRenamesAndCarriesChildNamesStartingWithSoundMarks() throws {
        let root = try TestSupport.directory("lha-name-split-updater")
        let source = root.appendingPathComponent("source.lzh"), first = root.appendingPathComponent("first.lzh")
        // 以前の writer が書いた、file 名の中に / の byte がある member。編集しなければ byte のまま運ぶ。
        let joined = Item(components: ["資料", "\u{FF9E}濁点.txt"], filename: "8E 91 97 BF 2F DE 91 F7 93 5F 2E 74 78 74", directory: "")
        let member = LHAHeaderBuilder.member(level: 2, name: joined.name, data: joined.data)
        try (member + LHAHeaderBuilder.member(level: 2, name: "案内.txt", data: Self.renamed.data) + Data([0])).write(to: source)
        let updater = try LHAUpdater.open(url: source, output: first)
        try updater.rename(entryAt: 1, to: Self.renamed.name)
        try updater.add(data: Self.items[1].data, as: Self.items[1].name, modificationDate: TestSupport.date)
        try updater.addDirectory(Self.items[2].name)
        try updater.add(data: Self.items[3].data, as: Self.items[3].name, modificationDate: TestSupport.date)
        try updater.commit()
        let before = try check(first, [joined, Self.renamed] + Self.items[1...3])
        XCTAssertEqual(before[0].header + before[0].payload, member)

        // 名前がこの形の項目を持つ書庫の改名・削除。改名した member の header は新しく作る。
        let second = root.appendingPathComponent("second.lzh")
        let editor = try LHAUpdater.open(url: first, output: second)
        try editor.remove(entriesAt: [1, 4])
        try editor.rename(entryAt: 0, to: "資料/表/\u{FF9E}")
        try editor.rename(entryAt: 3, to: "資料/表/\u{FF9F}/")
        try editor.commit()
        let after = try check(second, [
            Item(components: ["資料", "表", "\u{FF9E}"], filename: "DE", directory: "8E 91 97 BF FF 95 5C FF"), Self.items[1], Self.items[4]
        ], contents: [joined.data, Self.items[1].data, Data()])
        XCTAssertEqual(after[1].header + after[1].payload, before[2].header + before[2].payload)
    }

    /// Lhasa は file 名の中の / を _ に置き換えるので、分け方の誤りが path に現れる。CP932 の byte は ? と表示する。
    func testLhasaListsTheSamePathsWhenAvailable() throws {
        let lhasa = try ReferenceTool.optional([ReferenceTool.lhasa])
        let url = try archive("lha-name-split-lhasa")
        let listing = try LHATestSupport.run(lhasa, ["vv", url.path], in: url.deletingLastPathComponent(), log: "lha-vv")
        LHATestSupport.clean(listing)
        XCTAssertEqual(listing.text.components(separatedBy: "\n").filter { $0.hasPrefix("????") },
                       ["????/????_.txt", "????/?", "????/??}/", "????/??}/??G.txt", "????/?\\/?/"])
    }

    func testLHaForUNIXListsTheSamePathsWhenAvailable() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let lha = try ReferenceTool.optional([home.appendingPathComponent(".local/bin/lha-unix").path])
        let url = try archive("lha-name-split-unix")
        let listing = try ReferenceTool.run(lha, ["-v", "--archive-kanji-code=sjis", "--system-kanji-code=utf8", url.path],
                                            in: url.deletingLastPathComponent(), log: "lha-unix-v")
        let paths = listing.text.components(separatedBy: "\n").compactMap { line in line.range(of: "資料").map { String(line[$0.lowerBound...]) } }
        XCTAssertEqual(paths, Self.items.map(\.name))
    }

    /// CP932 で書ける全ての文字を、/ の直後に置く。
    func testEveryCP932ScalarAfterTheSlashStartsANewComponent() throws {
        let parent = Data([0x78, 0xFF])
        var wrong: [String] = [], checked = 0
        for value in UInt32(0)...0xFFFF where value != 0x2F {
            guard let scalar = Unicode.Scalar(value), let child = Self.encoded(String(scalar) + "y") else { continue }
            let file = try LHARecords.Entry(name: "x/\(scalar)y", mode: 0o100644, size: 0, date: TestSupport.date)
            let directory = try LHARecords.Entry(name: "x/\(scalar)y/", mode: 0o040755, size: 0, date: TestSupport.date)
            if file.filename != child || file.directory != parent || !directory.filename.isEmpty
                || directory.directory != parent + child + Data([0xFF]) { wrong.append(String(value, radix: 16, uppercase: true)) }
            checked += 1
        }
        XCTAssertEqual(wrong, [])
        XCTAssertGreaterThan(checked, 7_000)
    }

    /// / が前後の文字と一つの書記素にならない名前では、Character で分けていたときと同じ byte・同じ error になる。
    func testOtherNamesKeepTheirBytesAndErrors() {
        let parts = ["", "a", "x.txt", "表", "ソ", "ｶﾞ", "a\u{FF9F}", "カ\u{3099}", "ガ", "cafe\u{301}", "한", "🗂", "\u{A5}", "\u{F8F3}"]
        var accepted = 0, refused = 0
        for first in parts {
            for second in parts {
                for third in parts {
                    let name = [first, second, third].joined(separator: "/")
                    for mode: UInt16 in [0o100644, 0o040755] {
                        let expected = Result { try Self.splitByCharacter(name, isDirectory: mode == 0o040755) }
                        let actual = Result {
                            let entry = try LHARecords.Entry(name: name, mode: mode, size: 0, date: TestSupport.date)
                            return [entry.filename, entry.directory]
                        }
                        switch (actual, expected) {
                        case (.success(let actual), .success(let expected)):
                            XCTAssertEqual(actual, expected, name)
                            accepted += 1
                        case (.failure(let actual), .failure(let expected)):
                            XCTAssertEqual(actual as? WriterError, expected as? WriterError, name)
                            refused += 1
                        default: XCTFail("\(name): \(actual) != \(expected)")
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(accepted, 1_000)
        XCTAssertGreaterThan(refused, 1_000)
    }

    private func archive(_ label: String) throws -> URL {
        let url = try TestSupport.directory(label).appendingPathComponent("archive.lzh")
        let writer = try ArchiveWriter.create(url: url, format: .lha)
        for item in Self.items {
            if item.isDirectory { try writer.addDirectory(item.name) }
            else { try writer.add(data: item.data, as: item.name, modificationDate: TestSupport.date) }
        }
        try writer.finish()
        return url
    }

    /// 書庫の raw header・KaitoKit が読む path・本文を照合し、member を返す。
    @discardableResult
    private func check(_ url: URL, _ items: [Item], contents: [Data]? = nil,
                       file: StaticString = #filePath, line: UInt = #line) throws -> [LHABytes.Member] {
        func hex(_ bytes: Data?) -> String { (bytes ?? Data()).map { String(format: "%02X", $0) }.joined(separator: " ") }
        let members = try LHABytes(Data(contentsOf: url)).members
        XCTAssertEqual(members.map { hex($0.extensions[1]) }, items.map(\.filename), "0x01", file: file, line: line)
        XCTAssertEqual(members.map { hex($0.extensions[2]) }, items.map(\.directory), "0x02", file: file, line: line)
        // LHA は文字コードを宣言しない。推定に頼らずに読む。
        let reader = try ArchiveReader.open(url: url, options: ReaderOptions(encodingPolicy: .fixed(.shiftJIS)))
        XCTAssertEqual(reader.entries.map(\.pathComponents), items.map(\.components), file: file, line: line)
        XCTAssertEqual(reader.entries.map { $0.kind == .directory }, items.map(\.isDirectory), file: file, line: line)
        XCTAssertEqual(try reader.entries.map { try reader.read($0) }, contents ?? items.map(\.data), file: file, line: line)
        return members
    }

    /// LHARecords の名前の符号化と同じ条件。往復しない名前は nil。
    private static func encoded(_ name: String) -> Data? {
        guard let bytes = name.data(using: .shiftJIS, allowLossyConversion: false),
              String(data: bytes, encoding: .shiftJIS) == name, !bytes.contains(0xFF) else { return nil }
        return bytes
    }

    /// 以前の LHARecords.Entry の分け方の写し。製品を変えてもここは変えない。
    private static func splitByCharacter(_ name: String, isDirectory: Bool) throws -> [Data] {
        func bytes(_ component: Substring) throws -> Data {
            guard let bytes = encoded(String(component)) else { throw WriterError.invalidPath(String(component)) }
            return bytes
        }
        let components = name.split(separator: "/")
        let filename = isDirectory ? Data() : try bytes(components.last ?? "")
        return [filename, try (isDirectory ? components[...] : components.dropLast()).reduce(into: Data()) { $0 += try bytes($1) + [0xFF] }]
    }
}
