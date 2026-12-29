import Foundation
import XCTest

/// opt-in の codec 計測（`*BenchmarkTests`）が共有する、release の確認・繰返し・時計・行の書式・共通の入力。
///
/// 見出しと行は過去の計測の記録や script が読むので、列の並びと桁数を変えない。
/// 入力の準備と結果の照合は `timed` の外に置き、計測に含めない。
enum CodecBenchmark {
    /// 1 回以上の計測の結果。`median` は、回数が偶数なら中央の二つの遅い方。
    typealias Measurement = (best: Double, median: Double, samples: [Double])

    // MARK: 設定

    /// debug build の値は比べられないので、失敗にして false を返す。`OptInGate` の門の後で呼ぶ。
    static func requireRelease(fileID: String = #fileID, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        #if DEBUG
        XCTFail("Run \(OptInGate.testClass(fileID)) with -c release", file: file, line: line)
        return false
        #else
        return true
        #endif
    }

    /// `key` の繰返しの回数。1 より小さくしない。
    static func repeats(_ key: String, default defaultValue: Int) -> Int {
        max(1, OptInGate.integer(key, default: defaultValue))
    }

    /// `key` に comma 区切りで並べた level のうち、`range` に入るもの。
    static func levels(_ key: String, in range: ClosedRange<Int>, default defaultValue: [Int]) -> [Int] {
        OptInGate.value(key)?.split(separator: ",").compactMap { Int($0) }.filter { range.contains($0) } ?? defaultValue
    }

    /// `key` に comma 区切りで並べた入力の名前。
    static func corpora(_ key: String, default defaultValue: Set<String>) -> Set<String> {
        OptInGate.value(key).map { Set($0.split(separator: ",").map(String.init)) } ?? defaultValue
    }

    // MARK: 計測

    /// `body` だけの時間を秒で測る。全ての計測がこの時計を使う。
    static func timed<T>(_ body: () throws -> T) rethrows -> (value: T, seconds: Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let value = try body()
        return (value, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000)
    }

    /// `iteration` を `repeats` 回呼び、返した秒数をまとめる。測る区間は `iteration` の中で `timed` で囲む。
    static func measure(repeats: Int, _ iteration: (Int) throws -> Double) rethrows -> Measurement {
        precondition(repeats > 0)
        let samples = try (0..<repeats).map(iteration)
        let sorted = samples.sorted()
        return (sorted[0], sorted[sorted.count / 2], samples)
    }

    /// 入力 `bytes` を `seconds` 秒で処理した時の MB/s（10 進）。
    static func throughput(bytes: Int, seconds: Double) -> Double {
        Double(bytes) / 1_000_000 / seconds
    }

    // MARK: 行

    /// `<tag>\t<columns…>\t<best 秒>\t<best MB/s>\t<median 秒>\t<median MB/s>`。`bytes` は一回に処理した入力の大きさ。
    static func row(tag: String, columns: [String], bytes: Int, best: Double, median: Double, secondsDigits: Int = 6) {
        ScaleProbe.report(tag: tag, columns: columns + [best, median].flatMap { seconds in
            [String(format: "%.\(secondsDigits)f", seconds), String(format: "%.3f", throughput(bytes: bytes, seconds: seconds))]
        })
    }

    /// `<tag>\t<columns…>\t<MB/s>\t<秒>`。外部の道具と並べる計測の行。
    static func row(tag: String, columns: [String], bytes: Int, seconds: Double) {
        ScaleProbe.report(tag: tag, columns: columns + [String(format: "%.3f", throughput(bytes: bytes, seconds: seconds)),
                                                        String(format: "%.6f", seconds)])
    }

    // MARK: 入力

    /// 圧縮しやすい文章、dyld の実行 file、圧縮できない乱数。`size` は文章と乱数の大きさで、dyld は丸ごと使う。
    static func standardCorpora(size: Int) throws -> [(name: String, data: Data)] {
        [("text", LZMAEncoderCorpus.text(size: size)),
         ("binary", try Data(contentsOf: URL(fileURLWithPath: "/usr/lib/dyld"), options: .mappedIfSafe)),
         ("random", TestCorpus.random(size))]
    }

    /// 同じ byte が 127 回ずつ続く列。
    static func runs127(size: Int) -> Data {
        Data((0..<size).map { UInt8(($0 / 127) & 0xFF) })
    }

    /// dyld と system の framework の Mach-O をつないだ、32 MiB までの入力。使った file を `<tag>-SOURCE` の行に出す。
    static func systemBinaries(tag: String) throws -> Data {
        let manager = FileManager.default
        var paths = ["/usr/lib/dyld"]
        let root = "/System/Library/Frameworks"
        // bundle の主実行 file は shared cache に移った機械では存在しないため、実在する file だけを選ぶ。
        for bundle in try manager.contentsOfDirectory(atPath: root).sorted() where bundle.hasSuffix(".framework") {
            let stem = String(bundle.dropLast(".framework".count))
            paths.append("\(root)/\(bundle)/Versions/A/\(stem)")
        }
        var result = Data()
        for path in paths where manager.isReadableFile(atPath: path) {
            let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
            guard isMachO(data) else { continue }
            let n = min(data.count, (32 << 20) - result.count)
            result.append(data.prefix(n))
            ScaleProbe.report(tag: "\(tag)-SOURCE", columns: [path, "\(n)"])
            if result.count == 32 << 20 { break }
        }
        guard !result.isEmpty else { throw CocoaError(.fileReadNoSuchFile) }
        return result
    }

    /// 64 bit の Mach-O（両 endian）か universal file か。
    static func isMachO(_ data: Data) -> Bool {
        [[0xCF, 0xFA, 0xED, 0xFE], [0xCA, 0xFE, 0xBA, 0xBE], [0xFE, 0xED, 0xFA, 0xCF]].contains(Array(data.prefix(4)))
    }
}
