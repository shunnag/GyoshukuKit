import CryptoKit
import Darwin
import Foundation
import Synchronization
import XCTest
@testable import GyoshukuKit

/// solid / filter の folder 入力をどこに溜めても、書庫の byte・待ちの入力・error・後始末が変わらないこと。
final class SevenZipFolderMemoryInputTests: XCTestCase {
    private static let limit = 64 << 10
    private static let solidLimit = OrderedEntrySpool.memoryLimit
    private static let methods: [SevenZipCompressionMethod] = [.lzma2, .lzma, .ppmd, .bzip2, .deflate, .copy]
    private static let corpus = TestCorpus.random(4 << 20, alphabetMask: 15)

    // 全ての folder 入力を scratch に置いていた ccb98aa の出力。書庫をつないだ SHA-256。
    private static let oneFileHashes = [
        "lzma2": "d26ab4aaa931ae4197b3574187ffe557ce791f76a481175ac1aba18369b06374",
        "lzma": "3a1bf2fbd58a4048ebb2cba39e03db83d79a737d3e9d66b76c99178d51cff050",
        "ppmd": "1c5d9975d7a938602bc4ed59ff28962416e06480a6cf5fcfb7dcb61f92844ab2",
        "bzip2": "ebba6a7bb1dc862ddbbf8cfd89a856ca4e43225fa8b8e5a13446fe0580c9e0ec",
        "deflate": "b56ed808e86975ad6eca5328d8059c673ee4bd13ff0554d55e9e0b860661e2e1",
        "copy": "464ede3b76c7ecc9e73cc9093291ae141dffb71c122675e2503a212dcfc63a67"
    ]
    private static let solidHashes = [
        "lzma2": "56adc6f80a6e10a8de41af565c7a99051398e33ed142974aca954509ad534d51",
        "lzma": "ecd6b21d6333e560bc87268fecefa27a4a6ede2b47b038597da0bfc8cd2896ef",
        "ppmd": "62d287eb10abcf05361447b01d2f65d0c84b266296dd2acb885a5157136016a8",
        "bzip2": "e4f528d47437d71b823ac127e0c2b8a708a5ce20ef234f79028146142c1a0c8a",
        "deflate": "26a5e4be54fda6ef9ad730d78f133c1141a805149283bc342d5ef2e08b42506e",
        "copy": "ff6703219fea81df352b8eefae88c753897207392e6debeb3aa8564ab888c3ed"
    ]

    /// 書いた byte だけを持つ、block writer の出力先。
    private final class Sink {
        var data = Data()
        var position: UInt64 { UInt64(data.count) }
        func write(_ bytes: Data) { data.append(bytes) }
    }

    /// file ごとに違う内容。順序の入れ替わりを byte で見分ける。
    private static func payload(_ size: Int, index: Int) -> Data {
        let start = index * 4099
        return corpus.subdata(in: start..<(start + size))
    }

    private static func options(_ method: SevenZipCompressionMethod, solid: SevenZipSolidMode = .off,
                                filter: SevenZipFilterMode = .delta(distance: 4), encrypted: Bool = false,
                                threads: Int) -> WriterOptions {
        WriterOptions(sevenZipMethod: method, sevenZipSolid: solid, sevenZipFilter: filter, bzip2Level: 1,
            ppmdMemoryMiB: 1, lzmaLevel: 0, password: encrypted ? "folder-input" : nil,
            encryptsSevenZipHeaders: encrypted, compressionThreads: threads)
    }

    private static func archive(_ files: [Data], options: WriterOptions, in root: URL) throws -> Data {
        let url = root.appendingPathComponent(UUID().uuidString + ".7z")
        defer { try? FileManager.default.removeItem(at: url) }
        let iv = Mutex<UInt8>(0)
        try SevenZipAESEncryptor.$testingIV.withValue({ iv.withLock { $0 &+= 1; return Data(repeating: $0, count: 16) } }) {
            let writer = try ArchiveWriter.create(url: url, format: .sevenZip, options: options)
            for (index, file) in files.enumerated() {
                try writer.add(data: file, as: "file-\(index)", modificationDate: TestSupport.date)
                XCTAssertLessThanOrEqual(writer.pendingInputBytes, options.maximumPendingInputBytes(for: .sevenZip))
            }
            try writer.finish()
        }
        return try Data(contentsOf: url)
    }

