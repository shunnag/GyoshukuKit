import Foundation

// ZIP の record を直列化する。名前の検証・衝突検査・ディスク探索は ArchiveWriter と共有し、ここでは ZIP だけを扱う。
// position は論理 offset。出力 buffer は seek、外部への引渡し、公開操作の完了前に書き出す。
final class ZipWriter {
    // 大項目の投入直前に先行 block が窓に残っていることを検証する。
    @TaskLocal static var testingBeforeBatchBlocks: (@Sendable (Int, Int, UInt64) -> Void)?
    @TaskLocal static var testingBatchXZEncoder: LZMA2ChunkPipeline<Void>.Encoder?
    typealias AppendedRecords = (entries: [ZipRecords.Entry], end: UInt64)

    // 最初の block は entry、最後は crc を運ぶ。一括追加の block は帰属先と入力幅も運び、
    // 最後の verification で先行 callback 中の source 置換を検査する。
    struct Tag {
        let entry: ZipRecords.Entry?
        let crc: UInt32?
        var attribution: AdditionAttribution? = nil
        var inputBytes: UInt64? = nil
        var verification: FileJob? = nil
        var keysOnly = false
    }

    private let output: FileHandle
    private let url: URL
    private let options: WriterOptions
    private let deflateBlockSize: Int
    private let pipeline: OrderedChunkPipeline<ZipWork, Prefetched, Tag>
    private let salt: () throws -> Data
    private let aesPassword: Data?
    private let entryCompressor: ZipEntryCompressor
    private let entryPipeline: OrderedChunkPipeline<EntryInput, EncodedEntry, Tag>?
    private let entryCancellation = CompressionCancellation()
    private var earlyEntry: (index: Int, ticket: OrderedChunkPipeline<EntryInput, EncodedEntry, Tag>.Early)?

    // 項目ごとに一度だけ決める経路。各呼出側はこの値を読み、名前・設定から判定し直さない。
    struct EntryRoute: Equatable, Sendable {
        let method: CompressionMethod
        /// 項目窓の一枠が入力全体を保持する上限。
        let slotLimit: Int
        /// 一枠に収まらない通常ファイル。worker が読みながら圧縮し、disk spool へ運ぶ。
        let streamed: Bool
        /// 項目別の追加が入力を読み切り、項目窓へ渡す。
        let usesEntryWindow: Bool
        /// 一括追加が一つの job か block で先読みする上限。
        let singleBlockLimit: Int
        /// singleBlockLimit を超えても、項目別の追加へ戻さず一括追加の窓へ流せる。
        let supportsBatchStream: Bool
        /// singleBlockLimit を超える項目を、XZ の片か Zstandard の独立 frame に分けて窓へ渡す。
        let splitsIntoPieces: Bool
        /// 一括追加の最長の項目として、前の項目より先に圧縮を始められる。
        let supportsEarlyEntry: Bool
    }

    // 項目窓の job。種類ごとに worker が要る値だけを運ぶ。
    private enum EntryJob: Sendable {
        /// 項目別の追加が読み終えた入力。spool が無ければ無圧縮のまま返す。
        case buffered(Data, name: String, method: CompressionMethod, spool: OrderedEntrySpool?)
        /// 一括追加の一枠に収まる file。worker が全体を読んでから、buffered と同じく圧縮する。
        case file(FileJob, method: CompressionMethod, spool: OrderedEntrySpool?)
        /// 一枠を超える file。worker が読みながら圧縮し、全入力を保持しない。
        case streamed(FileJob, method: CompressionMethod, spool: OrderedEntrySpool)
        case xzPiece(Data, AdditionAttribution)
        case zstdFrame(Data, AdditionAttribution)
        /// 先行した項目の鍵。圧縮結果は early の job が運ぶ。
        case keysOnly(AdditionAttribution)

        var spool: OrderedEntrySpool? {
            switch self {
            case let .buffered(_, _, _, spool), let .file(_, _, spool): spool
            case let .streamed(_, _, spool): spool
            case .xzPiece, .zstdFrame, .keysOnly: nil
            }
        }

        /// 失敗を帰属させる一括追加の項目。項目別の追加には無い。
        var attribution: AdditionAttribution? {
            switch self {
            case .buffered: nil
            case let .file(file, _, _), let .streamed(file, _, _):
                AdditionAttribution(index: file.index, addition: file.addition)
            case let .xzPiece(_, attribution), let .zstdFrame(_, attribution), let .keysOnly(attribution): attribution
            }
        }
    }
    // 鍵導出は種類によらず、worker の最初に行う。
    private struct EntryInput: Sendable {
        let job: EntryJob
        var aes: ZipAESEncryptor.KeyInput? = nil
    }
    private struct EncodedEntry: Sendable {
        let spool: OrderedEntrySpool?
        let data: Data
        let crc: UInt32
        var xzBlock: XZLZMA2? = nil
        var aes: ZipAESEncryptor.KeyMaterial? = nil
    }
    private var waitingEntry: (entry: ZipRecords.Entry, name: String, input: Data)?
    private var emittingEntry: ZipRecords.Entry?
    private var emittingHeaderSize = 0
    private var emittingStart: UInt64 = 0
    private var emittingAES: ZipAESEncryptor?
    private var earlyAES: ZipAESEncryptor.KeyMaterial?
    private var xzRecords = Data()
    private var xzBlockCount: UInt64 = 0
    private(set) var position: UInt64 = 0
    private var outputBuffer = Data()
    private var bufferedAttribution: AdditionAttribution?
    private var appendStart: UInt64 = 0
    private var recordBase: UInt64 = 0
    private(set) var entries: [ZipRecords.Entry] = []

