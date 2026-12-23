import Foundation
import KaitoKit
import XCTest
@testable import GyoshukuKit

/// ownerIDs を渡せる四つの追加が、所有者を持てない LHA / 7z で返す error と、その後の session の状態。
/// plain と directory は updater が session に入る前に拒否し、session を失敗にしない。
/// progress と batch は writer が拒否するので、session は失敗して作業ファイルを消す。
/// tar はどの追加でも所有者を受け付ける。比較のために同じ条件で確かめる。
final class UpdaterOwnerIDsOverloadTests: XCTestCase {
    private typealias S = AdditionProgressTestSupport
    private typealias Format = GyoshukuKit.ArchiveFormat
    private static let ids = ArchiveOwnerIDs(user: 3_000_000, group: 4_000_000)
    private static let ownerless: [Format] = [.lha, .sevenZip]
    private static let formats = ownerless + [.tar]

    private enum Overload: CaseIterable {
        case plain, directory, progress, batch

        /// LHA / 7z の updater が perform の外で拒否する。session の状態と task の取消しは見ない。
        var isRefusedBeforeSession: Bool { self == .plain || self == .directory }
    }

    private final class Calls {
        var progress: [ArchiveUpdater.CommitProgress] = []
        var events: [ArchiveAdditionEvent] = []
    }

    private struct Fixture {
        let format: Format, overload: Overload
        let disk: URL, work: URL, output: URL
        let editor: any ArchiveEditing
        let calls = Calls()
        var label: String { "\(format) \(overload)" }

        init(_ name: String, _ format: Format, _ overload: Overload) throws {
            self.format = format; self.overload = overload
            let root = try TestSupport.directory("owner-ids-\(name)-\(format)-\(overload)")
            let source = try S.source(root, format: format)
            disk = try S.file(root, "disk", size: 1)
            work = try TestSupport.work(in: root)
            output = work.appendingPathComponent("output")
            editor = try S.editor(source, output: output, format: format)
        }

        func add(contentsOf url: URL? = nil) throws {
            let url = url ?? disk
            switch overload {
            case .plain: try editor.add(contentsOf: url, as: "owned", ownerIDs: ids)
            case .directory: try editor.addDirectory("owned", modificationDate: TestSupport.date, ownerIDs: ids)
            case .progress: try editor.add(contentsOf: url, as: "owned", ownerIDs: ids) { calls.progress.append($0) }
            case .batch:
                try editor.add([.init(path: "owned", source: .contents(of: url), ownerIDs: ids)]) { calls.events.append($0) }
            }
        }

