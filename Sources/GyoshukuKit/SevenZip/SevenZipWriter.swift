import Foundation
private import Darwin

final class SevenZipWriter {
    @TaskLocal static var testingOldDrain = false
    @TaskLocal static var testingWillSubmit: (@Sendable (String, Int, Bool, Int) -> Void)?
    @TaskLocal static var testingWorkerRead: (@Sendable (String, UInt64) throws -> Void)?
    @TaskLocal static var additionAttribution: AdditionAttribution?
    private let output: FileHandle
    private let url: URL
    private let options: WriterOptions
    private var encryptors: SevenZipAESEncryptor.Factory
    struct AppendedEntry {
        let record: SevenZipRecords.Entry
        let packRange: Range<UInt64>
        var folder: SevenZipEditPlan.Replacement? = nil
        var folderSubstreamIndex: Int? = nil
    }
    private var entries: [SevenZipRecords.Entry] = []
    private var appendedEntries: [AppendedEntry] = []
    private let isAppend: Bool
    private var position: UInt64 = 0
    private var finished = false
    private var aborted = false
    private let pipeline: SevenZipChunkPipeline<ChunkTag>
    private let blocks: SevenZipBlockWriter?
    private let entryPipeline: OrderedChunkPipeline<EntryJob, EncodedEntry, EntryTag>?
    private let entryConfiguration: EntryCompressionConfiguration
    private var assignedEntryThreads = 0
    private var waitingBzip2: (job: EntryJob, tag: EntryTag)?
    private let entryCancellation = CompressionCancellation()
    private var earlyEntry: (index: Int, ticket: OrderedChunkPipeline<EntryJob, EncodedEntry, EntryTag>.Early, threads: Int, encoderThreads: Int)?
    // AES と spool は一つの worker に移譲し、完了後は呼出側だけが結果を読む。
    private struct EntryJob: @unchecked Sendable {
        enum Input: @unchecked Sendable { case data(Data), scratch(ScratchFile), file(FileJob) }
        let input: Input
        let size: UInt64
        let name: String
        var threads: Int
        let aes: SevenZipAESEncryptor?
        let spool: OrderedEntrySpool
    }
    private struct EntryTag {
        let record: SevenZipRecords.Entry
        var threads: Int
        var attribution: AdditionAttribution?
        let verification: FileJob?
    }
    private struct EncodedEntry: Sendable {
        let spool: OrderedEntrySpool
        let properties: UInt8
        let lzmaProperties: Data
        let ppmdProperties: Data
        let aesProperties: Data?
        let compressedSize: UInt64
        let crc: UInt32
    }
    private let startPosition: UInt64

    private final class PendingEntry {
        var record: SevenZipRecords.Entry
        let encoder: SevenZipFolderEncoder
        var start: UInt64?

        init(record: SevenZipRecords.Entry, aes: SevenZipAESEncryptor?, options: WriterOptions) throws {
            self.record = record
            encoder = SevenZipFolderEncoder(aes: aes, method: options.sevenZipMethod,
                deflateLevel: options.deflateLevel, bzip2Level: options.bzip2Level,
                lzma: options.sevenZipMethod == .lzma || options.sevenZipMethod == .lzma2
                    ? try LZMAWriterConfiguration(options: options, raw: options.sevenZipMethod == .lzma, parallelFinder: true, size: record.size) : nil,
                ppmd: options.sevenZipMethod == .ppmd ? try options.ppmd7Properties() : nil,
                bzip2Threads: options.sevenZipMethod == .bzip2
                    ? ParallelBzip2StreamEncoder.resolvedThreads(options: options) : 1, size: record.size)
            self.record.method = options.sevenZipMethod
            self.record.lzmaProperties = encoder.lzmaProperties
            self.record.ppmdProperties = encoder.ppmdProperties
            self.record.aesProperties = aes?.properties
        }
    }

    private struct ChunkTag {
        let entry: PendingEntry
        let isLast: Bool
    }