    init(output: FileHandle, url: URL, options: WriterOptions, deflateBlockSize: Int,
         deflateEncoder: @escaping DeflateBlock.Encoder, salt: @escaping () throws -> Data) {
        self.output = output
        self.url = url
        self.options = options
        self.deflateBlockSize = min(deflateBlockSize, options.deflatePieceSize)
        self.salt = salt
        aesPassword = options.zipEncryption == .aes256 ? options.password.map { Data($0.utf8) } : nil
        entryCompressor = ZipEntryCompressor(options: options)
        let entryConfiguration = EntryCompressionConfiguration(options: options)
        let entryThreads = entryConfiguration.threads
        let finderReservation = LZMAFinderThreadReservation(enabled: entryConfiguration.longPoleThreads > 0)
        let cancellation = entryCancellation
        var workerOptions = options
        workerOptions.compressionThreads = 1
        let resolvedWorkerOptions = workerOptions
        let xzEncoder = options.compressionMethod == .xz
            ? Self.testingBatchXZEncoder ?? (try? LZMAWriterConfiguration(options: options))?.encoder : nil
        entryPipeline = entryThreads > 1 && options.compressionMethod != .deflate && options.compressionMethod != .stored
            ? OrderedChunkPipeline(threads: entryThreads) { input in
                // 一枠が保持する入力の圧縮。無圧縮と空の項目は spool を持たず、入力をそのまま返す。
                func encode(_ data: Data, name: String, method: CompressionMethod, spool: OrderedEntrySpool?,
                            aes: ZipAESEncryptor.KeyMaterial?) throws -> EncodedEntry {
                    guard let spool else { return EncodedEntry(spool: nil, data: data, crc: updateCRC(0, data), aes: aes) }
                    var offset = 0
                    let crc = try ZipEntryCompressor(options: resolvedWorkerOptions, inlineSingleThread: true)
                        .compress(name: name, size: UInt64(data.count), method: method,
                            read: { count in
                                try cancellation.check()
                                let end = min(data.count, offset + count)
                                defer { offset = end }
                                return data.subdata(in: offset..<end)
                            }, emit: { bytes in
                                try cancellation.check()
                                try spool.append(bytes)
                            })
                    return EncodedEntry(spool: spool, data: Data(), crc: crc, aes: aes)
                }
                do {
                    let aes = try input.aes?.derive()
                    switch input.job {
                    case .keysOnly:
                        return EncodedEntry(spool: nil, data: Data(), crc: 0, aes: aes)
                    case let .xzPiece(data, _):
                        // 大きいXZも項目と同じ窓の葉workerで圧縮し、内側の待機workerを作らない。
                        // 項目窓は XZ の設定を解決できたときだけ作るので、encoder は必ずある。
                        guard let xzEncoder else { throw WriterError.invalidState }
                        try cancellation.check()
                        return EncodedEntry(spool: nil, data: Data(), crc: updateCRC(0, data),
                                            xzBlock: try xzEncoder(data), aes: aes)
                    case let .zstdFrame(data, _):
                        try cancellation.check()
                        return EncodedEntry(spool: nil, data: try ZstdFrameEncoder.encode(data, level: options.zstdLevel), crc: 0, aes: aes)
                    case let .streamed(file, method, spool):
                        // 大項目は窓の codec 一つで stream 圧縮し、全入力を保持せず disk spool へ運ぶ。
                        let parallelFinder = method == .lzma && finderReservation.acquire()
                        defer { if parallelFinder { finderReservation.release() } }
                        var jobOptions = resolvedWorkerOptions
                        if parallelFinder { jobOptions.compressionThreads = 2 }
                        let compressor = ZipEntryCompressor(options: jobOptions, inlineSingleThread: true)
                        let crc = try file.withReader { read in
                            try compressor.compress(name: file.addition.path, size: UInt64(file.size), method: method,
                                read: { try cancellation.check(); return try read($0) },
                                emit: { try cancellation.check(); try spool.append($0) })
                        }
                        return EncodedEntry(spool: spool, data: Data(), crc: crc, aes: aes)
                    case let .file(file, method, spool):
                        let data = try file.run { _ in throw WriterError.invalidState }.data
                        return try encode(data, name: file.addition.path, method: method, spool: spool, aes: aes)
                    case let .buffered(data, name, method, spool):
                        return try encode(data, name: name, method: method, spool: spool, aes: aes)
                    }
                } catch {
                    input.job.spool?.close()
                    if let item = input.job.attribution { throw additionFailure(error, index: item.index, addition: item.addition) }
                    throw error
                }
            } : nil
        pipeline = OrderedChunkPipeline(threads: options.resolvedCompressionThreads) {
            switch $0 {
            case let .block(block, attribution, aes):
                do {
                    let keys = try aes?.derive()
                    return Prefetched(data: try deflateEncoder(block, options.deflateLevel), crc: 0, zipAES: keys)
                }
                catch {
                    if let attribution { throw additionFailure(error, index: attribution.index, addition: attribution.addition) }
                    throw error
                }
            case let .stored(data, aes): return Prefetched(data: data, crc: 0, zipAES: try aes?.derive())
            case let .file(job, aes):
                do {
                    let keys = try aes?.derive()
                    let result = try job.run { try deflateEncoder($0, options.deflateLevel) }
                    return Prefetched(data: result.data, crc: result.crc, zipAES: keys)
                } catch { throw additionFailure(error, index: job.index, addition: job.addition) }
            case let .keys(aes): return Prefetched(data: Data(), crc: 0, zipAES: try aes.derive())
            }
        }
    }

    deinit { abort() }

    var pendingInputBytes: UInt64 { pipeline.pendingInputBytes + (entryPipeline?.pendingInputBytes ?? 0) + UInt64(waitingEntry?.input.count ?? 0) }

    // ZipCrypto は CRC が要るので spool を通り、一括追加の通常ファイルは項目別の経路へ戻す。
    var encryptsWithZipCrypto: Bool { options.password != nil && options.zipEncryption == .zipCrypto }

    // updater は既存書庫の CD の位置から書き始める。recordBase は entry.offset の基準で、原本の CD offset。
    func prepareAppend(at offset: UInt64, recordBase: UInt64?) {
        position = offset
        appendStart = offset
        self.recordBase = recordBase ?? offset
    }

    func finishAdditions(didEmit: ((UInt64) throws -> Void)?) throws {
        try flushWaitingEntry(didEmit: didEmit)
        try entryPipeline?.drain(didEmit: didEmit, emit: emitEntry)
        try pipeline.drain(didEmit: didEmit, emit: emitDeflate)
    }

    func drainAppendedRecords() throws -> AppendedRecords {
        try flushWaitingEntry()
        try entryPipeline?.drain(emit: emitEntry)
        try pipeline.drain(emit: emitDeflate)
        return (entries, position)
    }

