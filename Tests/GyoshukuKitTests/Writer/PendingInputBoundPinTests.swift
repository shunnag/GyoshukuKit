import Foundation
import XCTest
@testable import GyoshukuKit

/// maximumPendingInputBytes(for:) は公開契約の値なので、式を各 writer の隣へ分けても変わらないことを固定する。
/// 分ける前の一つの関数を末尾に写し、広い格子で比べる。写しと製品が共有する部品の変化は、具体値の表で見つける。
final class PendingInputBoundPinTests: XCTestCase {
    private static let formats: [ArchiveFormat] = [.zip, .tar, .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLZMA, .tarLzip,
        .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive, .sevenZip, .lha]
    // ZIP の全方式に 7z の全方式を組み合わせる。7z の LZMA2 は二度現れる。
    private static let methods: [(CompressionMethod, SevenZipCompressionMethod)] = [
        (.stored, .copy), (.deflate, .deflate), (.bzip2, .bzip2), (.lzma, .lzma), (.xz, .lzma2), (.zstd, .lzma2), (.ppmd, .ppmd)
    ]
    private static let solidModes: [SevenZipSolidMode] = [.off, .on(), .on(blockSize: 1 << 20, filesPerBlock: 8), .on(blockSize: .max)]
    private static let filterModes: [SevenZipFilterMode] = [.none, .auto, .bcjX86, .arm64, .delta(distance: 4)]
    private static let threads: [Int?] = [nil, 1, 2, 4, 10, 36, 128]
    private static let physicalMemories: [UInt64] = [2 << 30, 16 << 30, 1 << 40]
    private static let automaticThreads = 7

    /// 方式と level の組。LZMA は0...9の通常と extreme、続けて nil の通常と extreme。他の方式は自身の範囲で折り返す。
    private static func shapes(_ method: (CompressionMethod, SevenZipCompressionMethod)) -> [WriterOptions] {
        (0..<22).map { index in
            WriterOptions(compressionMethod: method.0, sevenZipMethod: method.1,
                lhaMethod: [.lh5, .lh6, .lh7, .stored][index % 4], lhaLevel: 1 + index % 9, deflateLevel: index % 10,
                bzip2Level: 1 + index % 9, zstdLevel: 1 + index % 19, ppmdLevel: 1 + index % 9,
                lzmaLevel: index < 20 ? index % 10 : nil, lzmaExtreme: (10..<20).contains(index) || index == 21)
        }
    }

    func testEveryFormatMethodLevelAndThreadCountKeepsItsBound() {
        withFixedLimits {
            var grid = Grid()
            for method in Self.methods {
                for shape in Self.shapes(method) { grid.compare(shape, formats: Self.formats) }
            }
            grid.assertIdentical(cells: 7 * 22 * 84 * 15)
        }
    }

    func testSevenZipSolidAndFilterModesKeepTheirBound() {
        withFixedLimits {
            var grid = Grid()
            for method in Self.methods where method.0 != .zstd {
                for var shape in Self.shapes(method) {
                    for solid in Self.solidModes {
                        for filter in Self.filterModes where solid != .off || filter != .none {
                            shape.sevenZipSolid = solid
                            shape.sevenZipFilter = filter
                            grid.compare(shape, formats: [.sevenZip])
                        }
                    }
                }
            }
            grid.assertIdentical(cells: 6 * 22 * 84 * 19)
        }
    }

    func testEncryptionKeepsTheBound() {
        withFixedLimits {
            var grid = Grid()
            for method in Self.methods {
                for var shape in Self.shapes(method) {
                    shape.password = "p"
                    for encryption: ZipEncryption in [.aes256, .zipCrypto] {
                        shape.zipEncryption = encryption
                        grid.compare(shape, formats: [.zip])
                    }
                    for solid: SevenZipSolidMode in [.off, .on()] {
                        shape.sevenZipSolid = solid
                        grid.compare(shape, formats: [.sevenZip])
                    }
                }
            }
            grid.assertIdentical(cells: 7 * 22 * 84 * 4)
        }
    }