        func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: work.path).sorted() }

        /// 失敗していない session は、続きの編集を受け付けて commit できる。
        func assertUsable(adding: Bool = true) throws {
            try editor.remove(entriesAt: [])
            if adding { try editor.add(data: Data([7]), as: "later", modificationDate: TestSupport.date, permissions: nil) }
            try editor.commit()
            XCTAssertEqual(try ArchiveReader.open(url: output).entries.map(\.name), adding ? ["base", "later"] : ["base"], label)
        }

        func assertFailed() throws {
            XCTAssertThrowsError(try editor.remove(entriesAt: []), label) { XCTAssertEqual($0 as? UpdaterError, .invalidState, label) }
            XCTAssertThrowsError(try editor.commit(), label) { XCTAssertEqual($0 as? UpdaterError, .invalidState, label) }
            XCTAssertEqual(try files(), [], label)
        }
    }

    private static func forEach(_ name: String, _ formats: [Format], _ body: (Fixture) throws -> Void) throws {
        for format in formats { for overload in Overload.allCases { try body(Fixture(name, format, overload)) } }
    }

    // 元の file は無い。どの追加も、file を調べる前に ownerIDs を拒否する。
    func testRefusalErrorAndSessionStateDependOnTheOverload() throws {
        try Self.forEach("refused", Self.ownerless) { fixture in
            let missing = fixture.work.appendingPathComponent("missing"), before = try fixture.files()
            XCTAssertThrowsError(try fixture.add(contentsOf: missing), fixture.label) { error in
                if fixture.overload == .batch {
                    guard let error = error as? ArchiveAdditionError else { return XCTFail("\(fixture.label): \(error)") }
                    XCTAssertEqual(error.index, 0, fixture.label)
                    XCTAssertEqual(error.path, "owned", fixture.label)
                    XCTAssertEqual(error.sourceURL, missing, fixture.label)
                    XCTAssertEqual(error.underlying as? WriterError, .unsupportedOption("ownerIDs"), fixture.label)
                } else { XCTAssertEqual(error as? WriterError, .unsupportedOption("ownerIDs"), fixture.label) }
            }
            XCTAssertEqual(fixture.calls.progress, [], fixture.label)
            XCTAssertEqual(fixture.calls.events, fixture.overload == .batch ? [.willStart(index: 0)] : [], fixture.label)
            if fixture.overload.isRefusedBeforeSession {
                XCTAssertEqual(try fixture.files(), before, fixture.label)
                try fixture.assertUsable()
            } else { try fixture.assertFailed() }
        }
    }

    func testTarAcceptsOwnersThroughEveryOverload() throws {
        try Self.forEach("accepted", [.tar]) { fixture in
            try fixture.add()
            try fixture.editor.commit()
            let entries = try ArchiveReader.open(url: fixture.output).entries
            XCTAssertEqual(entries.map(\.name), ["base", fixture.overload == .directory ? "owned/" : "owned"], fixture.label)
            XCTAssertEqual(entries.last?.formatSpecific["uid"], String(Self.ids.user), fixture.label)
            XCTAssertEqual(entries.last?.formatSpecific["gid"], String(Self.ids.group), fixture.label)
        }
    }

    // 追加を閉じた後は ownerIDs より先に invalidState になり、session は失敗しない。
    func testClosedAdditionsTakePrecedenceOverOwners() throws {
        try Self.forEach("closed", Self.formats) { fixture in
            try fixture.editor.finishAdditions(progress: nil)
            XCTAssertThrowsError(try fixture.add(), fixture.label) { XCTAssertEqual($0 as? UpdaterError, .invalidState, fixture.label) }
            try fixture.assertUsable(adding: false)
        }
    }

    func testFailedAndCommittedSessionsReportOwnersOnlyBeforeTheSession() throws {
        for commit in [false, true] {
            try Self.forEach("ended-\(commit)", Self.formats) { fixture in
                if commit { try fixture.editor.commit() }
                else { XCTAssertThrowsError(try fixture.editor.rename(entryAt: -1, to: "bad"), fixture.label) }
                let before = try fixture.files()
                XCTAssertThrowsError(try fixture.add(), fixture.label) { error in
                    if fixture.format != .tar, fixture.overload.isRefusedBeforeSession {
                        XCTAssertEqual(error as? WriterError, .unsupportedOption("ownerIDs"), fixture.label)
                    } else { XCTAssertEqual(error as? UpdaterError, .invalidState, fixture.label) }
                }
                XCTAssertEqual(try fixture.files(), before, fixture.label)
                // commit の済んだ session は成功のまま。二度目の commit は何もしない。
                if commit { try fixture.editor.commit() } else { try fixture.assertFailed() }
            }
        }
    }

    // 取り消された task でも、session に入る前の拒否は unsupportedOption のまま。
    // 続く操作の error で、session が失敗したか（invalidState）、まだ使えたか（CancellationError）を見分ける。
    func testCancellationTakesPrecedenceOnlyInsideTheSession() async throws {
        for format in Self.formats {
            for overload in Overload.allCases {
                try await Task.detached {
                    let fixture = try Fixture("cancelled", format, overload)
                    withUnsafeCurrentTask { $0?.cancel() }
                    let refused = format != .tar && overload.isRefusedBeforeSession
                    XCTAssertThrowsError(try fixture.add(), fixture.label) { error in
                        if refused { XCTAssertEqual(error as? WriterError, .unsupportedOption("ownerIDs"), fixture.label) }
                        else { XCTAssertTrue(error is CancellationError, "\(fixture.label): \(error)") }
                    }
                    XCTAssertThrowsError(try fixture.editor.remove(entriesAt: []), fixture.label) { error in
                        if refused { XCTAssertTrue(error is CancellationError, "\(fixture.label): \(error)") }
                        else { XCTAssertEqual(error as? UpdaterError, .invalidState, fixture.label) }
                    }
                    XCTAssertEqual(try fixture.files(), [], fixture.label)
                }.value
            }
        }
    }

    // callback は error を握りつぶす。session に入った追加だけが commit を失敗にする。
    func testReentrantAdditionDuringCommitFailsOnlyInsideTheSession() throws {
        try Self.forEach("commit-reentry", Self.formats) { fixture in
            let refused = fixture.format != .tar && fixture.overload.isRefusedBeforeSession
            try fixture.editor.add(data: Data([7]), as: "later", modificationDate: TestSupport.date, permissions: nil)
            var calls = 0
            func commit() throws {
                func reenter(_ update: ArchiveUpdater.CommitProgress) {
                    calls += 1
                    guard calls == 1 else { return }
                    XCTAssertThrowsError(try fixture.add(), fixture.label) { error in
                        if refused { XCTAssertEqual(error as? WriterError, .unsupportedOption("ownerIDs"), fixture.label) }
                        else { XCTAssertEqual(error as? UpdaterError, .invalidState, fixture.label) }
                    }
                }
                switch fixture.editor {
                case let editor as TarUpdater: try editor.commit(progress: reenter)
                case let editor as LHAUpdater: try editor.commit(progress: reenter)
                case let editor as SevenZipUpdater: try editor.commit(progress: reenter)
                default: XCTFail(fixture.label)
                }
            }
            if refused {
                try commit()
                XCTAssertGreaterThan(calls, 1, fixture.label)
                XCTAssertEqual(try ArchiveReader.open(url: fixture.output).entries.map(\.name), ["base", "later"], fixture.label)
            } else {
                XCTAssertThrowsError(try commit(), fixture.label) { XCTAssertEqual($0 as? UpdaterError, .invalidState, fixture.label) }
                XCTAssertEqual(calls, 1, fixture.label)
                try fixture.assertFailed()
            }
        }
    }

    // 追加の最初の通知の中で、もう一度追加する。session に入った追加は外側の追加と共有する writer を失敗にする。
    func testReentrantAdditionDuringAdditionFailsOnlyInsideTheSession() throws {
        try Self.forEach("add-reentry", Self.ownerless) { fixture in
            var calls = 0
            func add() throws {
                try fixture.editor.add(contentsOf: fixture.disk, as: "later", ownerIDs: nil) { _ in
                    calls += 1
                    guard calls == 1 else { return }
                    XCTAssertThrowsError(try fixture.add(), fixture.label) { error in
                        let error = (error as? ArchiveAdditionError)?.underlying ?? error
                        XCTAssertEqual(error as? WriterError, .unsupportedOption("ownerIDs"), fixture.label)
                    }
                }
            }
            if fixture.overload.isRefusedBeforeSession {
                try add()
                XCTAssertEqual(calls, 2, fixture.label)
                try fixture.editor.commit()
                XCTAssertEqual(try ArchiveReader.open(url: fixture.output).entries.map(\.name), ["base", "later"], fixture.label)
            } else {
                XCTAssertThrowsError(try add(), fixture.label) { XCTAssertEqual($0 as? WriterError, .invalidState, fixture.label) }
                XCTAssertEqual(calls, 1, fixture.label)
                try fixture.assertFailed()
            }
        }
    }
}