    // 旧 CD は copyCentral が一定量ずつ運び、追加分の central と EOCD をこの writer が続けて書く。
    func finish(existingCount: UInt64, comment: Data,
                progress: ((UInt64, Int) throws -> Void)?,
                copyCentral: (_ emit: (Data) throws -> Void) throws -> Void) throws {
        try flushWaitingEntry()
        try entryPipeline?.finish(emit: emitEntry)
        try pipeline.finish(emit: emitDeflate)
        let start = position
        func emit(_ bytes: Data) throws {
            let offset = position
            try write(bytes)
            if let progress {
                try flushOutput()
                ZipCopyEngine.writeObserver?(offset, bytes.count)
                try progress(offset, bytes.count)
            }
        }
        var central = ZipCentralDirectory.CopyValidator(expectedCount: existingCount)
        try copyCentral { bytes in
            try central.consume(bytes)
            try emit(bytes)
        }
        try central.finish()
        for entry in entries {
            try autoreleasepool { try emit(entry.central()) }
        }
        try emit(ZipRecords.end(count: checkedAdd(existingCount, UInt64(entries.count)),
                                centralSize: position - start, centralOffset: start, comment: comment))
        try flushOutput()
        try output.truncate(atOffset: position)
        try output.synchronize()
        try output.close()
    }

    // 失敗した writer の pipeline を止め、未出力の buffer と進行中の entry を捨てる。
    func abort() {
        entryCancellation.cancel()
        entryPipeline?.abandonAndWait()
        // 通常追加の block は Data だけを所有する。取消しは codec の完了を待たない。
        // 一括追加の source descriptor は別の abandonAndWait() で回収する。
        pipeline.abandon()
        waitingEntry = nil
        emittingEntry = nil
        emittingAES = nil
        earlyAES = nil
        xzRecords = Data()
        xzBlockCount = 0
        outputBuffer.removeAll()
        bufferedAttribution = nil
    }

    // MARK: 項目別の追加

    func add(name: String, mode: UInt16, size: UInt64, date: Date, atime: Date?, owners: (UInt32, UInt32)?,
             read: (Int) throws -> Data) throws {
        try Task.checkCancellation()
        let route = self.route(name: name, mode: mode, size: size)
        let method = route.method
        if let entryPipeline, route.usesEntryWindow {
            try submitWaitingEntry()
            try entryPipeline.waitForCapacity(emit: emitEntry)
            let entry = try makeEntry(name: name, mode: mode, size: size, date: date, atime: atime, owners: owners, method: method)
            var input = Data()
            input.reserveCapacity(Int(size))
            while input.count < Int(size) {
                try Task.checkCancellation()
                let requested = min(IOChunk.size, Int(size) - input.count)
                let bytes = try read(requested)
                guard !bytes.isEmpty, bytes.count <= requested else { throw WriterError.sourceChanged(name) }
                input.append(bytes)
            }
            guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
            // 単独なら finish で直接書き、後続が来たときだけ worker へ渡す。
            if method != .stored, size >= 64 << 10, entry.encryption != .zipCrypto, entryPipeline.pendingCount == 0 {
                waitingEntry = (entry, name, input)
            } else {
                let spool = method == .stored || size == 0 ? nil
                    : try OrderedEntrySpool(directory: url.deletingLastPathComponent(), tag: "zip-entry")
                let aes = try keyInput(for: entry)
                try entryPipeline.submit(EntryInput(job: .buffered(input, name: name, method: method, spool: spool), aes: aes),
                    tag: Tag(entry: entry, crc: nil), weight: size,
                    inline: aes == nil && (method == .stored || size == 0 || (method == .zstd && size < 64 << 10)), emit: emitEntry)
            }
            return
        }
        try flushWaitingEntry()
        // 項目窓がある stored はその場で書き切り、二つの窓に未出力の本文を残さない。
        let usesBlockPipeline = method == .deflate
            || (method == .stored && entryPipeline == nil && mode.isRegularFileMode && aesPassword != nil)
        if !usesBlockPipeline || encryptsWithZipCrypto || entryPipeline != nil {
            try entryPipeline?.drain(emit: emitEntry)
            try pipeline.drain(emit: emitDeflate)
        }
        var entry = try makeEntry(name: name, mode: mode, size: size, date: date, atime: atime, owners: owners, method: method)
        let password = mode.isRegularFileMode ? options.password : nil
        if let password, entry.encryption == .zipCrypto {
            try writeZipCryptoEntry(&entry, name: name, password: password, read: read)
            entries.append(entry)
            return
        }
        if usesBlockPipeline {
            try submitDeflate(entry, name: name, emit: emitDeflate, read: read)
            return
        }
        try writeStreamedEntry(entry, name: name, read: read)
    }

    private func writeStreamedEntry(_ source: ZipRecords.Entry, name: String, read: (Int) throws -> Data) throws {
        var entry = source
        entry.offset = try checkedAdd(recordBase, position - appendStart)
        let aes = try streamedAES(for: entry)
        let header = entry.local()
        try write(header)
        let start = position
        if let aes { try write(aes.prefix) }
        entry.crc = try compressEntry(name: name, size: entry.size, method: entry.method, read: read) { chunk in
            try write(aes.map { try $0.encrypt(chunk) } ?? chunk)
        }
        if let aes { try write(aes.finish()) }
        entry.compressedSize = position - start
        try patchLocalHeader(entry, expectedSize: header.count)
        entries.append(entry)
    }

    private func submitWaitingEntry() throws {
        guard let waiting = waitingEntry else { return }
        waitingEntry = nil
        let spool = try OrderedEntrySpool(directory: url.deletingLastPathComponent(), tag: "zip-entry")
        // 待機中の AES の salt も、後続項目の salt より先に投入側で確保する。
        let aes = try keyInput(for: waiting.entry)
        try entryPipeline!.submit(EntryInput(job: .buffered(waiting.input, name: waiting.name, method: waiting.entry.method, spool: spool), aes: aes),
            tag: Tag(entry: waiting.entry, crc: nil), weight: UInt64(waiting.input.count), emit: emitEntry)
    }

    private func flushWaitingEntry(didEmit: ((UInt64) throws -> Void)? = nil) throws {
        guard let waiting = waitingEntry else { return }
        waitingEntry = nil
        var offset = 0
        try writeStreamedEntry(waiting.entry, name: waiting.name) { count in
            let end = min(waiting.input.count, offset + count)
            defer { offset = end }
            return waiting.input[offset..<end]
        }
        try didEmit?(UInt64(waiting.input.count))
    }

