import Darwin
import Foundation
@_spi(TarEditLayout) import KaitoKit
import Synchronization
import XCTest
@_spi(Testing) @testable import GyoshukuKit

/// 指定した位置から N byte を満たすまで読む箇所が、途中で終わる source に返す error と、読む位置・量を固定する。
/// error は型と payload まで比べる。updater の中の読取は、updater から出る値で比べる。
final class ByteSourceReadTests: XCTestCase {
    private typealias Request = ScriptedByteSource.Request

    // MARK: 呼出し元ごとの表

    func testTarLayoutTruncations() throws {
        // header の窓（4096 byte）より長い pax にして、窓・拡張 payload・padding・次の header を別々に読ませる。
        let payload = TarRecords.paxRecord("comment", value: Data(repeating: 97, count: 5980))
        let padding = TarRecords.padding(UInt64(payload.count)), member = 512 + payload.count + padding
        XCTAssertGreaterThan(padding, 1)
        var data = TarEditTestSupport.extensionBytes(TarRecords.TypeFlag.pax, payload)
        data += TarRecords.Entry(name: Data("file".utf8), size: 3).ustar() + Data("abc".utf8)
        data += Data(count: 509 + 1024)
        let complete = [Request(0, 4096), Request(512, payload.count), Request(512 + payload.count, padding), Request(member, 2048)]
        for maximumRead in [Int.max, 1000, 7] {
            let source = ScriptedByteSource(data, .init(maximumRead: maximumRead))
            let layout = try TarLayout.walk(source: source, range: 0..<source.length) { _, _, _ in }
            XCTAssertEqual(layout.memberUnitIndices.count, 1)
            XCTAssertEqual(layout.membersEnd, UInt64(member + 1024))
            XCTAssertEqual(source.requests, Self.split(complete, maximumRead))
        }
        for (site, end) in [("header", 0), ("header window", 100), ("extension payload", 5000),
                            ("extension padding", 512 + payload.count + 1), ("member header", member + 100)] {
            let source = ScriptedByteSource(data, .init(readable: UInt64(end)))
            check("tar layout: \(site)", TarUpdaterError.requiresRewrite(reason: "R8: short read")) {
                _ = try TarLayout.walk(source: source, range: 0..<source.length) { _, _, _ in }
            }
        }
        let source = ScriptedByteSource(Data(count: 50))
        for (offset, count) in [(10, 41), (51, 0), (0, -1)] as [(UInt64, Int)] {
            check("tar layout: bounds \(offset) \(count)", TarUpdaterError.requiresRewrite(reason: "R8: read bounds")) {
                _ = try TarLayout.bytes(source, at: offset, count: count)
            }
        }
        XCTAssertEqual(try TarLayout.bytes(source, at: 50, count: 0), Data())
        XCTAssertEqual(source.requests, [])
    }

    func testLHALayoutTruncations() throws {
        let first = LHAHeaderBuilder.member(level: 0, name: "a", data: Data(repeating: 1, count: 5000))
        // level 1 の二つ目の拡張 header は窓より長く、一度に全体を読む。
        let second = LHAHeaderBuilder.header(level: 1, name: Data("b".utf8), packed: 0, original: 0, crc: 0,
                                             extensions: [(0, Data(count: 2)), (1, Data(repeating: 97, count: 5000))])
        let data = first + second + Data([0])
        let long = first.count + Int(second[0]) + 2 + 5
        let complete = [Request(0, 4096), Request(first.count, 4096), Request(long, 5003), Request(data.count - 1, 1)]
        for maximumRead in [Int.max, 1000, 7] {
            let source = ScriptedByteSource(data, .init(maximumRead: maximumRead))
            let walk = try LHALayout.walk(source: source, range: 0..<source.length) { _, _ in }
            XCTAssertEqual(walk.count, 2)
            XCTAssertTrue(walk.terminated)
            XCTAssertEqual(source.requests, Self.split(complete, maximumRead))
        }
        let short = UpdaterRouteError.requiresRewrite(reason: "R8: short header read")
        for (site, end) in [("header", 0), ("header window", 100), ("second header", first.count + 10),
                            ("long extension", long + 4500), ("terminator", data.count - 1)] {
            let source = ScriptedByteSource(data, .init(readable: UInt64(end)))
            check("lha layout: \(site)", short) { _ = try LHALayout.walk(source: source, range: 0..<source.length) { _, _ in } }
        }
        for miscount in [1, -4097] {
            let source = ScriptedByteSource(data, .init(miscount: miscount))
            check("lha layout: miscount \(miscount)", short) { _ = try LHALayout.walk(source: source, range: 0..<source.length) { _, _ in } }
            XCTAssertEqual(source.requests, [Request(0, 4096)])
        }
        let source = ScriptedByteSource(data)
        for (site, end) in [("header bounds", long + 100), ("walk bounds", data.count + 1)] {
            check("lha layout: \(site)", UpdaterRouteError.requiresRewrite(reason: "R8: \(site)")) {
                _ = try LHALayout.walk(source: source, range: 0..<UInt64(end)) { _, _ in }
            }
        }
    }

