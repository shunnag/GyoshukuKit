import Foundation

/// tar と単独 file の sink を共有する。既存 tar の区切り・framing は変えない。
enum StreamCompressor {
    static func make(format: ArchiveFormat, options: WriterOptions, size: UInt64? = nil) throws -> any TarCompressor {
        switch format {
        case .tarGzip:
            return try GzipCompressor(level: options.deflateLevel, threads: options.resolvedCompressionThreads,
                                      blockSize: options.deflatePieceSize)
        case .tarBzip2:
            return try ParallelBzip2Compressor(level: options.bzip2Level, threads: options.resolvedCompressionThreads)
        case .tarXZ:
            let configuration = try LZMAWriterConfiguration(options: options, size: size)
            return try ParallelXZCompressor(threads: configuration.threads, chunkSize: configuration.pieceSize,
                allowsLightChunks: configuration.properties == nil, assistance: configuration,
                encoder: configuration.encoder)
        case .tarLZMA: return try LZMAAloneCompressor(options: options)
        case .tarZstd: return try ParallelZstdCompressor(options: options)
        case .tarLzip: return try ParallelLzipCompressor(options: options, size: size)
        case .tarLZ4: return try LZ4TarCompressor(threads: options.resolvedCompressionThreads, speedSize: options.prefersSpeed ? size : nil)
        case .tarBrotli: return try SequentialStreamCompressor(AppleCompressionStreamEncoder(algorithm: .brotli))
        case .tarLZFSE:
            if options.prefersSpeed { return try ParallelLZFSECompressor(threads: options.resolvedCompressionThreads) }
            return try SequentialStreamCompressor(AppleCompressionStreamEncoder(algorithm: .lzfse))
        case .tarCompress: return try SequentialStreamCompressor(LZWStreamEncoder(maxbits: 16))
        default: throw WriterError.unsupportedOption("format")
        }
    }
}

private final class LZMAAloneCompressor: TarCompressor {
    private var encoder: LZMAEncoder?
    private let properties: LZMAEncoderProperties
    private var started = false
    var pendingInputBytes: UInt64 { 0 }

    init(options: WriterOptions) throws {
        let configuration = try LZMAWriterConfiguration.singleStream(options: options)
        properties = configuration.properties!
        encoder = try lzmaWriterOperation {
            try LZMAEncoder(properties: properties, endMarker: true, memoryLimit: configuration.encoderMemory,
                finderThreads: configuration.finderThreads, usesCompactRawWindow: configuration.usesCompactRawWindow)
        }
    }

    func finishAdditions(didEmit: ((UInt64) throws -> Void)?, emit: (Data) throws -> Void) throws {}

    func write(_ input: Data, finish: Bool, emit: (Data) throws -> Void) throws {
        guard let encoder else { throw WriterError.invalidState }
        do {
            try Task.checkCancellation()
            if !started {
                var header = properties.bytes
                header.le(UInt64.max)
                try emit(header)
                started = true
            }
            try emit(try lzmaWriterOperation { try encoder.push(input) })
            if finish {
                try emit(try lzmaWriterOperation { try encoder.finish() })
                self.encoder = nil
            }
        } catch { abandon(); throw error }
    }

    func abandon() { encoder = nil }
}

private final class LZ4TarCompressor: TarCompressor {
    private let encoder: LZ4FrameEncoder
    var pendingInputBytes: UInt64 { encoder.pendingInputBytes }
    init(threads: Int, speedSize: UInt64?) throws { encoder = try LZ4FrameEncoder(threads: threads, speedSize: speedSize) }
    func finishAdditions(didEmit: ((UInt64) throws -> Void)?, emit: (Data) throws -> Void) throws {
        try encoder.finishAdditions(didEmit: didEmit, emit: emit)
    }
    func write(_ input: Data, finish: Bool, emit: (Data) throws -> Void) throws {
        try encoder.write(input, finish: finish, emit: emit)
    }
    func abandon() { encoder.abandon() }
}

/// 入力を受けた順に一つの stream へ圧縮する encoder。終端・失敗・取消しの後の write は拒否する。
protocol SequentialStreamEncoder: AnyObject {
    func write(_ input: Data, finish: Bool, emit: (Data) throws -> Void) throws
}

extension AppleCompressionStreamEncoder: SequentialStreamEncoder {}
extension LZWStreamEncoder: SequentialStreamEncoder {}

/// 逐次 codec の内部辞書・buffer は pendingInputBytes の対象外。
private final class SequentialStreamCompressor: TarCompressor {
    private var encoder: (any SequentialStreamEncoder)?
    var pendingInputBytes: UInt64 { 0 }
    init(_ encoder: any SequentialStreamEncoder) { self.encoder = encoder }
    func finishAdditions(didEmit: ((UInt64) throws -> Void)?, emit: (Data) throws -> Void) throws {}
    func write(_ input: Data, finish: Bool, emit: (Data) throws -> Void) throws {
        guard let encoder else { throw WriterError.invalidState }
        do {
            try encoder.write(input, finish: finish, emit: emit)
            if finish { abandon() }
        } catch { abandon(); throw error }
    }
    func abandon() { encoder = nil }
}