    // 圧縮と鍵導出を worker で行い、暗号化・header・本文・CRC は投入順に確定する。
    private func emitEntry(_ tag: Tag, _ result: EncodedEntry?) throws {
        guard let entry = tag.entry, let result else { throw WriterError.invalidState }
        if let spool = result.spool { try emitComplete(entry, spool: spool, crc: result.crc, aes: result.aes) }
        else { try emitComplete(entry, data: result.data, crc: result.crc, aes: result.aes) }
    }

    private func emitEntry(_ tag: Tag, _ result: EncodedEntry?, batchEmit: (Tag, Prefetched?) throws -> Void) throws {
        if tag.keysOnly {
            guard let aes = result?.aes, earlyAES == nil else { throw WriterError.invalidState }
            earlyAES = aes
            return
        }
        var result = result
        if let earlyAES {
            guard result != nil else { throw WriterError.invalidState }
            result!.aes = earlyAES
            self.earlyAES = nil
        }
        if let block = result?.xzBlock {
            // 項目APIと同じ一組のheader・block・index・footerを投入順に組み立てる。
            var bytes = Data()
            if tag.entry != nil {
                xzRecords = Data(); xzBlockCount = 0
                bytes.append(XZFraming.streamHeader)
            }
            xzRecords.append(try XZFraming.emitBlock(block, crc: result!.crc) { bytes.append($0) })
            xzBlockCount = try checkedAdd(xzBlockCount, 1)
            if tag.crc != nil {
                try XZFraming.emitIndexAndFooter(records: xzRecords, blockCount: xzBlockCount) { bytes.append($0) }
                xzRecords = Data(); xzBlockCount = 0
            }
            try batchEmit(tag, Prefetched(data: bytes, crc: 0, zipAES: result?.aes))
        } else if tag.attribution != nil {
            try batchEmit(tag, result.map { Prefetched(data: $0.data, crc: $0.crc, spool: $0.spool, zipAES: $0.aes) })
        } else { try emitEntry(tag, result) }
    }

    func emitComplete(_ source: ZipRecords.Entry, spool: OrderedEntrySpool, crc: UInt32,
                      attribution: AdditionAttribution? = nil, aes keys: ZipAESEncryptor.KeyMaterial? = nil) throws {
        try Task.checkCancellation()
        let scratch = spool
        defer { scratch.close() }
        var entry = source
        entry.offset = try checkedAdd(recordBase, position - appendStart)
        entry.crc = crc
        func emit(_ bytes: Data) throws { try write(bytes, attribution: attribution) }
        if entry.encryption == .zipCrypto {
            entry.compressedSize = try checkedAdd(scratch.length, 12)
            var encryptor = ZipCryptoEncryptor(password: options.password!)
            let header = try ZipCryptoEncryptor.header(crc: entry.crc)
            try emit(entry.local())
            try emit(encryptor.encrypt(header))
            try scratch.forEachChunk { try emit(encryptor.encrypt($0)) }
        } else {
            let aes = try encryptor(for: entry, keys: keys)
            entry.compressedSize = try checkedAdd(scratch.length, aes == nil ? 0 : 28)
            try emit(entry.local())
            if let aes { try emit(aes.prefix) }
            try scratch.forEachChunk { chunk in try emit(aes.map { try $0.encrypt(chunk) } ?? chunk) }
            if let aes { try emit(aes.finish()) }
        }
        entries.append(entry)
    }

    private func submitDeflate(_ entry: ZipRecords.Entry, name: String, attribution: AdditionAttribution? = nil,
                               verification: FileJob? = nil, emit: (Tag, Prefetched?) throws -> Void,
                               read: (Int) throws -> Data) throws {
        var remaining = entry.size
        var first = true
        var crc: UInt32 = 0
        var dictionary = Data()
        let aes = try keyInput(for: entry)
        if remaining == 0 {
            guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
            try pipeline.submit(.stored(Data(), aes), tag: Tag(entry: entry, crc: 0, attribution: attribution), emit: emit)
            return
        }
        while remaining > 0 {
            try pipeline.waitForCapacity(emit: emit)
            let width = entry.method == .stored ? DeflateBlock.size : deflateBlockSize
            let count = Int(min(remaining, UInt64(width)))
            var input = Data()
            input.reserveCapacity(count)
            while input.count < count {
                try Task.checkCancellation()
                let requested = min(IOChunk.size, count - input.count)
                let chunk = try read(requested)
                guard !chunk.isEmpty, chunk.count <= requested else { throw WriterError.sourceChanged(name) }
                input.append(chunk)
                crc = updateCRC(crc, chunk)
            }
            remaining -= UInt64(count)
            if remaining == 0, try !read(1).isEmpty { throw WriterError.sourceChanged(name) }
            let work: ZipWork
            if entry.method == .stored { work = .stored(input, first ? aes : nil) }
            else {
                work = .block(DeflateBlock(input: input, dictionary: dictionary, final: remaining == 0), attribution, first ? aes : nil)
                dictionary = remaining == 0 ? Data() : DeflateBlock.dictionary(from: input)
            }
            try pipeline.submit(work, tag: Tag(entry: first ? entry : nil, crc: remaining == 0 ? crc : nil,
                attribution: attribution, inputBytes: attribution == nil ? nil : UInt64(count),
                verification: remaining == 0 ? verification : nil), weight: UInt64(input.count), emit: emit)
            first = false
        }
    }

