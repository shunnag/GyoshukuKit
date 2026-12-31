import Foundation

extension SevenZipWriter {
    /// 待機中の入力 byte の上界。solid / filter なしは方式ごとの pipeline、ありは SevenZipBlockWriter の folder 窓で待つ。
    static func maximumPendingInputBytes(options: WriterOptions, physicalMemory: UInt64) -> UInt64 {
        guard options.sevenZipSolid == .off, options.sevenZipFilter == .none else {
            return folderWindow(options: options, physicalMemory: physicalMemory)
        }
        func entryWindow() -> UInt64 {
            EntryCompressionConfiguration(options: options, method: options.sevenZipMethod,
                physicalMemory: physicalMemory).sevenZipMaximumPendingInputBytes
        }
        switch options.sevenZipMethod {
        case .lzma2:
            let configuration = try? LZMAWriterConfiguration(options: options, physicalMemory: physicalMemory)
            return WriterOptions.clampedThreads(configuration?.threads)
                * UInt64(configuration?.pieceSize ?? ParallelXZCompressor.defaultBlockSize)
        case .deflate:
            return WriterOptions.clampedThreads(options.resolvedCompressionThreads) * UInt64(options.deflatePieceSize)
        case .bzip2:
            return max(ParallelBzip2StreamEncoder.maximumPendingInputBytes(options: options, physicalMemory: physicalMemory), entryWindow())
        case .lzma, .ppmd:
            return entryWindow()
        case .copy:
            return 0
        }
    }

    /// solid / filter の未圧縮入力は disk 上の spool。組立中も folder 窓の一枠に数える。
    private static func folderWindow(options: WriterOptions, physicalMemory: UInt64) -> UInt64 {
        let count = UInt64(EntryCompressionConfiguration(options: options, method: options.sevenZipMethod,
            physicalMemory: physicalMemory, innerParallelism: true).sevenZipWindowCount)
        let limit = options.sevenZipSolid == .off ? UInt64(EntryCompressionConfiguration.inputLimit) : options.resolvedSevenZipBlockSize
        let (folders, overflow) = limit.multipliedReportingOverflow(by: count)
        guard !overflow else { return .max }
        guard options.sevenZipMethod == .bzip2 else { return folders }
        // disk spool と、複数 folder の内側組立 buffer を同時に数える。
        let buffers = ParallelBzip2StreamEncoder.maximumPendingInputBytes(options: options, physicalMemory: physicalMemory)
            + count * UInt64(ParallelBzip2StreamEncoder.inputCap)
        let (total, totalOverflow) = folders.addingReportingOverflow(buffers)
        return totalOverflow ? .max : total
    }
}
