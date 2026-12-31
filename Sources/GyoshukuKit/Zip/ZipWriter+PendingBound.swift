import Foundation

extension ZipWriter {
    /// 待機中の入力 byte の上界。小項目は項目窓（entryPipeline）、大項目は内側の片並列で待つ。両方を持つ方式は大きい方を取る。
    static func maximumPendingInputBytes(options: WriterOptions, physicalMemory: UInt64) -> UInt64 {
        func entryWindow() -> UInt64 {
            EntryCompressionConfiguration(options: options, physicalMemory: physicalMemory).maximumPendingInputBytes
        }
        switch options.compressionMethod {
        case .stored, .deflate:
            if options.password != nil && options.zipEncryption == .zipCrypto { return 0 }
            return WriterOptions.clampedThreads(options.resolvedCompressionThreads) * UInt64(DeflateBlock.size)
        case .bzip2:
            return max(ParallelBzip2StreamEncoder.maximumPendingInputBytes(options: options, physicalMemory: physicalMemory), entryWindow())
        case .lzma, .ppmd:
            return entryWindow()
        case .zstd:
            guard options.prefersSpeed else { return entryWindow() }
            let configuration = try? ZstdWriterConfiguration(options: options, physicalMemory: physicalMemory)
            let frames = WriterOptions.clampedThreads(configuration?.threads) * UInt64(configuration?.chunkSize ?? (4 << 20))
            return max(frames, entryWindow())
        case .xz:
            let configuration = try? LZMAWriterConfiguration(options: options, physicalMemory: physicalMemory)
            // 速さ優先は項目のサイズで片が縮み、入る並列数が増え得る。最小片の並列数と従来幅の積を上界にする。
            let smaller = options.prefersSpeed ? try? LZMAWriterConfiguration(options: options, size: 1, physicalMemory: physicalMemory) : nil
            let threads = max(WriterOptions.clampedThreads(configuration?.threads), WriterOptions.clampedThreads(smaller?.threads))
            return max((threads + 1) * UInt64(configuration?.pieceSize ?? ParallelXZCompressor.defaultBlockSize), entryWindow())
        }
    }
}