    // pipeline の結果を順に書く。単一 block の entry は一度に、複数 block の entry は header を先に書いて最後に patch する。
    func emitDeflate(_ tag: Tag, _ result: Prefetched?) throws {
        try Task.checkCancellation()
        if let entry = tag.entry, let crc = tag.crc {
            try emitComplete(entry, data: result!.data, crc: crc, attribution: tag.attribution, aes: result?.zipAES)
            return
        }
        if var entry = tag.entry {
            entry.offset = try checkedAdd(recordBase, position - appendStart)
            emittingEntry = entry
            let header = entry.local()
            emittingHeaderSize = header.count
            try write(header, attribution: tag.attribution)
            emittingStart = position
            emittingAES = try encryptor(for: entry, keys: result?.zipAES)
            if let emittingAES { try write(emittingAES.prefix, attribution: tag.attribution) }
        }
        let compressed = result!.data
        for offset in stride(from: compressed.startIndex, to: compressed.endIndex, by: IOChunk.size) {
            let chunk = compressed[offset..<min(offset + IOChunk.size, compressed.endIndex)]
            try write(emittingAES.map { try $0.encrypt(chunk) } ?? chunk, attribution: tag.attribution)
        }
        if let crc = tag.crc {
            if let emittingAES { try write(emittingAES.finish(), attribution: tag.attribution) }
            var entry = emittingEntry!
            entry.crc = crc
            entry.compressedSize = position - emittingStart
            try patchLocalHeader(entry, expectedSize: emittingHeaderSize)
            entries.append(entry)
            emittingEntry = nil
            emittingAES = nil
        }
    }

    // 一括追加は方式を決めてから entry を作る。offset はここでの値を emit 時に置き直す。
    func makeEntry(name: String, mode: UInt16, size: UInt64, date: Date, atime: Date?,
                   owners: (UInt32, UInt32)?) throws -> ZipRecords.Entry {
        try makeEntry(name: name, mode: mode, size: size, date: date, atime: atime, owners: owners,
                      method: compression(name: name, mode: mode, size: size))
    }

    private func makeEntry(name: String, mode: UInt16, size: UInt64, date: Date, atime: Date?,
                           owners: (UInt32, UInt32)?, method: CompressionMethod) throws -> ZipRecords.Entry {
        let dos = ZipRecords.dosDate(date)
        var entry = ZipRecords.Entry(name: Data(name.utf8), method: method,
            mtime: try ZipRecords.timestamp(date), atime: try ZipRecords.timestamp(atime ?? date),
            dosTime: dos.time, dosDate: dos.date, mode: mode, owners: owners,
            offset: try checkedAdd(recordBase, position - appendStart), size: size)
        entry.encryption = mode.isRegularFileMode && options.password != nil ? options.zipEncryption : nil
        // ZipCrypto は spool の後に確定したサイズで header を書くので予約しない。他は圧縮後の最大長
        // （各 codec の上限、AES は salt・verifier・認証 tag の 28 byte を足す）が 4 GiB に届けば ZIP64 を予約する。
        if entry.encryption != .zipCrypto {
            var bound = try compressedSizeBound(size: size, method: method)
            if entry.encryption == .aes256 { bound = try checkedAdd(bound, 28) }
            entry.reservedZIP64 = bound >= ZipRecords.limit
        }
        return entry
    }

    // local header の長さを patch 後も保つため、圧縮が膨らむ場合も先に ZIP64 の余白を予約する。
    private func compressedSizeBound(size: UInt64, method: CompressionMethod) throws -> UInt64 {
        switch method {
        case .stored: return size
        case .deflate: return try DeflateBlock.bound(size: size, blockSize: deflateBlockSize)
        case .bzip2:
            // libbz2 の入力長 + 1% + 600 byte の出力上界を使う。
            // https://sourceware.org/bzip2/manual/manual.html §3.5.1
            return try checkedAdd(checkedAdd(size, size / 100), 600)
        case .lzma:
            // range coding の最悪 literal 膨張を覆い、properties header と EOS の余白も予約する。
            let (bound, overflow) = size.multipliedReportingOverflow(by: 16)
            guard !overflow else { throw WriterError.sizeOverflow }
            return try checkedAdd(bound, 1024)
        case .zstd:
            // raw fallback 以下の block と3 byte header、frame header・checksum の上界。
            let width = UInt64(try ZstdWriterConfiguration(options: options, streaming: true).chunkSize)
            let frames = options.prefersSpeed && size > width ? (size - 1) / width + 1 : 1
            let blocks = try checkedAdd(size / UInt64(ZstdFrameEncoder.blockSize), frames)
            return try checkedAdd(checkedAdd(size, blocks * 3), frames * 18)
        case .ppmd:
            // 最大 order の全 suffix で escape しても、各 range 操作の正規化は最大4 byte。
            // literal と EOF、parameter word・flush を含む保守的な上界で ZIP64 の余白を予約する。
            let bytesPerSymbol = UInt64((try options.ppmd8Properties().order + 1) * 4)
            let (bound, overflow) = size.multipliedReportingOverflow(by: bytesPerSymbol)
            guard !overflow else { throw WriterError.sizeOverflow }
            return try checkedAdd(bound, bytesPerSymbol + 6)
        case .xz:
            // encodeXZ は block ごとに入力長の2倍 + 65,536 byte まで。
            // 組み直す block header・check・index record は各1,024 byte、stream 終端も1,024 byteで覆う。
            let blockSize = UInt64(try LZMAWriterConfiguration(options: options, size: size).pieceSize)
            let blocks = size / blockSize + (size % blockSize == 0 ? 0 : 1)
            let (overhead, overflow) = blocks.multipliedReportingOverflow(by: 65_536 + 1_024)
            guard !overflow else { throw WriterError.sizeOverflow }
            return try checkedAdd(checkedAdd(checkedAdd(size, size), overhead), 1_024)
        }
    }

    // 完成済みの単一 block は、既存と同じ header/data を一度の write で出力する。
    func emitComplete(_ source: ZipRecords.Entry, data: Data, crc: UInt32, attribution: AdditionAttribution? = nil,
                      aes keys: ZipAESEncryptor.KeyMaterial? = nil) throws {
        var entry = source
        entry.offset = try checkedAdd(recordBase, position - appendStart)
        entry.crc = crc
        var payload = data
        if entry.encryption == .aes256 {
            let aes = try encryptor(for: entry, keys: keys)!
            payload = aes.prefix
            payload.append(try aes.encrypt(data))
            payload.append(try aes.finish())
        }
        entry.compressedSize = UInt64(payload.count)
        var record = entry.local()
        record.append(payload)
        try write(record, attribution: attribution)
        entries.append(entry)
    }

    private func keyInput(for entry: ZipRecords.Entry) throws -> ZipAESEncryptor.KeyInput? {
        guard entry.encryption == .aes256, let aesPassword else { return nil }
        // TaskLocal の乱数 seam は GCD に継承されない。必ず投入順に呼ぶ。
        let salt = try salt()
        guard salt.count == 16 else { throw WriterError.invalidOption("ZIP AES salt") }
        return .init(password: aesPassword, salt: salt)
    }

