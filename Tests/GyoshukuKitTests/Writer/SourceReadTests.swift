import CryptoKit
import Darwin
import Foundation
import KaitoKit
import Synchronization
import XCTest
@testable import GyoshukuKit

/// 各 writer が入力の closure を読む loop の契約。要求する長さの並び、短い・長い・多く返す入力の error、取消しを見る位置と、
/// read のたび・終わった後の出力を形式ごとの表で固定する。
/// digest は、loop を writer ごとに手で書いていた f5087c9 の記録から採った。
final class SourceReadTests: XCTestCase {
    private static let chunk = 256 << 10
    private static let corpus = TestCorpus.random(1_200_000, alphabetMask: 15)
    private struct SourceFailure: Error {}

    // MARK: 入力

    private enum Fault: String, CaseIterable {
        /// 宣言どおりの入力。dribble は要求より短く返し続ける。
        case exact, dribble
        /// 何も返さない、1 byte 短い、1 byte 長い。
        case empty, short, long
        /// 最初か最後の本文の read が、要求より 1 byte 多く返す。
        case overFirst, overLast
        /// 二度目の read が throw する。
        case failure
        /// 最初・最後の本文の read か、終わりを確かめる read の中で取り消す。
        case cancelFirst, cancelLast, cancelEnd
        /// 取り消した上で、最後の本文の read が何も返さないか、多く返す。
        case cancelEmpty, cancelOver

        /// first は最初に要求する長さ。最初と最後の read が同じ大きさでは、一方だけを試す。
        func applies(to size: Int, first: Int) -> Bool {
            switch self {
            case .exact, .long, .cancelEnd: true
            case .overFirst, .cancelFirst: size > first
            default: size > 0
            }
        }
    }

    /// 要求と、その時点の出力を記録する入力。
    private final class Source {
        let size: Int
        private let fault: Fault, observe: () -> String, cancel: () -> Void
        private var offset = 0
        private(set) var requests: [Int] = [], observed: [String] = [], cancelled = false

        init(size: Int, fault: Fault, observe: @escaping () -> String = { "" }, cancel: @escaping () -> Void = {}) {
            self.size = size; self.fault = fault; self.observe = observe; self.cancel = cancel
        }

        private var supply: Int {
            switch fault {
            case .empty: 0
            case .short: size - 1
            case .long, .overLast, .cancelOver: size + 1
            default: size
            }
        }

        func read(_ count: Int) throws -> Data {
            let index = requests.count, start = offset
            requests.append(count)
            observed.append(observe())
            let atEnd = start >= size, isLast = !atEnd && size - start <= count
            var length = min(count, supply - start)
            switch fault {
            case .dribble: length = min(length, 100_003)
            case .overFirst where index == 0, .overLast where isLast, .cancelOver where isLast:
                length = min(count + 1, supply - start)
            case .cancelEmpty where isLast: length = 0
            case .failure where index == 1: throw SourceFailure()
            default: break
            }
            switch fault {
            case .cancelFirst where index == 0, .cancelLast where isLast, .cancelEmpty where isLast, .cancelOver where isLast,
                 .cancelEnd where atEnd:
                cancelled = true
                cancel()
            default: break
            }
            offset += length
            return SourceReadTests.corpus.subdata(in: start..<(start + length))
        }
    }

    // MARK: 表

    private struct Route {
        let name: String
        var item = "item"
        let sizes: [Int]
        /// loop が続けて埋める幅。既定は項目の全体。
        var pieces: (Int) -> [Int] = { $0 > 0 ? [$0] : [] }
        /// 続きが残っていた時の名前。既定は本文と同じ。
        var label: String? = nil, endLabel: String? = nil
        /// 要求より多く返しても、埋める幅に収まれば受け取る。
        var acceptsUpToPiece = false
        /// chunk ごとに取消しを見る。
        var checksEveryChunk = true
        /// 最後の chunk を渡した後、取消しを見る前に入力の終わりを確かめる。chunk ごとの書込みが取消しを見る経路は false。
        var probesBeforeCheck = true
        var inputLimit: Int? = nil
        let open: (URL) throws -> Target
    }

    private struct Target {
        /// 大きさを宣言した項目を一つ、closure から読ませる。
        let add: (Int, (Int) throws -> Data) throws -> Void
        /// read のたびに採る状態。
        let observe: () -> String
        /// 終わった後の状態。成功なら書庫を完成させ、失敗なら溜めた分を書き出してから採る。
        let settle: (Bool) throws -> String
    }