    init(output: FileHandle, url: URL, options: WriterOptions,
         startPosition: UInt64? = nil, chunkSize: Int? = nil,
         encoder: LZMA2ChunkPipeline<Void>.Encoder? = nil) throws {
        self.output = output
        self.url = url
        self.options = options
        encryptors = SevenZipAESEncryptor.Factory(password: options.password)
        isAppend = startPosition != nil
        position = startPosition ?? 0
        self.startPosition = startPosition ?? 32
        pipeline = try SevenZipChunkPipeline(options: options, chunkSize: chunkSize, encoder: encoder)
        blocks = options.sevenZipSolid == .off && options.sevenZipFilter == .none ? nil
            : SevenZipBlockWriter(options: options, directory: url.deletingLastPathComponent(), chunkSize: chunkSize)
        let configuration = EntryCompressionConfiguration(options: options, method: options.sevenZipMethod)
        entryConfiguration = configuration
        let threads = configuration.threads
        let cancellation = entryCancellation
        let workerRead = Self.testingWorkerRead
        let bzip2Encoder = ParallelBzip2StreamEncoder.testingEncoder
        entryPipeline = blocks == nil && (threads > 1 || configuration.longPoleThreads > 0) && options.sevenZipMethod != .lzma2 && options.sevenZipMethod != .deflate
            && options.sevenZipMethod != .copy ? OrderedChunkPipeline(threads: threads, failure: { tag, error in
                guard let attribution = tag.attribution else { return error }
                return additionFailure(error, index: attribution.index, addition: attribution.addition)
            }) { job in
                do {
                    var workerOptions = options
                    workerOptions.compressionThreads = job.threads
                    var offset = 0
                    var crc: UInt32 = 0
                    func encode(read: (Int) throws -> Data) throws -> SevenZipFolderEncoder {
                        try ParallelBzip2StreamEncoder.$testingEncoder.withValue(bzip2Encoder) {
                            try SevenZipFolderEncoder.encode(size: job.size, options: workerOptions,
                            chunkSize: chunkSize, inlineSingleThread: true, aes: job.aes, cancellation: cancellation, read: { count in
                                try cancellation.check()
                                try workerRead?(job.name, job.size)
                                let bytes = try read(count)
                                crc = updateCRC(crc, bytes)
                                return bytes
                            }, write: { bytes in
                                try cancellation.check()
                                try job.spool.append(bytes)
                            })
                        }
                    }
                    let encoder: SevenZipFolderEncoder
                    switch job.input {
                    case .data(let data):
                        encoder = try encode { count in
                            let end = min(offset + count, data.count)
                            defer { offset = end }
                            return data.subdata(in: offset..<end)
                        }
                    case .scratch(let input):
                        defer { input.close() }
                        try input.handle.seek(toOffset: 0)
                        encoder = try encode { try FileRead.readChunk(input.handle.fileDescriptor, upTo: $0) }
                    case .file(let file): encoder = try file.withReader { try encode(read: $0) }
                    }
                    return EncodedEntry(spool: job.spool, properties: encoder.properties, lzmaProperties: encoder.lzmaProperties,
                                        ppmdProperties: encoder.ppmdProperties, aesProperties: job.aes?.properties,
                                        compressedSize: encoder.compressedSize, crc: crc)
                } catch {
                    job.spool.close()
                    throw error
                }
            } : nil
    }

    deinit { abort() }

    var pendingInputBytes: UInt64 {
        blocks?.pendingInputBytes ?? (pipeline.pendingInputBytes + (entryPipeline?.pendingInputBytes ?? 0) + (waitingBzip2?.job.size ?? 0))
    }

    func finishAdditions(didEmit: ((UInt64) throws -> Void)?) throws {
        try submitWaitingBzip2(alone: true)
        try blocks?.flush(position: { self.position }, write: write, didEmit: didEmit)
        try entryPipeline?.drain(didEmit: didEmit, emit: emitEntry)
        try pipeline.drain(didEmit: didEmit, emit: emit)
    }