    private func encryptor(for entry: ZipRecords.Entry, keys: ZipAESEncryptor.KeyMaterial?) throws -> ZipAESEncryptor? {
        guard entry.encryption == .aes256 else { return nil }
        guard let keys else { throw WriterError.invalidState }
        return try keys.encryptor()
    }

    // 逐次 stream の codec に入る前にも、同じ worker 窓で鍵導出を済ませる。
    private func streamedAES(for entry: ZipRecords.Entry) throws -> ZipAESEncryptor? {
        guard let input = try keyInput(for: entry) else { return nil }
        guard pipeline.pendingCount == 0 else { throw WriterError.invalidState }
        var keys: ZipAESEncryptor.KeyMaterial?
        func receive(_ tag: Tag, _ result: Prefetched?) throws { keys = result?.zipAES }
        try pipeline.submit(.keys(input), tag: Tag(entry: nil, crc: nil), emit: receive)
        try pipeline.drain(emit: receive)
        return try encryptor(for: entry, keys: keys)
    }

    private func writeZipCryptoEntry(_ entry: inout ZipRecords.Entry, name: String, password: String,
                                     read: (Int) throws -> Data) throws {
        let spool = try ZipCryptoSpool(nextTo: url)
        // spool は作成直後に unlink 済み。どの失敗でも deinit で descriptor を閉じる。
        entry.crc = try compressEntry(name: name, size: entry.size, method: entry.method, read: read, emit: spool.write)
        entry.compressedSize = try checkedAdd(spool.size, 12)
        var encryptor = ZipCryptoEncryptor(password: password)
        let header = try ZipCryptoEncryptor.header(crc: entry.crc)
        try write(entry.local())
        try write(encryptor.encrypt(header))
        try spool.copy(encryptor: &encryptor, emit: write)
        try spool.close()
    }

    private func compressEntry(name: String, size: UInt64, method: CompressionMethod,
                               read: (Int) throws -> Data, emit: (Data) throws -> Void) throws -> UInt32 {
        try entryCompressor.compress(name: name, size: size, method: method, read: read, emit: emit)
    }

    // 圧縮後に確定した CRC とサイズで local header を書き直す。長さは予約時と同じでなければならない。
    private func patchLocalHeader(_ entry: ZipRecords.Entry, expectedSize: Int) throws {
        let patched = entry.local()
        guard patched.count == expectedSize else { throw WriterError.sizeOverflow }
        let headerPosition = try checkedAdd(appendStart, entry.offset - recordBase)
        let bufferedStart = position - UInt64(outputBuffer.count)
        if headerPosition >= bufferedStart, headerPosition <= position,
           UInt64(patched.count) <= position - headerPosition {
            let offset = outputBuffer.startIndex + Int(headerPosition - bufferedStart)
            outputBuffer.replaceSubrange(offset..<(offset + patched.count), with: patched)
            return
        }
        try flushOutput()
        try output.seek(toOffset: headerPosition)
        try output.write(contentsOf: patched)
        try output.seek(toOffset: position)
    }

    // MARK: 項目の経路

    // 項目別・再帰・一括の追加が同じ方式を選ぶための唯一の定義。
    private func compression(name: String, mode: UInt16, size: UInt64) -> CompressionMethod {
        guard size > 0, mode.isRegularFileMode else { return .stored }
        if options.useCompressionHeuristic {
            if CompressedContent.contains(name) { return .stored }
        }
        return options.compressionMethod
    }

    func route(name: String, mode: UInt16, size: UInt64) -> EntryRoute {
        route(method: compression(name: name, mode: mode, size: size), mode: mode, size: size)
    }

    // 上限の比較をここに集める。片の設定は一度だけ解決し、解決できないときの fallback は判定ごとに違う。
    private func route(method: CompressionMethod, mode: UInt16, size: UInt64) -> EntryRoute {
        let inputLimit = EntryCompressionConfiguration.inputLimit
        // stored は従来の1 MiB先読みかstream経路を使い、完成recordの複製を有界にする。
        let slotLimit = method == .stored ? DeflateBlock.size : inputLimit
        let streamed = mode.isRegularFileMode && size > UInt64(slotLimit)
        guard entryPipeline != nil else {
            // 項目窓を持たない deflate / stored の指定は、block 窓が deflate の block 幅、stored の既定幅まで先読みする。
            // 他の codec は項目窓が無ければ先読みせず、項目別の追加で逐次に書く。
            let usesBlocks = options.compressionMethod == .deflate || options.compressionMethod == .stored
            return EntryRoute(method: method, slotLimit: slotLimit, streamed: streamed, usesEntryWindow: false,
                singleBlockLimit: !usesBlocks ? 0 : method == .deflate ? deflateBlockSize : DeflateBlock.size,
                supportsBatchStream: method == .deflate || options.compressionMethod == .stored,
                splitsIntoPieces: false, supportsEarlyEntry: false)
        }
        // 項目別の追加が項目窓を使う上限。超える項目は窓を drain し、内側の並列へ渡す。
        var windowLimit = slotLimit
        var singleBlockLimit = slotLimit
        var supportsBatchStream = true
        var splitsIntoPieces = false
        switch method {
        case .bzip2:
            // 大項目の一括disk追加も、項目workerを経ず内側のblock並列へ渡す。
            singleBlockLimit = min(inputLimit, ParallelBzip2StreamEncoder.entryWindowLimit(level: options.bzip2Level))
            windowLimit = singleBlockLimit
            supportsBatchStream = false
        case .xz:
            let pieceSize = try? LZMAWriterConfiguration(options: options, size: size).pieceSize
            // 速さ優先の中サイズも項目内へcoreを渡し、項目worker一つで片を逐次にしない。
            if options.prefersSpeed {
                singleBlockLimit = min(inputLimit, pieceSize ?? inputLimit)
                windowLimit = singleBlockLimit
            }
            // XZ の片が項目入力の予約を超える設定は、既存の内部並列へ戻す。
            supportsBatchStream = (pieceSize ?? Int.max) <= inputLimit
            splitsIntoPieces = true
        case .zstd where options.prefersSpeed:
            let configuration = try? ZstdWriterConfiguration.zip(options: options)
            singleBlockLimit = min(inputLimit, configuration?.chunkSize ?? inputLimit)
            splitsIntoPieces = configuration?.streaming == false
            // 独立 frame の buffer が予算に入らず単一 frame へ戻す設定は、片に分けない。
            if splitsIntoPieces { windowLimit = singleBlockLimit }
            supportsBatchStream = configuration.map { $0.streaming || $0.chunkSize <= inputLimit } ?? false
        case .stored, .deflate, .lzma, .zstd, .ppmd: break
        }
        // CRC が先に要る ZipCrypto のうち、codec を通らない項目は窓に入れず、その場で spool へ書く。
        let needsCryptoSpool = encryptsWithZipCrypto && mode.isRegularFileMode && (method == .stored || size == 0)
        return EntryRoute(method: method, slotLimit: slotLimit, streamed: streamed,
            usesEntryWindow: !needsCryptoSpool && size <= UInt64(windowLimit), singleBlockLimit: singleBlockLimit,
            supportsBatchStream: supportsBatchStream, splitsIntoPieces: splitsIntoPieces,
            supportsEarlyEntry: allowsEarlyEntry(size: size)
                && (method == .lzma || method == .ppmd || (method == .zstd && !options.prefersSpeed)))
    }