    func testArchiveFileSourceTruncations() throws {
        let url = try TestSupport.directory("byte-source-file").appendingPathComponent("source")
        try Data(count: 100).write(to: url)
        let source = try ArchiveFileSource(url: url)
        XCTAssertEqual(truncate(url.path, 40), 0)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 60, alignment: 1)
        defer { buffer.deallocate() }
        let outside = UpdaterError.invalidArchive("終端構造がファイル範囲外です")
        let rows: [(site: String, expected: UpdaterError, reads: [Request], body: () throws -> Void)] = [
            ("bytes", .sourceChanged, [Request(0, 40), Request(40, 0)], { _ = try source.bytes(at: 0, count: 100) }),
            ("readExactly", .sourceChanged, [Request(40, 0)], { try source.readExactly(into: buffer, at: 40) }),
            ("bytes bounds", outside, [], { _ = try source.bytes(at: 90, count: 11) }),
            ("bytes negative", outside, [], { _ = try source.bytes(at: 0, count: -1) }),
            ("readExactly bounds", outside, [], { try source.readExactly(into: buffer, at: 41) })
        ]
        for row in rows {
            let reads = IOEvents()
            check("archive file: \(row.site)", row.expected) { try reads.measureReads(row.body) }
            XCTAssertEqual(reads.events.map { Request(offset: $0.offset, count: $0.count) }, row.reads, row.site)
        }
        let reads = IOEvents()
        XCTAssertEqual(try reads.measureReads { try source.bytes(at: 100, count: 0) }, Data())
        XCTAssertEqual(try reads.measureReads { try source.bytes(at: 30, count: 10) }, Data(count: 10))
        XCTAssertEqual(reads.events.map { Request(offset: $0.offset, count: $0.count) }, [Request(30, 10)])
    }

    func testOutputReadBackTruncations() throws {
        let url = try TestSupport.directory("byte-source-output").appendingPathComponent("output")
        let short = UpdaterError.invalidArchive("追加 record が途中で終わっています")
        var entry = ZipRecords.Entry(name: Data("name".utf8), method: .stored, mtime: 0, atime: 0, dosTime: 0, dosDate: 0x21,
                                     mode: 0o644, offset: 0, size: 3)
        entry.compressedSize = 3
        let header = entry.local(), blockLength = UInt64(header.count) + 3
        try header.prefix(20).write(to: url)
        let file = try FileHandle(forReadingFrom: url), reads = IOEvents()
        defer { try? file.close() }
        let descriptor = file.fileDescriptor
        try SegmentedArchiveOutput.$verificationReadObserver.withValue(reads.write) {
            check("zip record: read", short) { _ = try ZipAppendedRecordSelfCheck.read(descriptor, at: 0, count: 21) }
            check("zip record: read at the end", short) { _ = try ZipAppendedRecordSelfCheck.read(descriptor, at: 20, count: 1) }
            check("zip record: check", UpdaterError.invalidArchive("追加した record を KaitoKit で照合できません: \(short)")) {
                try ZipAppendedRecordSelfCheck.check(descriptor: descriptor, entries: [entry], start: 0, recordBase: 0,
                                                     blockLength: blockLength, centralOffset: blockLength)
            }
            check("output: counted read", short) { _ = try SegmentedArchiveOutput.read(descriptor, at: 0, count: 21, counted: true) }
            XCTAssertEqual(try SegmentedArchiveOutput.read(descriptor, at: 0, count: 20), header.prefix(20))
            XCTAssertEqual(reads.events.count, 0)
            XCTAssertEqual(try SegmentedArchiveOutput.read(descriptor, at: 4, count: 16, counted: true), header[4..<20])
        }
        XCTAssertEqual(reads.ranges, [4..<20])
    }

    /// V5 は先頭の区間を原本から読んだ直後、V3 は V2 が最初の境界を読んだ直後に、出力を縮める。
    func testTarSelfCheckTruncations() throws {
        let root = try TestSupport.directory("byte-source-tar")
        let source = try TarEditTestSupport.fixture(root)
        let membersEnd = 5 * 1536, short = UpdaterError.invalidArchive("追加 record が途中で終わっています")
        let rows: [(site: String, expected: any Error, trigger: Int, size: Int)] = [
            ("V5", short, membersEnd, 100),
            ("V3 first header", TarUpdaterError.outputVerificationFailed(reason: "tar verification: \(short)"), 512, membersEnd),
            ("V3 window", TarUpdaterError.outputVerificationFailed(reason: "tar verification: \(short)"), 512, membersEnd + 700)
        ]
        for row in rows {
            let work = try TestSupport.work(in: root), output = work.appendingPathComponent("out.tar")
            let editor = try TarUpdater.open(url: source, output: output)
            try editor.remove(entriesAt: [0])
            try editor.add(data: Data(repeating: 1, count: 8192), as: "added")
            let truncated = Mutex(false)
            check("tar self-check: \(row.site)", row.expected) {
                try SegmentedArchiveOutput.$verificationReadObserver.withValue({ _, count in
                    guard count == row.trigger, !truncated.withLock({ let old = $0; $0 = true; return old }) else { return }
                    XCTAssertEqual(truncate(output.path, off_t(row.size)), 0)
                }) { try editor.commit() }
            }
            XCTAssertTrue(truncated.withLock { $0 }, row.site)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [], row.site)
        }
    }

    /// 改名した header を持つ作業ファイルを、橋の符号化の前と自己照合の前に空にする。
    func testCompressedTarScratchTruncations() throws {
        let rows: [(stage: CompressedTarUpdater.Stage, expected: any Error)] = [
            (.planned, UpdaterError.sourceChanged),
            (.selfCheck, TarUpdaterError.outputVerificationFailed(reason: "V1: \(UpdaterError.sourceChanged)"))
        ]
        for format in CompressedTarTestSupport.formats {
            let root = try TestSupport.directory("byte-source-splice-\(format)")
            let source = try CompressedTarTestSupport.fixture(root, format, large: false)
            for row in rows {
                let output = root.appendingPathComponent("output"), scratch = Mutex<Int32>(-1)
                let editor = try CompressedTarUpdater.open(reader: CompressedTarTestSupport.open(source), output: output, format: format)
                try editor.rename(entryAt: 0, to: "large-C")
                check("compressed tar: \(format) \(row.stage)", row.expected) {
                    try ScratchFile.$testingCreated.withValue({ fd in scratch.withLock { $0 = fd } }) {
                        try CompressedTarUpdater.$testingStage.withValue({ stage in
                            if stage == row.stage { XCTAssertEqual(ftruncate(scratch.withLock { $0 }, 0), 0) }
                        }) { try editor.commit() }
                    }
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            }
        }
    }

    /// 地図の無い gzip / xz を変更なしで commit すると、copy の後に framing を原本から読み直して payload の範囲を決める。
    func testCompressedTarFramingTruncations() throws {
        for format in [GyoshukuKit.ArchiveFormat.tarGzip, .tarXZ] {
            let root = try TestSupport.directory("byte-source-framing-\(format)")
            let url = try CompressedTarTestSupport.fixture(root, format, large: false)
            var data = try Data(contentsOf: url)
            let payload: Range<UInt64>, reads: [Request], cuts: [(Request, Int)]
            if format == .tarGzip {
                // 拡張欄・名前・注釈のある header に替え、空の member を足して地図を無くす。
                let empty = try GzipCompressor(level: 6, threads: 1)
                var header = Data([0x1F, 0x8B, 8, 0x1C, 0, 0, 0, 0, 0, 3, 5, 0, 65, 66, 1, 0, 67])
                header += Data("name.tar\0note\0".utf8)
                data.replaceSubrange(0..<10, with: header)
                try empty.write(Data(), finish: true) { data.append($0) }
                payload = 31..<UInt64(data.count - 8)
                reads = [Request(0, 10), Request(10, 2)] + (17..<31).map { Request($0, 1) }
                cuts = [(Request(0, 10), 0), (Request(0, 10), 4), (Request(10, 2), 1), (Request(17, 1), 0), (Request(26, 1), 0)]
            } else {
                data.append(Data(count: 8))
                let end = data.count - 8
                payload = 12..<UInt64(end - 12 - (Int(data.uint32LE(at: end - 8)) + 1) * 4)
                reads = [Request(end + 4, 4), Request(end, 4), Request(end - 4, 4), Request(end - 12, 12)]
                cuts = [(Request(end + 4, 4), 0), (Request(end - 4, 4), 3), (Request(end - 12, 12), 7)]
            }
            let output = root.appendingPathComponent("output")
            func commit(_ cut: (Request, Int)?, _ body: (CompressedTarUpdater, ScriptedByteSource) throws -> Void) throws {
                let source = ScriptedByteSource(data)
                let reader = try ArchiveReader.open(source: source, sourceURL: url, options: CompressedTarTestSupport.readerOptions)
                XCTAssertNil(try XCTUnwrap(reader.tarEditingSnapshot()).chunkMap)
                let editor = try CompressedTarUpdater.open(reader: reader, output: output, format: format)
                source.restart(.init(cut: cut))
                try body(editor, source)
            }
            try commit(nil) { editor, source in
                let result = try editor.commit(progress: nil)
                XCTAssertEqual(result.strategy, .unchanged)
                XCTAssertEqual(result.segments, [.reused(output: payload, base: payload)])
                XCTAssertEqual(source.requests, [Request(0, data.count)] + reads)
                XCTAssertEqual(try Data(contentsOf: output), data)
            }
            try FileManager.default.removeItem(at: output)
            for cut in cuts {
                try commit(cut) { editor, source in
                    check("compressed tar: \(format) framing \(cut.0) keep \(cut.1)", UpdaterError.sourceChanged) { try editor.commit() }
                    XCTAssertTrue(source.requests.contains(cut.0))
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            }
        }
    }

    /// EntryStream は位置を持たず、終端では error にせず短い Data を返す。取消しは read のたびに確かめる。
    func testEntryStreamReads() async throws {
        let body = Data((0..<513).map { UInt8(truncatingIfNeeded: $0) })
        let header = TarRecords.Entry(name: Data("file".utf8), size: UInt64(body.count)).ustar()
        let archive = header + body + Data(count: 511 + 1024)
        @Sendable func open(_ script: ScriptedByteSource.Script) throws -> (EntryStream, ScriptedByteSource) {
            let source = ScriptedByteSource(archive)
            let reader = try ArchiveReader.open(source: source, sourceURL: nil, options: TestSupport.editingReaderOptions)
            let stream = try reader.stream(reader.entries[0])
            source.restart(script)
            return (stream, source)
        }
        let (stream, source) = try open(.init(maximumRead: 100))
        XCTAssertEqual(try stream.readFully(upTo: 0), Data())
        XCTAssertEqual(try stream.readFully(upTo: 250), body.prefix(250))
        XCTAssertEqual(try stream.readFully(upTo: 1000), body.suffix(263))
        XCTAssertEqual(try stream.readFully(upTo: 10), Data())
        XCTAssertEqual(source.requests, Self.split([Request(512, 250), Request(762, 263)], 100))
        let (broken, _) = try open(.init(maximumRead: 100, readable: 812))
        check("entry stream: truncated", KaitoError.truncated) { _ = try broken.readFully(upTo: 513) }
        let cancelling = ScriptedByteSource.Script(maximumRead: 100, afterRead: { withUnsafeCurrentTask { $0?.cancel() } })
        for (calls, script) in [(0, ScriptedByteSource.Script()), (1, cancelling)] {
            let result = await Task { () -> (error: String, calls: Int) in
                do {
                    let (stream, source) = try open(script)
                    if calls == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                    do { _ = try stream.readFully(upTo: 513); return ("none", source.requests.count) }
                    catch { return (String(reflecting: error), source.requests.count) }
                } catch { return ("open: \(error)", -1) }
            }.value
            XCTAssertEqual(result.error, String(reflecting: CancellationError()))
            XCTAssertEqual(result.calls, calls)
        }
    }

    /// 一行の表。変更の前後で比べられるよう、error を型まで含めて標準エラー出力にも書く。
    private func check(_ site: String, _ expected: any Error, line: UInt = #line, _ body: () throws -> Void) {
        do {
            try body()
            XCTFail("\(site): no error", line: line)
        } catch {
            TestSupport.report("READ-SITE\t\(site)\t\(String(reflecting: error))")
            XCTAssertEqual(String(reflecting: error), String(reflecting: expected), site, line: line)
        }
    }

    /// 一度に maximum byte までしか返らないとき、残りを読み直す要求の列。
    private static func split(_ requests: [Request], _ maximum: Int) -> [Request] {
        requests.flatMap { request in
            stride(from: 0, to: request.count, by: maximum).map {
                Request(offset: request.offset + UInt64($0), count: request.count - $0)
            }
        }
    }

    // MARK: ByteSource.readExactly / bytes と FileRead.fill

    private enum ReadFailure: Error { case short, source }

    /// 足りている読取が shortRead を評価すれば失敗にする。
    private static func unexpected(line: UInt = #line) -> any Error {
        XCTFail("shortRead was evaluated", line: line)
        return ReadFailure.short
    }

    func testHelperFillsTheRangeFromPartialReads() throws {
        let data = Data((0..<100).map { UInt8($0) })
        for (offset, count) in [(0, 100), (3, 90), (99, 1)] {
            for maximumRead in [1, 7, 89, 90, Int.max] {
                let source = ScriptedByteSource(data, .init(maximumRead: maximumRead))
                XCTAssertEqual(try source.bytes(at: UInt64(offset), count: count) { Self.unexpected() }, data[offset..<(offset + count)])
                XCTAssertEqual(source.requests, Self.split([Request(offset, count)], maximumRead))
            }
        }
    }

    func testHelperThrowsTheCallersErrorOnShortReads() throws {
        for (readable, requests) in [(3, [Request(3, 90)]), (50, [Request(3, 90), Request(50, 43)]),
                                     (92, [Request(3, 90), Request(92, 1)])] {
            let source = ScriptedByteSource(Data(count: 100), .init(readable: UInt64(readable)))
            XCTAssertThrowsError(try source.bytes(at: 3, count: 90) { ReadFailure.short }) { XCTAssertEqual($0 as? ReadFailure, .short) }
            XCTAssertEqual(source.requests, requests)
        }
        // 契約に反する byte 数も、足りない読取として断る。
        for miscount in [1, -90, -91] {
            let source = ScriptedByteSource(Data(count: 100), .init(miscount: miscount))
            XCTAssertThrowsError(try source.bytes(at: 3, count: 90) { ReadFailure.short }) { XCTAssertEqual($0 as? ReadFailure, .short) }
            XCTAssertEqual(source.requests, [Request(3, 90)])
        }
        // source 自身の error は置き換えない。
        struct FailingSource: ByteSource {
            let length: UInt64 = 10
            func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int { throw ReadFailure.source }
        }
        XCTAssertThrowsError(try FailingSource().bytes(at: 0, count: 1) { Self.unexpected() }) { XCTAssertEqual($0 as? ReadFailure, .source) }
    }

    func testHelperBoundsAndZeroCounts() throws {
        let source = ScriptedByteSource(Data(count: 100))
        for offset: UInt64 in [0, 50, 100] { XCTAssertEqual(try source.bytes(at: offset, count: 0) { Self.unexpected() }, Data()) }
        for (offset, count) in [(50, 51), (100, 1), (101, 0), (.max, 1), (0, -1), (1, .max)] as [(UInt64, Int)] {
            XCTAssertThrowsError(try source.bytes(at: offset, count: count) { ReadFailure.short }) { XCTAssertEqual($0 as? ReadFailure, .short) }
        }
        XCTAssertEqual(source.requests, [])
        // buffer へ読む側は範囲を確かめず、source が終端で返す 0 で断る。
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 10, alignment: 1)
        defer { buffer.deallocate() }
        for offset in [95, 100, 200] {
            XCTAssertThrowsError(try source.readExactly(into: buffer, at: UInt64(offset)) { ReadFailure.short }) { XCTAssertEqual($0 as? ReadFailure, .short) }
        }
        try source.readExactly(into: .init(rebasing: buffer[..<0]), at: 200) { Self.unexpected() }
        XCTAssertEqual(source.requests, [Request(95, 10), Request(100, 5), Request(100, 10), Request(200, 10)])
    }

    func testFillReportsHowMuchWasRead() throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 10, alignment: 1)
        defer { buffer.deallocate() }
        for (available, calls) in [(10, [0, 4, 8]), (8, [0, 4, 8]), (5, [0, 4, 5]), (0, [0])] {
            var seen: [Int] = []
            let filled = FileRead.fill(buffer) { rest, done in
                seen.append(done)
                XCTAssertEqual(rest.count, 10 - done)
                XCTAssertEqual(rest.baseAddress, buffer.baseAddress! + done)
                return min(4, available - done, rest.count)
            }
            XCTAssertEqual(filled, available)
            XCTAssertEqual(seen, calls)
        }
    }
}

