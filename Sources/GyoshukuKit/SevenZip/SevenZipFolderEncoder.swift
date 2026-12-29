import Foundation
internal import KaitoKit

// writer・solid の作り直しで圧縮方式と AES の framing を共有する。header の既定は LZMA2。
final class SevenZipFolderEncoder {
    let aes: SevenZipAESEncryptor?
    private let method: SevenZipCompressionMethod
    private let deflateLevel: Int
    private let bzip2Level: Int
    private var bzip2: ParallelBzip2StreamEncoder?
    private let cancellation: CompressionCancellation?
    private let bzip2Threads: Int
    private let workerActivity: (@Sendable (Bool) -> Void)?
    private var rawLZMA: LZMAEncoder?
    private var ppmd: PPMd7StreamEncoder?
    private let ppmdConfiguration: PPMd7EncoderProperties?
    private let lzma: LZMAWriterConfiguration?
    private let size: UInt64
    private let filter: SevenZipWriteFilter
    var lzmaProperties: Data { lzma?.properties?.bytes ?? LZMAEncoderProperties.preset(6).bytes }
    var ppmdProperties: Data { ppmdConfiguration?.coderProperties ?? Data([6, 0, 0, 0, 1]) }
    private(set) var properties: UInt8 = 0
    private(set) var compressedSize: UInt64 = 0
    private(set) var packedSize: UInt64 = 0

    /// 方式ごとの設定は options から解決する。片を直接渡す writer の逐次経路と `encode` が同じ設定になる。
    init(size: UInt64, options: WriterOptions, aes: SevenZipAESEncryptor?, filter: SevenZipWriteFilter = .none,
         workerActivity: (@Sendable (Bool) -> Void)? = nil, cancellation: CompressionCancellation? = nil) throws {
        let method = options.sevenZipMethod
        self.aes = aes; self.method = method; deflateLevel = options.deflateLevel; bzip2Level = options.bzip2Level
        lzma = method == .lzma || method == .lzma2
            ? try LZMAWriterConfiguration(options: options, raw: method == .lzma, parallelFinder: true, size: size) : nil
        ppmdConfiguration = method == .ppmd ? try options.ppmd7Properties() : nil
        bzip2Threads = method == .bzip2 ? ParallelBzip2StreamEncoder.resolvedThreads(options: options) : 1
        self.size = size; self.filter = filter
        self.workerActivity = workerActivity; self.cancellation = cancellation
        // 空の solid folder でも選択した辞書を宣言する。Apple 経路の既定値は変えない。
        if method == .lzma2, let properties = lzma?.properties {
            self.properties = LZMA2Encoder.dictionaryProperty(for: properties.dictSize)
        }
    }

    func consume(_ result: SevenZipChunkOutput, write: (Data) throws -> Void) throws {
        switch result {
        case .lzma2(let compressed):
            guard let control = compressed.payload.first, control == 1 || control >= 0xE0,
                  compressed.payload.last == 0 else { throw WriterError.compression(-1) }
            properties = max(properties, compressed.properties)
            try emit(compressed.payload.dropLast(), write: write)
        case .packed(let bytes): try emit(bytes, write: write)
        case .input(let bytes):
            if method == .lzma {
                try beginRawLZMA()
                try emit(lzmaWriterOperation { try rawLZMA!.push(bytes) }, write: write)
            } else if method == .bzip2 {
                try beginBzip2()
                try bzip2!.write(bytes, finish: false) { try emit($0, write: write) }
            } else if method == .ppmd {
                try beginPPMd()
                try ppmd!.write(bytes, finish: false) { try emit($0, write: write) }
            } else { try emit(bytes, write: write) }
        }
    }
    func finish(write: (Data) throws -> Void) throws {
        switch method {
        case .lzma2: try emit(Data([0]), write: write)
        case .lzma:
            try beginRawLZMA()
            try emit(lzmaWriterOperation { try rawLZMA!.finish() }, write: write)
            rawLZMA = nil
        case .bzip2:
            try beginBzip2()
            try bzip2!.write(Data(), finish: true) { try emit($0, write: write) }
            bzip2 = nil
        case .ppmd:
            try beginPPMd()
            try ppmd!.write(Data(), finish: true) { try emit($0, write: write) }
            ppmd = nil
        case .deflate:
            // 生存する substream が全て空でも、Deflate の終端を持つ一つの stream にする。
            if compressedSize == 0 {
                try emit(DeflateBlock.encode(.init(input: Data(), dictionary: Data(), final: true), level: deflateLevel), write: write)
            }
        case .copy: break
        }
        if let aes { try output(aes.finish(), write: write) }
    }
    func abandon() { bzip2?.abandon(); bzip2 = nil; rawLZMA?.abandon(); rawLZMA = nil }

