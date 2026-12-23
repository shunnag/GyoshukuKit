import Foundation
import Darwin
import KaitoKit
import XCTest
@_spi(Testing) @testable import GyoshukuKit

/// 追加した分の自己照合（V3。member / folder を一つずつ復号する）が commit に占める割合を測る。release 専用。
/// disk 上の 256 MiB を既定の並列数で一括追加し、finishAdditions で圧縮を出し切ってから commit するので、
/// commit_ms に圧縮の残りは入らない。圧縮も含めた割合は V3_append_pct（分母は add + finish + commit）で見る。
final class SelfCheckShareProbeTests: XCTestCase {
    func testSelfCheckShareOfAppendAndCommit() throws {
        try OptInGate.flag("GYOSHUKU_SELF_CHECK_SHARE_PROBE")
        #if DEBUG
        XCTFail("Run SelfCheckShareProbeTests with -c release")
        #else
        let repeats = max(1, OptInGate.integer("GYOSHUKU_SELF_CHECK_SHARE_PROBE_REPEATS", default: 3))
        // 起動確認用だけに縮める。通常の測定では未設定にする。
        let bytes = max(1, OptInGate.integer("GYOSHUKU_SELF_CHECK_SHARE_PROBE_MIB", default: 256)) << 20
        let root = try TestSupport.directory("self-check-share")
        defer { try? FileManager.default.removeItem(at: root) }
        ScaleProbe.report(tag: "SELF-CHECK-SHARE", columns: ["format", "method", "corpus", "layout", "members", "threads", "round",
            "input_bytes", "packed_bytes", "open_ms", "add_ms", "finish_ms", "commit_ms", "V3_ms", "self_check_ms",
            "V3_commit_pct", "V3_append_pct", "load1", "load5", "load15"])
        for name in ["text", "binary"] {
            let data = try name == "text" ? LZMAEncoderCorpus.text(size: bytes) : binaryCorpus(size: bytes)
            // 7z は非 solid なので、many では一つの file が一つの folder になる。
            for (layout, size) in [("one", bytes), ("many", 256 << 10)] {
                let directory = root.appendingPathComponent("\(name)-\(layout)")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let files = try stride(from: 0, to: data.count, by: size).map { offset in
                    let url = directory.appendingPathComponent(String(format: "%05d.bin", offset / size))
                    try data[offset..<min(offset + size, data.count)].write(to: url)
                    return url
                }
                try measure(files, corpus: name, layout: layout, in: root, repeats: repeats)
                try FileManager.default.removeItem(at: directory)
            }
        }
        // Benchmarks/multicore.py の混合 corpus（2 MiB × 96 と 64 MiB）があれば同じ条件で加える。
        if let corpus = OptInGate.value("GYOSHUKU_MULTICORE_CORPUS") {
            let mixed = URL(fileURLWithPath: corpus).appendingPathComponent("mixed")
            let files = try FileManager.default.contentsOfDirectory(at: mixed, includingPropertiesForKeys: nil)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            try measure(files, corpus: "mixed", layout: "files", in: root, repeats: repeats)
        }
        #endif
    }