    func add(name: String, mode: UInt16, size: UInt64, date: Date, read: (Int) throws -> Data) throws {
        try Task.checkCancellation()
        try submitWaitingBzip2(alone: false)
        if let blocks {
            try reserveSignature()
            try blocks.add(name: name, mode: mode, size: size, date: date, read: read,
                           position: { self.position }, write: write)
            try Task.checkCancellation()
            return
        }
        var record = SevenZipRecords.Entry(name: name, mode: mode, size: size,
                                           mtime: try SevenZipRecords.timestamp(date))
        try reserveSignature()
        if options.storesSevenZipContent(name: name, mode: mode, size: size) {
            try addStored(record: record, read: read)
            return
        }
        let streamed = isStreamedEntry(size: size)
        if let entryPipeline, !streamed || (entryPipeline.pendingCount > 0 && !Self.testingOldDrain) {
            try entryPipeline.waitForCapacity(reserved: streamed, emit: emitEntry)
            var input = Data()
            let scratch = streamed ? try ScratchFile(directory: url.deletingLastPathComponent(), tag: "7z-input", pathExtension: "spool") : nil
            var remaining = size
            if !streamed { input.reserveCapacity(Int(size)) }
            while remaining > 0 {
                try Task.checkCancellation()
                let requested = Int(min(UInt64(IOChunk.size), remaining))
                let bytes = try read(requested)
                guard !bytes.isEmpty, bytes.count <= requested else { throw WriterError.sourceChanged(name) }
                record.crc = updateCRC(record.crc, bytes)
                if let scratch { try scratch.append(bytes) }
                else { input.append(bytes) }
                remaining -= UInt64(bytes.count)
            }
            guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
            record.method = options.sevenZipMethod
            try submitEntry(record, input: scratch.map { .scratch($0) } ?? .data(input), streamed: streamed)
            return
        }
        try entryPipeline?.drain(emit: emitEntry)
        let entry = try PendingEntry(record: record, aes: size > 0 ? try encryptors.make() : nil, options: options)
        var remaining = size
        let pieceSize = pipeline.pieceSize(for: size)
        while remaining > 0 {
            try Task.checkCancellation()
            let inputSize = Int(min(UInt64(pieceSize), remaining))
            var input = Data()
            input.reserveCapacity(inputSize)
            // 短い read でも圧縮境界を変えず、I/O だけを 256 KiB に保つ。
            while input.count < inputSize {
                try Task.checkCancellation()
                let requested = min(IOChunk.size, inputSize - input.count)
                let chunk = try read(requested)
                guard !chunk.isEmpty, chunk.count <= requested else { throw WriterError.sourceChanged(name) }
                entry.record.crc = updateCRC(entry.record.crc, chunk)
                remaining -= UInt64(chunk.count)
                input.append(chunk)
            }
            if remaining == 0 {
                guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
            }
            try pipeline.submit(input, tag: ChunkTag(entry: entry, isLast: remaining == 0), isLast: remaining == 0,
                                weight: UInt64(input.count), entrySize: size, emit: emit)
        }
        if size == 0 {
            guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
            try pipeline.submit(nil, tag: ChunkTag(entry: entry, isLast: true), isLast: true, emit: emit)
        }
        try Task.checkCancellation()
    }

    private func isStreamedEntry(size: UInt64) -> Bool {
        size > UInt64(EntryCompressionConfiguration.inputLimit)
            || (options.sevenZipMethod == .bzip2 && size > UInt64(ParallelBzip2StreamEncoder.entryWindowLimit(level: options.bzip2Level)))
    }

