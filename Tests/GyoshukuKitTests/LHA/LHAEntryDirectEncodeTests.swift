import CryptoKit
import Darwin
import Foundation
import KaitoKit
import Synchronization
import XCTest
@testable import GyoshukuKit

/// 1 MiB を超えて項目窓に入る member は、入力をメモリに持ったまま片並列で圧縮する。
/// 書庫の byte は、出力へ流しながら圧縮する経路（逐次と、項目窓に入らない大きさ）と同じになる。
final class LHAEntryDirectEncodeTests: XCTestCase {
    private static let chunk = LHAWriter.compressionChunkSize

    private enum Route: CaseIterable {
        /// 並列数 1。member ごとに出力へ流す。
        case serial
        /// 並列数 4。後続があるので項目 worker が圧縮する。
        case window
        /// 並列数 2。項目窓の入力上限を 1 MiB へ下げ、大きい入力と同じように出力へ流す。
        /// 片が並列数より多い member では、残りの raw byte を出力へ書く前に、先頭の片の圧縮 byte を scratch へ書き始める。
        case streamed

        var threads: Int {
            switch self {
            case .serial: 1
            case .window: 4
            case .streamed: 2
            }
        }
        var inputLimit: Int { self == .streamed ? chunk : 16 << 20 }
    }

