import Foundation

final class ParallelBzip2Compressor: TarCompressor {
    typealias Encoder = @Sendable (Data, Int) throws -> Data
    // RLE1 で縮む tar 入力も、複数の内部 block を満たしてから区切る。
    static func chunkSize(level: Int) -> Int { 5 * level * 100_000 }
    private let chunkSize: Int
    private let level: Int
    private let innerThreads: Int
    private var ending = false
    private var layout: TarChunkCutter
    private let pipeline: OrderedChunkPipeline<Data, Data, Void>
    private var input = Data()
    private var submitted = false
    private var finished = false
    var pendingInputBytes: UInt64 { UInt64(input.count) + pipeline.pendingInputBytes }

    func finishAdditions(didEmit: ((UInt64) throws -> Void)?, emit: (Data) throws -> Void) throws {
        if !input.isEmpty { try submit(draining: true, didEmit: didEmit, emit: emit) }
        try pipeline.drain(didEmit: didEmit) { _, result in try emit(result!) }
    }

    init(level: Int, threads: Int, encoder: Encoder? = nil) throws {
        guard (1...9).contains(level) else { throw WriterError.invalidOption("bzip2Level") }
        guard WriterOptions.compressionThreadsRange.contains(threads) else { throw WriterError.invalidOption("compressionThreads") }
        chunkSize = Self.chunkSize(level: level)
        self.level = level
        innerThreads = encoder == nil ? threads : 1
        let encode = encoder ?? Bzip2StreamEncoder.encode
        layout = TarChunkCutter(limit: chunkSize)
        pipeline = OrderedChunkPipeline(threads: threads) { try encode($0, level) }
    }

    func beginMember(headerLength: UInt64, bodyLength: UInt64) {
        layout.beginMember(headerLength: headerLength, bodyLength: bodyLength, bufferedCount: input.count)
    }

    func beginEndOfArchive() {
        ending = true
        layout.beginEndOfArchive(bufferedCount: input.count)
    }

    func write(_ data: Data, finish: Bool, emit: (Data) throws -> Void) throws {
        guard !finished else { throw WriterError.invalidState }
        do {
            try Task.checkCancellation()
            if layout.takePendingCut() { try submit(draining: ending, emit: emit) }
            var offset = data.startIndex
            while offset < data.endIndex {
                try Task.checkCancellation()
                if input.isEmpty {
                    try pipeline.waitForCapacity { _, result in try emit(result!) }
                    input.reserveCapacity(chunkSize)
                }
                let count = layout.nextCount(available: data.endIndex - offset, bufferedCount: input.count)
                input.append(data[offset..<(offset + count)])
                offset += count
                let cut = layout.appended(count, bufferedCount: input.count)
                if cut || (!layout.hasHints && input.count == chunkSize) { try submit(emit: emit) }
            }
            if finish {
                if !input.isEmpty || !submitted { try submit(draining: true, emit: emit) }
                try pipeline.finish { _, result in try emit(result!) }
                finished = true
            }
        } catch {
            abandon()
            throw error
        }
    }

    func abandon() {
        pipeline.abandon()
        input = Data()
        finished = true
    }

    private func submit(draining: Bool = false, didEmit: ((UInt64) throws -> Void)? = nil, emit: (Data) throws -> Void) throws {
        if draining, !submitted, innerThreads > 1, ParallelBzip2StreamEncoder.prefersSplice(input, level: level) {
            let size = UInt64(input.count)
            let pieces = ParallelBzip2StreamEncoder.estimatedChunkCount(size: size, level: level)
            let stream = try ParallelBzip2StreamEncoder(level: level, threads: min(innerThreads, pieces),
                                                       size: size, inputCap: input.count)
            try stream.write(input, finish: true, emit: emit)
            input = Data()
            submitted = true
            try didEmit?(size)
            return
        }
        let block = input
        input = Data()
        submitted = true
        try pipeline.submit(block, tag: (), weight: UInt64(block.count), didEmit: didEmit) { _, result in try emit(result!) }
    }
}