    private func allowsEarlyEntry(size: UInt64) -> Bool {
        options.resolvedCompressionThreads >= 4 && entryPipeline != nil && !encryptsWithZipCrypto
            && size > UInt64(EntryCompressionConfiguration.inputLimit)
    }

    // MARK: 出力 buffer

    private func write(_ data: Data) throws {
        try write(data, attribution: nil)
    }

    private func write(_ data: Data, attribution: AdditionAttribution?) throws {
        try Task.checkCancellation()
        let next = try checkedAdd(position, UInt64(data.count))
        if data.count >= IOChunk.size {
            try flushOutput()
            try output.write(contentsOf: data)
        } else {
            if outputBuffer.count + data.count > IOChunk.size { try flushOutput() }
            if outputBuffer.isEmpty { bufferedAttribution = attribution }
            outputBuffer.append(data)
        }
        position = next
    }

    func flushOutput() throws {
        guard !outputBuffer.isEmpty else { return }
        try Task.checkCancellation()
        do { try output.write(contentsOf: outputBuffer) }
        catch {
            // 一括 write の失敗は、まだ書き終えていない最初の項目へ帰属させる。
            if let entry = bufferedAttribution { throw additionFailure(error, index: entry.index, addition: entry.addition) }
            throw error
        }
        outputBuffer.removeAll(keepingCapacity: true)
        bufferedAttribution = nil
    }

    // MARK: 一括追加

    // bzip2 / LZMA / XZ / Zstandard / PPMd の一括追加も有界の項目窓を共有する。
    func singleBlockLimit(name: String, mode: UInt16, size: UInt64) -> Int {
        route(name: name, mode: mode, size: size).singleBlockLimit
    }

    func supportsBatchStream(name: String, mode: UInt16, size: UInt64) -> Bool {
        route(name: name, mode: mode, size: size).supportsBatchStream
    }

    // 先行の候補を探す走査は全項目を見る。小さい項目は、名前を調べる前に大きさだけで断る。
    func supportsEarlyEntry(name: String, mode: UInt16, size: UInt64) -> Bool {
        allowsEarlyEntry(size: size) && route(name: name, mode: mode, size: size).supportsEarlyEntry
    }

    func startEarlyEntry(_ file: FileJob) throws {
        guard let entryPipeline, earlyEntry == nil else { throw WriterError.invalidState }
        let method = compression(name: file.addition.path, mode: FileMode.regular, size: UInt64(file.size))
        let ticket = try entryPipeline.startEarly(weight: UInt64(EntryCompressionConfiguration.inputLimit), borrowsThread: true) {
            do {
                return EntryInput(job: .streamed(file, method: method,
                    spool: try OrderedEntrySpool(directory: url.deletingLastPathComponent(), tag: "zip-entry", diskBacked: true,
                        maximumLength: OrderedEntrySpool.sevenZipMaximumLength(size: UInt64(file.size)))))
            } catch { throw additionFailure(error, index: file.index, addition: file.addition) }
        }
        earlyEntry = (file.index, ticket)
    }

    func waitForCapacity(emit: (Tag, Prefetched?) throws -> Void) throws {
        try submitWaitingEntry()
        // 項目別の入力はbatchのsourceを読む前に出力し、失敗も元の呼出しのまま返す。
        while let tag = entryPipeline?.firstTag, tag.attribution == nil {
            try entryPipeline!.emitNext { tag, result in try self.emitEntry(tag, result, batchEmit: emit) }
        }
        while let tag = pipeline.firstTag, tag.attribution == nil { try pipeline.emitNext(emit) }
        try entryPipeline?.waitForCapacity { tag, result in try self.emitEntry(tag, result, batchEmit: emit) }
        try pipeline.waitForCapacity(emit: emit)
    }

    // job が nil の項目（directory・symlink）は worker を通さず、tag だけが順に emit される。
    func submit(_ job: FileJob?, entry: ZipRecords.Entry, attribution: AdditionAttribution, weight: UInt64,
                emit: (Tag, Prefetched?) throws -> Void) throws {
        let route = self.route(method: entry.method, mode: entry.mode, size: entry.size)
        let method = route.method
        let streamed = route.streamed
        let aes = try keyInput(for: entry)
        if let entryPipeline {
            let work = try job.map { file -> EntryInput in
                let spool = !streamed && (method == .stored || file.size == 0) ? nil
                    : try OrderedEntrySpool(directory: url.deletingLastPathComponent(), tag: "zip-entry", diskBacked: streamed)
                if streamed, let spool { return EntryInput(job: .streamed(file, method: method, spool: spool), aes: aes) }
                return EntryInput(job: .file(file, method: method, spool: spool), aes: aes)
            }
            try entryPipeline.submit(work, tag: Tag(entry: nil, crc: nil, attribution: attribution,
                verification: streamed ? job : nil), weight: min(weight, UInt64(route.slotLimit)),
                inline: aes == nil && ((method == .stored && !streamed) || weight == 0 || (method == .zstd && weight < 64 << 10))) {
                tag, result in try self.emitEntry(tag, result, batchEmit: emit)
            }
        } else {
            try pipeline.submit(job.map { .file($0, aes) }, tag: Tag(entry: nil, crc: nil, attribution: attribution), weight: weight, emit: emit)
        }
    }

