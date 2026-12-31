import Foundation
import Darwin
import XCTest
@testable import GyoshukuKit

final class TarWriterBufferTests: XCTestCase {
    func testBatchFlushesAtCallbacksAndReturnWithIdenticalBytes() throws {
        let root = try TestSupport.directory("r2-tar-buffer")
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try BatchAdditionTestSupport.small(root, count: 8, size: 65_537)
        var baseline: Data?
        for mode in 0..<3 {
            let output = root.appendingPathComponent("\(mode).tar")
            let writer = try ArchiveWriter.create(url: output, format: .tar)
            if mode == 0 { try BatchAdditionTestSupport.singles(writer, items) }
            else {
                var lastSize = 0
                try writer.add(items, events: mode == 1 ? nil : { event in
                    if case .didFinish = event {
                        let size = try Data(contentsOf: output).count
                        XCTAssertGreaterThan(size, lastSize)
                        lastSize = size
                    }
                })
                XCTAssertGreaterThan(try Data(contentsOf: output).count, 8 * 65_537)
            }
            try writer.finish()
            let bytes = try Data(contentsOf: output)
            if let baseline { XCTAssertEqual(bytes, baseline) } else { baseline = bytes }
            let expected = try items.map { ExpectedEntry(name: $0.path, data: try Data(contentsOf: $0.sourceURL!)) }
            try TestSupport.assertKaitoKitRoundTrip(output, expected: expected)
            try TestSupport.run(ReferenceTool.sevenZip, ["t", output.path], in: root, log: "7zz-\(mode)")
        }
    }

