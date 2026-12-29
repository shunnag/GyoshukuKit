import Foundation

/// 宣言された大きさの入力を source の closure から読む。全形式の writer の読取 loop が共有する。
///
/// 一度に要求するのは IOChunk.size まで。空の chunk と、受け取れる長さを超える chunk は、入力が宣言と違うので
/// label を付けた sourceChanged にする。取消しは read の前にだけ見る。
/// 入力の終わりを確かめる位置は writer ごとに違うので、読み終えた後の expectEnd は呼出側が置く。
/// 全項目が通る経路なので、closure の割当てと間接呼出しを足さないよう呼出側へ inline する。
enum SourceRead {
    /// 一度の read から受け取る長さの上限。
    enum Bound {
        /// 要求した長さ。
        case requested
        /// この呼出しで読む残り。要求より多く返しても、残りに収まれば受け取る。
        case remaining
    }

    /// 残り remaining byte の先頭の chunk を一つ読む。
    @inline(__always)
    static func chunk(of remaining: UInt64, label: String, bound: Bound = .requested, checksCancellation: Bool = true,
                      read: (Int) throws -> Data) throws -> Data {
        if checksCancellation { try Task.checkCancellation() }
        let requested = Int(min(UInt64(IOChunk.size), remaining))
        let bytes = try read(requested)
        let limit = switch bound {
        case .requested: UInt64(requested)
        case .remaining: remaining
        }
        guard !bytes.isEmpty, UInt64(bytes.count) <= limit else { throw WriterError.sourceChanged(label) }
        return bytes
    }

    /// count byte を読み、受け取った chunk を順に each へ渡す。
    @inline(__always)
    static func exactly(_ count: UInt64, label: String, bound: Bound = .requested, checksCancellation: Bool = true,
                        read: (Int) throws -> Data, each: (Data) throws -> Void) throws {
        var remaining = count
        while remaining > 0 {
            let bytes = try chunk(of: remaining, label: label, bound: bound, checksCancellation: checksCancellation, read: read)
            try each(bytes)
            remaining -= UInt64(bytes.count)
        }
    }

    /// count byte を読み、input の末尾へ続ける。容量は呼出側が確保する。
    @inline(__always)
    static func collect(_ count: Int, into input: inout Data, label: String, bound: Bound = .requested,
                        checksCancellation: Bool = true, read: (Int) throws -> Data) throws {
        try exactly(UInt64(count), label: label, bound: bound, checksCancellation: checksCancellation, read: read) {
            input.append($0)
        }
    }

    /// 入力に続きが無いことを、1 byte の read で確かめる。
    @inline(__always)
    static func expectEnd(label: String, read: (Int) throws -> Data) throws {
        guard try read(1).isEmpty else { throw WriterError.sourceChanged(label) }
    }
}