    private func addStored(record: SevenZipRecords.Entry, read: (Int) throws -> Data) throws {
        // 先行する LZMA2 folder を確定してから Copy を同期出力し、項目順と AES の IV 順を保つ。
        try entryPipeline?.drain(emit: emitEntry)
        try pipeline.drain(emit: emit)
        var storedOptions = options
        storedOptions.sevenZipMethod = .copy
        let entry = try PendingEntry(record: record, aes: try encryptors.make(), options: storedOptions)
        var remaining = record.size
        while remaining > 0 {
            try Task.checkCancellation()
            let count = Int(min(UInt64(IOChunk.size), remaining))
            let bytes = try read(count)
            guard !bytes.isEmpty, bytes.count <= count else { throw WriterError.sourceChanged(record.name) }
            entry.record.crc = updateCRC(entry.record.crc, bytes)
            remaining -= UInt64(bytes.count)
            if remaining == 0 {
                guard try read(1).isEmpty else { throw WriterError.sourceChanged(record.name) }
            }
            try emit(ChunkTag(entry: entry, isLast: remaining == 0), .input(bytes))
        }
    }

    func supportsStreamEntry(size: UInt64) -> Bool {
        entryPipeline != nil && isStreamedEntry(size: size) && !Self.testingOldDrain
    }

    func supportsEarlyEntry(size: UInt64) -> Bool {
        guard options.resolvedCompressionThreads >= 4, options.password == nil, !Self.testingOldDrain else { return false }
        if let blocks { return blocks.supportsEarlyEntry(size: size) }
        guard waitingBzip2 == nil, supportsStreamEntry(size: size), entryPipeline?.hasReservedItem == false, pipeline.pendingInputBytes == 0 else { return false }
        if options.sevenZipMethod == .bzip2 {
            let threads = min(ParallelBzip2StreamEncoder.estimatedChunkCount(size: size, level: options.bzip2Level),
                max(2, entryConfiguration.codecThreads / 2))
            return entryConfiguration.codecThreads >= 3 && entryConfiguration.codecThreads - assignedEntryThreads >= threads
        }
        return (options.sevenZipMethod == .lzma || options.sevenZipMethod == .ppmd) && entryConfiguration.longPoleThreads > 0
    }

    func hasEarlyEntry(index: Int) -> Bool { earlyEntry?.index == index || blocks?.hasEarlyEntry(index: index) == true }

    func startEarlyEntry(_ file: FileJob) throws {
        if let blocks { try blocks.startEarlyEntry(file); return }
        guard let entryPipeline, earlyEntry == nil else { throw WriterError.invalidState }
        let normalCodecs = entryConfiguration.codecThreads - entryConfiguration.longPoleThreads
        let threads = options.sevenZipMethod == .bzip2
            ? min(ParallelBzip2StreamEncoder.estimatedChunkCount(size: UInt64(file.size), level: options.bzip2Level), max(2, normalCodecs / 2))
            : entryConfiguration.longPoleThreads
        let normalThreads = entryConfiguration.longPoleThreads > 0 ? 0 : threads
        assignedEntryThreads += normalThreads
        let ticket = try entryPipeline.startEarly(weight: UInt64(EntryCompressionConfiguration.inputLimit)) {
            EntryJob(input: .file(file), size: UInt64(file.size), name: file.addition.path, threads: threads,
                aes: nil,
                spool: try OrderedEntrySpool(directory: url.deletingLastPathComponent(), tag: "7z-entry", diskBacked: true,
                    maximumLength: OrderedEntrySpool.sevenZipMaximumLength(size: UInt64(file.size))))
        }
        earlyEntry = (file.index, ticket, normalThreads, threads)
    }

    private func joinEarlyBeforeStream() throws {
        if let earlyEntry {
            try entryPipeline!.joinEarly(earlyEntry.ticket)
            assignedEntryThreads -= earlyEntry.threads
            self.earlyEntry?.threads = 0
        }
    }

