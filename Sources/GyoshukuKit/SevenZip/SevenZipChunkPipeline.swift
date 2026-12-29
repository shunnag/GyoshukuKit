import Foundation

enum SevenZipChunkOutput: Sendable {
    case lzma2(XZLZMA2)
    case packed(Data)
    case input(Data)
}

/// LZMA2 / Deflate の block は並列化し、LZMA / Copy / BZip2 / PPMd の入力は同期で folder encoder に渡す。
/// BZip2 のblock並列と単一streamへのspliceはfolder encoderが持つ。
final class SevenZipChunkPipeline<Tag> {
    private enum Input: Sendable {
        case lzma2(Data)
        case deflate(DeflateBlock)
    }
    private let options: WriterOptions
    private let explicitChunkSize: Int?
    private let method: SevenZipCompressionMethod
    private let pipeline: OrderedChunkPipeline<Input, SevenZipChunkOutput, Tag>
    private let assisted: OrderedChunkPipeline<Input, SevenZipChunkOutput, Tag>.Encoder?
    private let assistedPieces: UInt64
    private var dictionary = Data()
    let chunkSize: Int
    var pendingInputBytes: UInt64 { pipeline.pendingInputBytes }

    init(options: WriterOptions, chunkSize: Int? = nil, size: UInt64? = nil, inlineSingleThread: Bool = false,
         encoder: LZMA2ChunkPipeline<Void>.Encoder? = nil,
         workerActivity: (@Sendable (Bool) -> Void)? = nil) throws {
        self.options = options; explicitChunkSize = chunkSize
        let configuration = try LZMAWriterConfiguration(options: options.sevenZipMethod == .lzma || options.sevenZipMethod == .lzma2
            ? options : WriterOptions(compressionThreads: options.resolvedCompressionThreads), raw: options.sevenZipMethod == .lzma, size: size)
        let pieceSize = chunkSize ?? configuration.pieceSize
        precondition(pieceSize > 0)
        let encode = encoder ?? configuration.encoder
        assistedPieces = UInt64(configuration.threads / 2)
        method = options.sevenZipMethod
        switch method {
        case .lzma2: self.chunkSize = pieceSize
        case .deflate: self.chunkSize = min(pieceSize, options.deflatePieceSize)
        case .lzma, .bzip2, .ppmd, .copy: self.chunkSize = min(pieceSize, IOChunk.size)
        }
        @Sendable func encodeChunk(_ input: Input, using encode: LZMA2ChunkPipeline<Void>.Encoder) throws -> SevenZipChunkOutput {
            workerActivity?(true)
            defer { workerActivity?(false) }
            switch input {
            case .lzma2(let bytes): return .lzma2(try encode(bytes))
            case .deflate(let block): return .packed(try DeflateBlock.encode(block, level: options.deflateLevel))
            }
        }
        if method == .lzma2, encoder == nil, let helper = configuration.assistedEncoder {
            assisted = { try encodeChunk($0, using: helper) }
        } else { assisted = nil }
        pipeline = OrderedChunkPipeline(threads: method == .lzma2 ? configuration.threads : options.resolvedCompressionThreads,
                                         inlineSingleThread: inlineSingleThread) { try encodeChunk($0, using: encode) }
    }

    // 複数項目を共有する窓は従来幅のメモリを予約し、実際の切断だけ項目サイズで決める。
    func pieceSize(for size: UInt64) -> Int {
        guard method == .lzma2, explicitChunkSize == nil, LZMAWriterConfiguration.testingPieceSize == nil else { return chunkSize }
        return CompressionPieceSize.resolve(standard: chunkSize, size: size, prefersSpeed: options.prefersSpeed)
    }

    /// batchCount は一括追加の項目数。補助 finder を使うかの判断だけに使い、出力 byte は変えない。
    func submit(_ data: Data?, tag: Tag, isLast: Bool, weight: UInt64 = 0, entrySize: UInt64? = nil,
                batchCount: Int = LZMAWriterConfiguration.batchCount,
                emit: (Tag, SevenZipChunkOutput?) throws -> Void) throws {
        if let data { precondition(!data.isEmpty && data.count <= chunkSize) }
        switch method {
        case .lzma2:
            let helper = assisted != nil && (entrySize.map { $0 <= UInt64(pieceSize(for: $0)) * assistedPieces } ?? true)
                && LZMAWriterConfiguration.worthAssisting(data, threads: pipeline.threads, batchCount: batchCount) ? assisted : nil
            try pipeline.submit(data.map { .lzma2($0) }, tag: tag, weight: weight, assistedEncoder: helper, emit: emit)
        case .deflate:
            let block = data.map { DeflateBlock(input: $0, dictionary: dictionary, final: isLast) }
            dictionary = isLast ? Data() : data.map(DeflateBlock.dictionary(from:)) ?? Data()
            try pipeline.submit(block.map { .deflate($0) }, tag: tag, weight: weight, emit: emit)
        case .lzma, .bzip2, .ppmd, .copy:
            try Task.checkCancellation()
            try emit(tag, data.map { .input($0) })
        }
    }

    func drain(didEmit: ((UInt64) throws -> Void)? = nil, emit: (Tag, SevenZipChunkOutput?) throws -> Void) throws {
        try pipeline.drain(didEmit: didEmit, emit: emit)
    }
    func finish(emit: (Tag, SevenZipChunkOutput?) throws -> Void) throws { try pipeline.finish(emit: emit) }
    func abandon() { pipeline.abandon() }
    func abandonAndWait() { pipeline.abandonAndWait() }
}
