import Foundation
import Darwin
import KaitoKit
import XCTest
@_spi(Testing) @testable import GyoshukuKit

final class TarUpdaterCancellationTests: XCTestCase {
    func testCancellationDuringCommitAndSequentialFirstAdd() async throws {
        for sequential in [false, true] {
            for duringAdd in [false, true] where sequential || !duringAdd {
                let root = try TestSupport.directory("p2-cancel-\(sequential)-\(duringAdd)")
                let source = try TarEditTestSupport.fixture(root, count: 8, size: 65536), work = try TestSupport.work(in: root)
                let before = try Data(contentsOf: source)
                let task = Task {
                    try TarUpdater.$testingDisablesClone.withValue(sequential) {
                        let editor = try TarUpdater.open(url: source, output: work.appendingPathComponent("out.tar"))
                        try editor.remove(entriesAt: [0])
                        try ZipCopyEngine.$testingBufferSize.withValue(16384) {
                            try ZipCopyEngine.$writeObserver.withValue({ _, _ in withUnsafeCurrentTask { $0?.cancel() } }) {
                                if duringAdd { try editor.add(data: Data(), as: "new") }
                                else { try editor.commit() }
                            }
                        }
                    }
                }
                do { try await task.value; XCTFail("expected cancellation") }
                catch { XCTAssertTrue(error is CancellationError, "\(error)") }
                XCTAssertEqual(try Data(contentsOf: source), before)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [])
            }
        }
    }

    // 追加した byte を書いた通知で取り消す。以後は書かず、出力も作業ファイルも残さない。
    func testCancellationAtFirstAppendedWrite() async throws {
        for format in [GyoshukuKit.ArchiveFormat.tar, .tarGzip] {
            // 0 は項目別に追加した後の commit での取消し。
            for count in [0, 1, 8] {
                let root = try TestSupport.directory("tar-append-cancel-\(format)-\(count)")
                let source = format == .tar ? try TarEditTestSupport.fixture(root)
                    : try CompressedTarTestSupport.fixture(root, format, large: false)
                let work = try TestSupport.work(in: root), before = try Data(contentsOf: source)
                let chunk = try AdditionProgressTestSupport.file(root, "chunk", size: 262_144)
                let items = try BatchAdditionTestSupport.small(root, count: count, size: 65_536)
                    + [ArchiveAddition(path: "chunk", source: .contents(of: chunk))]
                let writes = IOEvents()
                let task = Task {
                    let editor = try AdditionProgressTestSupport.editor(source, output: work.appendingPathComponent("out"), format: format)
                    if count == 0 { try editor.add(data: Data([1]), as: "single", modificationDate: nil, permissions: nil) }
                    try ZipCopyEngine.$writeObserver.withValue({ offset, count in
                        writes.write(offset, count)
                        withUnsafeCurrentTask { $0?.cancel() }
                    }) {
                        if count == 0 { try editor.commit() } else { try editor.add(items, events: nil) }
                    }
                }
                do { try await task.value; XCTFail("expected cancellation") }
                catch { XCTAssertTrue(error is CancellationError, "\(error)") }
                if count > 0 { XCTAssertEqual(writes.events.count, 1) }
                XCTAssertEqual(try Data(contentsOf: source), before)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [])
            }
        }
    }

    // 項目を書いている間の取消しは、完了を通知する前に、その追加の呼出しで返す。
    func testCancellationDuringAppendIsReportedBeforeCompletion() async throws {
        for format in [GyoshukuKit.ArchiveFormat.tar, .tarGzip] {
            for batch in [false, true] {
                let context = "\(format), batch: \(batch)"
                let root = try TestSupport.directory("tar-append-cancel-completion-\(format)-\(batch)")
                let source = format == .tar ? try TarEditTestSupport.fixture(root)
                    : try CompressedTarTestSupport.fixture(root, format, large: false)
                let work = try TestSupport.work(in: root), items = try BatchAdditionTestSupport.small(root, count: 1, size: 1_024)
                let task = Task {
                    let editor = try AdditionProgressTestSupport.editor(source, output: work.appendingPathComponent("out"), format: format)
                    try ZipCopyEngine.$writeObserver.withValue({ _, _ in withUnsafeCurrentTask { $0?.cancel() } }) {
                        if batch { try editor.add(items) { if case .didFinish = $0 { XCTFail("\(context): finished") } } }
                        else { try BatchAdditionTestSupport.singles(editor, items) }
                    }
                }
                do { try await task.value; XCTFail("\(context): expected cancellation") }
                catch { XCTAssertTrue(error is CancellationError, "\(context): \(error)") }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [], context)
            }
        }
    }

    func testProgressThrowsAndAllReentrantOperationsInvalidateCommit() throws {
        for action in 0..<6 {
            let root = try TestSupport.directory("p2-progress-\(action)")
            let source = try TarEditTestSupport.fixture(root), work = try TestSupport.work(in: root)
            let editor = try TarUpdater.open(url: source, output: work.appendingPathComponent("out.tar"))
            try editor.add(data: Data(), as: "added")
            XCTAssertThrowsError(try editor.commit { update in
                if action == 5, update.completedBytes == 0 { return }
                switch action {
                case 0, 5: throw CancellationError()
                case 1: try editor.addDirectory("nested")
                case 2: try editor.remove(entriesAt: [0])
                case 3: try editor.rename(entryAt: 0, to: "nested")
                default: try editor.commit()
                }
            }) { if action == 0 || action == 5 { XCTAssertTrue($0 is CancellationError) } else { XCTAssertEqual($0 as? UpdaterError, .invalidState) } }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [])
        }
    }
}
