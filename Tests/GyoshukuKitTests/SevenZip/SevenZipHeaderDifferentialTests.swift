import Foundation
import CryptoKit
import Synchronization
import XCTest
@_spi(SevenZipEditLayout) import KaitoKit
@_spi(Testing) @testable import GyoshukuKit

/// 非 solid の writer が使う `SevenZipRecords.header` と、solid / filter の writer と updater が使う
/// `SevenZipEditPlan.assemble` + `SevenZipHeaderSerializer.header` を同じ項目で比べる特性試験。
/// 二つの serializer は意図して別に保つので、差を直さず、どの欄が違うかだけを固定する。
/// - 項目が無い書庫は `01 00` と `01 05 00 00 00`。
/// - 本文の無い項目が directory だけなら、records は全 bit 0 の kEmptyFile (0x0F) を置き、model は省く。
/// - records は anti item を表せない。model だけが kAnti (0x10) を置く。
/// - 16 MiB の上限は model だけにある（SevenZipEditPlanTests）。
final class SevenZipHeaderDifferentialTests: XCTestCase {
    private typealias Entry = SevenZipRecords.Entry

    private struct Generator {
        var source = TestCorpus.XorShift64(state: 0x7A5E_21D0_93C4_B86F)

        mutating func below(_ limit: Int) -> Int { Int((source.next() >> 16) % UInt64(limit)) }
        mutating func bytes(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8(truncatingIfNeeded: source.next() >> 24) }) }
        /// 可変長の number の全ての幅を通るように、先に bit 数を選ぶ。
        mutating func size(bits: Int) -> UInt64 { (source.next() >> (64 - UInt64(1 + below(bits)))) | 1 }

        /// writer が置く形の項目。`kinds` は directory・空 file・本文のある file のうち、この書庫に現れるもの。
        mutating func entries(kinds: [Int], encryption: Int) -> [Entry] {
            let methods: [SevenZipCompressionMethod] = [.lzma2, .lzma, .deflate, .bzip2, .ppmd, .copy]
            return (0..<below(40)).map { index in
                let kind = kinds[below(kinds.count)]
                let name = ["file-", "日本語-", "e\u{301}/", "😀 "][below(4)] + "\(index)"
                var entry = Entry(name: name, mode: kind == 0 ? 0o40755 : [0o100644, 0o100755, 0o120755][below(3)],
                                  size: kind == 2 ? size(bits: 48) : 0, mtime: source.next())
                guard kind == 2 else { return entry }
                entry.method = methods[below(methods.count)]
                entry.properties = UInt8(below(41))
                entry.lzmaProperties = bytes(5); entry.ppmdProperties = bytes(5)
                entry.crc = UInt32(truncatingIfNeeded: source.next())
                entry.compressedSize = size(bits: 48)
                entry.packedSize = entry.compressedSize
                if encryption == 2 || (encryption == 1 && below(2) == 0) {
                    entry.aesProperties = Data([0x53, 0x0F]) + bytes(16)
                    entry.packedSize = (entry.compressedSize + 15) / 16 * 16
                }
                return entry
            }
        }
    }

    private func model(_ entries: [Entry]) throws -> SevenZipEditModel {
        var position: UInt64 = 32
        let additions = entries.map { entry in
            defer { position += entry.packedSize }
            return SevenZipWriter.AppendedEntry(record: entry, packRange: position..<(position + entry.packedSize))
        }
        return try SevenZipEditPlan.make(model: .init(), filesByFolder: [], names: [], removed: [], renamed: [:],
            additions: entries.count, reencrypt: false, currentPassword: nil, headerPassword: nil, options: WriterOptions())
            .assemble(original: .init(), filesByFolder: [], replacements: [:], additions: additions).model
    }

    private struct FileProperties {
        var order: [UInt8] = []
        var values: [UInt8: Data] = [:]

        func differs(from other: Self) -> Set<UInt8> {
            Set(values.keys).union(other.values.keys).filter { values[$0] != other.values[$0] }
        }
    }

    /// StreamsInfo までは byte が同じことを確かめ、FilesInfo を property ごとに分ける。
    private func properties(_ header: Data, model: SevenZipEditModel) throws -> FileProperties {
        var prefix = Data([1])
        if !model.folders.isEmpty { prefix.append(4); SevenZipHeaderSerializer.streams(model, to: &prefix) }
        prefix.append(5)
        prefix.append(SevenZipRecords.number(UInt64(model.files.count)))
        XCTAssertEqual(header.prefix(prefix.count), prefix)
        let bytes = Array(header.dropFirst(prefix.count))
        var offset = 0, result = FileProperties()
        while let id = bytes.dropFirst(offset).first, id != 0 {
            let first = try XCTUnwrap(bytes.dropFirst(offset + 1).first)
            let extra = (~first).leadingZeroBitCount
            offset += 2
            var count = extra < 8 ? Int(first & (0x7F >> UInt8(extra))) << (8 * extra) : 0
            for index in 0..<extra { count |= Int(bytes[offset + index]) << (8 * index) }
            offset += extra
            result.order.append(id)
            XCTAssertNil(result.values.updateValue(Data(bytes[offset..<(offset + count)]), forKey: id))
            offset += count
        }
        XCTAssertEqual(Array(bytes.dropFirst(offset)), [0, 0])
        return result
    }

    private static let shapes = [[0, 1, 2], [0, 1, 2, 2, 2], [0, 2], [1, 2], [2], [0], [1], [0, 1]]

    func testWriterShapesDifferOnlyInTheAllZeroEmptyFileProperty() throws {
        var generator = Generator()
        var identical = 0, omitted = 0, empty = 0
        for iteration in 0..<600 {
            let entries = generator.entries(kinds: Self.shapes[iteration % Self.shapes.count], encryption: iteration % 3)
            let model = try model(entries)
            let records = try SevenZipRecords.header(entries), edited = try SevenZipHeaderSerializer.header(model)
            if entries.isEmpty {
                XCTAssertEqual(records, Data([1, 0]))
                XCTAssertEqual(edited, Data([1, 5, 0, 0, 0]))
                empty += 1
                continue
            }
            let left = try properties(records, model: model), right = try properties(edited, model: model)
            let streamless = entries.filter { $0.size == 0 }
            if !streamless.isEmpty, streamless.allSatisfy(\.isDirectory) {
                XCTAssertEqual(left.differs(from: right), [0x0F], "\(iteration)")
                XCTAssertEqual(left.values[0x0F], Data(count: (streamless.count + 7) / 8))
                XCTAssertNil(right.values[0x0F])
                XCTAssertEqual(left.order.filter { $0 != 0x0F }, right.order)
                omitted += 1
            } else {
                XCTAssertEqual(left.differs(from: right), [], "\(iteration)")
                XCTAssertEqual(records, edited, "\(iteration)")
                identical += 1
            }
        }
        for count in [identical, omitted, empty] { XCTAssertGreaterThan(count, 0) }
        TestSupport.report("7Z-HEADER-DIFF identical=\(identical) emptyFileOmitted=\(omitted) emptyArchive=\(empty)")
    }

    func testAntiItemsAddOnlyTheAntiProperty() throws {
        var generator = Generator()
        var checked = 0
        for iteration in 0..<200 {
            let entries = generator.entries(kinds: Self.shapes[iteration % Self.shapes.count], encryption: iteration % 3)
            let streamless = entries.indices.filter { entries[$0].size == 0 }
            guard !streamless.isEmpty else { continue }
            var model = try model(entries)
            for index in streamless { model.files[index].isAnti = generator.below(3) == 0 }
            model.files[streamless[generator.below(streamless.count)]].isAnti = true
            let left = try properties(SevenZipRecords.header(entries), model: model)
            let right = try properties(SevenZipHeaderSerializer.header(model), model: model)
            let directoriesOnly = streamless.allSatisfy { entries[$0].isDirectory }
            XCTAssertEqual(left.differs(from: right), directoriesOnly ? [0x0F, 0x10] : [0x10], "\(iteration)")
            XCTAssertEqual(right.values[0x10], SevenZipHeaderSerializer.bits(streamless.map { model.files[$0].isAnti }))
            checked += 1
        }
        XCTAssertGreaterThan(checked, 0)
    }

    /// 省いた kEmptyFile は、読む側から見た書庫を変えない。
    func testBothDirectoryOnlyHeadersReadAsTheSameEntries() throws {
        let root = try TestSupport.directory("7z-header-differential")
        let entries = try (0..<9).map {
            Entry(name: "dir-\($0)", mode: 0o40755, size: 0, mtime: try SevenZipRecords.timestamp(TestSupport.date))
        }
        let headers = [try SevenZipRecords.header(entries), try SevenZipHeaderSerializer.header(model(entries))]
        XCTAssertNotEqual(headers[0], headers[1])
        let files = try headers.enumerated().map { index, header in
            let url = root.appendingPathComponent("\(index).7z")
            try (SevenZipRecords.signature(packedSize: 0, header: header) + header).write(to: url)
            let reader = try SevenZipEditSupport.reader(url, password: nil)
            XCTAssertEqual(reader.entries.map(\.kind), Array(repeating: .directory, count: 9))
            return try XCTUnwrap(SevenZipEditModel.read(reader)).files
        }
        XCTAssertEqual(files[0], files[1])
    }

    func testAESEncodedHeadersAreIdentical() {
        var generator = Generator()
        let widths = (0..<9).flatMap { [UInt64(1) << (7 * UInt64($0)) - 1, UInt64(1) << (7 * UInt64($0))] }
        for iteration in 0..<400 {
            func value() -> UInt64 { iteration < widths.count ? widths[iteration] : generator.size(bits: 62) }
            let offset = value(), packed = value(), plain = value()
            let crc = UInt32(truncatingIfNeeded: generator.source.next()), properties = Data([0x53, 0x0F]) + generator.bytes(16)
            let folder = SevenZipEditModel.Folder(coders: [.aes(properties: Array(properties))], bindPairs: [], packedInputs: [0],
                unpackSizes: [plain], finalOutput: 0, crc32: crc, packIndices: 0..<1, substreamIndices: 0..<1)
            XCTAssertEqual(SevenZipRecords.encodedHeader(packOffset: offset, packedSize: packed, unpackedSize: plain, crc: crc, properties: properties),
                           SevenZipHeaderSerializer.encodedHeader(folder: folder, packOffset: offset, length: packed))
        }
    }

    /// 256 KiB ごとに書いても、一度に暗号化した場合と同じ pack と EncodedHeader になる。IV は一回だけ引く。
    func testWrapDoesNotDependOnTheWriteBoundaries() throws {
        let key = Data(repeating: 7, count: 32), iv = Data((0..<16).map { UInt8($0) })
        for count in [1, 2, 15, 16, 17, IOChunk.size - 1, IOChunk.size, IOChunk.size + 1, 2 * IOChunk.size + 5] {
            let plain = Data(repeating: 0xEE, count: 3) + TestCorpus.random(count)
            // 先頭が 0 でない slice も受け取る。
            let slice = plain.dropFirst(3)
            let draws = Mutex(0)
            try SevenZipAESEncryptor.$testingIV.withValue({ draws.withLock { $0 += 1 }; return iv }) {
                let whole = try SevenZipAESEncryptor(key: key)
                let expected = try whole.encrypt(slice) + whole.finish()
                let folder = SevenZipEditModel.Folder(coders: [.aes(properties: Array(whole.properties))], bindPairs: [], packedInputs: [0],
                    unpackSizes: [UInt64(count)], finalOutput: 0, crc32: SevenZipRecords.checksum(slice), packIndices: 0..<1, substreamIndices: 0..<1)
                var pack = Data()
                let header = try SevenZipHeaderEncryption.wrap(slice, aes: SevenZipAESEncryptor(key: key), packOffset: 1234) { pack.append($0) }
                XCTAssertEqual(pack, expected, "\(count)")
                XCTAssertEqual(header, SevenZipHeaderSerializer.encodedHeader(folder: folder, packOffset: 1234, length: UInt64(expected.count)), "\(count)")
            }
            XCTAssertEqual(draws.withLock { $0 }, 2)
        }
        XCTAssertThrowsError(try SevenZipHeaderEncryption.wrap(Data([1, 0]), aes: SevenZipAESEncryptor(key: key), packOffset: 0) { _ in
            throw WriterError.compression(-77)
        }) { XCTAssertEqual($0 as? WriterError, .compression(-77)) }
    }

    /// 改名と追加をした updater の書庫は、同じ項目を最初から書いた writer の書庫と byte 単位で一致する。
    /// IV は folder の順、最後に header の一回。期待値の hash は暗号化を共有する前（2415abe）の出力から凍結した。
    func testWriterAndUpdaterStoreTheSameEncryptedHeader() throws {
        let root = try TestSupport.directory("7z-encrypted-header-identity")
        // 平文の header が一回の書込 (256 KiB) を越える場合も含め、区切りが暗号文に現れないことを確かめる。
        let cases: [(solid: Bool, directories: Int, hash: String)] = [
            (false, 1, "32adae03fba2baeb9bb4ebe70693a39189f6f3887134f244f4edd4808a48add4"),
            (true, 1, "32adae03fba2baeb9bb4ebe70693a39189f6f3887134f244f4edd4808a48add4"),
            (false, 48, "a7c0010cfaf4be263bc625cc92c30caeeaf87bf9d0da68db43923b00265f93b3"),
            (true, 48, "a7c0010cfaf4be263bc625cc92c30caeeaf87bf9d0da68db43923b00265f93b3")
        ]
        for (solid, directories, hash) in cases {
            let label = "solid=\(solid), directories=\(directories)"
            // Copy は OS の codec に依存しない。folder は一項目ずつにして、追加後の並びを writer と揃える。
            let options = WriterOptions(sevenZipMethod: .copy, sevenZipSolid: solid ? .on(blockSize: 1 << 20, filesPerBlock: 1) : .off,
                password: "secret", encryptsSevenZipHeaders: true, compressionThreads: 4)
            let work = try TestSupport.work(in: root)
            func ivs<T>(after count: UInt8, _ body: () throws -> T) throws -> (T, UInt8) {
                let last = Mutex(count)
                let result = try SevenZipAESEncryptor.$testingIV.withValue({
                    last.withLock { $0 += 1; return Data(repeating: $0, count: 16) }
                }, operation: body)
                return (result, last.withLock { $0 })
            }
            func write(_ url: URL, second: String, addition: Bool) throws -> UInt8 {
                try ivs(after: 0) {
                    let writer = try ArchiveWriter.create(url: url, format: .sevenZip, options: options)
                    try writer.add(data: Data(repeating: 0x41, count: 1000), as: "first", modificationDate: TestSupport.date)
                    for index in 0..<directories {
                        try writer.addDirectory(String(repeating: "d", count: 3000) + "\(index)", modificationDate: TestSupport.date, ownerIDs: nil)
                    }
                    try writer.add(data: Data(repeating: 0x42, count: 77), as: second, modificationDate: TestSupport.date)
                    try writer.add(data: Data(), as: "empty", modificationDate: TestSupport.date)
                    if addition { try writer.add(data: Data(repeating: 0x43, count: 33), as: "third", modificationDate: TestSupport.date) }
                    try writer.finish()
                }.1
            }
            let source = work.appendingPathComponent("source.7z"), written = work.appendingPathComponent("written.7z")
            let updated = work.appendingPathComponent("updated.7z")
            XCTAssertEqual(try write(source, second: "second", addition: false), 3, label)
            XCTAssertEqual(try write(written, second: "renamed", addition: true), 4, label)
            let (_, last) = try ivs(after: 2) {
                let updater = try SevenZipUpdater.open(url: source, password: "secret", output: updated, options: options)
                try updater.rename(entryAt: directories + 1, to: "renamed")
                try updater.add(data: Data(repeating: 0x43, count: 33), as: "third", modificationDate: TestSupport.date)
                try updater.commit()
            }
            XCTAssertEqual(last, 4, label)
            let bytes = try Data(contentsOf: written)
            XCTAssertEqual(try Data(contentsOf: updated), bytes, label)
            XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), hash, label)
            let model = try XCTUnwrap(SevenZipEditModel.read(SevenZipEditSupport.reader(updated)))
            XCTAssertTrue(model.header.encrypted && !model.header.compressed, label)
            XCTAssertEqual(model.plainHeaderLength > UInt64(IOChunk.size), directories > 1, label)
            XCTAssertThrowsError(try SevenZipEditSupport.reader(updated, password: nil), label)
        }
    }
}