    func testDelayedWriteFailureBelongsToFirstUnwrittenAddition() throws {
        let root = try TestSupport.directory("r2-tar-buffer-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try BatchAdditionTestSupport.small(root, count: 8, size: 1_024)
        let output = root.appendingPathComponent("read-only.tar")
        try Data().write(to: output)
        let handle = try FileHandle(forReadingFrom: output)
        let tar = TarWriter(output: handle, url: output, compressor: nil)
        let writer = ArchiveWriter(output: handle, url: output, format: .tar,
                                   options: .init(compressionThreads: 4), tarWriter: tar)
        XCTAssertThrowsError(try writer.add(items, events: nil)) {
            let failure = $0 as? ArchiveAdditionError
            XCTAssertEqual(failure?.index, 0)
            XCTAssertEqual(failure?.path, items[0].path)
            XCTAssertEqual(failure?.sourceURL, items[0].sourceURL)
        }
        XCTAssertThrowsError(try writer.finish())
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    // MARK: updater の末尾追加（位置・区切りの記録・書込の通知・容量の計上を全て使う）

    private static let spaceFailure = WriterError.io(operation: "free space", code: ENOSPC)

    /// 書込量の計上。呼ばれた時点のファイルには、計上済みの byte だけがあることを確かめる。
    private final class Accounting {
        static let start = 1_536
        let output: URL, limit: Int
        private(set) var accepted = 0, calls = 0
        init(_ output: URL, limit: Int = .max) throws {
            self.output = output
            self.limit = limit
            try Data(repeating: 0x5a, count: Self.start).write(to: output)
        }
        func willWrite(_ count: Int) throws {
            XCTAssertEqual(Int(try ZipEditTestSupport.info(output).st_size), Self.start + accepted)
            guard count > 0 else { return }
            guard accepted + count <= limit else { throw TarWriterBufferTests.spaceFailure }
            accepted += count
            calls += 1
        }
        func writer() throws -> ArchiveWriter {
            try ArchiveWriter.tarAppend(output: FileHandle(forUpdating: output), url: output, at: UInt64(Self.start),
                                        options: .init(compressionThreads: 4), existingPaths: [],
                                        recordsMemberLayout: true, willWrite: willWrite)
        }
    }

    func testAppendKeepsBytesLayoutsAndContiguousWrites() throws {
        let root = try TestSupport.directory("tar-append-observed")
        defer { try? FileManager.default.removeItem(at: root) }
        var items = try BatchAdditionTestSupport.fixture(root, full: false)
        // 先の三つは、header と本文の合計が 256 KiB の 512 byte 手前・ちょうど・1 byte 超過になる。
        for size in [261_120, 261_632, 261_633, 262_143, 262_144, 262_145, 524_288, 1_048_577] {
            let url = try AdditionProgressTestSupport.file(root, "chunk-\(size)", size: size)
            items.append(.init(path: url.lastPathComponent, source: .contents(of: url)))
        }
        items.append(.init(path: "tree", source: .contents(of: root.appendingPathComponent("input"))))
        let reference = root.appendingPathComponent("reference.tar")
        let plain = try ArchiveWriter.create(url: reference, format: .tar)
        try BatchAdditionTestSupport.singles(plain, items)
        try plain.finish()
        let expected = try Data(contentsOf: reference)
        let start = Accounting.start
        let members = try TarChunkCutterTestSupport.members(in: expected)
            .map { [$0.groupStart, $0.dataStart, $0.end].map { UInt64($0 + start) } }
        for mode in 0..<3 {
            let accounting = try Accounting(root.appendingPathComponent("append-\(mode).tar")), writes = IOEvents()
            let writer = try accounting.writer()
            let end = try ZipCopyEngine.$writeObserver.withValue(writes.write) {
                if mode == 0 { try BatchAdditionTestSupport.singles(writer, items) }
                else { try writer.add(items, events: mode == 1 ? nil : { _ in }) }
                return try writer.endAppendedMembers()
            }
            let bytes = try Data(contentsOf: accounting.output)
            XCTAssertEqual(end, UInt64(bytes.count))
            XCTAssertEqual(bytes.prefix(start), Data(repeating: 0x5a, count: start))
            XCTAssertTrue(bytes.dropFirst(start) == expected.prefix(bytes.count - start), "mode \(mode)")
            XCTAssertEqual(writer.appendedTarMemberLayouts.map { [$0.groupStart, $0.dataStart, $0.end] }, members)
            // 通知した範囲は書いた順に隙間なく続き、追加した範囲と計上した量に一致する。
            var cursor = UInt64(start)
            for range in writes.ranges where !range.isEmpty {
                XCTAssertEqual(range.lowerBound, cursor)
                cursor = range.upperBound
            }
            XCTAssertEqual(cursor, end)
            XCTAssertEqual(writes.bytes, UInt64(accounting.accepted))
        }
    }

    func testAppendSpaceFailureIsAttributedAndWritesNothingMore() throws {
        let root = try TestSupport.directory("tar-append-space")
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try BatchAdditionTestSupport.small(root, count: 6, size: 1_024)
        for (limit, index) in [(0, 0), (3 * 1_536 + 600, 3)] {
            let accounting = try Accounting(root.appendingPathComponent("batch-\(index).tar"), limit: limit)
            let writer = try accounting.writer()
            XCTAssertThrowsError(try writer.add(items, events: { _ in })) {
                let failure = $0 as? ArchiveAdditionError
                XCTAssertEqual(failure?.index, index)
                XCTAssertEqual(failure?.path, items[index].path)
                XCTAssertEqual(failure?.sourceURL, items[index].sourceURL)
                XCTAssertEqual(failure?.underlying as? WriterError, Self.spaceFailure)
            }
            XCTAssertThrowsError(try writer.endAppendedMembers()) { XCTAssertEqual($0 as? WriterError, .invalidState) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: accounting.output.path))
        }
        // 項目別の追加の失敗は包まない。
        let accounting = try Accounting(root.appendingPathComponent("single.tar"), limit: 0)
        let writer = try accounting.writer()
        XCTAssertThrowsError(try {
            try writer.add(data: Data([1]), as: "single", modificationDate: TestSupport.date)
            _ = try writer.endAppendedMembers()
        }()) { XCTAssertEqual($0 as? WriterError, Self.spaceFailure) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: accounting.output.path))
    }