    // 同じ窓へ複数 block を投入する。入力の組立前に空きを作るので、組立中も t × block の枠内。
    func submitLarge(_ entry: ZipRecords.Entry, file: FileJob, attribution: AdditionAttribution,
                     emit: (Tag, Prefetched?) throws -> Void) throws {
        Self.testingBeforeBatchBlocks?(attribution.index, entryPipeline?.pendingCount ?? pipeline.pendingCount, pendingInputBytes)
        if entryPipeline != nil {
            if let earlyEntry, earlyEntry.index == file.index {
                if let aes = try keyInput(for: entry) {
                    // early 圧縮の開始時はまだ前方の salt が未確保。元の投入位置で同じ窓へ鍵 job を置く。
                    try entryPipeline!.submit(EntryInput(job: .keysOnly(attribution), aes: aes),
                        tag: Tag(entry: nil, crc: nil, attribution: attribution, keysOnly: true)) {
                        tag, result in try self.emitEntry(tag, result, batchEmit: emit)
                    }
                }
                try entryPipeline!.submitEarly(earlyEntry.ticket, tag: Tag(entry: nil, crc: nil,
                    attribution: attribution, verification: file)) {
                    tag, result in try self.emitEntry(tag, result, batchEmit: emit)
                }
                self.earlyEntry = nil
            } else if route(method: entry.method, mode: entry.mode, size: entry.size).splitsIntoPieces {
                try submitPieces(entry, file: file, attribution: attribution, emit: emit)
            } else {
                try submit(file, entry: entry, attribution: attribution, weight: entry.size, emit: emit)
            }
            return
        }
        do {
            try file.withReader { read in
                try submitDeflate(entry, name: attribution.addition.path, attribution: attribution,
                                  verification: file, emit: emit, read: read)
            }
        } catch {
            if !(error is CancellationError || error is AdditionEventFailure || error is ArchiveAdditionError) {
                // caller の読取失敗より前の worker の失敗だけを確認する。失敗した項目は完了通知しない。
                while let first = pipeline.firstTag, first.attribution.map({ $0.index < attribution.index }) ?? true {
                    try pipeline.emitNext(emit)
                }
            }
            throw additionFailure(error, index: attribution.index, addition: attribution.addition)
        }
    }

    // 先行項目をdrainせず、XZの片・Zstandardの独立frameを共有の有界窓へ投入する。
    private func submitPieces(_ entry: ZipRecords.Entry, file: FileJob, attribution: AdditionAttribution,
                          emit: (Tag, Prefetched?) throws -> Void) throws {
        guard let entryPipeline else { throw WriterError.invalidState }
        let width = entry.method == .xz
            ? try LZMAWriterConfiguration(options: options, size: entry.size).pieceSize
            : try ZstdWriterConfiguration(options: options).chunkSize
        var remaining = entry.size
        var first = true
        var crc: UInt32 = 0
        let aes = try keyInput(for: entry)
        func receive(_ tag: Tag, _ result: EncodedEntry?) throws { try emitEntry(tag, result, batchEmit: emit) }
        do {
            try file.withReader { read in
                while remaining > 0 {
                    // 組立中の入力も項目窓一枠に数え、予約幅を超えない。
                    try entryPipeline.waitForCapacity(emit: receive)
                    let count = Int(min(remaining, UInt64(width)))
                    var input = Data(); input.reserveCapacity(count)
                    while input.count < count {
                        try Task.checkCancellation()
                        let requested = min(IOChunk.size, count - input.count)
                        let bytes = try read(requested)
                        guard !bytes.isEmpty, bytes.count <= requested else { throw WriterError.sourceChanged(attribution.addition.path) }
                        crc = updateCRC(crc, bytes)
                        input.append(bytes)
                    }
                    remaining -= UInt64(count)
                    if remaining == 0, try !read(1).isEmpty { throw WriterError.sourceChanged(attribution.addition.path) }
                    try entryPipeline.submit(EntryInput(job: entry.method == .xz ? .xzPiece(input, attribution) : .zstdFrame(input, attribution),
                        aes: first ? aes : nil), tag: Tag(entry: first ? entry : nil,
                        crc: remaining == 0 ? crc : nil, attribution: attribution, inputBytes: UInt64(count),
                        verification: remaining == 0 ? file : nil), weight: UInt64(count), emit: receive)
                    first = false
                }
            }
        } catch {
            if !(error is CancellationError || error is AdditionEventFailure || error is ArchiveAdditionError) {
                // source読取より前の項目の失敗を優先する。
                while let first = entryPipeline.firstTag, first.attribution.map({ $0.index < attribution.index }) ?? true {
                    try entryPipeline.emitNext(receive)
                }
            }
            throw additionFailure(error, index: attribution.index, addition: attribution.addition)
        }
    }

    func drain(emit: (Tag, Prefetched?) throws -> Void) throws {
        try flushWaitingEntry()
        try entryPipeline?.drain { tag, result in try self.emitEntry(tag, result, batchEmit: emit) }
        try pipeline.drain(emit: emit)
    }

    func abandonAndWait() {
        waitingEntry = nil
        earlyAES = nil
        entryCancellation.cancel()
        entryPipeline?.abandonAndWait()
        pipeline.abandonAndWait()
    }

    // 検証済みの前方の項目の write 失敗を、後方の項目の source 失敗より先に報告する。
    func flushOutput(ifBufferedBefore index: Int) throws {
        guard let buffered = bufferedAttribution, buffered.index < index else { return }
        try flushOutput()
    }
}

// 項目別 API と一括追加の deflate / stored block、一括追加が worker で読む小 file。
enum ZipWork: Sendable {
    case block(DeflateBlock, AdditionAttribution?, ZipAESEncryptor.KeyInput?)
    case stored(Data, ZipAESEncryptor.KeyInput?)
    case file(FileJob, ZipAESEncryptor.KeyInput?)
    case keys(ZipAESEncryptor.KeyInput)
}

// 一括追加の項目への失敗の帰属。writer は index の比較と ArchiveAdditionError の生成にだけ使う。
struct AdditionAttribution: Sendable {
    let index: Int
    let addition: ArchiveAddition
}
