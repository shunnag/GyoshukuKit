import Foundation
@_spi(Parallelism) internal import KaitoKit

// 要求並列数の解決。codec のメモリ予算と項目 / folder 窓の制限は、各 writer の設定が続けて適用する。
extension WriterOptions {
    /// 現在の自動要求並列数。codec のメモリ制限と項目 / folder 窓の制限を適用する前の値。
    /// 表示時の snapshot であり、writer / updater は自身の開始時に一度解決する。
    public static func automaticCompressionThreads(powerPolicy: CompressionPowerPolicy = .reduceInLowPowerMode) -> Int {
        if let testingAutomaticThreads { return testingAutomaticThreads(powerPolicy) }
        let topology = CPUTopology.current
        let process = ProcessInfo.processInfo
        let memory = process.physicalMemory
        let lowPower = process.isLowPowerModeEnabled
        let thermal = process.thermalState
        return automaticCompressionThreads(topology: topology, physicalMemory: memory,
            lowPowerMode: lowPower, thermalState: thermal, policy: powerPolicy)
    }

    static func automaticCompressionThreads(topology: CPUTopology, physicalMemory: UInt64,
                                            lowPowerMode: Bool, thermalState: ProcessInfo.ThermalState,
                                            policy: CompressionPowerPolicy) -> Int {
        let n = topology.activeLogicalCPUs
        let thermalPressure = thermalState == .serious || thermalState == .critical
        let reduced = policy != .alwaysUseAllCores && (lowPowerMode
            || (policy == .reduceInLowPowerModeOrThermalPressure && thermalPressure))
        let half = n / 2 + n % 2
        let lowest = topology.performanceLevels.count >= 2 ? topology.performanceLevels.last!.logicalCPUs : half
        let requested = reduced ? max(1, min(half, lowest)) : n
        return max(1, Int(min(UInt64(requested), max(1, physicalMemory / (1 << 30)))))
    }

    var resolvedCompressionThreads: Int {
        compressionThreads ?? automaticThreadsSnapshot ?? Self.automaticCompressionThreads(powerPolicy: powerPolicy)
    }

    /// 内部コピーに自動値を固定し、追加・commit・内側 worker も同じ値を共有する。
    func resolvingCompressionThreads() -> Self {
        var result = self
        if compressionThreads == nil, automaticThreadsSnapshot == nil {
            result.automaticThreadsSnapshot = Self.automaticCompressionThreads(powerPolicy: powerPolicy)
        }
        return result
    }

    // test seam
    func resolvedCompressionThreads(activeProcessorCount: Int, physicalMemory: UInt64) -> Int {
        compressionThreads ?? Self.automaticCompressionThreads(topology: .init(activeLogicalCPUs: activeProcessorCount),
            physicalMemory: physicalMemory, lowPowerMode: false, thermalState: .nominal, policy: powerPolicy)
    }

    /// 待ち入力の上界に使う並列数。解決できなかった設定は逐次の1とし、検証前の値も受理範囲へ収める。
    static func clampedThreads(_ threads: Int?) -> UInt64 {
        UInt64(max(1, min(compressionThreadsRange.upperBound, threads ?? 1)))
    }
}