    private static func add(_ data: Data, as name: String, to writer: SevenZipBlockWriter, sink: Sink) throws {
        var offset = 0
        try writer.add(name: name, mode: 0o100644, size: UInt64(data.count), date: TestSupport.date, read: { count in
            let end = min(offset + count, data.count)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }, position: { sink.position }, write: sink.write)
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    /// spilled は、上限を超えて必ず scratch を作る入力。一つも作られず、後始末の確認が空振りすることを防ぐ。
    private static func assertReleased(_ descriptors: borrowing Mutex<[Int32]>, _ message: String = "", spilled: Bool = false,
                                       file: StaticString = #filePath, line: UInt = #line) {
        let created = descriptors.withLock { $0 }
        if spilled { XCTAssertFalse(created.isEmpty, "scratch が作られていない: \(message)", file: file, line: line) }
        for fd in created { XCTAssertEqual(fcntl(fd, F_GETFD), -1, message, file: file, line: line) }
    }

    func testFrozenBytesAroundOneFileFolderLimit() throws {
        let root = try TestSupport.directory("7z-folder-input-one-file"), limit = Self.limit
        let files = [SevenZipSolidFilterSupport.macho(arm64: false, size: limit - 1),
            SevenZipSolidFilterSupport.macho(arm64: true, size: limit), SevenZipSolidFilterSupport.macho(arm64: false, size: limit + 1),
            Self.payload(limit + 1, index: 3), Self.payload(limit, index: 4), Self.payload(limit - 1, index: 5), Data(),
            Self.payload(5, index: 7)]
        try EntryCompressionConfiguration.$testingInputLimit.withValue(limit) {
            for method in Self.methods {
                var hasher = SHA256()
                for filter: SevenZipFilterMode in [.auto, .delta(distance: 4)] {
                    for encrypted in [false, true] {
                        let serial = try Self.archive(files, options: Self.options(method, filter: filter, encrypted: encrypted, threads: 1), in: root)
                        let parallel = try Self.archive(files, options: Self.options(method, filter: filter, encrypted: encrypted, threads: 4), in: root)
                        XCTAssertEqual(parallel, serial, "\(method), \(filter), AES=\(encrypted)")
                        hasher.update(data: serial)
                    }
                }
                let hash = Self.hex(hasher.finalize())
                TestSupport.report("7Z-FOLDER-INPUT one-file \(method) \(hash)")
                XCTAssertEqual(hash, Self.oneFileHashes["\(method)"], "\(method)")
            }
        }
    }

    func testFrozenBytesAroundSolidFolderLimits() throws {
        let root = try TestSupport.directory("7z-folder-input-solid"), limit = Self.limit
        // 小さい block の上限と、大きい block で folder が 1 MiB を越える前後。
        let small = [limit - 1, limit / 2, limit / 2, limit + 1, 7, 9].enumerated().map { Self.payload($1, index: $0) }
        let grown = [Self.solidLimit - 1, Self.solidLimit, Self.solidLimit + 1].flatMap { [300_001, 700_001, $0 - 1_000_002] }
        let large = (grown + [11]).enumerated().map { Self.payload($1, index: $0) }
        for method in Self.methods {
            var hasher = SHA256()
            for (files, solid) in [(small, SevenZipSolidMode.on(blockSize: UInt64(limit))), (large, .on(filesPerBlock: 3))] {
                for (filter, encrypted) in [(SevenZipFilterMode.auto, false), (.delta(distance: 4), true)] {
                    let serial = try Self.archive(files, options: Self.options(method, solid: solid, filter: filter, encrypted: encrypted, threads: 1), in: root)
                    let parallel = try Self.archive(files, options: Self.options(method, solid: solid, filter: filter, encrypted: encrypted, threads: 4), in: root)
                    XCTAssertEqual(parallel, serial, "\(method), \(solid), \(filter), AES=\(encrypted)")
                    hasher.update(data: serial)
                }
            }
            let hash = Self.hex(hasher.finalize())
            TestSupport.report("7Z-FOLDER-INPUT solid \(method) \(hash)")
            XCTAssertEqual(hash, Self.solidHashes["\(method)"], "\(method)")
        }
    }

    func testPendingBytesAndProgressCountEveryFolderByte() throws {
        let root = try TestSupport.directory("7z-folder-input-pending")
        for threads in [1, 4] {
            for total in [Self.solidLimit - 1, Self.solidLimit, Self.solidLimit + 1] {
                let options = Self.options(.copy, solid: .on(), threads: threads), sink = Sink()
                let writer = SevenZipBlockWriter(options: options, directory: root, chunkSize: nil)
                defer { writer.abandon() }
                var added: UInt64 = 0
                for (index, size) in [300_001, 700_001, total - 1_000_002].enumerated() {
                    try Self.add(Self.payload(size, index: index), as: "file-\(index)", to: writer, sink: sink)
                    added += UInt64(size)
                    XCTAssertEqual(writer.pendingInputBytes, added)
                }
                var emissions: [UInt64] = []
                try writer.flush(position: { sink.position }, write: sink.write, didEmit: { emissions.append($0) })
                // 一 folder だけの flush は、入力を読む 256 KiB ごとに通知する。
                let (chunks, tail) = total.quotientAndRemainder(dividingBy: IOChunk.size)
                XCTAssertEqual(emissions, Array(repeating: UInt64(IOChunk.size), count: chunks) + (tail > 0 ? [UInt64(tail)] : []))
                XCTAssertEqual(writer.pendingInputBytes, 0)
                XCTAssertEqual(sink.data.count, total)
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testChangedSourceKeepsErrorAndLeavesNoScratch() throws {
        let root = try TestSupport.directory("7z-folder-input-source-changed")
        try EntryCompressionConfiguration.$testingInputLimit.withValue(Self.limit) {
            for solid: SevenZipSolidMode in [.off, .on()] {
                for (threads, size) in [(1, 9), (4, 9), (1, Self.solidLimit + 9), (4, Self.solidLimit + 9)] {
                    for difference in [-1, 1] {
                        let descriptors = Mutex<[Int32]>([]), context = "\(solid), t=\(threads), \(size) \(difference)"
                        try ScratchFile.$testingCreated.withValue({ fd in descriptors.withLock { $0.append(fd) } }) {
                            let sink = Sink()
                            let writer = SevenZipBlockWriter(options: Self.options(.copy, solid: solid, threads: threads), directory: root, chunkSize: nil)
                            try Self.add(Self.payload(100, index: 0), as: "first", to: writer, sink: sink)
                            var remaining = size + difference
                            XCTAssertThrowsError(try writer.add(name: "changed", mode: 0o100644, size: UInt64(size), date: TestSupport.date, read: { count in
                                let actual = min(count, remaining)
                                remaining -= actual
                                return Data(count: actual)
                            }, position: { sink.position }, write: sink.write), context) {
                                XCTAssertEqual($0 as? WriterError, .sourceChanged("changed"), context)
                            }
                            writer.abandon()
                            XCTAssertEqual(writer.pendingInputBytes, 0, context)
                        }
                        Self.assertReleased(descriptors, context, spilled: size > Self.solidLimit)
                    }
                }
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testCancellationWhileAssemblingLeavesNoScratch() async throws {
        let root = try TestSupport.directory("7z-folder-input-cancel-assembly")
        let output = root.appendingPathComponent("archive.7z")
        for solid: SevenZipSolidMode in [.off, .on()] {
            for size in [Self.solidLimit / 2, 2 * Self.solidLimit] {
                let descriptors = Mutex<[Int32]>([]), context = "\(solid), \(size)"
                let task = Task.detached {
                    try EntryCompressionConfiguration.$testingInputLimit.withValue(Self.solidLimit) {
                        try ScratchFile.$testingCreated.withValue({ fd in descriptors.withLock { $0.append(fd) } }) {
                            let writer = try ArchiveWriter.create(url: output, format: .sevenZip, options: Self.options(.copy, solid: solid, threads: 4))
                            for index in 0..<2 {
                                try writer.add(data: Self.payload(Self.limit, index: index), as: "file-\(index)", modificationDate: TestSupport.date)
                            }
                            var remaining = size
                            // 最後の片を渡す直前に取り消す。次の片か、読み終わりの確認で止まる。
                            try writer.addEntry(path: "long", mode: FileMode.regular | 0o644, size: UInt64(size),
                                date: TestSupport.date, atime: nil, owners: nil) { count in
                                let actual = min(count, remaining)
                                remaining -= actual
                                if remaining == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                                return Data(count: actual)
                            }
                            try writer.finish()
                        }
                    }
                }
                do { try await task.value; XCTFail("取消しが成功として返った: \(context)") }
                catch { XCTAssertTrue(error is CancellationError, "\(context): \(error)") }
                Self.assertReleased(descriptors, context, spilled: size > Self.solidLimit)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [], context)
            }
        }
    }

    func testCancellationWhileEncodingLeavesNoScratch() async throws {
        let root = try TestSupport.directory("7z-folder-input-cancel-encoding")
        let output = root.appendingPathComponent("archive.7z")
        for solid: SevenZipSolidMode in [.off, .on(blockSize: UInt64(Self.limit))] {
            for size in [Self.limit, Self.limit + 1] {
                let started = DispatchSemaphore(value: 0), descriptors = Mutex<[Int32]>([]), context = "\(solid), \(size)"
                let task = Task.detached {
                    try EntryCompressionConfiguration.$testingInputLimit.withValue(Self.limit) {
                        try ScratchFile.$testingCreated.withValue({ fd in descriptors.withLock { $0.append(fd) } }) {
                            try SevenZipWriter.$testingWorkerRead.withValue({ _, _ in
                                started.signal()
                                Thread.sleep(forTimeInterval: 0.05)
                            }) {
                                let writer = try ArchiveWriter.create(url: output, format: .sevenZip, options: Self.options(.ppmd, solid: solid, threads: 4))
                                for index in 0..<64 {
                                    try writer.add(data: Self.payload(size, index: index), as: "file-\(index)", modificationDate: TestSupport.date)
                                }
                                try writer.finish()
                            }
                        }
                    }
                }
                try await LZMA2ChunkPipelineTests.wait(started)
                task.cancel()
                do { try await task.value; XCTFail("取消しが成功として返った: \(context)") }
                catch { XCTAssertTrue(error is CancellationError, "\(context): \(error)") }
                Self.assertReleased(descriptors, context, spilled: size > Self.limit)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [], context)
            }
        }
    }

    /// folder を一つずつ書いて閉じ、作られた scratch を数える。
    private static func scratchCount(_ sizes: [Int], options: WriterOptions, in root: URL) throws -> Int {
        let descriptors = Mutex<[Int32]>([])
        try ScratchFile.$testingCreated.withValue({ fd in descriptors.withLock { $0.append(fd) } }) {
            let writer = SevenZipBlockWriter(options: options, directory: root, chunkSize: nil), sink = Sink()
            defer { writer.abandon() }
            for (index, size) in sizes.enumerated() {
                try add(Data(repeating: UInt8(truncatingIfNeeded: index), count: size), as: "file-\(index)", to: writer, sink: sink)
            }
            try writer.flush(position: { sink.position }, write: sink.write)
        }
        assertReleased(descriptors)
        return descriptors.withLock { $0.count }
    }

    func testFolderInputStaysInMemoryUpToLimit() throws {
        let root = try TestSupport.directory("7z-folder-input-placement"), limit = Self.limit
        // 1 MiB より小さい入力窓では、pipeline の有無によらず窓の上限まで。超えると入力の一つと、並列の窓では出力の一つを disk に置く。
        try EntryCompressionConfiguration.$testingInputLimit.withValue(limit) {
            for method in Self.methods {
                for (size, serial, parallel) in [(limit - 1, 0, 0), (limit, 0, 0), (limit + 1, 1, 2)] {
                    XCTAssertEqual(try Self.scratchCount([size], options: Self.options(method, threads: 1), in: root), serial, "\(method), \(size)")
                    XCTAssertEqual(try Self.scratchCount([size], options: Self.options(method, threads: 4), in: root), parallel, "\(method), \(size)")
                }
            }
        }
        let window = EntryCompressionConfiguration.inputLimit, solidLimit = Self.solidLimit
        // 既定の 16 MiB の窓。出力が小さくなる deflate で、入力の置き場所だけを数える。
        let deflate = Self.options(.deflate, threads: 4)
        XCTAssertEqual(try Self.scratchCount([window], options: deflate, in: root), 0)
        XCTAssertEqual(try Self.scratchCount([window + 1], options: deflate, in: root), 2)
        // 予算に二枠が入らず pipeline を作らないときは、thread 数によらず 1 MiB まで。
        try EntryCompressionConfiguration.$testingMemoryBudget.withValue(1) {
            XCTAssertEqual(try Self.scratchCount([solidLimit], options: deflate, in: root), 0)
            XCTAssertEqual(try Self.scratchCount([solidLimit + 1], options: deflate, in: root), 1)
        }
        // 一 thread も pipeline がなく、枠の I/O 予約もないので、非 solid でも 1 MiB まで。
        let cases: [([Int], SevenZipSolidMode, Int)] = [([solidLimit], .off, 0), ([solidLimit + 1], .off, 1), ([window], .off, 1),
            // 後から育つ solid は出力 spool と同じ 1 MiB まで。最初の file だけで超えても、途中で超えても一つ。
            ([solidLimit - 1], .on(), 0), ([solidLimit], .on(), 0), ([solidLimit + 1], .on(), 1),
            ([300_001, 700_001, solidLimit - 1_000_003], .on(), 0), ([300_001, 700_001, solidLimit - 1_000_002], .on(), 0),
            ([300_001, 700_001, solidLimit - 1_000_001], .on(), 1), ([300_001, 700_001, solidLimit, 1, solidLimit], .on(), 1),
            // block の上限が 1 MiB より小さければ、それを超える file は数えられる分より多くをメモリに置かない。
            ([limit], .on(blockSize: UInt64(limit)), 0), ([limit + 1], .on(blockSize: UInt64(limit)), 1)]
        for (sizes, solid, expected) in cases {
            let options = Self.options(.copy, solid: solid, filter: .none, threads: 1)
            XCTAssertEqual(try Self.scratchCount(sizes, options: options, in: root), expected, "\(sizes), \(solid)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testManyOneFileFoldersCreateNoScratch() throws {
        let root = try TestSupport.directory("7z-folder-input-many")
        let items = (0..<200).map { ExpectedEntry(name: "file-\($0)", data: Self.payload(1024 + $0 * 13, index: $0)) }
        for method in Self.methods {
            for (filter, threads) in [(SevenZipFilterMode.auto, 1), (.auto, 4), (.delta(distance: 4), 4)] {
                let url = root.appendingPathComponent(UUID().uuidString + ".7z"), created = Mutex(0)
                try ScratchFile.$testingCreated.withValue({ _ in created.withLock { $0 += 1 } }) {
                    try SevenZipMethodTestSupport.write(url, items: items, options: Self.options(method, filter: filter, threads: threads))
                }
                XCTAssertEqual(created.withLock { $0 }, 0, "\(method), \(filter), t=\(threads)")
                try TestSupport.assertKaitoKitRoundTrip(url, expected: items)
            }
        }
    }

    func testGrowingFolderSpillsOnceAndKeepsOrder() throws {
        let root = try TestSupport.directory("7z-folder-input-growing")
        let items = (0..<9).map { ExpectedEntry(name: "file-\($0)", data: Self.payload(300_000 + $0, index: $0)) }
        for method: SevenZipCompressionMethod in [.copy, .deflate] {
            for threads in [1, 4] {
                let url = root.appendingPathComponent("\(method)-\(threads).7z"), created = Mutex(0)
                let options = Self.options(method, solid: .on(), threads: threads)
                try ScratchFile.$testingCreated.withValue({ _ in created.withLock { $0 += 1 } }) {
                    try SevenZipMethodTestSupport.write(url, items: items, options: options)
                }
                XCTAssertEqual(created.withLock { $0 }, 1, "\(method), t=\(threads)")
                try SevenZipSolidFilterSupport.verify(url, items: items, options: options, blocks: 1, solid: true, filter: "Delta")
            }
        }
    }

    func testSpillFailureKeepsErrorAndLeavesNoScratch() throws {
        let root = try TestSupport.directory("7z-folder-input-spill-failure")
        let options = Self.options(.copy, solid: .on(), threads: 1), descriptors = Mutex<[Int32]>([])
        try ScratchFile.$testingFreeSpaceReserve.withValue(.max) {
            // メモリに収まる folder は disk を使わないので、空き容量に左右されない。
            XCTAssertEqual(try Self.scratchCount([Self.solidLimit], options: options, in: root), 0)
            try ScratchFile.$testingCreated.withValue({ fd in descriptors.withLock { $0.append(fd) } }) {
                let writer = SevenZipBlockWriter(options: options, directory: root, chunkSize: nil), sink = Sink()
                try Self.add(Self.payload(700_001, index: 0), as: "first", to: writer, sink: sink)
                XCTAssertThrowsError(try Self.add(Self.payload(400_000, index: 1), as: "second", to: writer, sink: sink)) {
                    XCTAssertEqual($0 as? WriterError, .io(operation: "free space", code: ENOSPC))
                }
                writer.abandon()
                XCTAssertEqual(writer.pendingInputBytes, 0)
            }
        }
        XCTAssertEqual(descriptors.withLock { $0.count }, 1)
        Self.assertReleased(descriptors)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
}