    // sourceの署名とfd上限は既存FileJobに任せ、長い入力をworkerから直接読む。
    func add(name: String, mode: UInt16, date: Date, file: FileJob) throws {
        try submitWaitingBzip2(alone: false)
        if let blocks, blocks.hasEarlyEntry(index: file.index) {
            try reserveSignature()
            try blocks.addEarlyEntry(name: name, mode: mode, date: date, file: file, position: { self.position }, write: write)
            return
        }
        guard supportsStreamEntry(size: UInt64(file.size)) else { throw WriterError.invalidState }
        try reserveSignature()
        var record = SevenZipRecords.Entry(name: name, mode: mode, size: UInt64(file.size), mtime: try SevenZipRecords.timestamp(date))
        record.method = options.sevenZipMethod
        if let earlyEntry, earlyEntry.index == file.index {
            Self.testingWillSubmit?(name, entryPipeline!.pendingCount, true, earlyEntry.encoderThreads)
            try entryPipeline!.submitEarly(earlyEntry.ticket, tag: EntryTag(record: record, threads: earlyEntry.threads,
                attribution: Self.additionAttribution, verification: file), reserved: true, emit: emitEntry)
            self.earlyEntry = nil
            return
        }
        try submitEntry(record, input: .file(file), streamed: true)
    }

    private func submitEntry(_ record: SevenZipRecords.Entry, input: EntryJob.Input, streamed: Bool) throws {
        guard let entryPipeline else { throw WriterError.invalidState }
        if streamed { try joinEarlyBeforeStream() }
        else if let earlyEntry, earlyEntry.threads > 0, entryPipeline.isEarlyComplete(earlyEntry.ticket) {
            // 符号化済みの結果を保持する間はcodecを占有せず、通常項目へ戻す。
            assignedEntryThreads -= earlyEntry.threads
            self.earlyEntry?.threads = 0
        }
        try entryPipeline.waitForCapacity(reserved: streamed, emit: emitEntry)
        let reservedCodec = streamed && entryConfiguration.longPoleThreads > 0
        let normalCodecs = entryConfiguration.codecThreads - entryConfiguration.longPoleThreads
        let finderThreads = streamed && options.sevenZipMethod == .lzma ? min(2, normalCodecs) : 1
        let pieces = streamed && options.sevenZipMethod == .bzip2
            ? ParallelBzip2StreamEncoder.estimatedChunkCount(size: record.size, level: options.bzip2Level) : finderThreads
        // LZMAの追加finderも、BZip2の片と同じcodec予算の内側から借りる。
        let minimum = streamed ? max(finderThreads, entryConfiguration.minimumLongPoleCodecs(pieces: pieces)) : 1
        while !reservedCodec && normalCodecs - assignedEntryThreads < minimum { try entryPipeline.emitNext(emitEntry) }
        let share = streamed ? normalCodecs : max(1, options.resolvedCompressionThreads / (entryPipeline.pendingCount + 1))
        let threads = reservedCodec ? entryConfiguration.longPoleThreads : min(pieces, normalCodecs - assignedEntryThreads, share)
        let attribution = Self.additionAttribution
        let spool = record.size == 0 ? nil : try OrderedEntrySpool(directory: url.deletingLastPathComponent(), tag: "7z-entry",
            diskBacked: streamed, maximumLength: OrderedEntrySpool.sevenZipMaximumLength(size: record.size))
        let job = try spool.map { EntryJob(input: input, size: record.size, name: record.name, threads: threads,
            aes: try encryptors.make(), spool: $0) }
        let normalThreads = reservedCodec ? 0 : threads
        let verification: FileJob?
        if case .file(let file) = input { verification = file } else { verification = nil }
        let tag = EntryTag(record: record, threads: normalThreads, attribution: attribution, verification: verification)
        if !streamed, options.sevenZipMethod == .bzip2, normalCodecs > 1, entries.isEmpty, appendedEntries.isEmpty,
           earlyEntry == nil, entryPipeline.pendingCount == 0, case .data(let data) = input, let job,
           ParallelBzip2StreamEncoder.prefersSplice(data, level: options.bzip2Level) {
            waitingBzip2 = (job, tag)
            return
        }
        try enqueue(job, tag: tag, streamed: streamed)
    }

