import Foundation

/// tar・圧縮 tar・LHA・7z の updater が共有する session。状態の遷移、予約の台帳、末尾追加の writer を持つ。
/// callback の中から同じ updater が呼ばれても状態を読み書きできるよう、struct ではなく class にする。
/// 失敗時の始末は updater ごとに違う。保持すると updater との循環参照になるので、cleanup は操作のたびに受け取る。
/// thread-safe ではない。失敗した session は再利用できない。
final class UpdaterSession {
    enum State { case adding, committing, committed, failed }
    private(set) var state = State.adding
    let ledger: EntryEditLedger
    /// 最初の追加で作る。commit は追加を閉じた後に、cleanup は出力を破棄する前に手放す。
    var writer: ArchiveWriter?
    private var additionsClosed = false
    // 予約が変えた名前を、writer の衝突検査へまだ渡していない。
    private var writerPathsNeedRefresh = false

    init(ledger: EntryEditLedger) { self.ledger = ledger }

    /// body か取消しの error は session を失敗にし、cleanup の後にそのまま返す。
    /// commit 中の再入は失敗だけを記録する。始末は、commitProgress で失敗に気付いた外側の commit が行う。
    func perform(cleanup: () -> Void, _ body: () throws -> Void) throws {
        guard state == .adding else {
            if state == .committing { state = .failed }
            throw UpdaterError.invalidState
        }
        do { try Task.checkCancellation(); try body() }
        catch { state = .failed; cleanup(); throw error }
    }

    func performAddition(cleanup: () -> Void, _ body: () throws -> Void) throws {
        try checkAdditionsOpen()
        try perform(cleanup: cleanup, body)
    }

    /// 閉じた後の追加は invalidState。session は失敗にしない。
    func checkAdditionsOpen() throws {
        guard !additionsClosed else { throw UpdaterError.invalidState }
    }

    /// 成功後の再呼出しは何もしない。
    func commit(cleanup: () -> Void, _ body: () throws -> Void) throws {
        if state == .committed { return }
        try perform(cleanup: cleanup) {
            state = .committing
            try body()
            state = .committed
        }
    }

    /// commit の進捗の通知。callback の中の再入で session が失敗していれば、続きを書かずに invalidState を返す。
    func commitProgress(_ progress: ((ArchiveUpdater.CommitProgress) throws -> Void)?)
        -> (ArchiveUpdater.CommitProgress) throws -> Void {
        { update in
            try progress?(update)
            guard self.state == .committing else { throw UpdaterError.invalidState }
        }
    }

    // 以下は perform の body の中で呼ぶ。

    /// 追加を閉じる。drainsWriter は、writer が待ちの入力を溜める形式（LHA / 7z）で true にして出力させる。
    /// 溜めない形式と、まだ追加の無い session は (0, 0) を二度通知する。
    func closeAdditions(drainsWriter: Bool, progress: ((ArchiveUpdater.CommitProgress) throws -> Void)?) throws {
        additionsClosed = true
        if drainsWriter, let writer { try writer.finishAdditions(progress: progress) }
        else {
            let meter = CommitProgressMeter(total: 0, progress: progress)
            try meter.start()
            try meter.finish()
        }
    }

    func remove(_ indices: [Int]) throws {
        try ledger.remove(indices, appendedBy: writer)
        writerPathsNeedRefresh = true
    }

    /// 正規化した名前を返す。
    @discardableResult
    func rename(_ index: Int, to path: String, format: ArchiveFormat) throws -> String {
        let name = try ledger.rename(index, to: path, format: format, appendedBy: writer)
        writerPathsNeedRefresh = true
        return name
    }

    /// 最初の追加では make が今の台帳の名前で writer を作る。その後は、予約が名前を変えていたときだけ渡し直す。
    func preparedWriter(make: () throws -> ArchiveWriter) throws -> ArchiveWriter {
        if let writer {
            if writerPathsNeedRefresh { writer.replaceExistingPaths(ledger.existingPaths); writerPathsNeedRefresh = false }
            return writer
        }
        let writer = try make()
        self.writer = writer; writerPathsNeedRefresh = false
        return writer
    }
}

/// SegmentedArchiveOutput の結果をそのままの語で公開する CommitStrategy。tar と LHA が使う。
protocol SegmentedUpdaterStrategy {
    static var unchanged: Self { get }
    static var inPlacePatch: Self { get }
    static var appendOnly: Self { get }
    static var splice: Self { get }
    static var sequential: Self { get }
    static var relocatedAppend: Self { get }
}

extension SegmentedUpdaterStrategy {
    /// 共有 engine の戦略を updater の戦略に写す。engine には追加だけに見える commit でも、削除や header 変更を含めば splice。
    init(_ shared: SegmentCommitStrategy, appendWasSplice: Bool) {
        switch shared {
        case .unchanged: self = .unchanged
        case .inPlacePatch: self = .inPlacePatch
        case .appendOnly: self = appendWasSplice ? .splice : .appendOnly
        case .splice: self = .splice
        case .sequential: self = .sequential
        case .relocatedAppend: self = .relocatedAppend
        }
    }
}