    private func beginBzip2() throws {
        if bzip2 == nil {
            bzip2 = try ParallelBzip2StreamEncoder(level: bzip2Level, threads: bzip2Threads, size: size,
                cancellation: cancellation, workerActivity: workerActivity)
        }
    }

    private func beginRawLZMA() throws {
        if rawLZMA == nil {
            guard let lzma else { throw WriterError.invalidState }
            rawLZMA = try lzma.rawEncoder(size: size, endMarker: false)
        }
    }
    private func beginPPMd() throws {
        if ppmd == nil {
            guard let ppmdConfiguration else { throw WriterError.invalidState }
            ppmd = try PPMd7StreamEncoder(properties: ppmdConfiguration)
        }
    }
    private func emit(_ data: Data, write: (Data) throws -> Void) throws {
        compressedSize = try checkedAdd(compressedSize, UInt64(data.count))
        for offset in stride(from: 0, to: data.count, by: IOChunk.size) {
            try Task.checkCancellation()
            let start = data.startIndex + offset
            let chunk = data[start..<min(start + IOChunk.size, data.endIndex)]
            try output(aes.map { try $0.encrypt(chunk) } ?? chunk, write: write)
        }
    }
    private func output(_ bytes: Data, write: (Data) throws -> Void) throws {
        try write(bytes)
        packedSize = try checkedAdd(packedSize, UInt64(bytes.count))
    }

    func folder(size: UInt64, crc: UInt32? = nil, substreamCount: Int = 1) -> SevenZipEditModel.Folder {
        let methodCoder = SevenZipEditModel.Coder.compression(method, properties: properties,
            lzmaProperties: lzmaProperties, ppmdProperties: ppmdProperties)
        var coders: [SevenZipEditModel.Coder] = aes.map { [.aes(properties: Array($0.properties))] } ?? []
        coders.append(methodCoder)
        if let coder = filter.coder { coders.append(coder) }
        var sizes: [UInt64] = aes == nil ? [] : [compressedSize]
        sizes.append(size)
        if filter.coder != nil { sizes.append(size) }
        return .init(coders: coders, bindPairs: (1..<coders.count).map { .init(input: $0, output: $0 - 1) }, packedInputs: [0],
                     unpackSizes: sizes, finalOutput: coders.count - 1,
                     crc32: crc, packIndices: 0..<1, substreamIndices: 0..<substreamCount)
    }

    static func encode(size: UInt64, options: WriterOptions, chunkSize: Int? = nil, inlineSingleThread: Bool = false,
                       batchCount: Int = LZMAWriterConfiguration.batchCount, aes: SevenZipAESEncryptor?, filter: SevenZipWriteFilter = .none,
                       workerActivity: (@Sendable (Bool) -> Void)? = nil, cancellation: CompressionCancellation? = nil, read: (Int) throws -> Data,
                       write: (Data) throws -> Void) throws -> SevenZipFolderEncoder {
        let encoder = try SevenZipFolderEncoder(size: size, options: options, aes: aes, filter: filter,
            workerActivity: workerActivity, cancellation: cancellation)
        let pipeline = try SevenZipChunkPipeline<Void>(options: options, chunkSize: chunkSize, size: size, inlineSingleThread: inlineSingleThread, workerActivity: workerActivity)
        let filtered = filter == .none ? nil : SevenZipFilteredInput(filter: filter, size: size)
        defer { pipeline.abandonAndWait(); encoder.abandon() }
        func emit(_: Void, _ result: SevenZipChunkOutput?) throws {
            if let result { try encoder.consume(result, write: write) }
        }
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            let count = Int(min(UInt64(pipeline.chunkSize), remaining))
            var data = Data()
            data.reserveCapacity(count)
            // 取消しは片ごとに上で見る。片に収まる限り、要求より長い chunk も受け取る。
            try SourceRead.collect(count, into: &data, label: "7z folder", bound: .remaining, checksCancellation: false) { requested in
                try filtered.map { try $0.read(requested, source: read) } ?? read(requested)
            }
            remaining -= UInt64(data.count)
            try pipeline.submit(data, tag: (), isLast: remaining == 0, batchCount: batchCount, emit: emit)
        }
        try SourceRead.expectEnd(label: "7z folder", read: read)
        try pipeline.finish(emit: emit)
        try encoder.finish(write: write)
        return encoder
    }
}

