import Foundation
private import Compression

final class ParallelLZFSECompressor: TarCompressor {
    static let blockSize = 128 * 1024
    private static let end = Data("bvx$".utf8)
    private let pipeline: OrderedChunkPipeline<Data, Data, Void>
    private var input = Data()
    private var hasInput = false
    private var finished = false

    var pendingInputBytes: UInt64 { UInt64(input.count) + pipeline.pendingInputBytes }

    init(threads: Int) throws {
        guard WriterOptions.compressionThreadsRange.contains(threads) else { throw WriterError.invalidOption("compressionThreads") }
        pipeline = OrderedChunkPipeline(threads: threads, inlineSingleThread: true) { try Self.encode($0) }
    }

    deinit { abandon() }

    func write(_ data: Data, finish: Bool, emit: (Data) throws -> Void) throws {
        guard !finished else { throw WriterError.invalidState }
        do {
            try Task.checkCancellation()
            if !data.isEmpty { hasInput = true }
            var offset = data.startIndex
            while offset < data.endIndex {
                try Task.checkCancellation()
                if input.isEmpty {
                    try pipeline.waitForCapacity { _, block in try emit(block!) }
                    input.reserveCapacity(Self.blockSize)
                }
                let count = min(Self.blockSize - input.count, data.endIndex - offset)
                input.append(data[offset..<(offset + count)])
                offset += count
                if input.count == Self.blockSize { try submit(emit: emit) }
            }
            if finish {
                if !input.isEmpty { try submit(emit: emit) }
                try pipeline.finish { _, block in try emit(block!) }
                if !hasInput { try emit(Data([0x62, 0x76, 0x78, 0x2D, 0, 0, 0, 0])) }
                try emit(Self.end)
                finished = true
            }
        } catch { abandon(); throw error }
    }

    func finishAdditions(didEmit: ((UInt64) throws -> Void)?, emit: (Data) throws -> Void) throws {
        guard !finished else { throw WriterError.invalidState }
        do {
            if !input.isEmpty { try submit(didEmit: didEmit, emit: emit) }
            try pipeline.drain(didEmit: didEmit) { _, block in try emit(block!) }
        } catch { abandon(); throw error }
    }

    func abandon() {
        pipeline.abandon()
        input = Data()
        finished = true
    }

    private func submit(didEmit: ((UInt64) throws -> Void)? = nil, emit: (Data) throws -> Void) throws {
        let block = input
        input = Data()
        try pipeline.submit(block, tag: (), weight: UInt64(block.count), didEmit: didEmit) { _, result in try emit(result!) }
    }

    private static func encode(_ input: Data) throws -> Data {
        try Task.checkCancellation()
        var packed = Data(count: input.count + 8 + end.count)
        let count = input.withUnsafeBytes { source in
            packed.withUnsafeMutableBytes { target in
                compression_encode_buffer(target.baseAddress!.assumingMemoryBound(to: UInt8.self), target.count,
                                          source.baseAddress!.assumingMemoryBound(to: UInt8.self), source.count,
                                          nil, COMPRESSION_LZFSE)
            }
        }
        try Task.checkCancellation()
        if count == 0 {
            var stored = Data("bvx-".utf8)
            stored.le(UInt32(input.count))
            stored.append(input)
            return stored
        }
        guard count > end.count, packed.prefix(count).suffix(end.count) == end else { throw WriterError.compression(-1) }
        packed.count = count - end.count
        return packed
    }
}
