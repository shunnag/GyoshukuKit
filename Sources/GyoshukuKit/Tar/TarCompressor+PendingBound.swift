import Foundation

// 各 compressor の pendingInputBytes の上界。WriterOptions が形式から選んで呼ぶ。逐次の compressor は 0 なので持たない。
// 引数は ZIP / 7z / LHA の writer と揃え、使わないものは名前を付けない。

extension GzipCompressor {
    /// 送信済みの t 片と、組立中の一片。
    static func maximumPendingInputBytes(options: WriterOptions, physicalMemory _: UInt64) -> UInt64 {
        (WriterOptions.clampedThreads(options.resolvedCompressionThreads) + 1) * UInt64(options.deflatePieceSize)
    }
}

extension ParallelBzip2Compressor {
    /// 送信済みの t 片と、組立中の一片。
    static func maximumPendingInputBytes(options: WriterOptions, physicalMemory _: UInt64) -> UInt64 {
        (WriterOptions.clampedThreads(options.resolvedCompressionThreads) + 1)
            * UInt64(chunkSize(level: max(1, min(9, options.bzip2Level))))
    }
}

extension ParallelBzip2StreamEncoder {
    /// 大項目の内側の splice。送信済みの t 片と、組立中の一片。ZIP と 7z の上界が共有する。
    static func maximumPendingInputBytes(options: WriterOptions, physicalMemory: UInt64) -> UInt64 {
        UInt64(resolvedThreads(options: options, physicalMemory: physicalMemory) + 1) * UInt64(inputCap)
    }
}

extension ParallelXZCompressor {
    static func maximumPendingInputBytes(options: WriterOptions, physicalMemory: UInt64) -> UInt64 {
        let configuration = try? LZMAWriterConfiguration(options: options, physicalMemory: physicalMemory)
        let threads = WriterOptions.clampedThreads(configuration?.threads)
        // 未出力は通常枠 t 個、合計 2t + 1 個以下。member の終了時の組立中は packing 以下。
        let light = options.lzmaLevel == nil && threads > 1 ? (threads + 1) * UInt64(lightChunkLimit) : 0
        return threads * UInt64(configuration?.pieceSize ?? defaultBlockSize) + light + UInt64(memberPackingSize)
    }
}

extension ParallelZstdCompressor {
    /// 組立中の frame も t 個に含む。t は init と同じく実機の物理メモリで解決し、引数は使わない。
    static func maximumPendingInputBytes(options: WriterOptions, physicalMemory _: UInt64) -> UInt64 {
        let configuration = try? ZstdWriterConfiguration(options: options)
        return WriterOptions.clampedThreads(configuration?.threads) * UInt64(configuration?.chunkSize ?? (4 << 20))
    }
}

extension ParallelLzipCompressor {
    /// 組立中の member も t 個に含む。t は init と同じく実機の物理メモリで解決し、引数は使わない。
    static func maximumPendingInputBytes(options: WriterOptions, physicalMemory _: UInt64) -> UInt64 {
        let configuration = try? LZMAWriterConfiguration.singleStream(options: options, lzip: true)
        // 速さ優先は入力のサイズで片が縮み、入る並列数が増え得る。最小片の並列数と従来幅の積を上界にする。
        let smaller = options.prefersSpeed ? try? LZMAWriterConfiguration.singleStream(options: options, lzip: true, size: 1) : nil
        let threads = max(WriterOptions.clampedThreads(configuration?.threads), WriterOptions.clampedThreads(smaller?.threads))
        return threads * UInt64(configuration?.pieceSize ?? (16 << 20))
    }
}

extension LZ4FrameEncoder {
    /// 組立中の block も t 個に含む。
    static func maximumPendingInputBytes(options: WriterOptions, physicalMemory _: UInt64) -> UInt64 {
        WriterOptions.clampedThreads(options.resolvedCompressionThreads) * UInt64(blockSize)
    }
}

extension ParallelLZFSECompressor {
    /// 速さ優先だけが片を並列化する。既定の tar.lzfse は逐次の compressor を使う。
    static func maximumPendingInputBytes(options: WriterOptions, physicalMemory _: UInt64) -> UInt64 {
        options.prefersSpeed ? WriterOptions.clampedThreads(options.resolvedCompressionThreads) * UInt64(blockSize) : 0
    }
}