    private func measure(_ files: [URL], corpus: String, layout: String, in root: URL, repeats: Int) throws {
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        func length(_ url: URL) throws -> UInt64 { try ArchiveFileSource(url: url).length }
        let additions = files.map { ArchiveAddition(path: "added/" + $0.lastPathComponent, source: .contents(of: $0)) }
        let input = try files.reduce(UInt64(0)) { try $0 + length($1) }
        let cases = [("lha", "lh5", WriterOptions(lhaMethod: .lh5)), ("lha", "lh7", WriterOptions(lhaMethod: .lh7)),
                     ("7z", "lzma2", WriterOptions())]
        for (format, method, options) in cases {
            let work = try TestSupport.work(in: root)
            defer { try? FileManager.default.removeItem(at: work) }
            let source = try format == "lha" ? LHAUpdateSupport.generated(work) : SevenZipEditSupport.source(work)
            let existing = try ArchiveReader.open(url: source).entries.count
            let output = work.appendingPathComponent("out." + source.pathExtension)
            var commits: [Double] = [], checks: [Double] = [], commitShares: [Double] = [], appendShares: [Double] = []
            for round in 0..<repeats {
                try autoreleasepool {
                    var load = [Double](repeating: 0, count: 3); _ = getloadavg(&load, 3)
                    let start = now()
                    let editor: any ArchiveEditing = try format == "lha"
                        ? LHAUpdater.open(url: source, output: output, options: options)
                        : SevenZipUpdater.open(url: source, output: output, options: options)
                    let opened = now()
                    try editor.add(additions, events: nil)
                    let added = now()
                    try editor.finishAdditions(progress: nil)
                    let finished = now()
                    try editor.commit()
                    let ended = now()
                    let v3: Double, selfCheck: Double
                    if let updater = editor as? LHAUpdater {
                        (v3, selfCheck) = (updater.verificationSeconds.v3, updater.verificationSeconds.total)
                    } else {
                        let statistics = try XCTUnwrap((editor as? SevenZipUpdater)?.lastCommitStatistics)
                        (v3, selfCheck) = (statistics.v3Seconds, statistics.selfCheckSeconds)
                    }
                    let packed = try length(output) - length(source)
                    let commitShare = 100 * v3 / (ended - finished), appendShare = 100 * v3 / (ended - opened)
                    let times = [opened - start, added - opened, finished - added, ended - finished, v3, selfCheck]
                    ScaleProbe.report(tag: "SELF-CHECK-SHARE", columns: [format, method, corpus, layout, "\(files.count)",
                        "\(options.resolvedCompressionThreads)", "\(round)", "\(input)", "\(packed)"]
                        + times.map { String(format: "%.3f", $0 * 1000) }
                        + [commitShare, appendShare].map { String(format: "%.1f", $0) } + load.map { String(format: "%.2f", $0) })
                    commits.append(ended - finished); checks.append(v3)
                    commitShares.append(commitShare); appendShares.append(appendShare)
                    // 全 member を圧縮して追加し、V3 が実際に走った回だけを割合として読む。
                    XCTAssertEqual(try ArchiveReader.open(url: output, options: TestSupport.editingReaderOptions).entries.count,
                                   existing + files.count)
                    XCTAssertLessThan(packed, input, "\(format) \(method) \(corpus) \(layout)")
                    XCTAssertGreaterThan(v3, 0)
                    try FileManager.default.removeItem(at: output)
                }
            }
            func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
            ScaleProbe.report(tag: "SELF-CHECK-SHARE-MEDIAN", columns: [format, method, corpus, layout,
                String(format: "commit_ms=%.3f", median(commits) * 1000), String(format: "V3_ms=%.3f", median(checks) * 1000),
                String(format: "V3_commit_pct=%.1f", median(commitShares)), String(format: "V3_append_pct=%.1f", median(appendShares))])
        }
    }

    /// OS の Mach-O を directory ごとに名前順で連結する。hard link の別名は一度だけ使う。
    private func binaryCorpus(size: Int) throws -> Data {
        let manager = FileManager.default
        var paths = ["/usr/lib/dyld"], inodes: Set<UInt64> = [], result = Data(), count = 0
        for directory in ["/usr/bin", "/usr/libexec", "/usr/sbin"] {
            paths += try manager.contentsOfDirectory(atPath: directory).sorted().map { directory + "/" + $0 }
        }
        result.reserveCapacity(size)
        for path in paths where result.count < size {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, manager.isReadableFile(atPath: path),
                  inodes.insert(UInt64(info.st_ino)).inserted else { continue }
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
            guard [[0xCF, 0xFA, 0xED, 0xFE], [0xCA, 0xFE, 0xBA, 0xBE]].contains(Array(bytes.prefix(4))) else { continue }
            result.append(bytes.prefix(size - result.count))
            count += 1
        }
        guard result.count == size else { throw CocoaError(.fileReadNoSuchFile) }
        ScaleProbe.report(tag: "SELF-CHECK-SHARE-CORPUS", columns: ["binary", "files=\(count)", "bytes=\(size)"])
        return result
    }
}