    /// 検証前の options でも呼べる関数なので、範囲外の値で使う代替値も変えない。
    func testUnvalidatedValuesKeepTheirFallbacks() {
        var cases: [(ArchiveFormat?, (inout WriterOptions) -> Void)] = []
        for value in [Int.min, 0, 1025, Int.max] { cases.append((nil, { $0.compressionThreads = value })) }
        for value in [Int.min, -1, 10, Int.max] { cases.append((nil, { $0.lzmaLevel = value })) }
        for value in [Int.min, 0, 20, Int.max] { cases.append((nil, { $0.zstdLevel = value })) }
        for value in [0, 10] { cases.append((nil, { $0.bzip2Level = value })) }
        for value in [Int.min, Int.max] { cases.append((.tarBzip2, { $0.bzip2Level = value })) }
        for value in [Int.min, 0, 10, Int.max] { cases.append((nil, { $0.ppmdLevel = value })) }
        for value in [Int.min, 0, Int.max] { cases.append((nil, { $0.ppmdMemoryMiB = value })) }
        for value in [UInt64(0), 1] { cases.append((nil, { $0.memoryLimit = value })) }
        cases.append((.sevenZip, { $0.sevenZipSolid = .on(blockSize: 0, filesPerBlock: 0) }))
        cases.append((.sevenZip, { $0.sevenZipFilter = .delta(distance: 0) }))
        withFixedLimits {
            var grid = Grid()
            for (only, change) in cases {
                for (zip, sevenZip) in Self.methods {
                    for speed in [false, true] {
                        for threads in [1, 4, 36] {
                            var options = WriterOptions(compressionMethod: zip, sevenZipMethod: sevenZip,
                                prefersSpeed: speed, compressionThreads: threads)
                            change(&options)
                            for format in only.map({ [$0] }) ?? Self.formats {
                                for physicalMemory in [UInt64(0), 16 << 30] {
                                    grid.compare(options, options, format, physicalMemory)
                                }
                            }
                        }
                    }
                }
            }
            grid.assertIdentical(cells: (23 * 15 + 4) * 7 * 2 * 3 * 2)
        }
    }

    func testPublicFunctionUsesHostMemoryAndAutomaticThreads() {
        // 二度の呼出しの間に電力状態が変わっても値が動かない方針を使う。
        let options = WriterOptions(powerPolicy: .alwaysUseAllCores)
        var expected = options
        expected.compressionThreads = WriterOptions.automaticCompressionThreads(powerPolicy: .alwaysUseAllCores)
        for format in Self.formats {
            XCTAssertEqual(options.maximumPendingInputBytes(for: format), expected.undividedPendingInputBound(for: format,
                physicalMemory: ProcessInfo.processInfo.physicalMemory), "\(format)")
        }
    }

    func testResolvedThreadsAndSnapshot() {
        for threads in Self.threads {
            for policy: CompressionPowerPolicy in [.reduceInLowPowerMode, .reduceInLowPowerModeOrThermalPressure, .alwaysUseAllCores] {
                let options = WriterOptions(compressionThreads: threads, powerPolicy: policy)
                for cores in [0, 1, 2, 8, 10, 16, 36, 128] {
                    for memory: UInt64 in [0, 1 << 29, 1 << 30, 4 << 30, 16 << 30, 1 << 40] {
                        XCTAssertEqual(options.resolvedCompressionThreads(activeProcessorCount: cores, physicalMemory: memory),
                            threads ?? max(1, min(cores, Int(memory >> 30))), "threads=\(String(describing: threads)), cores=\(cores), memory=\(memory)")
                    }
                }
                let snapshot: WriterOptions = WriterOptions.$testingAutomaticThreads.withValue({ _ in 7 }) {
                    XCTAssertEqual(options.resolvedCompressionThreads, threads ?? 7)
                    return options.resolvingCompressionThreads()
                }
                WriterOptions.$testingAutomaticThreads.withValue({ _ in 99 }) {
                    // 固定した自動値は読み直さず、後から明示した値はそれに優先する。
                    XCTAssertEqual(options.resolvedCompressionThreads, threads ?? 99)
                    XCTAssertEqual(snapshot.resolvedCompressionThreads, threads ?? 7)
                    XCTAssertEqual(snapshot.resolvingCompressionThreads().resolvedCompressionThreads, threads ?? 7)
                    var explicit = snapshot
                    explicit.compressionThreads = 3
                    XCTAssertEqual(explicit.resolvedCompressionThreads, 3)
                }
            }
        }
    }