    private func write(_ items: [ExpectedEntry], options: WriterOptions, route: Route, in root: URL) throws -> Data {
        let url = root.appendingPathComponent(UUID().uuidString + ".lzh")
        var options = options
        options.compressionThreads = route.threads
        try EntryCompressionConfiguration.$testingInputLimit.withValue(route.inputLimit) {
            let writer = try ArchiveWriter.create(url: url, format: .lha, options: options)
            for item in items {
                if item.kind == .directory {
                    try writer.addDirectory(String(item.name.dropLast()), modificationDate: item.date, ownerIDs: nil)
                } else {
                    try writer.add(data: item.data, as: item.name, modificationDate: item.date, permissions: item.permissions)
                }
            }
            try writer.finish()
        }
        defer { try? FileManager.default.removeItem(at: url) }
        return try Data(contentsOf: url)
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 1 MiB の片を一本の `Bits` で続けて圧縮した本文。縮まなくても最後まで圧縮する。
    private func stream(_ data: Data, _ configuration: LH5Encoder.Configuration) throws -> Data {
        var bits = LH5Encoder.Bits()
        for start in stride(from: 0, to: data.count, by: Self.chunk) {
            let prefix = min(start, configuration.windowSize)
            try LH5Encoder.write(data.subdata(in: (start - prefix)..<min(data.count, start + Self.chunk)), startingAt: prefix,
                                 configuration: configuration, to: &bits)
        }
        return bits.finish()
    }

    /// 圧縮した本文が入力より 1 byte 短い・同じ・1 byte 長い member。縮んだ時だけ圧縮した側を残す。digest は ccb98aa の writer の出力。
    func testOutputAroundInputSizeKeepsMethodAndBytes() throws {
        let root = try TestSupport.directory("lha-direct-boundary")
        let size = Self.chunk + (64 << 10)
        // 末尾の 0 の長さで、乱数の本文の圧縮後の長さを 1 byte ずつ変える。
        let cases: [(method: LHACompressionMethod, difference: Int, zeros: Int, digest: String)] = [
            (.lh5, -1, 1824, "c90f3e2dfe8bcaf68f93fbadb6d01b8859d11b6a53ac809964b670c5b90be901"),
            (.lh5, 0, 1823, "2caaee3b5abec2b3ba0487bca5dbfa7acf5e9f2a25156f183e62a620f60806d8"),
            (.lh5, 1, 1822, "2f0653ed47d9b2219700dacccc4e901ba93233b11ebc132c3fe991f4a3a3df48"),
            (.lh6, -1, 2043, "cce65e15b5c1bb84790302de79097a66a7507e94ad1cf8c0edebdc7d9ce23a6b"),
            (.lh6, 0, 2042, "f40d6fdd2a40ebd48cd2247bc7bef749ee66ed6696617d3044c8e8d19f3ebb2c"),
            (.lh6, 1, 2041, "ee04a4f2365206fcf725b03a723617468bf99e2e7ac815de2046fe98fc3408d7"),
            (.lh7, -1, 2593, "8a40370162e34974872b532c0bf9ba975f6a75dd5bc9e8e02e69ea30b9c15d55"),
            (.lh7, 0, 2592, "6850f618da5bdacbd0722f1c80f00f1cfad82aa6650a5346775e829b91a306b3"),
            (.lh7, 1, 2591, "a2ab4f03ce1552d2d59a685858a8b971bfe6e155f1742364db32424129d574e8")
        ]
        let after = ExpectedEntry(name: "after", data: Data([66]))
        let last = try LHAWriterParallelTests.serialMember(after.data, name: after.name) + Data([0])
        for (method, difference, zeros, digest) in cases {
            let label = "\(method), \(difference)"
            let configuration = LH5Encoder.Configuration(method: method, level: 6)
            let item = ExpectedEntry(name: "data.bin", data: LHATestSupport.random(size - zeros) + Data(count: zeros))
            let compressed = try stream(item.data, configuration)
            XCTAssertEqual(compressed.count - size, difference, label)
            let payload = difference < 0 ? compressed : item.data
            let entry = try LHARecords.Entry(name: item.name, mode: 0o100644, size: UInt64(size), date: TestSupport.date)
            let member = try entry.header(method: difference < 0 ? method.headerMethod : "-lh0-", packedSize: UInt32(payload.count),
                                          crc: LHACRC16.update(0, item.data)) + payload
            XCTAssertEqual(self.digest(member), digest, label)
            let options = WriterOptions(lhaMethod: method)
            for route in Route.allCases {
                XCTAssertTrue(try write([item, after], options: options, route: route, in: root) == member + last, "\(label), \(route)")
            }
            XCTAssertTrue(try write([item], options: options, route: .window, in: root) == member + Data([0]), "\(label), lone")
        }
    }

    /// 大きさの区分・方式・level のどれでも、経路に依らず同じ byte を書く。digest は ccb98aa の writer の出力。
    func testEveryRouteWritesTheSameFrozenBytes() throws {
        let root = try TestSupport.directory("lha-direct-routes")
        let items: [ExpectedEntry] = [
            .init(name: "before.txt", data: Data("before".utf8)),
            .init(name: "text.txt", data: Self.text(Self.chunk + 345_678)),
            .init(name: "random.bin", data: LHATestSupport.random(Self.chunk + 65_537)),
            .init(name: "folder/", kind: .directory, permissions: 0o755),
            .init(name: "folder/masked.bin", data: LHATestSupport.random(2 * Self.chunk + 1, alphabetMask: 31), permissions: 0o600),
            .init(name: "exact.bin", data: LHATestSupport.random(Self.chunk)),
            .init(name: "after.txt", data: Data(repeating: 67, count: 1000))
        ]
        let cases: [(method: LHACompressionMethod, level: Int, digest: String)] = [
            (.lh5, 1, "7061024e095a0580ad0d7cb5009436567264a020b0e35d5b575d3bdd25cd3a3b"),
            (.lh5, 6, "5cf264559db3759c8ea6a6769deb56c41d3228d2807ac0dc6e2810163958baca"),
            (.lh5, 9, "28824298271cb0238ff22f1ad6eed166f2e8a2fa7bc2c8d338655ebf15192fe7"),
            (.lh6, 1, "1d7d9f0ae829ba2c5165c6d7ad0000a303e4047275b5687ef5db9eeca0c202e9"),
            (.lh6, 6, "40036edd46b894709c181e45eba49fbc23cb1100506f27186ed490e876edc1dd"),
            (.lh6, 9, "83b46576cf0053a0e7c25156b6a8effcc90dc194ed7b10dccd2912d0fbdd1128"),
            (.lh7, 1, "15fd6721f0519a3d5d7861930939bf52164198e7e2686ec29fec4cdc83e36705"),
            (.lh7, 6, "f9e6f9dc99d90eb14afcd0aea3c872c35ecd29abd203d0a69798ec4da1484590"),
            (.lh7, 9, "29ad3998d6f72346562a81d862da544d7146f89a2fc1e5388e942261044f7f9f")
        ]
        for (method, level, digest) in cases {
            let label = "\(method), level=\(level)", options = WriterOptions(lhaMethod: method, lhaLevel: level)
            let expected = try write(items, options: options, route: .serial, in: root)
            XCTAssertEqual(self.digest(expected), digest, label)
            let members = try LHABytes(expected).members
            let compressed = method.headerMethod
            XCTAssertEqual(members.map(\.method), ["-lh0-", compressed, "-lh0-", "-lhd-", compressed, "-lh0-", compressed], label)
            XCTAssertTrue(try write(items, options: options, route: .window, in: root) == expected, "\(label), window")
            // 残りの経路は level を同じ設定で渡すだけなので、既定の level で比べる。
            guard level == 6 else { continue }
            XCTAssertTrue(try write(items, options: options, route: .streamed, in: root) == expected, "\(label), streamed")
            for (item, member) in zip(items, members) where item.data.count > Self.chunk {
                let lone = try write([item], options: options, route: .window, in: root)
                XCTAssertTrue(lone == member.header + member.payload + Data([0]), "\(label), \(item.name), lone")
            }
        }
    }

    /// 作られた scratch。fd の番号は閉じた後に使い回されるので inode と組で覚える。
    private struct Scratch {
        let descriptor: Int32
        let inode: ino_t

        init(_ descriptor: Int32) {
            var info = stat()
            XCTAssertEqual(fstat(descriptor, &info), 0)
            self.descriptor = descriptor
            inode = info.st_ino
        }

        var isOpen: Bool {
            var info = stat()
            return fstat(descriptor, &info) == 0 && info.st_ino == inode
        }
    }

    /// 後続の無い member は呼出側の task で圧縮する。最初の片を scratch へ書いた時に取り消すと、残りを圧縮せずに片付ける。
    func testCancellationAfterFirstPieceOfLoneMemberLeavesNothing() async throws {
        let root = try TestSupport.directory("lha-direct-cancel-lone")
        let data = LHATestSupport.random(5 * Self.chunk + 1, alphabetMask: 31)
        for threads in [2, 4] {
            let created = Mutex<[Scratch]>([]), writes = Mutex(0)
            let task = Task.detached {
                try ScratchFile.$testingCreated.withValue({ fd in created.withLock { $0.append(Scratch(fd)) } }) {
                    let writer = try ArchiveWriter.create(url: root.appendingPathComponent("archive.lzh"), format: .lha,
                                                          options: .init(compressionThreads: threads))
                    try writer.add(data: data, as: "lone")
                    try ZipCopyEngine.$writeObserver.withValue({ _, _ in
                        writes.withLock { $0 += 1 }
                        withUnsafeCurrentTask { $0?.cancel() }
                    }) { try writer.finish() }
                }
            }
            do { try await task.value; XCTFail("cancelled writer succeeded") }
            catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            XCTAssertEqual(writes.withLock { $0 }, 1, "threads=\(threads)")
            XCTAssertEqual(created.withLock { $0.map(\.isOpen) }, [false], "threads=\(threads)")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        }
    }

    /// 項目 worker が圧縮している間に取り消しても、worker の終了を待って全ての scratch を閉じる。
    func testCancellationDuringWindowMembersLeavesNothing() async throws {
        let root = try TestSupport.directory("lha-direct-cancel-window")
        let data = LHATestSupport.random(4 * Self.chunk + 1, alphabetMask: 31)
        let created = Mutex<[Scratch]>([])
        let task = Task.detached {
            try ScratchFile.$testingCreated.withValue({ fd in created.withLock { $0.append(Scratch(fd)) } }) {
                let writer = try ArchiveWriter.create(url: root.appendingPathComponent("archive.lzh"), format: .lha,
                                                      options: .init(compressionThreads: 4))
                for index in 0..<3 { try writer.add(data: data, as: "member-\(index)") }
                withUnsafeCurrentTask { $0?.cancel() }
                try writer.finish()
            }
        }
        do { try await task.value; XCTFail("cancelled writer succeeded") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let scratches = created.withLock { $0 }
        XCTAssertGreaterThanOrEqual(scratches.count, 3)
        XCTAssertFalse(scratches.contains(where: \.isOpen))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    /// scratch の容量不足は、単独の member では finish、後続があれば次の追加で返る。
    func testScratchFailureKeepsErrorAndRemovesOutput() throws {
        let root = try TestSupport.directory("lha-direct-scratch-failure")
        let data = Data(repeating: 65, count: Self.chunk + 1)
        let url = root.appendingPathComponent("archive.lzh")
        for lone in [true, false] {
            let writer = try ArchiveWriter.create(url: url, format: .lha, options: .init(compressionThreads: 4))
            try writer.add(data: data, as: "first")
            try ScratchFile.$testingFreeSpaceReserve.withValue(.max) {
                XCTAssertThrowsError(try lone ? writer.finish() : writer.add(data: data, as: "second")) {
                    XCTAssertEqual($0 as? WriterError, .io(operation: "free space", code: ENOSPC), "lone=\(lone)")
                }
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [], "lone=\(lone)")
        }
    }

    private func entry(_ data: Data) throws -> LHARecords.Entry {
        try LHARecords.Entry(name: "data", mode: 0o100644, size: UInt64(data.count), date: TestSupport.date)
    }

    private func encode(_ data: Data, threads: Int, cancellation: CompressionCancellation = .init(), in root: URL) throws -> LHAEncodedMember {
        let spool = try OrderedEntrySpool(directory: root, tag: "lha-entry", diskBacked: true)
        // 1 MiB を超える member は片の圧縮だけを使い、差し替えた encoder を呼ばない。
        let job = try LHAEntryCompressionJob(entry: entry(data), data: data, spool: spool, threads: threads,
                                             encoder: { _ in throw WriterError.compression(-77) })
        return try LHAEntryCompressor.encode(job, configuration: .init(), cancellation: cancellation)
    }

    /// 入力は既にメモリにあるので、scratch へ書くのは圧縮した byte だけ。member ごとに一つを作り、書き終えると閉じる。
    /// 並列数 1 の乱数は最後の片を読む前に圧縮をやめるので、header の CRC に読み残した byte も入ることを確かめる。
    func testWindowMembersWriteOnlyCompressedBytesToScratch() throws {
        let root = try TestSupport.directory("lha-direct-scratch")
        let text = Self.text(3 * Self.chunk + 17), random = LHATestSupport.random(2 * Self.chunk + 17)
        let created = Mutex<[Scratch]>([])
        try ScratchFile.$testingCreated.withValue({ fd in created.withLock { $0.append(Scratch(fd)) } }) {
            let items = [text, random, text].enumerated().map { ExpectedEntry(name: "member-\($0)", data: $1) }
            let archive = try write(items + [.init(name: "after", data: Data([66]))], options: .init(), route: .window, in: root)
            XCTAssertEqual(try LHABytes(archive).members.map(\.method), ["-lh5-", "-lh0-", "-lh5-", "-lh0-"])
        }
        XCTAssertEqual(created.withLock { $0.map(\.isOpen) }, [false, false, false])
        let compressed = try stream(text, .init())
        let compressedHeader = try entry(text).header(method: "-lh5-", packedSize: UInt32(compressed.count), crc: LHACRC16.update(0, text))
        let storedHeader = try entry(random).header(method: "-lh0-", packedSize: UInt32(random.count), crc: LHACRC16.update(0, random))
        for threads in [1, 2] {
            let written = Mutex(0)
            try ZipCopyEngine.$writeObserver.withValue({ _, count in written.withLock { $0 += count } }) {
                let member = try encode(text, threads: threads, in: root)
                XCTAssertEqual(member.method, "-lh5-")
                XCTAssertEqual(member.dataLength, UInt64(compressed.count))
                XCTAssertEqual(member.header, compressedHeader, "threads=\(threads)")
                guard case let .spool(spool) = member.body else { return XCTFail("compressed member left its spool") }
                var body = Data()
                try spool.forEachChunk { body.append($0) }
                XCTAssertTrue(body == compressed, "threads=\(threads)")
                spool.close()
            }
            XCTAssertEqual(written.withLock { $0 }, compressed.count, "threads=\(threads)")
            let stored = try encode(random, threads: threads, in: root)
            XCTAssertEqual(stored.method, "-lh0-")
            XCTAssertEqual(stored.dataLength, UInt64(random.count))
            XCTAssertEqual(stored.header, storedHeader, "threads=\(threads)")
            guard case let .memory(body) = stored.body else { return XCTFail("stored member was copied to a spool") }
            XCTAssertTrue(body == random, "threads=\(threads)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    /// writer の abort は worker の取消しに同じ印を使う。次の片を渡す前に止まり、spool を閉じる。
    func testCancellationBetweenPiecesReleasesSpool() throws {
        let root = try TestSupport.directory("lha-direct-cancel-pieces")
        let data = LHATestSupport.random(5 * Self.chunk + 1, alphabetMask: 31)
        for threads in [1, 2] {
            let created = Mutex<[Scratch]>([]), writes = Mutex(0), cancellation = CompressionCancellation()
            try ScratchFile.$testingCreated.withValue({ fd in created.withLock { $0.append(Scratch(fd)) } }) {
                try ZipCopyEngine.$writeObserver.withValue({ _, _ in
                    writes.withLock { $0 += 1 }
                    cancellation.cancel()
                }) {
                    XCTAssertThrowsError(try encode(data, threads: threads, cancellation: cancellation, in: root)) {
                        XCTAssertTrue($0 is CancellationError, "\($0)")
                    }
                }
            }
            XCTAssertEqual(writes.withLock { $0 }, 1, "threads=\(threads)")
            XCTAssertEqual(created.withLock { $0.map(\.isOpen) }, [false], "threads=\(threads)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    /// 後続の無い member も圧縮を終えてから書く。圧縮の間、出力へ raw byte を先に書かない。
    func testLoneMemberReachesOutputOnlyAfterCompression() throws {
        let root = try TestSupport.directory("lha-direct-lone-output")
        let url = root.appendingPathComponent("archive.lzh")
        for data in [Self.text(3 * Self.chunk + 17), LHATestSupport.random(2 * Self.chunk + 17)] {
            let writer = try ArchiveWriter.create(url: url, format: .lha, options: .init(compressionThreads: 4))
            let output = try writer.duplicateOutput()
            defer { try? output.close() }
            try writer.add(data: data, as: "lone", modificationDate: TestSupport.date)
            let descriptor = output.fileDescriptor, sizes = Mutex<[off_t]>([])
            try ZipCopyEngine.$writeObserver.withValue({ _, _ in
                var info = stat()
                XCTAssertEqual(fstat(descriptor, &info), 0)
                sizes.withLock { $0.append(info.st_size) }
            }) { try writer.finish() }
            XCTAssertGreaterThan(sizes.withLock { $0.count }, 1)
            XCTAssertEqual(Set(sizes.withLock { $0 }), [0])
            let reader = try ArchiveReader.open(url: url)
            XCTAssertTrue(try reader.read(reader.entries[0]) == data)
            try FileManager.default.removeItem(at: url)
        }
    }

    private static func text(_ count: Int) -> Data {
        var result = Data(), line = 0
        while result.count < count {
            result.append(Data("line \(line &* 7919 % 10_007): the writer keeps \(line % 97) members in order\n".utf8))
            line += 1
        }
        return result.prefix(count)
    }
}