    func testCompressedUpdaterSpaceFailureDuringAppend() throws {
        let root = try TestSupport.directory("tar-append-scratch-space")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try CompressedTarTestSupport.fixture(root, .tarGzip, large: false), work = try TestSupport.work(in: root)
        let items = try BatchAdditionTestSupport.small(root, count: 3)
        let editor = try CompressedTarUpdater.open(reader: CompressedTarTestSupport.open(source),
                                                   output: work.appendingPathComponent("out.tgz"), format: .tarGzip)
        // 作業ファイルを先に作り、作成時ではなく追加の計上で失敗させる。
        try editor.add(data: Data([1]), as: "first")
        XCTAssertThrowsError(try ScratchFile.$testingFreeSpaceReserve.withValue(.max) { try editor.add(items, events: nil) }) {
            let failure = $0 as? ArchiveAdditionError
            XCTAssertEqual(failure?.index, 0)
            XCTAssertEqual(failure?.sourceURL, items[0].sourceURL)
            XCTAssertEqual(failure?.underlying as? WriterError, Self.spaceFailure)
        }
        XCTAssertThrowsError(try editor.commit()) { XCTAssertEqual($0 as? UpdaterError, .invalidState) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [])
    }

    // 256 KiB ちょうどの file は本文を直接書き、長さ 0 の padding で終わる。
    func testWriteFailureAfterFullChunkBelongsToNextAddition() throws {
        let root = try TestSupport.directory("tar-buffer-full-chunk")
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try [262_144, 1_024].map { size in
            let url = try AdditionProgressTestSupport.file(root, "file-\(size)", size: size)
            return ArchiveAddition(path: url.lastPathComponent, source: .contents(of: url))
        }
        for appending in [false, true] {
            let output = root.appendingPathComponent("\(appending).tar")
            try Data().write(to: output)
            let handle = try FileHandle(forWritingTo: output)
            let tar = TarWriter(output: handle, url: output, compressor: nil, recordsMemberLayout: appending,
                                observesWrites: appending, willWrite: appending ? { _ in } : nil)
            let writer = ArchiveWriter(output: handle, url: output, format: .tar,
                                       options: .init(compressionThreads: 4), tarWriter: tar)
            XCTAssertThrowsError(try writer.add(items, events: { event in
                guard event == .didFinish(index: 0) else { return }
                let descriptor = Darwin.open(output.path, O_RDONLY | O_CLOEXEC)
                defer { Darwin.close(descriptor) }
                XCTAssertEqual(dup2(descriptor, handle.fileDescriptor), handle.fileDescriptor)
            })) {
                let failure = $0 as? ArchiveAdditionError
                XCTAssertEqual(failure?.index, 1, "appending: \(appending)")
                XCTAssertEqual(failure?.path, items[1].path, "appending: \(appending)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testAppendCoalescesSmallMembers() throws {
        let root = try TestSupport.directory("tar-append-coalesced")
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try BatchAdditionTestSupport.small(root, count: 600, size: 1_024), total = items.count * 1_536
        // 一括追加は 256 KiB ごと、項目ごとに通知する一括追加と項目別の追加は一項目に一度だけ書く。
        for (mode, limit) in [(total + IOChunk.size - 1) / IOChunk.size + 1, items.count, items.count].enumerated() {
            let accounting = try Accounting(root.appendingPathComponent("\(mode).tar")), writes = IOEvents()
            let writer = try accounting.writer()
            try ZipCopyEngine.$writeObserver.withValue(writes.write) {
                if mode == 2 { try BatchAdditionTestSupport.singles(writer, items) }
                else { try writer.add(items, events: mode == 0 ? nil : { _ in }) }
                XCTAssertEqual(try writer.endAppendedMembers(), UInt64(Accounting.start + total))
            }
            XCTAssertEqual(writes.bytes, UInt64(total))
            XCTAssertEqual(writes.events.count, accounting.calls)
            XCTAssertLessThanOrEqual(accounting.calls, limit, "mode \(mode)")
        }
    }

    // 項目別の追加は戻る前に書き終え、書込の失敗もその呼出しで返す。
    func testPerItemAppendIsWrittenBeforeReturning() throws {
        let root = try TestSupport.directory("tar-append-per-item")
        defer { try? FileManager.default.removeItem(at: root) }
        let accounting = try Accounting(root.appendingPathComponent("out.tar"), limit: 1_536), writes = IOEvents()
        let writer = try accounting.writer()
        try ZipCopyEngine.$writeObserver.withValue(writes.write) {
            for (index, name) in ["first/", "second/", "third/"].enumerated() {
                try writer.addDirectory(name, modificationDate: TestSupport.date, ownerIDs: nil)
                XCTAssertEqual(accounting.accepted, (index + 1) * 512)
                XCTAssertEqual(writes.bytes, UInt64(accounting.accepted))
                XCTAssertEqual(Int(try ZipEditTestSupport.info(accounting.output).st_size), Accounting.start + accounting.accepted)
            }
            XCTAssertThrowsError(try writer.add(data: Data([1]), as: "fourth", modificationDate: TestSupport.date)) {
                XCTAssertEqual($0 as? WriterError, Self.spaceFailure)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: accounting.output.path))
    }

    // 溜めた分の計上に失敗したら、前の書き出しまでで止め、まだ書いていない最初の項目へ帰属させる。
    func testAppendSpaceFailureStopsAtPreviousFlush() throws {
        let root = try TestSupport.directory("tar-append-flush-space")
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try BatchAdditionTestSupport.small(root, count: 400, size: 1_024)
        let accounting = try Accounting(root.appendingPathComponent("out.tar"), limit: 300_000), writes = IOEvents()
        let writer = try accounting.writer()
        XCTAssertThrowsError(try ZipCopyEngine.$writeObserver.withValue(writes.write) { try writer.add(items, events: nil) }) {
            let failure = $0 as? ArchiveAdditionError
            XCTAssertEqual(failure?.index, accounting.accepted / 1_536)
            XCTAssertEqual(failure?.index, 170)
            XCTAssertEqual(failure?.underlying as? WriterError, Self.spaceFailure)
        }
        XCTAssertEqual(accounting.calls, 1)
        // 170 項目と次の項目の header まで。まだ書いていない最初の byte は 170 番の本文になる。
        XCTAssertEqual(accounting.accepted, 261_632)
        XCTAssertEqual(writes.ranges, [UInt64(Accounting.start)..<UInt64(Accounting.start + accounting.accepted)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: accounting.output.path))
    }

    // folder を追加した時の、溜めた分の失敗の帰属。index と path は追加した項目のまま、
    // sourceURL はまだ書いていない最初の byte を渡した子孫になる。folder 自身の header なら、追加した folder を返す。
    func testAppendFlushFailureInsideFolderReportsDescendant() throws {
        let root = try TestSupport.directory("tar-append-folder-space")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let children = try BatchAdditionTestSupport.small(folder, count: 400, size: 1_024).map { $0.sourceURL!.lastPathComponent }.sorted()
        let item = ArchiveAddition(path: "added", source: .contents(of: folder))
        // 512 + 400 * 1,536 byte は三度に分けて書く。最初と途中の書き出し、再帰を終えた後の最後の書き出しで失敗させる。
        // 三度の書き出しは、folder の header、名前順で 170 番の本文、341 番の header から始まる。
        for (limit, source) in [(0, folder), (262_144, folder.appendingPathComponent(children[170])),
                                (524_288, folder.appendingPathComponent(children[341]))] {
            for notifies in [false, true] {
                let label = "limit \(limit), events \(notifies)"
                let accounting = try Accounting(root.appendingPathComponent("\(limit)-\(notifies).tar"), limit: limit)
                let writer = try accounting.writer()
                XCTAssertThrowsError(try writer.add([item], events: notifies ? { _ in } : nil), label) {
                    let failure = $0 as? ArchiveAdditionError
                    XCTAssertEqual(failure?.index, 0, label)
                    XCTAssertEqual(failure?.path, "added", label)
                    XCTAssertEqual(failure?.sourceURL, source, label)
                    XCTAssertEqual(failure?.underlying as? WriterError, Self.spaceFailure, label)
                }
                XCTAssertEqual(accounting.accepted, limit, label)
                XCTAssertFalse(FileManager.default.fileExists(atPath: accounting.output.path), label)
            }
        }
    }

    // 新規作成の tar も同じ。入れ子の folder の中の子孫まで帰属させ、項目別の追加の失敗は包まない。
    func testCreationFlushFailureInsideNestedFolderReportsDescendant() throws {
        let root = try TestSupport.directory("tar-create-folder-space")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("tree"), nested = folder.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let children = try BatchAdditionTestSupport.small(nested, count: 200, size: 1_024).map { $0.sourceURL!.lastPathComponent }.sorted()
        for batch in [false, true] {
            let output = root.appendingPathComponent("\(batch).tar")
            try Data().write(to: output)
            let handle = try FileHandle(forWritingTo: output)
            var accepted = 0
            let tar = TarWriter(output: handle, url: output, compressor: nil, willWrite: { count in
                guard accepted + count <= 262_144 else { throw Self.spaceFailure }
                accepted += count
            })
            let writer = ArchiveWriter(output: handle, url: output, format: .tar,
                                       options: .init(compressionThreads: 4), tarWriter: tar)
            XCTAssertThrowsError(try {
                if batch { try writer.add([.init(path: "added", source: .contents(of: folder))], events: nil) }
                else { try writer.add(contentsOf: folder, as: "added"); try writer.finish() }
            }()) { error in
                guard batch else { return XCTAssertEqual(error as? WriterError, Self.spaceFailure) }
                let failure = error as? ArchiveAdditionError
                XCTAssertEqual(failure?.index, 0)
                XCTAssertEqual(failure?.path, "added")
                // 二つの header と 170 個の file で最初の書き出しがちょうど埋まり、次は 170 番の header から始まる。
                XCTAssertEqual(failure?.sourceURL, nested.appendingPathComponent(children[170]))
                XCTAssertEqual(failure?.underlying as? WriterError, Self.spaceFailure)
            }
            XCTAssertEqual(accepted, 262_144)
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    // 書込の失敗に気付いた子孫ではなく、溜めた最初の byte を渡した子孫を返す。実際の書込の失敗でも確かめる。
    func testCreationWriteFailureReportsFirstUnwrittenDescendant() throws {
        let root = try TestSupport.directory("tar-create-folder-read-only")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("tree"), output = root.appendingPathComponent("out.tar")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        // a の最後の 255 KiB と b の header は 256 KiB に収まり、b の本文で書き出す。
        let first = try AdditionProgressTestSupport.file(folder, "a", size: 4_193_280)
        for name in ["b", "c"] { _ = try AdditionProgressTestSupport.file(folder, name, size: 1_024) }
        try Data().write(to: output)
        let handle = try FileHandle(forWritingTo: output)
        let writer = ArchiveWriter(output: handle, url: output, format: .tar, options: .init(compressionThreads: 4),
                                   tarWriter: TarWriter(output: handle, url: output, compressor: nil))
        XCTAssertThrowsError(try writer.add([.init(path: "added", source: .contents(of: folder))]) { event in
            // b の本文を読んだ時に、4 MiB の途中の進捗が届く。
            guard event == .progress(index: 0, .init(completedBytes: 4_194_304, totalBytes: 4_195_328)) else { return }
            let descriptor = Darwin.open(output.path, O_RDONLY | O_CLOEXEC)
            defer { Darwin.close(descriptor) }
            XCTAssertEqual(dup2(descriptor, handle.fileDescriptor), handle.fileDescriptor)
        }) {
            let failure = $0 as? ArchiveAdditionError
            XCTAssertEqual(failure?.index, 0)
            XCTAssertEqual(failure?.path, "added")
            XCTAssertEqual(failure?.sourceURL, first)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    // 項目ごとに通知する一括追加は、完了を通知する前にその項目まで書き終える。
    func testAppendIsWrittenBeforeEachCompletion() throws {
        let root = try TestSupport.directory("tar-append-completion")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try BatchAdditionTestSupport.small(folder, count: 200, size: 1_024)
        let large = try AdditionProgressTestSupport.file(root, "large", size: 300_000)
        let items = try BatchAdditionTestSupport.small(root, count: 2, size: 1_024)
            + [ArchiveAddition(path: "tree", source: .contents(of: folder)), .init(path: "large", source: .contents(of: large)),
               .init(path: "empty", source: .directory(modificationDate: TestSupport.date))]
        // 項目ごとの終わり。file は 1,536 byte、folder は 512 + 200 * 1,536 byte、300,000 byte の本文は 300,032 byte になる。
        let ends = [1_536, 3_072, 310_784, 611_328, 611_840]
        let accounting = try Accounting(root.appendingPathComponent("out.tar")), writes = IOEvents()
        let writer = try accounting.writer()
        var finished: [Int] = []
        try ZipCopyEngine.$writeObserver.withValue(writes.write) {
            try writer.add(items) { event in
                guard case .didFinish(let index) = event else { return }
                finished.append(index)
                XCTAssertEqual(accounting.accepted, ends[index], "\(index)")
                XCTAssertEqual(writes.bytes, UInt64(ends[index]), "\(index)")
                XCTAssertEqual(Int(try ZipEditTestSupport.info(accounting.output).st_size), Accounting.start + ends[index], "\(index)")
            }
        }
        XCTAssertEqual(finished, Array(items.indices))
        XCTAssertEqual(try writer.endAppendedMembers(), UInt64(Accounting.start + ends.last!))
    }

    // 一括追加の通知の中から項目別に追加しても、その呼出しで書き終え、書込の失敗を外側の項目の失敗として包まない。
    func testPerItemAppendInsideBatchEventIsWrittenBeforeReturning() throws {
        let root = try TestSupport.directory("tar-append-nested-item")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try BatchAdditionTestSupport.small(folder, count: 2, size: 1_024)
        let item = ArchiveAddition(path: "added", source: .contents(of: folder))
        for limit in [Int.max, 0] {
            let accounting = try Accounting(root.appendingPathComponent("\(limit).tar"), limit: limit)
            let writer = try accounting.writer()
            var nested: Result<Void, any Error>?
            let batch = Result {
                try writer.add([item]) { event in
                    // folder を項目別の追加へ戻した後の、まだ何も書いていない通知。
                    guard case .progress(index: 0, let progress) = event, progress.completedBytes == 0, nested == nil else { return }
                    nested = Result { try writer.add(data: Data([1]), as: "nested", modificationDate: TestSupport.date) }
                    XCTAssertEqual(accounting.accepted, limit == 0 ? 0 : 1_024)
                }
            }
            if limit == 0 {
                XCTAssertThrowsError(try nested?.get()) { XCTAssertEqual($0 as? WriterError, Self.spaceFailure) }
                XCTAssertThrowsError(try batch.get())
                XCTAssertFalse(FileManager.default.fileExists(atPath: accounting.output.path))
            } else {
                XCTAssertNoThrow(try XCTUnwrap(nested).get())
                XCTAssertNoThrow(try batch.get())
                XCTAssertEqual(try writer.endAppendedMembers(), UInt64(Accounting.start + 1_024 + 512 + 2 * 1_536))
            }
        }
    }
}