    /// 要求 1・4・36・128、memoryLimit 3 GiB、物理16 GiB、項目窓の安全上限160での値（byte）。
    /// tar.zst と lzip は引数ではなく実機の物理メモリも見るため、6 GiB 以上の host を前提とする。
    func testRecordedValues() {
        var rows: [(String, ArchiveFormat, WriterOptions)] = []
        for speed in [false, true] {
            let prefix = speed ? "speed " : ""
            for method: CompressionMethod in [.stored, .deflate, .bzip2, .lzma, .xz, .zstd, .ppmd] {
                rows.append(("\(prefix)zip \(method)", .zip, WriterOptions(compressionMethod: method, prefersSpeed: speed)))
            }
            for method: SevenZipCompressionMethod in [.copy, .deflate, .bzip2, .lzma, .lzma2, .ppmd] {
                var options = WriterOptions(sevenZipMethod: method, prefersSpeed: speed)
                rows.append(("\(prefix)7z \(method)", .sevenZip, options))
                options.sevenZipSolid = .on()
                rows.append(("\(prefix)7z \(method) solid", .sevenZip, options))
                options.sevenZipSolid = .off
                options.sevenZipFilter = .delta(distance: 4)
                rows.append(("\(prefix)7z \(method) filter", .sevenZip, options))
            }
            for format: ArchiveFormat in [.tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLzip, .tarLZ4, .tarLZFSE] {
                rows.append(("\(prefix)\(format)", format, WriterOptions(prefersSpeed: speed)))
            }
        }
        for method: LHACompressionMethod in [.lh5, .lh6, .lh7, .stored] {
            rows.append(("lha \(method)", .lha, WriterOptions(lhaMethod: method)))
        }
        for format: ArchiveFormat in [.tar, .tarLZMA, .tarBrotli, .tarCompress, .appleArchive] {
            rows.append(("\(format)", format, WriterOptions()))
        }
        withFixedLimits {
            for (label, format, base) in rows {
                let values = [1, 4, 36, 128].map { threads in
                    var options = base
                    options.memoryLimit = 3 << 30
                    options.compressionThreads = threads
                    return options.maximumPendingInputBytes(for: format, physicalMemory: 16 << 30)
                }
                XCTAssertEqual(values, Self.recorded[label], "\"\(label)\": \(values),")
            }
        }
        XCTAssertEqual(Set(rows.map(\.0)), Set(Self.recorded.keys))
    }