    private func submitWaitingBzip2(alone: Bool) throws {
        guard var pending = waitingBzip2 else { return }
        waitingBzip2 = nil
        if alone {
            let pieces = ParallelBzip2StreamEncoder.estimatedChunkCount(size: pending.job.size, level: options.bzip2Level)
            pending.job.threads = min(pieces, entryConfiguration.codecThreads)
            pending.tag.threads = pending.job.threads
        }
        try enqueue(pending.job, tag: pending.tag, streamed: false)
    }

    private func enqueue(_ job: EntryJob?, tag: EntryTag, streamed: Bool) throws {
        guard let entryPipeline else { throw WriterError.invalidState }
        assignedEntryThreads += tag.threads
        Self.testingWillSubmit?(tag.record.name, entryPipeline.pendingCount, streamed, job?.threads ?? tag.threads)
        try entryPipeline.submit(job, tag: tag, weight: min(tag.record.size, UInt64(EntryCompressionConfiguration.inputLimit)),
                                 reserved: streamed, emit: emitEntry)
    }

    func drainPending() throws {
        try submitWaitingBzip2(alone: false)
        try blocks?.drainPending(position: { self.position }, write: write)
        if let entryPipeline, entryPipeline.pendingCount > 0 { try entryPipeline.drain(emit: emitEntry) }
        if pipeline.pendingInputBytes > 0 { try pipeline.drain(emit: emit) }
    }

    // batch外のfinish / addは従来どおり原因をそのまま返す。入力や出力の窓は維持する。
    func clearBatchAttributions() {
        waitingBzip2?.tag.attribution = nil
        entryPipeline?.updatePendingTags { $0.attribution = nil }
        blocks?.clearBatchAttributions()
    }

    // 検証済みの単一 chunk は、読み直し・コピー・CRC の再計算をせず既存の encoder へ渡す。
    func add(name: String, mode: UInt16, date: Date, prefetched: Prefetched) throws {
        let data = prefetched.data
        guard blocks == nil, entryPipeline == nil, data.count <= pipeline.chunkSize,
              !options.storesSevenZipContent(name: name, mode: mode, size: UInt64(data.count)) else {
            var offset = data.startIndex
            try add(name: name, mode: mode, size: UInt64(data.count), date: date) { count in
                let end = min(offset + count, data.endIndex)
                defer { offset = end }
                return data[offset..<end]
            }
            return
        }
        try Task.checkCancellation()
        var record = SevenZipRecords.Entry(name: name, mode: mode, size: UInt64(data.count),
                                           mtime: try SevenZipRecords.timestamp(date))
        record.crc = prefetched.crc
        try reserveSignature()
        let entry = try PendingEntry(record: record, aes: data.isEmpty ? nil : try encryptors.make(), options: options)
        try pipeline.submit(data.isEmpty ? nil : data, tag: ChunkTag(entry: entry, isLast: true),
                            isLast: true, weight: UInt64(data.count), emit: emit)
        try Task.checkCancellation()
    }

    func finish() throws {
        try Task.checkCancellation()
        try submitWaitingBzip2(alone: true)
        try reserveSignature()
        try blocks?.flush(position: { self.position }, write: write)
        try entryPipeline?.finish(emit: emitEntry)
        try pipeline.finish(emit: emit)
        var packedSize = position - 32
        var header = try blocks?.header(start: startPosition) ?? SevenZipRecords.header(entries)
        if options.encryptsSevenZipHeaders {
            let encryptor = try blocks != nil ? blocks!.makeEncryptor() : encryptors.make()
            guard let aes = encryptor else { throw WriterError.invalidOption("encryptsSevenZipHeaders") }
            let plainSize = UInt64(header.count)
            let crc = SevenZipRecords.checksum(header)
            let start = position
            for offset in stride(from: 0, to: header.count, by: IOChunk.size) {
                try Task.checkCancellation()
                try write(aes.encrypt(header[offset..<min(offset + IOChunk.size, header.count)]))
            }
            try write(aes.finish())
            header = SevenZipRecords.encodedHeader(packOffset: packedSize, packedSize: position - start,
                                                   unpackedSize: plainSize, crc: crc, properties: aes.properties)
            packedSize = position - 32
        }
        try write(header)
        try output.synchronize()
        try Task.checkCancellation()
        let signature = SevenZipRecords.signature(packedSize: packedSize, header: header)
        try Task.checkCancellation()
        // payload と header が揃ってから署名を確定する。失敗時は hard link 側も含めて無効化する。
        try output.seek(toOffset: 0)
        try output.write(contentsOf: signature)
        try output.synchronize()
        try Task.checkCancellation()
        try output.close()
        finished = true
    }