/// 項目窓（SevenZipWriter）と folder 窓（SevenZipBlockWriter）の worker が共有する本体。
/// 一つの job を、予約された codec 数だけで spool へ符号化する。入力の開き方・CRC・結果の形と、
/// 失敗した時に spool を閉じる処理は窓ごとに残す。
struct SevenZipFolderWorker: Sendable {
    private let chunkSize: Int?
    private let cancellation: CompressionCancellation
    private let workerActivity: (@Sendable (Bool) -> Void)?
    // task-local は worker の thread へ引き継がれないので、窓を作った時点の注入を捕捉する。
    private let bzip2Encoder = ParallelBzip2StreamEncoder.testingEncoder
    private let workerRead = SevenZipWriter.testingWorkerRead
    private let assistance = LZMAWriterConfiguration.testingAssistance

    init(chunkSize: Int?, cancellation: CompressionCancellation, workerActivity: (@Sendable (Bool) -> Void)? = nil) {
        self.chunkSize = chunkSize; self.cancellation = cancellation; self.workerActivity = workerActivity
    }

    func encode(name: String, size: UInt64, options: WriterOptions, threads: Int, aes: SevenZipAESEncryptor?,
                filter: SevenZipWriteFilter = .none, to spool: OrderedEntrySpool,
                read: (Int) throws -> Data) throws -> SevenZipFolderEncoder {
        var workerOptions = options
        workerOptions.compressionThreads = threads
        return try ParallelBzip2StreamEncoder.$testingEncoder.withValue(bzip2Encoder) {
            try LZMAWriterConfiguration.$testingAssistance.withValue(assistance) {
                try SevenZipFolderEncoder.encode(size: size, options: workerOptions, chunkSize: chunkSize, inlineSingleThread: true,
                    aes: aes, filter: filter, workerActivity: workerActivity, cancellation: cancellation, read: { count in
                        try cancellation.check()
                        try workerRead?(name, size)
                        return try read(count)
                    }, write: { bytes in
                        try cancellation.check()
                        try spool.append(bytes)
                    })
            }
        }
    }
}

/// 一つの job へ貸す codec 数。項目窓と folder 窓が同じ予算を同じ規則で分ける。
/// 片数と、投入の前に空ける最低数は窓ごとに違うので呼出側が決める。上限は要求した並列数から求め、固定の core 数で打ち切らない。
struct SevenZipThreadShare {
    /// 長い単一 stream は専用の codec を使い、通常窓の空きを待たず、通常窓の予約にも数えない。
    let usesReservedCodec: Bool
    /// 専用の codec を除いた、通常窓が分け合う数。
    let normalCodecs: Int
    /// 単一 stream の片数に当たる数。長い LZMA だけが parser と finder の二つを使う。
    let finderThreads: Int
    private let isLongPole: Bool
    private let longPoleThreads: Int
    private let requestedThreads: Int

    init(method: SevenZipCompressionMethod, isLongPole: Bool, requestedThreads: Int, codecThreads: Int, longPoleThreads: Int) {
        self.isLongPole = isLongPole; self.longPoleThreads = longPoleThreads; self.requestedThreads = requestedThreads
        usesReservedCodec = isLongPole && longPoleThreads > 0
        normalCodecs = codecThreads - longPoleThreads
        finderThreads = isLongPole && method == .lzma ? min(2, normalCodecs) : 1
    }

    /// 先行する job の予約が返るまで投入を待つか。
    func mustWait(assigned: Int, minimum: Int) -> Bool { !usesReservedCodec && normalCodecs - assigned < minimum }

    /// 長い job は空いている枠まで使い、通常の job 向けの等分で逐次化しない。
    func threads(pieces: Int, assigned: Int, pending: Int) -> Int {
        if usesReservedCodec { return longPoleThreads }
        return min(pieces, normalCodecs - assigned, isLongPole ? normalCodecs : max(1, requestedThreads / (pending + 1)))
    }

    /// 通常窓の予約として数える分。専用の codec は pipeline の専用枠の返却で再利用する。
    func normalThreads(_ threads: Int) -> Int { usesReservedCodec ? 0 : threads }
}

/// 作り直した solid folder の scratch と、その folder が持つ file・置換後の定義。
struct SevenZipReencodedFolder {
    let files: [Int]
    let scratch: ScratchFileSlice
    let replacement: SevenZipEditPlan.Replacement
}