    private static let recorded: [String: [UInt64]] = [
        "zip stored": [1048576, 4194304, 37748736, 134217728],
        "zip deflate": [1048576, 4194304, 37748736, 134217728],
        "zip bzip2": [16777216, 67108864, 603979776, 1082130432],
        "zip lzma": [0, 67108864, 419430400, 419430400],
        "zip xz": [33554432, 83886080, 620756992, 2164260864],
        "zip zstd": [0, 83886080, 620756992, 1811939328],
        "zip ppmd": [0, 83886080, 620756992, 2164260864],
        "7z copy": [0, 0, 0, 0],
        "7z copy solid": [67108864, 335544320, 2483027968, 8657043456],
        "7z copy filter": [16777216, 83886080, 620756992, 2164260864],
        "7z deflate": [1048576, 4194304, 37748736, 134217728],
        "7z deflate solid": [67108864, 335544320, 2483027968, 2013265920],
        "7z deflate filter": [16777216, 83886080, 620756992, 1677721600],
        "7z bzip2": [16777216, 100663296, 637534208, 1082130432],
        "7z bzip2 solid": [92274688, 419430400, 612368384, 1157627904],
        "7z bzip2 filter": [41943040, 167772160, 411041792, 1107296256],
        "7z lzma": [0, 67108864, 419430400, 419430400],
        "7z lzma solid": [67108864, 268435456, 1677721600, 1677721600],
        "7z lzma filter": [16777216, 50331648, 402653184, 402653184],
        "7z lzma2": [16777216, 67108864, 603979776, 2147483648],
        "7z lzma2 solid": [67108864, 335544320, 402653184, 402653184],
        "7z lzma2 filter": [16777216, 83886080, 352321536, 352321536],
        "7z ppmd": [0, 100663296, 637534208, 2181038080],
        "7z ppmd solid": [67108864, 402653184, 2550136832, 8724152320],
        "7z ppmd filter": [16777216, 83886080, 620756992, 2164260864],
        "tarGzip": [2097152, 5242880, 38797312, 135266304],
        "tarBzip2": [9000000, 22500000, 166500000, 580500000],
        "tarXZ": [20971520, 71630848, 610598912, 2160132096],
        "tarZstd": [4194304, 16777216, 150994944, 536870912],
        "tarLzip": [25165824, 100663296, 478150656, 478150656],
        "tarLZ4": [4194304, 16777216, 150994944, 536870912],
        "tarLZFSE": [0, 0, 0, 0],
        "speed zip stored": [1048576, 4194304, 37748736, 134217728],
        "speed zip deflate": [1048576, 4194304, 37748736, 134217728],
        "speed zip bzip2": [16777216, 67108864, 603979776, 1082130432],
        "speed zip lzma": [0, 67108864, 419430400, 419430400],
        "speed zip xz": [33554432, 83886080, 620756992, 2164260864],
        "speed zip zstd": [262144, 67108864, 603979776, 1778384896],
        "speed zip ppmd": [0, 83886080, 620756992, 2164260864],
        "speed 7z copy": [0, 0, 0, 0],
        "speed 7z copy solid": [67108864, 335544320, 2483027968, 8657043456],
        "speed 7z copy filter": [16777216, 83886080, 620756992, 2164260864],
        "speed 7z deflate": [131072, 524288, 4718592, 16777216],
        "speed 7z deflate solid": [16777216, 83886080, 620756992, 268435456],
        "speed 7z deflate filter": [16777216, 83886080, 620756992, 268435456],
        "speed 7z bzip2": [16777216, 100663296, 637534208, 1082130432],
        "speed 7z bzip2 solid": [41943040, 167772160, 411041792, 1107296256],
        "speed 7z bzip2 filter": [41943040, 167772160, 411041792, 1107296256],
        "speed 7z lzma": [0, 67108864, 419430400, 419430400],
        "speed 7z lzma solid": [16777216, 67108864, 419430400, 419430400],
        "speed 7z lzma filter": [16777216, 50331648, 402653184, 402653184],
        "speed 7z lzma2": [16777216, 67108864, 603979776, 2147483648],
        "speed 7z lzma2 solid": [16777216, 83886080, 50331648, 50331648],
        "speed 7z lzma2 filter": [16777216, 83886080, 50331648, 50331648],
        "speed 7z ppmd": [0, 100663296, 637534208, 2181038080],
        "speed 7z ppmd solid": [16777216, 100663296, 637534208, 2181038080],
        "speed 7z ppmd filter": [16777216, 83886080, 620756992, 2164260864],
        "speed tarGzip": [262144, 655360, 4849664, 16908288],
        "speed tarBzip2": [9000000, 22500000, 166500000, 580500000],
        "speed tarXZ": [20971520, 71630848, 610598912, 2160132096],
        "speed tarZstd": [262144, 1048576, 9437184, 33554432],
        "speed tarLzip": [25165824, 100663296, 603979776, 603979776],
        "speed tarLZ4": [4194304, 16777216, 150994944, 536870912],
        "speed tarLZFSE": [131072, 524288, 4718592, 16777216],
        "lha lh5": [0, 67108864, 436207616, 135266304],
        "lha lh6": [0, 67108864, 436207616, 138412032],
        "lha lh7": [0, 67108864, 436207616, 142606336],
        "lha stored": [0, 0, 0, 0],
        "tar": [0, 0, 0, 0],
        "tarLZMA": [0, 0, 0, 0],
        "tarBrotli": [0, 0, 0, 0],
        "tarCompress": [0, 0, 0, 0],
        "appleArchive": [0, 0, 0, 0]
    ]

    /// 自動並列数と項目窓の安全上限を固定する。上限は128 CPU相当の160とし、128並列を頭打ちにしない。
    private func withFixedLimits(_ body: () -> Void) {
        WriterOptions.$testingAutomaticThreads.withValue({ _ in Self.automaticThreads }) {
            EntryCompressionConfiguration.$testingEntryThreadLimit.withValue(160) { body() }
        }
    }