/// 要求の位置と量を記録し、短い読取・length より手前の終端・誤った返り値を起こす ByteSource。
/// 圧縮 tar の原本にもなれるよう、変わらない同一性を返す。
private final class ScriptedByteSource: ByteSource, ByteSourceFileIdentityProviding {
    struct Request: Equatable, CustomStringConvertible {
        let offset: UInt64, count: Int
        var description: String { "\(offset)+\(count)" }
        init(offset: UInt64, count: Int) { self.offset = offset; self.count = count }
        init(_ offset: Int, _ count: Int) { self.init(offset: UInt64(offset), count: count) }
    }
    struct Script: Sendable {
        var maximumRead = Int.max
        /// length の内でも、ここから先は 0 を返す。
        var readable = UInt64.max
        /// 返す byte 数に足す誤差。
        var miscount = 0
        /// この要求には指定した byte 数だけ返し、以後は全て 0 を返す。
        var cut: (Request, Int)?
        var afterRead: (@Sendable () -> Void)?
    }
    private struct State {
        var script: Script
        var requests: [Request] = []
        var ended = false
    }
    private let data: Data
    private let state: Mutex<State>
    var length: UInt64 { UInt64(data.count) }
    var requests: [Request] { state.withLock { $0.requests } }

    init(_ data: Data, _ script: Script = Script()) {
        self.data = data
        state = Mutex(State(script: script))
    }

    /// 記録を消し、以後の read を script に従わせる。
    func restart(_ script: Script) { state.withLock { $0 = State(script: script) } }

    func currentFileIdentity() throws -> ByteSourceFileIdentity {
        ByteSourceFileIdentity(device: 1, inode: 2, size: length, modificationSeconds: 3, modificationNanoseconds: 4)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        let request = Request(offset: offset, count: buffer.count)
        let (limit, script) = state.withLock { state -> (Int, Script) in
            state.requests.append(request)
            var limit = state.ended ? 0 : state.script.maximumRead
            if let cut = state.script.cut, cut.0 == request { limit = cut.1; state.ended = true }
            return (limit, state.script)
        }
        let end = min(length, script.readable)
        let count = offset < end ? min(buffer.count, limit, Int(end - offset)) : 0
        if count > 0 {
            data.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[Int(offset)..<(Int(offset) + count)])) }
        }
        script.afterRead?()
        return count + script.miscount
    }
}