    /// writer ごとに書かれていた loop の写し。要求と error はここから求める。
    private static func reference(_ route: Route, _ source: Source) throws {
        let label = route.label ?? route.item
        for width in route.pieces(source.size) {
            if source.cancelled { throw CancellationError() }
            var filled = 0
            while filled < width {
                if route.checksEveryChunk, source.cancelled { throw CancellationError() }
                let requested = min(chunk, width - filled)
                let bytes = try source.read(requested)
                guard !bytes.isEmpty, bytes.count <= (route.acceptsUpToPiece ? width - filled : requested) else {
                    throw WriterError.sourceChanged(label)
                }
                filled += bytes.count
            }
        }
        if source.cancelled, !route.probesBeforeCheck { throw CancellationError() }
        guard try source.read(1).isEmpty else { throw WriterError.sourceChanged(route.endLabel ?? label) }
    }

    private static func every(_ width: Int) -> (Int) -> [Int] {
        { size in stride(from: 0, to: size, by: width).map { min(width, size - $0) } }
    }

    private static func describe(_ result: Result<Void, any Error>) -> String {
        switch result {
        case .success: "ok"
        case let .failure(error): error is CancellationError ? "cancelled" : "\(error)"
        }
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private final class Log { var writes: [Int] = [] }

    /// 出力を直接開き、失敗の後も出力を消さない形式ごとの writer を使う。first は先に追加して待たせる項目の大きさ。
    private static func target(_ url: URL, item: String = "item", first: Int? = nil, log: Log = Log(),
                               _ make: (FileHandle) throws -> any FormatWriter) throws -> Target {
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw WriterError.io(operation: "create", code: errno) }
        let writer = try make(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
        func add(_ name: String, _ size: Int, _ read: (Int) throws -> Data) throws {
            let mode = FileMode.regular | 0o644, size = UInt64(size), date = TestSupport.date
            switch writer {
            case let zip as ZipWriter: try zip.add(name: name, mode: mode, size: size, date: date, atime: nil, owners: nil, read: read)
            case let tar as TarWriter: try tar.add(name: name, mode: mode, size: size, date: date, owners: nil, hardLink: nil, read: read)
            case let sevenZip as SevenZipWriter: try sevenZip.add(name: name, mode: mode, size: size, date: date, read: read)
            case let lha as LHAWriter: try lha.add(name: name, mode: mode, size: size, date: date, read: read)
            default: try (writer as! AppleArchiveWriter).add(name: name, mode: mode, size: size, date: date, owners: nil, read: read)
            }
        }
        if let first { try add("first", first, Source(size: first, fault: .exact).read) }
        // Apple Archive は system の thread が書くので、途中の長さは決まらない。
        let isApple = writer is AppleArchiveWriter
        func observe() -> String {
            var info = stat()
            guard !isApple, fstat(fd, &info) == 0 else { return "" }
            return "\(info.st_size)/\(writer.pendingInputBytes)"
        }
        return Target(add: { try add(item, $0, $1) }, observe: observe) { succeeded in
            guard !succeeded else {
                try writer.finish()
                return "\(try contents(of: url, isApple: isApple)) \(log.writes)"
            }
            defer { writer.abort() }
            guard !isApple else { return "" }
            var emitted: [UInt64] = []
            let drained = Result<Void, any Error> {
                try writer.finishAdditions(didEmit: { emitted.append($0) })
                try writer.flushOutput()
            }
            return "\(emitted) \(describe(drained)) \(observe()) \(hash(try Data(contentsOf: url))) \(log.writes)"
        }
    }

    /// 完成した書庫の SHA-256。圧縮した byte を system が決める Apple Archive は、展開した中身で比べる。
    private static func contents(of url: URL, isApple: Bool) throws -> String {
        guard isApple else { return hash(try Data(contentsOf: url)) }
        let reader = try ArchiveReader.open(url: url)
        return try reader.entries.map { "\($0.name) \(hash(try reader.read($0)))" }.joined(separator: ",")
    }

    private static func zip(_ url: URL, _ options: WriterOptions, item: String = "item") throws -> Target {
        // 圧縮しない encoder を渡し、出力を system の zlib に依らせない。
        try target(url, item: item) {
            ZipWriter(output: $0, url: url, options: options, deflateBlockSize: 300_001,
                      deflateEncoder: { block, _ in block.input }, salt: { Data(repeating: 0x17, count: 16) })
        }
    }

    private static func sevenZip(_ url: URL, _ options: WriterOptions, item: String = "item", first: Int? = nil,
                                 chunkSize: Int? = nil) throws -> Target {
        try target(url, item: item, first: first) {
            try SevenZipWriter(output: $0, url: url, options: options, chunkSize: chunkSize) {
                XZLZMA2(payload: Data([1]) + $0 + Data([0]), properties: 0, uncompressedSize: UInt64($0.count), payloadOffset: 0)
            }
        }
    }

    private static func lha(_ url: URL, threads: Int, method: LHACompressionMethod = .lh5) throws -> Target {
        try target(url) { LHAWriter(output: $0, url: url, threads: threads, method: method, level: 1, encoder: { $0 }) }
    }

    /// folder の encoder を直接呼ぶ。writer からは自分で溜めた入力だけが渡り、この error は起きない。
    private static func folder(_ filter: SevenZipWriteFilter) -> Target {
        var packed = Data(), sizes = ""
        let options = WriterOptions(sevenZipMethod: .deflate, deflateLevel: 0, compressionThreads: 1)
        return Target(add: { size, read in
            let encoder = try SevenZipFolderEncoder.encode(size: UInt64(size), options: options, chunkSize: 600_001,
                                                           aes: nil, filter: filter, read: read, write: { packed.append($0) })
            sizes = "\(encoder.compressedSize)/\(encoder.packedSize)"
        }, observe: { "\(packed.count)" }, settle: { _ in "\(hash(packed)) \(sizes)" })
    }

    private static let sizes = [0, 1, chunk, chunk + 1, 600_001]
    /// 300,001 byte ごとに区切る loop の、chunk と区切りの前後。
    private static let blockSizes = [1, chunk, 300_001, 600_002, 700_000]

    private static var zipRoutes: [Route] {
        [
            // 項目窓。無圧縮の項目はすぐ窓へ入り、圧縮する一つ目の項目は後続を待つ。
            Route(name: "zip window", item: "item.png", sizes: sizes) {
                try zip($0, WriterOptions(compressionMethod: .zstd, compressionThreads: 4), item: "item.png")
            },
            Route(name: "zip window waiting", sizes: [chunk + 1]) {
                try zip($0, WriterOptions(compressionMethod: .zstd, zstdLevel: 1, compressionThreads: 4))
            },
            Route(name: "zip deflate", sizes: blockSizes, pieces: every(300_001)) {
                try zip($0, WriterOptions(compressionThreads: 1))
            },
            Route(name: "zip stored aes", sizes: [0, 1, chunk + 1, 1_100_000], pieces: every(DeflateBlock.size)) {
                try zip($0, WriterOptions(compressionMethod: .stored, password: "secret", compressionThreads: 1))
            },
            Route(name: "zip streamed", sizes: sizes, probesBeforeCheck: false) {
                try zip($0, WriterOptions(compressionMethod: .stored, compressionThreads: 1))
            },
            Route(name: "zip crypto", sizes: sizes) {
                try zip($0, WriterOptions(compressionMethod: .stored, password: "secret", zipEncryption: .zipCrypto, compressionThreads: 1))
            }
        ]
    }

    private static var tarRoutes: [Route] {
        [
            Route(name: "tar", sizes: sizes, probesBeforeCheck: false) { url in
                try target(url) { TarWriter(output: $0, url: url, compressor: nil) }
            },
            Route(name: "tar append", sizes: sizes, probesBeforeCheck: false) { url in
                let log = Log()
                return try target(url, log: log) {
                    TarWriter(output: $0, url: url, compressor: nil, recordsMemberLayout: true, observesWrites: true,
                              willWrite: { log.writes.append($0) })
                }
            },
            Route(name: "apple archive", sizes: sizes, acceptsUpToPiece: true) { url in
                try target(url) { try AppleArchiveWriter(output: $0, url: url, threads: 1) }
            }
        ]
    }

    private static var lhaRoutes: [Route] {
        [
            Route(name: "lha window", sizes: [1_100_000]) { try lha($0, threads: 4) },
            Route(name: "lha member", sizes: [0, 1, chunk, chunk + 1, 1 << 20]) { try lha($0, threads: 1) },
            Route(name: "lha member window", sizes: [0, 1, chunk + 1]) { try lha($0, threads: 4) },
            Route(name: "lha stored", sizes: sizes, probesBeforeCheck: false) { try lha($0, threads: 1, method: .stored) },
            Route(name: "lha streamed", sizes: [1_100_000], pieces: every(1 << 20), probesBeforeCheck: false) { try lha($0, threads: 1) }
        ]
    }

    private static var sevenZipRoutes: [Route] {
        [
            Route(name: "7z window", sizes: sizes) {
                try sevenZip($0, WriterOptions(sevenZipMethod: .ppmd, ppmdMemoryMiB: 1, compressionThreads: 4))
            },
            // 項目窓の入力上限を超え、先行する項目があるので scratch に置く。
            Route(name: "7z window scratch", sizes: [chunk + 1, 600_001], probesBeforeCheck: false, inputLimit: 200_000) {
                try sevenZip($0, WriterOptions(sevenZipMethod: .ppmd, ppmdMemoryMiB: 1, compressionThreads: 4), first: 100)
            },
            Route(name: "7z lzma2", sizes: [0] + blockSizes, pieces: every(300_001)) {
                try sevenZip($0, WriterOptions(sevenZipMethod: .lzma2, compressionThreads: 1), chunkSize: 300_001)
            },
            Route(name: "7z copy", sizes: sizes, pieces: every(chunk)) {
                try sevenZip($0, WriterOptions(sevenZipMethod: .copy, compressionThreads: 1))
            },
            // 入力の終わりを確かめてから最後の chunk を書く。
            Route(name: "7z stored content", item: "item.png", sizes: [1, chunk, chunk + 1, 600_001]) {
                try sevenZip($0, WriterOptions(compressionThreads: 1), item: "item.png")
            }
        ]
    }

    private static var sevenZipFolderRoutes: [Route] {
        let head = 64 << 10
        return [
            // filter を選ぶ先頭 64 KiB と、残り。
            Route(name: "7z block auto", sizes: [0, 1, head, head + 1, 600_001],
                  pieces: { size in [min(size, head), size - min(size, head)].filter { $0 > 0 } }) {
                try sevenZip($0, WriterOptions(sevenZipMethod: .copy, sevenZipFilter: .auto, compressionThreads: 1))
            },
            Route(name: "7z block solid", sizes: [0, chunk + 1]) {
                try sevenZip($0, WriterOptions(sevenZipMethod: .copy, sevenZipSolid: .on(), compressionThreads: 1), first: 100)
            },
            // folder の入力がメモリの上限 1 MiB を超え、scratch に置く。
            Route(name: "7z block solid scratch", sizes: [1_100_000], probesBeforeCheck: false) {
                try sevenZip($0, WriterOptions(sevenZipMethod: .copy, sevenZipSolid: .on(), compressionThreads: 1), first: 100)
            },
            Route(name: "7z folder", sizes: [0, 1, 600_001, 700_000], pieces: every(600_001), label: "7z folder",
                  acceptsUpToPiece: true, checksEveryChunk: false, probesBeforeCheck: false) { _ in folder(.none) },
            Route(name: "7z folder filter", sizes: [0, 1, 600_001, 700_000], label: "7z filter", endLabel: "7z folder",
                  probesBeforeCheck: false) { _ in folder(.delta(4)) }
        ]
    }

    private static let digests: [String: String] = [
        "zip window": "3cef461c3f8e46efaadc1c8b94383719603fbe23dd315064d2106f43febc6fce",
        "zip window waiting": "6949dc9c06e452037ee410a34aebee29f5058ca23ae1d5e83404db468c852364",
        "zip deflate": "e9caf4eec9e3eec62ff1cea2bac926d169eff8b9a9de3e5bf20f79bd404993e2",
        "zip stored aes": "54d93e23763b975985a0ca9d9646d0693d2dff7e58a00a417b74abe41323b468",
        "zip streamed": "ae76c0d1589cd61bda1133cc5a56d7d1cab931bac33558e2c0669fa762762893",
        "zip crypto": "de228ce0c6053db3a90430131e122af5ed0c545e251d8e3db2d5388ae34d96a9",
        "tar": "f882769ba0bfba0ebbe8e1cc9b7ba0273bd204d753943562c15d548b3cc40353",
        "tar append": "b5e293eddd8815e3e62dab6611de8e140c120fcf804fb734063753352a98f4a5",
        "apple archive": "194cd0571e7a0d2a79ba9c1f55835937d12c6d391899adf69a46acdcd460b4a5",
        "lha window": "156294cd9ba10a477d4c2a632f5396f822c4a4118ca208fe976132defc8dd200",
        "lha member": "b966600270835539a64949fb9ee57d427722c72804df36fc5977656f5ac06f9f",
        "lha member window": "b781f1ca56e7611f798d9d0aaeac113032ea52d56bdce01e237439bda407a711",
        "lha stored": "a876a11eff41fa2935afa80b71c09ed1114cfde72e856589c4a1b077faf17e9d",
        "lha streamed": "4a6a29346680290051d37eb671222261a2020cd3c1de904a64b1f31119c12e42",
        "7z window": "70ef4067220610595b515552d19d91cd22df8e38df91007630c5d17d5ae1206f",
        "7z window scratch": "7d7be949f6a9f293de24941cac243aab1907e2763308d2c7efaeb3a11249b338",
        "7z lzma2": "528f2003683cdebd344dfdd498ec5756f9e4213c6e3127b73f8fb3edfd935b6e",
        "7z copy": "00ed689eeefceccd394d1c2e86b11737754b58ba35a20246573f56f37d0c37cc",
        "7z stored content": "eb3eed60912a0a1ce2dca166e7e5742ff70074781b50309dcc85a2928726b1af",
        "7z block auto": "ded9e40c4b756b69d5c1e98f45162d7a789a05a243b67c6c80ba9c2e19c59159",
        "7z block solid": "a3ce937b80ada7d97628e590c49319c0039e0e02fe060df42610a0403ea82f9e",
        "7z block solid scratch": "5f32588676e62f79fad12565894d4b46648f3e9df40541a034925a2a7c06dc1f",
        "7z folder": "cc498b9832b4f8f8c3d2fa62604f9ac26d643d6d9bb393dacf664f118b960a55",
        "7z folder filter": "794bdf336037bb9752f22d36b57f45cff68ece8291087377ccca0898ac624296"
    ]

    func testEveryLoopKeepsRequestsErrorsAndOutput() async throws {
        // ZIP の DOS timestamp を digest を採った時の JST に揃える。
        let originalZone = getenv("TZ").map { String(cString: $0) }
        setenv("TZ", "Asia/Tokyo", 1)
        NSTimeZone.resetSystemTimeZone()
        defer {
            if let originalZone { setenv("TZ", originalZone, 1) } else { unsetenv("TZ") }
            NSTimeZone.resetSystemTimeZone()
        }
        let root = try TestSupport.directory("source-read")
        defer { try? FileManager.default.removeItem(at: root) }
        var changed: [String] = []
        for route in Self.zipRoutes + Self.tarRoutes + Self.lhaRoutes + Self.sevenZipRoutes + Self.sevenZipFolderRoutes {
            var record: [String] = []
            for size in route.sizes {
                let first = min(Self.chunk, route.pieces(size).first ?? 0)
                for fault in Fault.allCases where fault.applies(to: size, first: first) {
                    record.append(try await EntryCompressionConfiguration.$testingInputLimit.withValue(route.inputLimit) {
                        try await EncryptionPrimitives.$testingRandomBytes.withValue({ Data(repeating: 0x17, count: $0) }) {
                            try await Self.run(route, size: size, fault: fault, in: root)
                        }
                    })
                }
            }
            let digest = Self.hash(Data(record.joined(separator: "\n").utf8))
            TestSupport.report("SOURCE-READ \"\(route.name)\": \"\(digest)\"")
            if digest != Self.digests[route.name] {
                TestSupport.report(record.map { "SOURCE-READ-CASE \(route.name): \($0)" }.joined(separator: "\n"))
                changed.append(route.name)
            }
        }
        // main thread の外で続けて起こした失敗は、XCTest が一部を記録しないことがあるので、一度にまとめて報告する。
        XCTAssertEqual(changed, [], "記録が変わった形式がある")
    }

    /// 一つの項目を読ませ、要求と結果を写しの loop と比べて、記録の一行を返す。
    private static func run(_ route: Route, size: Int, fault: Fault, in root: URL) async throws -> String {
        struct Case: @unchecked Sendable { let target: Target, source: Source }
        let url = root.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let target = try route.open(url)
        let source = Source(size: size, fault: fault, observe: target.observe) { withUnsafeCurrentTask { $0?.cancel() } }
        let test = Case(target: target, source: source)
        let outcome = describe(await Task {
            Result<Void, any Error> { try autoreleasepool { try test.target.add(size, test.source.read) } }
        }.value)

        let model = Source(size: size, fault: fault), context = "\(route.name), \(size), \(fault)"
        let expected = describe(Result { try reference(route, model) })
        XCTAssertEqual(source.requests, model.requests, context)
        if model.cancelled, expected == "ok" {
            // 終わりを確かめた後に取消しを見るかは writer と大きさで違うので、digest だけで固定する。
            XCTAssertTrue(["ok", "cancelled"].contains(outcome), "\(context): \(outcome)")
        } else {
            XCTAssertEqual(outcome, expected, context)
        }
        return "\(size) \(fault) \(source.requests) \(source.observed) \(outcome) \(try target.settle(outcome == "ok"))"
    }

    // MARK: 一括追加の block と片

    /// 読むのは FileJob なので、要求より多く返す入力は作れない。取消しも FileJob が read の前に見る。
    func testBatchBlocksAndPiecesKeepWidthsCRCAndErrors() async throws {
        let root = try TestSupport.directory("source-read-batch"), width = 300_001
        defer { try? FileManager.default.removeItem(at: root) }
        for method: CompressionMethod in [.deflate, .xz] {
            for size in [1, Self.chunk, width, 2 * width, 700_000] {
                let widths = Self.every(width)(size), reads = widths.map { ($0 + Self.chunk - 1) / Self.chunk }.reduce(0, +)
                let pieces = widths.enumerated().map { index, count in
                    "entry=\(index == 0) crc=nil input=\(count)"
                }
                let crc = updateCRC(0, Self.corpus.prefix(size))
                var whole = pieces
                whole[pieces.count - 1] = pieces.last!.replacingOccurrences(of: "crc=nil", with: "crc=\(crc)")
                func check(_ difference: Int, cancelAt: Int? = nil, reads: Int, outcome: String, pieces: [String]) async throws {
                    let result = try await Self.batch(method, size: size, file: size + difference, width: width, cancelAt: cancelAt, in: root)
                    let context = "\(method), \(size) \(difference), cancel=\(cancelAt ?? -1)"
                    XCTAssertEqual(result.reads, reads, context)
                    XCTAssertEqual(result.outcome, outcome, context)
                    XCTAssertEqual(result.pieces, pieces, context)
                }
                let changed = "0 item sourceChanged(\"item\")"
                try await check(0, reads: reads + 1, outcome: "ok", pieces: whole)
                // 短い file では、1 byte 足りない read の後にもう一度読んで終わりを知る。1 byte の file だけは最初の read が空になる。
                try await check(-1, reads: size == 1 ? 1 : reads + 1, outcome: changed, pieces: Array(pieces.dropLast()))
                try await check(1, reads: reads + 1, outcome: changed, pieces: Array(pieces.dropLast()))
                for index in Set([1, reads]) {
                    try await check(0, cancelAt: index, reads: index, outcome: "cancelled", pieces: [])
                }
            }
        }
    }

    private static func batch(_ method: CompressionMethod, size: Int, file: Int, width: Int, cancelAt: Int?,
                              in root: URL) async throws -> (reads: Int, outcome: String, pieces: [String]) {
        let directory = try TestSupport.work(in: root), source = directory.appendingPathComponent("source")
        try corpus.prefix(file).write(to: source)
        return try await Task {
            let reads = Mutex(0)
            var pieces: [String] = []
            func emit(_ tag: ZipWriter.Tag, _ result: Prefetched?) {
                pieces.append("entry=\(tag.entry != nil) crc=\(tag.crc.map(String.init) ?? "nil") input=\(tag.inputBytes.map(String.init) ?? "nil")")
            }
            let outcome = try LZMAWriterConfiguration.$testingPieceSize.withValue(width) {
                try ZipWriter.$testingBatchXZEncoder.withValue({
                    XZLZMA2(payload: Data([1]) + $0 + Data([0]), properties: 0, uncompressedSize: UInt64($0.count), payloadOffset: 0)
                }) {
                    try FileJob.$testingDuringWorkerRead.withValue({ _, _ in
                        if reads.withLock({ $0 += 1; return $0 }) == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
                    }) {
                        let output = directory.appendingPathComponent("archive")
                        try Data().write(to: output)
                        let zip = ZipWriter(output: try FileHandle(forUpdating: output), url: output,
                            options: .init(compressionMethod: method, compressionThreads: 4), deflateBlockSize: width,
                            deflateEncoder: { block, _ in block.input }, salt: { Data() })
                        defer { zip.abandonAndWait() }
                        let entry = try zip.makeEntry(name: "item", mode: FileMode.regular | 0o644, size: UInt64(size),
                                                      date: TestSupport.date, atime: nil, owners: nil)
                        var info = stat()
                        XCTAssertEqual(lstat(source.path, &info), 0)
                        let addition = ArchiveAddition(path: "item", source: .contents(of: source))
                        let job = FileJob(index: 0, addition: addition, path: Array(source.path.utf8CString),
                            expected: DiskSignature(info), size: size, deflate: method == .deflate, limiter: SourcePrefetchLimiter(threads: 4))
                        let result = Result<Void, any Error> {
                            try zip.submitLarge(entry, file: job, attribution: .init(index: 0, addition: addition), emit: emit)
                        }
                        // 失敗の前に投入した片は、窓に残っている。
                        try? zip.drain(emit: emit)
                        if case let .failure(error as ArchiveAdditionError) = result {
                            return "\(error.index) \(error.path) \(error.underlying)"
                        }
                        return describe(result)
                    }
                }
            }
            return (reads.withLock { $0 }, outcome, pieces)
        }.value
    }

    // MARK: filter

    /// filter は命令の端数を持ち越すので、出力が出るまで読み続ける。出力が残っていれば、読まず、取消しも見ない。
    func testFilteredInputReadsUntilOutputIsReady() async throws {
        let input = SevenZipFilteredInput(filter: .x86(0), size: 23)
        var requests: [Int] = [], remaining = 23, returned: [Int] = []
        repeat {
            returned.append(try input.read(8) { count in
                requests.append(count)
                let length = min(count, 3, remaining)
                remaining -= length
                return Data(count: length)
            }.count)
        } while returned.last != 0
        XCTAssertEqual(requests, [23, 20, 17, 14, 11, 8, 5, 2])
        XCTAssertEqual(returned, [2, 3, 3, 3, 3, 3, 6, 0])

        for bytes in [0, 24] {
            let input = SevenZipFilteredInput(filter: .x86(0), size: 23)
            XCTAssertThrowsError(try input.read(8) { _ in Data(count: bytes) }) {
                XCTAssertEqual($0 as? WriterError, .sourceChanged("7z filter"), "\(bytes)")
            }
        }

        let counts = await Task {
            let input = SevenZipFilteredInput(filter: .delta(4), size: UInt64(Self.chunk) + 1)
            var counts: [Int] = []
            let result = Result<Void, any Error> {
                for _ in 0..<3 {
                    counts.append(try input.read(Self.chunk / 2) { count in
                        withUnsafeCurrentTask { $0?.cancel() }
                        return Data(count: count)
                    }.count)
                }
            }
            XCTAssertEqual(Self.describe(result), "cancelled")
            return counts
        }.value
        XCTAssertEqual(counts, [Self.chunk / 2, Self.chunk / 2])
    }

    // MARK: SourceRead

    private func bytes(_ count: Int) -> Data { Data(repeating: 1, count: count) }

    /// 要求を記録し、返す長さを順に指定する closure。並びが尽きれば空を返す。
    private final class Script {
        private var lengths: [Int]
        private(set) var requests: [Int] = []
        init(_ lengths: [Int]) { self.lengths = lengths }
        func read(_ count: Int) -> Data {
            requests.append(count)
            return Data(repeating: 1, count: lengths.isEmpty ? 0 : lengths.removeFirst())
        }
    }

    func testExactlyRequestsChunksUntilCountIsReached() throws {
        let chunk = Self.chunk
        for (count, lengths, requests) in [
            (0, [], []), (1, [1], [1]), (chunk - 1, [chunk - 1], [chunk - 1]), (chunk, [chunk], [chunk]),
            (chunk + 1, [chunk, 1], [chunk, 1]), (2 * chunk, [chunk, chunk], [chunk, chunk]),
            // 短い read の続きは、残りだけを要求する。
            (chunk + 10, [4, chunk, 6], [chunk, chunk, 6]), (5, [2, 2, 1], [5, 3, 1])
        ] as [(Int, [Int], [Int])] {
            let script = Script(lengths)
            var received: [Int] = []
            try SourceRead.exactly(UInt64(count), label: "item", read: script.read) { received.append($0.count) }
            XCTAssertEqual(script.requests, requests, "\(count)")
            XCTAssertEqual(received, lengths, "\(count)")

            let collected = Script(lengths)
            var input = Data([9, 9])
            try SourceRead.collect(count, into: &input, label: "item", read: collected.read)
            XCTAssertEqual(collected.requests, requests, "\(count)")
            XCTAssertEqual(input, Data([9, 9]) + bytes(count), "\(count)")
        }
    }

    func testShortAndOverReadsThrowBeforeTheChunkIsUsed() {
        let chunk = Self.chunk
        for (count, lengths, bound, received) in [
            (5, [], .requested, []), (5, [4], .requested, [4]), (5, [6], .requested, []), (5, [2, 4], .requested, [2]),
            (chunk + 9, [chunk + 1], .requested, []), (chunk + 9, [chunk, 10], .requested, [chunk]),
            (5, [6], .remaining, []), (chunk + 9, [chunk + 10], .remaining, []), (chunk + 9, [chunk + 1, 9], .remaining, [chunk + 1])
        ] as [(Int, [Int], SourceRead.Bound, [Int])] {
            let context = "\(count) \(lengths) \(bound)"
            var used: [Int] = []
            XCTAssertThrowsError(try SourceRead.exactly(UInt64(count), label: "item", bound: bound, read: Script(lengths).read) {
                used.append($0.count)
            }, context) { XCTAssertEqual($0 as? WriterError, .sourceChanged("item"), context) }
            XCTAssertEqual(used, received, context)

            var input = Data()
            XCTAssertThrowsError(try SourceRead.collect(count, into: &input, label: "item", bound: bound, read: Script(lengths).read), context) {
                XCTAssertEqual($0 as? WriterError, .sourceChanged("item"), context)
            }
            XCTAssertEqual(input.count, received.reduce(0, +), context)
        }
    }

    func testRemainingBoundAcceptsLongerChunksWithinCount() throws {
        let chunk = Self.chunk, script = Script([chunk + 5, 4])
        var received: [Int] = []
        try SourceRead.exactly(UInt64(chunk) + 9, label: "item", bound: .remaining, read: script.read) { received.append($0.count) }
        XCTAssertEqual(script.requests, [chunk, 4])
        XCTAssertEqual(received, [chunk + 5, 4])
    }

    func testExpectEndProbesOneByte() throws {
        let ended = Script([])
        try SourceRead.expectEnd(label: "item", read: ended.read)
        XCTAssertEqual(ended.requests, [1])
        XCTAssertThrowsError(try SourceRead.expectEnd(label: "item", read: Script([1]).read)) {
            XCTAssertEqual($0 as? WriterError, .sourceChanged("item"))
        }
    }

    func testErrorsFromReadAndEachPassThrough() {
        XCTAssertThrowsError(try SourceRead.exactly(5, label: "item", read: { _ in throw SourceFailure() }, each: { _ in })) {
            XCTAssertTrue($0 is SourceFailure)
        }
        XCTAssertThrowsError(try SourceRead.expectEnd(label: "item") { _ in throw SourceFailure() }) { XCTAssertTrue($0 is SourceFailure) }
        let script = Script([2, 3])
        XCTAssertThrowsError(try SourceRead.exactly(5, label: "item", read: script.read) { _ in throw SourceFailure() }) {
            XCTAssertTrue($0 is SourceFailure)
        }
        XCTAssertEqual(script.requests, [5])
    }

    /// 取消しは read の前にだけ見る。取り消した read が返した chunk は、長さを調べてから渡す。
    func testCancellationIsCheckedBeforeEachReadUnlessDisabled() async {
        func outcome(_ lengths: [Int], checks: Bool, cancelsBefore: Bool = false) async -> (requests: [Int], received: [Int], outcome: String) {
            await Task {
                if cancelsBefore { withUnsafeCurrentTask { $0?.cancel() } }
                let script = Script(lengths)
                var received: [Int] = []
                let result = Result<Void, any Error> {
                    try SourceRead.exactly(5, label: "item", checksCancellation: checks, read: { count in
                        withUnsafeCurrentTask { $0?.cancel() }
                        return script.read(count)
                    }, each: { received.append($0.count) })
                    try SourceRead.expectEnd(label: "item", read: script.read)
                }
                return (script.requests, received, Self.describe(result))
            }.value
        }
        let changed = "sourceChanged(\"item\")"
        for (lengths, checks, before, expected) in [
            ([2, 3], true, false, ([5], [2], "cancelled")),
            ([2, 3], false, false, ([5, 3, 1], [2, 3], "ok")),
            ([2, 3], true, true, ([], [], "cancelled")),
            ([2, 3], false, true, ([5, 3, 1], [2, 3], "ok")),
            // 最後の chunk と終わりの確認には、取消しの確認を挟まない。
            ([5], true, false, ([5, 1], [5], "ok")),
            ([5, 1], true, false, ([5, 1], [5], changed)),
            ([0], true, false, ([5], [], changed)),
            ([6], true, false, ([5], [], changed))
        ] as [([Int], Bool, Bool, ([Int], [Int], String))] {
            let actual = await outcome(lengths, checks: checks, cancelsBefore: before), context = "\(lengths) \(checks) \(before)"
            XCTAssertEqual(actual.requests, expected.0, context)
            XCTAssertEqual(actual.received, expected.1, context)
            XCTAssertEqual(actual.outcome, expected.2, context)
        }
    }
}