    private struct Grid {
        private var cells = 0
        private var differences: [String] = []

        /// 速さ優先2 × 並列数7 × memoryLimit 2 × 物理メモリ3 = 84通り。
        mutating func compare(_ shape: WriterOptions, formats: [ArchiveFormat]) {
            for speed in [false, true] {
                for threads in PendingInputBoundPinTests.threads {
                    for memoryLimit: UInt64? in [nil, 1 << 30] {
                        var options = shape
                        options.prefersSpeed = speed
                        options.memoryLimit = memoryLimit
                        options.compressionThreads = threads
                        var explicit = options
                        explicit.compressionThreads = threads ?? PendingInputBoundPinTests.automaticThreads
                        for physicalMemory in PendingInputBoundPinTests.physicalMemories {
                            for format in formats { compare(options, explicit, format, physicalMemory) }
                        }
                    }
                }
            }
        }

        mutating func compare(_ options: WriterOptions, _ explicit: WriterOptions, _ format: ArchiveFormat, _ physicalMemory: UInt64) {
            cells += 1
            let expected = explicit.undividedPendingInputBound(for: format, physicalMemory: physicalMemory)
            let actual = options.maximumPendingInputBytes(for: format, physicalMemory: physicalMemory)
            if actual != expected, differences.count < 20 {
                differences.append("\(format), physicalMemory=\(physicalMemory): \(actual) != \(expected), \(options)")
            }
        }

        func assertIdentical(cells expected: Int, line: UInt = #line) {
            XCTAssertEqual(cells, expected, line: line)
            XCTAssertEqual(differences, [], line: line)
        }
    }
}

