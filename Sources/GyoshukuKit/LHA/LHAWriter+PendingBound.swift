import Foundation

extension LHAWriter {
    /// 待機中の入力 byte の上界。項目窓と、履歴を付けた 1 MiB の片の窓の大きい方。逐次と stored は待たない。
    static func maximumPendingInputBytes(options: WriterOptions, physicalMemory: UInt64) -> UInt64 {
        let threads = WriterOptions.clampedThreads(options.resolvedCompressionThreads)
        guard threads > 1, options.lhaMethod != .stored else { return 0 }
        let pieces = threads * UInt64(compressionChunkSize + options.lhaMethod.windowSize)
        return max(pieces, EntryCompressionConfiguration(lhaThreads: options.resolvedCompressionThreads,
            physicalMemory: physicalMemory).maximumPendingInputBytes)
    }
}
