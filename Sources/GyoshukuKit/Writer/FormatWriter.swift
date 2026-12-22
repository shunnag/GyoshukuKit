import Foundation

/// 形式ごとの writer のうち、ArchiveWriter が形式を区別せずに呼ぶ操作。
/// 項目の追加は受け取る情報が形式ごとに違うので含めず、ArchiveWriter が型で振り分ける。
protocol FormatWriter: AnyObject {
    /// 受け取ったが、まだ出力していない入力 byte。
    var pendingInputBytes: UInt64 { get }
    /// 待ちの入力を出力する。終端は書かない。didEmit には出力した分の入力 byte を渡す。
    func finishAdditions(didEmit: ((UInt64) throws -> Void)?) throws
    /// 終端を書いて出力を閉じる。
    func finish() throws
    /// 待ちの処理を捨てる。何度呼んでもよい。ZIP 以外は未完了の出力も無効にして消す。
    func abort()
    /// まとめて書くために溜めた byte を書き終える。
    func flushOutput() throws
}

extension FormatWriter {
    // 7z / LHA / Apple Archive は出力を溜めない。
    func flushOutput() throws {}
}

extension ZipWriter: FormatWriter {
    /// 新規作成の終端。updater は運ぶ CD と comment を渡す finish を直接呼ぶ。
    func finish() throws {
        try finish(existingCount: 0, comment: Data(), progress: nil) { _ in }
    }
}

extension TarWriter: FormatWriter {}

extension SevenZipWriter: FormatWriter {
    /// 一括追加の項目を worker に先読みさせるか。大きい LZMA2 入力は追加の reader と encoder の競合を避けて呼出側で読む。
    static func prefetchesBatchEntry(size: UInt64, options: WriterOptions) -> Bool {
        options.sevenZipMethod == .copy || (options.sevenZipSolid == .off && size <= 64 << 10)
    }
}

extension LHAWriter: FormatWriter {}

extension AppleArchiveWriter: FormatWriter {}