private extension WriterOptions {
    /// 分ける前の WriterOptions.pendingInputBound(for:physicalMemory:) の写し。上界を意図して変える時だけ、製品と共に直す。
    func undividedPendingInputBound(for format: ArchiveFormat, physicalMemory: UInt64) -> UInt64 {
        let lzma = try? LZMAWriterConfiguration(options: self, physicalMemory: physicalMemory)
        let lzmaThreads = UInt64(max(1, min(Self.compressionThreadsRange.upperBound, lzma?.threads ?? 1)))
        let piece = UInt64(lzma?.pieceSize ?? ParallelXZCompressor.defaultBlockSize)
        let threads = UInt64(max(1, min(Self.compressionThreadsRange.upperBound, resolvedCompressionThreads)))
        switch format {
        case .zip:
            switch compressionMethod {
            case .stored: return password != nil && zipEncryption == .zipCrypto ? 0 : threads * UInt64(DeflateBlock.size)
            case .bzip2:
                let inner = ParallelBzip2StreamEncoder.resolvedThreads(options: self, physicalMemory: physicalMemory)
                let chunks = UInt64(inner + 1) * UInt64(ParallelBzip2StreamEncoder.inputCap)
                return max(chunks, EntryCompressionConfiguration(options: self, physicalMemory: physicalMemory).maximumPendingInputBytes)
            case .zstd where prefersSpeed:
                let configuration = try? ZstdWriterConfiguration(options: self, physicalMemory: physicalMemory)
                let frames = UInt64(max(1, min(Self.compressionThreadsRange.upperBound, configuration?.threads ?? 1))) * UInt64(configuration?.chunkSize ?? (4 << 20))
                return max(frames, EntryCompressionConfiguration(options: self, physicalMemory: physicalMemory).maximumPendingInputBytes)
            case .lzma, .zstd, .ppmd:
                return EntryCompressionConfiguration(options: self, physicalMemory: physicalMemory).maximumPendingInputBytes
            case .deflate:
                return password != nil && zipEncryption == .zipCrypto ? 0 : threads * UInt64(DeflateBlock.size)
            case .xz:
                let smaller = prefersSpeed ? try? LZMAWriterConfiguration(options: self, size: 1, physicalMemory: physicalMemory) : nil
                let maximumThreads = max(lzmaThreads, UInt64(max(1, min(Self.compressionThreadsRange.upperBound, smaller?.threads ?? 1))))
                return max((maximumThreads + 1) * piece, EntryCompressionConfiguration(options: self, physicalMemory: physicalMemory).maximumPendingInputBytes)
            }
        case .tar: return 0
        case .tarLZFSE: return prefersSpeed ? threads * UInt64(ParallelLZFSECompressor.blockSize) : 0
        case .tarLZMA, .tarBrotli, .tarCompress, .appleArchive: return 0
        case .tarZstd:
            let configuration = try? ZstdWriterConfiguration(options: self)
            return UInt64(max(1, min(Self.compressionThreadsRange.upperBound, configuration?.threads ?? 1))) * UInt64(configuration?.chunkSize ?? (4 << 20))
        case .tarLZ4: return threads * UInt64(LZ4FrameEncoder.blockSize)
        case .tarLzip:
            let configuration = try? LZMAWriterConfiguration.singleStream(options: self, lzip: true)
            let resolved = UInt64(max(1, min(Self.compressionThreadsRange.upperBound, configuration?.threads ?? 1)))
            let smaller = prefersSpeed ? try? LZMAWriterConfiguration.singleStream(options: self, lzip: true, size: 1) : nil
            let maximumThreads = max(resolved, UInt64(max(1, min(Self.compressionThreadsRange.upperBound, smaller?.threads ?? 1))))
            return maximumThreads * UInt64(configuration?.pieceSize ?? (16 << 20))
        case .tarGzip: return (threads + 1) * UInt64(deflatePieceSize)
        case .tarBzip2: return (threads + 1) * UInt64(ParallelBzip2Compressor.chunkSize(level: max(1, min(9, bzip2Level))))
        case .tarXZ:
            // 未出力は通常枠 t 個、合計 2t + 1 個以下。member の終了時の組立中は packing 以下。
            let light = lzmaLevel == nil && lzmaThreads > 1 ? (lzmaThreads + 1) * UInt64(ParallelXZCompressor.lightChunkLimit) : 0
            return lzmaThreads * piece + light + UInt64(ParallelXZCompressor.memberPackingSize)
        case .sevenZip:
            // solid/filterの未圧縮入力はdisk上のspool。組立中もfolder窓の一枠に数える。
            if sevenZipSolid != .off || sevenZipFilter != .none {
                let count = UInt64(EntryCompressionConfiguration(options: self, method: sevenZipMethod,
                    physicalMemory: physicalMemory, innerParallelism: true).sevenZipWindowCount)
                let limit = sevenZipSolid == .off ? UInt64(EntryCompressionConfiguration.inputLimit) : resolvedSevenZipBlockSize
                let (bound, overflow) = limit.multipliedReportingOverflow(by: count)
                if sevenZipMethod == .bzip2 {
                    let inner = ParallelBzip2StreamEncoder.resolvedThreads(options: self, physicalMemory: physicalMemory)
                    let chunks = UInt64(inner + 1) * UInt64(ParallelBzip2StreamEncoder.inputCap)
                    // disk spoolと、複数folderの内側組立bufferを同時に数える。
                    let (total, totalOverflow) = bound.addingReportingOverflow(chunks + count * UInt64(ParallelBzip2StreamEncoder.inputCap))
                    return overflow || totalOverflow ? UInt64.max : total
                }
                return overflow ? UInt64.max : bound
            }
            switch sevenZipMethod {
            case .lzma2: return lzmaThreads * piece
            case .deflate: return threads * UInt64(deflatePieceSize)
            case .bzip2:
                let inner = ParallelBzip2StreamEncoder.resolvedThreads(options: self, physicalMemory: physicalMemory)
                let chunks = UInt64(inner + 1) * UInt64(ParallelBzip2StreamEncoder.inputCap)
                return max(chunks, EntryCompressionConfiguration(options: self, method: sevenZipMethod, physicalMemory: physicalMemory).sevenZipMaximumPendingInputBytes)
            case .lzma, .ppmd:
                return EntryCompressionConfiguration(options: self, method: sevenZipMethod, physicalMemory: physicalMemory).sevenZipMaximumPendingInputBytes
            case .copy: return 0
            }
        case .lha:
            guard threads > 1, lhaMethod != .stored else { return 0 }
            let pieces = threads * UInt64(LHAWriter.compressionChunkSize + lhaMethod.windowSize)
            return max(pieces, EntryCompressionConfiguration(lhaThreads: resolvedCompressionThreads, physicalMemory: physicalMemory).maximumPendingInputBytes)
        }
    }
}
