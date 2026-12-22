import CryptoKit
import Darwin
import Foundation
import KaitoKit
import Synchronization
import XCTest
@_spi(Testing) @testable import GyoshukuKit

/// ZIP の追加・検証・commit で省く作業（header の直列化、extra の複製、Calendar の生成）が、省かない計算と同じ値になることを確かめる。
/// 期待値は直列化した byte、`LegacyZipRebuild` の extra の走査、その場で作った Calendar から取る。
final class ZipRecordLengthTests: XCTestCase {
    // MARK: 計測（opt-in）

    // n 件の書庫を開き、同じ数の小さい項目を追加して commit する。append は旧 CD を運ぶだけ、mixed は先頭を消して全 record を詰め直す。
    // 比べる二つの build が同じ byte を書いたことを確かめられるように、出力の SHA-256 も並べる（計測の外で取る）。
    func testAppendScaleProbe() throws {
        let count = try OptInGate.count("GYOSHUKU_ZIP_APPEND_ENTRIES", minimum: 2)
        let directory = try TestSupport.directory("zip-append-scale-\(count)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let options = WriterOptions(compressionMethod: .stored)
        let source = try ZipEditTestSupport.fixture(directory, count: count, payloadSize: 1, options: options)
        let names = (0..<count).map { String(format: "added-%06d.txt", $0) }, body = Data([2])
        let output = directory.appendingPathComponent("out.zip")
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        ScaleProbe.report(tag: "ZIP-APPEND", columns: ["case", "round", "entries", "open_ms", "add_ms", "commit_ms", "sha256"])
        for round in 0..<3 {
            for (name, strategy) in [("append", ArchiveUpdater.CommitStrategy.appendOnly), ("mixed", .rebuildThenAppend)] {
                let start = now()
                let updater = try ArchiveUpdater.open(url: source, output: output, options: options)
                let opened = now()
                if strategy != .appendOnly { try updater.remove(entriesAt: [0]) }
                for name in names { try updater.add(data: body, as: name, modificationDate: TestSupport.date) }
                let added = now()
                try updater.commit()
                let end = now()
                XCTAssertEqual(updater.lastCommitStrategy, strategy, name)
                let digest = SHA256.hash(data: try Data(contentsOf: output, options: .mappedIfSafe))
                ScaleProbe.report(tag: "ZIP-APPEND", columns: [name, "\(round)", "\(count)"]
                    + [opened - start, added - opened, end - added].map { String(format: "%.3f", $0 * 1000) }
                    + [digest.map { String(format: "%02x", $0) }.joined()])
                try FileManager.default.removeItem(at: output)
            }
        }
    }

    // MARK: central header

    private static let boundarySizes: [UInt64] = [0, 19, 20, ZipRecords.limit - 1, ZipRecords.limit, ZipRecords.limit + 1]
    private static let boundaryOffsets: [UInt64] = [0, 17, ZipRecords.limit - 1, ZipRecords.limit, ZipRecords.limit + 1]

    /// 方式・暗号化・所有者・ZIP64 の余白の全組合せ。サイズと offset は呼出側が入れる。
    private static func shapes(names: [String]) -> [ZipRecords.Entry] {
        var result: [ZipRecords.Entry] = []
        for name in names {
            for method: CompressionMethod in [.stored, .deflate, .bzip2, .lzma, .xz, .zstd, .ppmd] {
                for encryption: ZipEncryption? in [nil, .aes256, .zipCrypto] {
                    for owners: (UInt32, UInt32)? in [nil, (501, 20)] {
                        for reserved in [false, true] {
                            var entry = ZipRecords.Entry(name: Data(name.utf8), method: method, mtime: 1_700_000_001, atime: 1_700_000_003,
                                dosTime: 0xB1AA, dosDate: 0x576E, mode: name.hasSuffix("/") ? 0o040755 : 0o100644, owners: owners, offset: 0, size: 0)
                            entry.crc = 0x12345678
                            entry.reservedZIP64 = reserved
                            entry.encryption = encryption
                            result.append(entry)
                        }
                    }
                }
            }
        }
        return result
    }

    // planCentral は追加した entry の central を元の offset で書き、組み直して新しい offset を入れる。新しい offset で直接書くのと
    // 違うのは一箇所だけ: 元の offset だけが ZIP64 を要求していた entry は、4 GiB 未満へ移っても抽出要求 version 4.5 を保つ。
    // 旧 CD が 4 GiB 以降にある書庫から大きい項目を消して追加すると起きるので、直接書く形へ置き換えられない。
    func testMovedAppendedCentralDiffersFromDirectSerialisationOnlyInZIP64Version() throws {
        var kept = 0
        for shape in Self.shapes(names: ["", "名前.txt"]) where !shape.reservedZIP64 {
            for size in Self.boundarySizes {
                for compressed in Self.boundarySizes {
                    for original in Self.boundaryOffsets {
                        var entry = shape
                        entry.size = size
                        entry.compressedSize = compressed
                        entry.offset = original
                        let header = try ZipRebuild.CentralHeader(bytes: entry.central())
                        for offset in Self.boundaryOffsets {
                            let moved = try header.rebuilt(offset: offset, size: size, compressedSize: compressed, name: nil)
                            entry.offset = offset
                            var direct = entry.central()
                            if original >= ZipRecords.limit, offset < ZipRecords.limit, !entry.needsSize64, entry.version < 45 {
                                XCTAssertEqual(moved.le16(6), 45)
                                XCTAssertEqual(direct.le16(6), 20)
                                direct.leSet(UInt16(45), at: 6)
                                kept += 1
                            }
                            guard moved == direct else {
                                return XCTFail("\(entry.method) size=\(size) compressed=\(compressed) offset=\(original)->\(offset)")
                            }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(kept, 0)
    }

    // commit の前に数える仕事量（旧 CD + 追加分の CD + EOCD）が、実際に書いた長さと一致する。
    // 旧 entry は data descriptor・ZIP64・Unicode 名・entry comment・書庫 comment を持つものを含む。
    func testAppendOnlyTotalMatchesWrittenDirectory() throws {
        let directory = try TestSupport.directory("zip-append-total")
        defer { try? FileManager.default.removeItem(at: directory) }
        for variant in ["plain", "padding", "marker", "sentinel", "unicode"] {
            let source = try ZipP1Corpus.crafted(directory, variant: variant)
            for (index, options) in [WriterOptions(compressionMethod: .stored), WriterOptions(password: "pass"),
                                     WriterOptions(password: "pass", zipEncryption: .zipCrypto)].enumerated() {
                let label = "\(variant)-\(index)", output = directory.appendingPathComponent(label + ".zip")
                let updater = try ArchiveUpdater.open(url: source, output: output, options: options)
                try updater.add(data: Data(), as: "empty", modificationDate: TestSupport.date)
                try updater.add(data: Data([1]), as: "追加した名前.txt", modificationDate: TestSupport.date)
                try updater.add(data: Data(repeating: 7, count: 4_096), as: "added.bin", modificationDate: TestSupport.date)
                try updater.addDirectory("added/", modificationDate: TestSupport.date, ownerIDs: .init(user: 501, group: 20))
                var progress: [ArchiveUpdater.CommitProgress] = []
                try updater.commit { progress.append($0) }
                XCTAssertEqual(updater.lastCommitStrategy, .appendOnly, label)
                let written = try ArchiveFileSource(url: output), layout = try ZipUpdateLayout(source: written)
                XCTAssertEqual(layout.count, 9, label)
                XCTAssertEqual(progress.last?.completedBytes, written.length - layout.centralOffset, label)
                XCTAssertTrue(progress.allSatisfy { $0.totalBytes == written.length - layout.centralOffset }, label)
            }
        }
    }

    // 計算した長さは直列化と並ぶ二つ目の定義なので、writer が作り得る形の全てで byte 数と照合する。
    // data descriptor と comment は ZipRecords.Entry では表せず、writer も書かない。それらを持つ旧 entry は上の試験が扱う。
    func testComputedLengthsMatchSerialisedHeaders() {
        let longest = String(repeating: "あ", count: 21_845)
        XCTAssertEqual(longest.utf8.count, Int(UInt16.max))
        for shape in Self.shapes(names: ["", "x", "folder/", "名前.txt", longest]) where shape.name.count < 100 || shape.method == .stored {
            for size in Self.boundarySizes {
                for compressed in Self.boundarySizes {
                    for offset in Self.boundaryOffsets {
                        var entry = shape
                        entry.size = size
                        entry.compressedSize = compressed
                        entry.offset = offset
                        guard entry.localHeaderLength == entry.local().count, entry.centralLength == entry.central().count else {
                            return XCTFail("\(entry.method) \(String(describing: entry.encryption)) name=\(entry.name.count) reserved=\(entry.reservedZIP64) "
                                + "size=\(size) compressed=\(compressed) offset=\(offset): local \(entry.localHeaderLength)/\(entry.local().count), "
                                + "central \(entry.centralLength)/\(entry.central().count)")
                        }
                    }
                }
            }
        }
    }

    // MARK: extra field の走査

    private struct CentralRecord {
        var fixed: Data, name: Data, extra: Data, comment = Data()

        var bytes: Data {
            var result = fixed
            result.leSet(UInt16(name.count), at: 28)
            result.leSet(UInt16(extra.count), at: 30)
            result.leSet(UInt16(comment.count), at: 32)
            return result + name + extra + comment
        }
    }

    /// `length` を渡すと、本体より長い（短い）長さを宣言した壊れた field になる。
    private static func field(_ id: UInt16, _ body: Data = Data(), length: Int? = nil) -> Data {
        var result = Data()
        result.le(id)
        result.le(UInt16(length ?? body.count))
        return result + body
    }

    private static func offsets(_ values: UInt64...) -> Data {
        values.reduce(into: Data()) { $0.le($1) }
    }

    // reader は正しい書庫のまま、照合する CD の byte だけを作り替える。どの検査が先に、どの文面で断るかを固定する。
    func testValidateFindsZIP64ExtraInPlaceAndKeepsErrorOrder() throws {
        let directory = try TestSupport.directory("zip-validate-extra")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try ZipEditTestSupport.fixture(directory)
        let source = try ArchiveFileSource(url: url), layout = try ZipUpdateLayout(source: source)
        let reader = try ArchiveReader.open(source: source, options: ArchiveUpdater.readerOptions)
        let original = try ZipCentralDirectory.validate(source: source, reader: reader,
            centralOffset: layout.centralOffset, centralSize: layout.centralSize)
        let records = try original.records.map { record in
            let header = try ZipRebuild.CentralHeader(bytes: original.bytes, range: record.centralRange)
            return CentralRecord(fixed: header.fixed, name: header.name, extra: header.extra, comment: header.comment)
        }
        let locals = try source.bytes(at: 0, count: Int(layout.centralOffset))
        // middle.txt の local header の位置。
        let offset = original.records[1].layout.recordRange.lowerBound
        let timestamp = records[1].extra, wide = Self.field(1, Self.offsets(offset))
        let missing = "CD の ZIP64 local-header offset がありません"
        let mismatch = "CD の ZIP64 extra の解釈が KaitoKit と一致しません: middle.txt"
        let moved = "CD の local-header offset と KaitoKit が一致しません: middle.txt"

        func check(_ label: String, _ expected: String?, dropping: Int = 0, truncating: Int = 0, line: UInt = #line, _ edit: (inout [CentralRecord]) -> Void) throws {
            var edited = records
            edit(&edited)
            let central = Data(edited.reduce(into: Data()) { $0.append($1.bytes) }.dropLast(truncating))
            let body = Data(locals.dropLast(dropping))
            let file = directory.appendingPathComponent("edited.zip")
            try (body + central).write(to: file)
            func validate() throws -> ZipValidatedDirectory {
                try ZipCentralDirectory.validate(source: ArchiveFileSource(url: file), reader: reader,
                    centralOffset: UInt64(body.count), centralSize: UInt64(central.count))
            }
            if let expected {
                XCTAssertThrowsError(try validate(), label, line: line) {
                    XCTAssertEqual($0 as? UpdaterError, .invalidArchive(expected), label, line: line)
                }
            } else {
                let result = try validate()
                XCTAssertEqual(result.bytes, central, label, line: line)
                XCTAssertEqual(result.records.map(\.canonical), Array(repeating: true, count: 5), label, line: line)
                XCTAssertEqual(result.records.last?.centralRange.upperBound, central.count, label, line: line)
            }
        }
        func sentinel(_ record: inout CentralRecord, _ extra: Data) {
            record.fixed.leSet(UInt32.max, at: 42)
            record.extra = extra
        }

        try check("untouched", nil) { _ in }
        // offset の sentinel: 最初の ZIP64 field だけを見て、短ければ後ろの field を探さない。
        try check("sentinel without field", missing) { sentinel(&$0[1], timestamp) }
        try check("sentinel, empty extra", missing) { sentinel(&$0[1], Data()) }
        try check("sentinel, short first field", missing) { sentinel(&$0[1], Self.field(1, Data(count: 4)) + wide) }
        try check("sentinel, field after overrun", missing) { sentinel(&$0[1], Self.field(0x1234, Data(count: 2), length: 60) + wide) }
        try check("sentinel, overrunning field", missing) { sentinel(&$0[1], Self.field(1, Self.offsets(offset), length: 9)) }
        try check("sentinel, wrong offset", moved) { sentinel(&$0[1], Self.field(1, Self.offsets(offset + 1))) }
        try check("sentinel, field after timestamp", mismatch) { sentinel(&$0[1], timestamp + wide) }
        try check("sentinel, field before malformed tail", mismatch) { sentinel(&$0[1], wide + Self.field(0x1234, length: 1)) }
        try check("size and offset sentinels", mismatch) {
            sentinel(&$0[1], Self.field(1, Self.offsets(96, offset)))
            $0[1].fixed.leSet(UInt32.max, at: 24)
        }
        try check("size sentinel without offset in the field", missing) {
            sentinel(&$0[1], wide)
            $0[1].fixed.leSet(UInt32.max, at: 24)
        }
        // offset の照合は ZIP64 extra の照合より先。
        try check("extra without sentinel", mismatch) { $0[1].extra = timestamp + Self.field(1) }
        try check("wrong offset and extra", moved) {
            $0[1].extra = wide
            $0[1].fixed.leSet(UInt32(offset + 1), at: 42)
        }
        // 走査は extra の範囲の中だけで行う。壊れた field の後ろ、別の field の本体、隣の名前と comment は数えない。
        try check("field after overrun", nil) { $0[1].extra = Self.field(0x1234, Data(count: 2), length: 60) + wide }
        try check("overrunning field", nil) { $0[1].extra = Self.field(1, Data(count: 8), length: 9) }
        try check("field inside another body", nil) { $0[1].extra = Self.field(0x1234, wide) }
        for count in 1...3 { try check("\(count) trailing bytes", nil) { $0[1].extra = timestamp + wide.prefix(count) } }
        try check("neighbouring name and comment", nil) {
            $0[1].name = wide
            $0[1].extra = Data()
            $0[1].comment = wide
        }
        try check("field split by the comment", nil) {
            $0[1].extra = Data(wide.prefix(4))
            $0[1].comment = Data(wide.dropFirst(4))
        }
        // record の構造の検査。
        try check("signature", "CD record の signature がありません") { $0[1].fixed.leSet(UInt32(0), at: 0) }
        try check("missing record", "CD record が途中で終わっています") { $0.removeLast() }
        try check("extra record", "CD の walk 終端と宣言されたサイズが一致しません") { $0.append($0[0]) }
        try check("truncated fixed part", "CD record が途中で終わっています", truncating: records[4].bytes.count - 45) { _ in }
        try check("truncated variable part", "CD record の可変長領域が範囲外です", truncating: 1) { _ in }
        try check("overlapping directory", "CD の開始位置が local record の終端より前です: folder/file.txt", dropping: 1) { _ in }
    }

    // 期待値は c0df9fb の走査を extra だけの複製に掛けたもの。複製しない走査は、前後に ZIP64 field に見える byte を置いた data の中で行う。
    func testExtraWalkInPlaceMatchesCopiedExtra() {
        func check(_ extra: Data, _ label: @autoclosure () -> String, line: UInt = #line) {
            let expected = LegacyZipRebuild.extraFields(extra)
            let fields = ZipRebuild.extraFields(extra)
            XCTAssertEqual(fields.map(\.id), expected.map(\.id), label(), line: line)
            XCTAssertEqual(fields.map(\.range), expected.map(\.range), label(), line: line)
            let neighbour = Self.field(1, Self.offsets(1, 2, 3))
            let data = neighbour + extra + neighbour
            // 先頭が 0 でない slice でも、range は data の index で受け取る。
            for bytes in [data, data.dropFirst(5)] {
                let range = neighbour.count..<(neighbour.count + extra.count)
                for id: UInt16 in [0x0001, 0x5455, 0x9901, 0xFFFF] {
                    let first = expected.first { $0.id == id }.map { ($0.range.lowerBound + range.lowerBound)..<($0.range.upperBound + range.lowerBound) }
                    XCTAssertEqual(ZipRebuild.firstExtra(id: id, in: bytes, range: range), first, label(), line: line)
                    XCTAssertEqual(ZipRebuild.containsExtra(id: id, in: bytes, range: range), first != nil, label(), line: line)
                }
            }
        }
        let wide = Self.field(1, Self.offsets(7, 8)), timestamp = Self.field(0x5455, Data([1, 2, 3, 4, 5]))
        let formed = timestamp + wide + Self.field(0x9901, Data(count: 7)) + wide + Self.field(0xFFFF)
        for count in 0...formed.count { check(Data(formed.prefix(count)), "prefix \(count)") }
        for count in 0..<4 { check(timestamp + Data(repeating: 1, count: count), "\(count) trailing bytes") }
        check(Self.field(1, length: 1), "overrun by one")
        check(Self.field(1, length: 65_535) + wide, "maximum length")
        check(Self.field(0x9901, Data(count: 3), length: 4) + wide, "overrun into the next field")
        check(wide + Self.field(0x9901, length: 30), "match before a malformed tail")

        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func random(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33) % bound
        }
        for round in 0..<5_000 {
            var extra = Data()
            for _ in 0..<random(5) {
                let body = Data((0..<random(12)).map { _ in UInt8(random(4)) })
                let id: UInt16 = [0x0001, 0x5455, 0x9901, 0xFFFF, 0x0100, 0x0000][random(6)]
                extra += Self.field(id, body, length: random(8) == 0 ? random(40) : nil)
            }
            if random(4) == 0 { extra = Data(extra.prefix(random(extra.count + 1))) }
            check(extra, "round \(round): \(Array(extra))")
        }
    }

    // MARK: DOS 日時

    private static let zones = ["Europe/London", "Asia/Tokyo", "America/New_York", "Australia/Lord_Howe", "Asia/Kolkata"]

    /// 1980 年と 2107 年の境界、夏時間の切替の前後、奇数秒と小数秒。
    private static let dates: [Date] = {
        let boundaries: [Double] = [0, 315_532_800, 4_354_819_200, 5_000_000_000, -1, 951_782_399,
                                    1_678_604_400, 1_699_164_000, 1_696_087_800, 1_680_361_200, 1_700_000_001]
        return boundaries.flatMap { base in [-86_400, -3_600, -1_800, -1, -0.5, 0, 0.5, 1, 1_800, 3_600, 86_400].map { Date(timeIntervalSince1970: base + $0) } }
    }()

    /// 呼出しごとに Calendar を作る参照実装。
    private static func reference(_ date: Date, _ zone: TimeZone) -> [UInt16] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard parts.year! >= 1980 else { return [0, 0x21] }
        guard parts.year! <= 2107 else { return [0xBF7D, 0xFF9F] }
        return [UInt16(parts.hour! * 2_048 + parts.minute! * 32 + parts.second! / 2),
                UInt16((parts.year! - 1980) * 512 + parts.month! * 32 + parts.day!)]
    }

    private static func values(_ dos: (time: UInt16, date: UInt16)) -> [UInt16] { [dos.time, dos.date] }

    /// process の時間帯を順に切り替えて `body` を呼び、終わりに元へ戻す。
    private func withProcessTimeZones(_ names: [String], _ body: (String) throws -> Void) rethrows {
        let previous = getenv("TZ").map { String(cString: $0) }
        defer {
            if let previous { setenv("TZ", previous, 1) } else { unsetenv("TZ") }
            NSTimeZone.resetSystemTimeZone()
        }
        for name in names {
            setenv("TZ", name, 1)
            NSTimeZone.resetSystemTimeZone()
            XCTAssertEqual(TimeZone.current.identifier, name)
            try body(name)
        }
    }

    func testDOSDateFollowsTimeZoneChangesInOneProcess() throws {
        // 参照実装によらない値。2023-11-14 22:13:21 UTC。
        let known: [String: [UInt16]] = ["Europe/London": [22 << 11 | 13 << 5 | 10, 43 << 9 | 11 << 5 | 14],
                                         "Asia/Tokyo": [7 << 11 | 13 << 5 | 10, 43 << 9 | 11 << 5 | 15],
                                         "America/New_York": [17 << 11 | 13 << 5 | 10, 43 << 9 | 11 << 5 | 14],
                                         "Australia/Lord_Howe": [9 << 11 | 13 << 5 | 10, 43 << 9 | 11 << 5 | 15],
                                         "Asia/Kolkata": [3 << 11 | 43 << 5 | 10, 43 << 9 | 11 << 5 | 15]]
        let zones = try Self.zones.map { try XCTUnwrap(TimeZone(identifier: $0)) }
        // 同じ時間帯へ戻る切替も含める。
        try withProcessTimeZones(["Asia/Tokyo", "America/New_York", "Australia/Lord_Howe", "Asia/Tokyo", "Europe/London"]) { name in
            XCTAssertEqual(Self.values(ZipRecords.dosDate(TestSupport.date)), try XCTUnwrap(known[name]), name)
            for (index, date) in Self.dates.enumerated() {
                // 明示した別の時間帯の呼出しを挟んでも、既定の引数は今の時間帯に従う。
                let zone = zones[index % zones.count]
                XCTAssertEqual(Self.values(ZipRecords.dosDate(date)), Self.reference(date, .current), "\(name) \(date)")
                XCTAssertEqual(Self.values(ZipRecords.dosDate(date, timeZone: zone)), Self.reference(date, zone), "\(zone) \(date)")
                XCTAssertEqual(Self.values(ZipRecords.dosDate(date, timeZone: .autoupdatingCurrent)), Self.reference(date, .current), "\(name) \(date)")
            }
        }
        // 自動更新の時間帯は切替の前後で同じ値と見なされるので、間に他の時間帯を挟まずに確かめる。
        try withProcessTimeZones(["Asia/Tokyo", "America/New_York", "Europe/London"]) { name in
            XCTAssertEqual(Self.values(ZipRecords.dosDate(TestSupport.date, timeZone: .autoupdatingCurrent)), try XCTUnwrap(known[name]), name)
        }
        for (zone, name) in zip(zones, Self.zones) {
            XCTAssertEqual(Self.values(ZipRecords.dosDate(TestSupport.date, timeZone: zone)), known[name], name)
            for date in Self.dates {
                XCTAssertEqual(Self.values(ZipRecords.dosDate(date, timeZone: zone)), Self.reference(date, zone), "\(name) \(date)")
            }
        }
    }

    func testConcurrentDOSDatesUseTheirOwnTimeZone() throws {
        let zones = try Self.zones.map { try XCTUnwrap(TimeZone(identifier: $0)) }
        let expected = zones.map { zone in Self.dates.map { Self.reference($0, zone) } }
        let failures = Mutex<[String]>([])
        DispatchQueue.concurrentPerform(iterations: 256) { iteration in
            for step in 0..<Self.dates.count {
                let zone = (iteration + step) % zones.count, date = (iteration * 7 + step) % Self.dates.count
                let actual = Self.values(ZipRecords.dosDate(Self.dates[date], timeZone: zones[zone]))
                if actual != expected[zone][date] { failures.withLock { $0.append("\(zones[zone]) \(Self.dates[date]): \(actual)") } }
            }
        }
        XCTAssertEqual(failures.withLock { $0 }, [])
    }

    // 一つの writer / updater の途中で時間帯が変わっても、各項目は追加した時の時間帯で書く。
    func testEntriesOfOneWriterFollowTheTimeZoneAtAddition() throws {
        let directory = try TestSupport.directory("zip-dos-zone-change")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("archive.zip"), zones = ["Asia/Tokyo", "America/New_York", "Asia/Tokyo"]
        let writer = try ArchiveWriter.create(url: url, options: .init(compressionMethod: .stored))
        try withProcessTimeZones(zones) { _ in try writer.add(data: Data([1]), as: "new-\(UUID().uuidString)", modificationDate: TestSupport.date) }
        try writer.finish()
        let updater = try ArchiveUpdater.open(url: url, options: .init(compressionMethod: .stored))
        try withProcessTimeZones(zones) { _ in try updater.add(data: Data([1]), as: "added-\(UUID().uuidString)", modificationDate: TestSupport.date) }
        try updater.commit()
        let bytes = ZipBytes(data: try Data(contentsOf: url))
        var cursor = bytes.central
        for name in zones + zones {
            let zone = try XCTUnwrap(TimeZone(identifier: name))
            XCTAssertEqual([bytes.u16(cursor + 12), bytes.u16(cursor + 14)], Self.reference(TestSupport.date, zone), name)
            cursor += 46 + Int(bytes.u16(cursor + 28)) + Int(bytes.u16(cursor + 30)) + Int(bytes.u16(cursor + 32))
        }
        XCTAssertEqual(cursor, bytes.end)
    }
}
