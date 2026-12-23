import Foundation

// tar record や単独 file の入力を順に受け取り、一つの圧縮形式の stream として出力する。
protocol TarCompressor: AnyObject {
    var pendingInputBytes: UInt64 { get }
    func finishAdditions(didEmit: ((UInt64) throws -> Void)?, emit: (Data) throws -> Void) throws
    func beginMember(headerLength: UInt64, bodyLength: UInt64)
    func beginEndOfArchive()
    func setStoresCompressedContent(_ stores: Bool)
    func write(_ input: Data, finish: Bool, emit: (Data) throws -> Void) throws
    func abandon()
}

extension TarCompressor {
    func beginMember(headerLength: UInt64, bodyLength: UInt64) {}
    func beginEndOfArchive() {}
    func setStoresCompressedContent(_ stores: Bool) {}
    func abandon() {}
}