    func abort() {
        guard !finished, !aborted else { return }
        aborted = true
        waitingBzip2 = nil
        entryCancellation.cancel()
        entryPipeline?.abandonAndWait()
        // chunk worker は入力 Data と結果だけを所有し、出力 file は呼出側だけが触る。
        // 取消し時は結果を捨て、実行中の codec の完了を待たずに出力を無効化する。
        pipeline.abandon()
        blocks?.abandon()
        // 出力先が置換されていても別の inode を削除しない。旧 inode の別名は truncate で無効になる。
        ArchiveOwnedFile.remove(url: url, descriptor: output.fileDescriptor)
        try? output.truncate(atOffset: 0)
    }

    private func reserveSignature() throws {
        if position == 0 { try write(Data(count: 32)) }
    }

    private func emitEntry(_ tag: EntryTag, _ result: EncodedEntry?) throws {
        assignedEntryThreads -= tag.threads
        do {
            try Task.checkCancellation()
            try tag.verification?.verifySource()
            var record = tag.record
            let start = position
            if let result {
                defer { result.spool.close() }
                try result.spool.forEachChunk(write)
                record.properties = result.properties
                record.lzmaProperties = result.lzmaProperties
                record.ppmdProperties = result.ppmdProperties
                record.aesProperties = result.aesProperties
                record.compressedSize = result.compressedSize
                record.crc = result.crc
                record.packedSize = position - start
            }
            entries.append(record)
            if isAppend { appendedEntries.append(.init(record: record, packRange: start..<position)) }
        } catch {
            if let attribution = tag.attribution {
                throw additionFailure(error, index: attribution.index, addition: attribution.addition)
            }
            throw error
        }
    }

    private func emit(_ tag: ChunkTag, _ result: SevenZipChunkOutput?) throws {
        try Task.checkCancellation()
        let entry = tag.entry
        if entry.start == nil { entry.start = position }
        if let result { try entry.encoder.consume(result, write: write) }
        if tag.isLast {
            if entry.record.size > 0 {
                try entry.encoder.finish(write: write)
                entry.record.properties = entry.encoder.properties
                entry.record.compressedSize = entry.encoder.compressedSize
                entry.record.packedSize = position - entry.start!
            }
            entries.append(entry.record)
            if isAppend { appendedEntries.append(AppendedEntry(record: entry.record, packRange: entry.start!..<position)) }
        }
    }

    func endEntries() throws -> [AppendedEntry] {
        guard !finished, !aborted, isAppend else { throw WriterError.invalidState }
        try Task.checkCancellation()
        try submitWaitingBzip2(alone: true)
        try blocks?.flush(position: { self.position }, write: write)
        try entryPipeline?.finish(emit: emitEntry)
        try pipeline.finish(emit: emit)
        finished = true
        return blocks?.appendedEntries(start: startPosition) ?? appendedEntries
    }

    private func write(_ data: Data) throws {
        for offset in stride(from: 0, to: data.count, by: IOChunk.size) {
            try Task.checkCancellation()
            let start = data.startIndex + offset
            let chunk = data[start..<min(start + IOChunk.size, data.endIndex)]
            let next = try checkedAdd(position, UInt64(chunk.count))
            try output.write(contentsOf: chunk)
            if isAppend { ZipCopyEngine.writeObserver?(position, chunk.count) }
            position = next
        }
    }
}
