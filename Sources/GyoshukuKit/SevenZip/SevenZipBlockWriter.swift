import Foundation

/// 新規 solid / filter の入力を folder ごとに集める。上限まではメモリ、超える folder は unlink 済み spool に置く。
/// folder のサイズ確定後に既存の有界 encoder を使い、巨大ファイルも全体をメモリに載せない。
final class SevenZipBlockWriter {
    private let options: WriterOptions
    private let directory: URL
    private let chunkSize: Int?
    private var encryptors: SevenZipAESEncryptor.Factory
    private var assembly: Assembly?
    private var indices: [Int] = []
    private var currentFilter: SevenZipWriteFilter = .none
    private var currentMethod: SevenZipCompressionMethod = .lzma2
    private var records: [SevenZipRecords.Entry] = []
    private struct Block {
        let files: [Int]
        let replacement: SevenZipEditPlan.Replacement
        let range: Range<UInt64>
    }
    private var blocks: [Block] = []
    private let pipeline: OrderedChunkPipeline<Job, EncodedBlock, BlockTag>?
    private let folderThreads: Int
    private let codecThreads: Int
    private let longPoleThreads: Int
    private let cancellation = CompressionCancellation()
    private(set) var assignedThreads = 0
    private var earlyEntry: (index: Int, ticket: OrderedChunkPipeline<Job, EncodedBlock, BlockTag>.Early)?
    // 入力と AES は worker に所有権を渡し、完了後は出力 spool だけを呼出側へ渡す。
    private struct Job: @unchecked Sendable {
        enum Input: @unchecked Sendable { case data(Data), scratch(ScratchFile), file(FileJob) }
        let input: Input
        let size: UInt64
        let output: OrderedEntrySpool
        let aes: SevenZipAESEncryptor?
        let filter: SevenZipWriteFilter
        let method: SevenZipCompressionMethod
        let files: Int
        let threads: Int
        let name: String
    }
    /// 組立中の folder の入力。submit するまで呼出側だけが触る。
    private struct Assembly {
        private(set) var data = Data()
        private(set) var scratch: ScratchFile?
        var length: UInt64 { scratch?.length ?? UInt64(data.count) }
        var input: Job.Input { scratch.map { .scratch($0) } ?? .data(data) }

        /// 次の file を受け入れる。合計が limit を超えるなら、溜めた分を先に scratch へ移す。
        /// 移すのは一度だけで、以後の byte は全て scratch に続ける。
        mutating func prepare(for size: UInt64, limit: UInt64, directory: URL) throws {
            guard scratch == nil else { return }
            guard size > limit - min(limit, length) else {
                if data.isEmpty { data.reserveCapacity(Int(size)) }
                return
            }
            let scratch = try ScratchFile(directory: directory, tag: "7z-solid", pathExtension: "spool")
            try scratch.append(data)
            self.scratch = scratch
            data = Data()
        }

        mutating func append(_ bytes: Data) throws {
            if let scratch { try scratch.append(bytes) } else { data.append(bytes) }
        }
    }
    private struct EncodedBlock: Sendable {
        let output: OrderedEntrySpool
        let folder: SevenZipEditModel.Folder
        let crc: UInt32
    }
    private struct BlockTag {
        let files: [Int]
        let streams: [SevenZipEditModel.Substream]
        let threads: Int
        var attribution: AdditionAttribution?
        var verification: FileJob? = nil
    }

    // 試験では実際に動く内側codecの開始・終了を観測する。
    init(options: WriterOptions, directory: URL, chunkSize: Int?, workerActivity: (@Sendable (Bool) -> Void)? = nil) {
        self.options = options; self.directory = directory; self.chunkSize = chunkSize
        encryptors = .init(password: options.password)
        let configuration = EntryCompressionConfiguration(options: options, method: options.sevenZipMethod, innerParallelism: true, chunkSize: chunkSize)
        let threads = configuration.threads
        folderThreads = threads
        codecThreads = configuration.codecThreads
        longPoleThreads = configuration.longPoleThreads
        let worker = SevenZipFolderWorker(chunkSize: chunkSize, cancellation: cancellation, workerActivity: workerActivity)

        pipeline = threads > 1 || configuration.longPoleThreads > 0 ? OrderedChunkPipeline(threads: threads, failure: { tag, error in
            guard let attribution = tag.attribution else { return error }
            return additionFailure(error, index: attribution.index, addition: attribution.addition)
        }) { job in
            do {
                var folderOptions = options
                folderOptions.sevenZipMethod = job.method
                var crc: UInt32 = 0
                func encode(read: (Int) throws -> Data) throws -> SevenZipFolderEncoder {
                    try worker.encode(name: job.name, size: job.size, options: folderOptions, threads: job.threads,
                                      aes: job.aes, filter: job.filter, to: job.output) { count in
                        let bytes = try read(count)
                        if case .file = job.input { crc = updateCRC(crc, bytes) }
                        return bytes
                    }
                }
                let encoder: SevenZipFolderEncoder
                switch job.input {
                case .data(let data): encoder = try encode(read: SevenZipBlockWriter.reader(data))
                case .scratch(let input):
                    defer { input.close() }
                    encoder = try encode(read: SevenZipBlockWriter.reader(input))
                case .file(let file): encoder = try file.withReader { try encode(read: $0) }
                }
                return EncodedBlock(output: job.output, folder: encoder.folder(size: job.size, substreamCount: job.files), crc: crc)
            } catch {
                job.output.close()
                throw error
            }
        } : nil
    }

    deinit { abandon() }

    private var parallelLimit: UInt64 {
        options.sevenZipSolid == .off ? UInt64(EntryCompressionConfiguration.inputLimit) : options.resolvedSevenZipBlockSize
    }
    /// メモリに置く folder 入力の上限。pipeline のある非 solid の一 file は、枠の I/O 予約が数える入力と同じ量まで。
    /// 後から育つ solid と、枠の予約を持たない pipeline なしの逐次経路は、出力 spool と同じ 1 MiB まで。
    /// pendingInputBytes は一 folder を parallelLimit までしか数えないので、それも超えない。
    private var memoryInputLimit: UInt64 {
        options.sevenZipSolid == .off && pipeline != nil ? parallelLimit : min(parallelLimit, UInt64(OrderedEntrySpool.memoryLimit))
    }
    var pendingInputBytes: UInt64 { min(assembly?.length ?? 0, parallelLimit) + (pipeline?.pendingInputBytes ?? 0) }
    private var attribution: AdditionAttribution?

    /// 本文と header の鍵導出を共有し、IV は folder ごとに作る。
    func makeEncryptor() throws -> SevenZipAESEncryptor? { try encryptors.make() }

    // 上限を超える通常ファイルは前後の入力と結合されないので、既存のfolder分割を事前に確定できる。
    // filterの自動選択とAESのIV順は通常の入力順に任せる。
    func supportsEarlyEntry(size: UInt64) -> Bool {
        pipeline?.hasReservedItem == false && longPoleThreads > 0 && options.sevenZipFilter == .none && options.password == nil
            && (options.sevenZipMethod == .lzma || options.sevenZipMethod == .ppmd)
            && size > max(parallelLimit, options.resolvedSevenZipBlockSize)
    }

    func hasEarlyEntry(index: Int) -> Bool { earlyEntry?.index == index }

    func startEarlyEntry(_ file: FileJob) throws {
        guard let pipeline, earlyEntry == nil else { throw WriterError.invalidState }
        let size = UInt64(file.size)
        let ticket = try pipeline.startEarly(weight: parallelLimit) {
            Job(input: .file(file), size: size,
                output: try OrderedEntrySpool(directory: directory, tag: "7z-folder", diskBacked: true,
                    maximumLength: OrderedEntrySpool.sevenZipMaximumLength(size: size)),
                aes: nil, filter: .none, method: options.sevenZipMethod, files: 1, threads: longPoleThreads,
                name: file.addition.path)
        }
        earlyEntry = (file.index, ticket)
    }

    func addEarlyEntry(name: String, mode: UInt16, date: Date, file: FileJob,
                       position: () -> UInt64, write: (Data) throws -> Void) throws {
        guard let pipeline, let earlyEntry, earlyEntry.index == file.index else { throw WriterError.invalidState }
        try submitBlock(position: position, write: write)
        let index = records.count, size = UInt64(file.size)
        records.append(.init(name: name, mode: mode, size: size, mtime: try SevenZipRecords.timestamp(date)))
        SevenZipWriter.testingWillSubmit?(name, pipeline.pendingCount, true, longPoleThreads)
        try pipeline.submitEarly(earlyEntry.ticket, tag: BlockTag(files: [index],
            streams: [.init(folderIndex: 0, offset: 0, size: size, crc32: nil)], threads: 0,
            attribution: SevenZipWriter.additionAttribution, verification: file), reserved: true) {
            tag, result in try self.emit(tag, result, position: position, write: write)
        }
        self.earlyEntry = nil
    }

    func add(name: String, mode: UInt16, size: UInt64, date: Date, read: (Int) throws -> Data,
             position: () -> UInt64, write: (Data) throws -> Void) throws {
        var record = SevenZipRecords.Entry(name: name, mode: mode, size: size, mtime: try SevenZipRecords.timestamp(date))
        guard size > 0 else {
            guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
            records.append(record)
            return
        }
        // auto は magic header のみで判定する。PE の探索にも上限を置く。
        var prefix = Data()
        if options.sevenZipFilter == .auto {
            let count = Int(min(size, 64 << 10))
            while prefix.count < count {
                try Task.checkCancellation()
                let bytes = try read(count - prefix.count)
                guard !bytes.isEmpty, bytes.count <= count - prefix.count else { throw WriterError.sourceChanged(name) }
                prefix.append(bytes)
            }
        }
        let filter = SevenZipWriteFilter.select(options.sevenZipFilter, prefix: prefix)
        let method: SevenZipCompressionMethod = options.storesSevenZipContent(name: name, mode: mode, size: size)
            ? .copy : options.sevenZipMethod
        let limit = options.resolvedSevenZipBlockSize
        let filesLimit: Int
        if case let .on(_, count) = options.sevenZipSolid { filesLimit = count ?? 1_000_000 }
        else { filesLimit = 1 }
        if let assembly, currentFilter != filter || currentMethod != method || indices.count >= filesLimit || size > limit - min(limit, assembly.length) {
            try submitBlock(position: position, write: write)
        }
        if assembly == nil {
            try pipeline?.waitForCapacity(reserved: size > parallelLimit && !SevenZipWriter.testingOldDrain) {
                tag, result in try self.emit(tag, result, position: position, write: write)
            }
            var started = Assembly()
            try started.prepare(for: size, limit: memoryInputLimit, directory: directory)
            assembly = started
            currentFilter = filter
            currentMethod = method
            attribution = SevenZipWriter.additionAttribution
        } else {
            try assembly!.prepare(for: size, limit: memoryInputLimit, directory: directory)
        }
        func append(_ bytes: Data) throws {
            record.crc = updateCRC(record.crc, bytes)
            try assembly!.append(bytes)
        }
        try append(prefix)
        var remaining = size - UInt64(prefix.count)
        while remaining > 0 {
            try Task.checkCancellation()
            let count = Int(min(UInt64(IOChunk.size), remaining))
            let bytes = try read(count)
            guard !bytes.isEmpty, bytes.count <= count else { throw WriterError.sourceChanged(name) }
            try append(bytes); remaining -= UInt64(bytes.count)
        }
        guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
        indices.append(records.count); records.append(record)
        // BZip2 solidは次の入力まで確定folderを保持する。単一folderならflushで全coreを使う。
        if options.sevenZipSolid == .off || (currentMethod != .bzip2 && (assembly!.length >= limit || indices.count >= filesLimit)) {
            try submitBlock(position: position, write: write)
        }
    }

    func flush(position: () -> UInt64, write: (Data) throws -> Void, didEmit: ((UInt64) throws -> Void)? = nil) throws {
        try submitBlock(position: position, write: write, didEmit: didEmit, final: true)
        try pipeline?.drain(didEmit: didEmit) { tag, result in try self.emit(tag, result, position: position, write: write) }
    }

    private func submitBlock(position: () -> UInt64, write: (Data) throws -> Void,
                             didEmit: ((UInt64) throws -> Void)? = nil, final: Bool = false) throws {
        do {
            try submitBlockWork(position: position, write: write, didEmit: didEmit, final: final)
        } catch {
            if let attribution {
                throw additionFailure(error, index: attribution.index, addition: attribution.addition)
            }
            throw error
        }
    }

    private func submitBlockWork(position: () -> UInt64, write: (Data) throws -> Void,
                                 didEmit: ((UInt64) throws -> Void)?, final: Bool) throws {
        guard let assembly else { return }
        try Task.checkCancellation()
        let size = assembly.length
        var streamOffset: UInt64 = 0
        let streams: [SevenZipEditModel.Substream] = indices.map { index in
            let record = records[index]
            defer { streamOffset += record.size }
            return .init(folderIndex: 0, offset: streamOffset, size: record.size, crc32: record.crc)
        }
        let oversized = size > parallelLimit
        if oversized, let earlyEntry { try pipeline!.joinEarly(earlyEntry.ticket) }
        if let pipeline, !(oversized && SevenZipWriter.testingOldDrain), !(final && pipeline.pendingCount == 0) {
            try pipeline.waitForCapacity(reserved: oversized, didEmit: didEmit) {
                tag, result in try self.emit(tag, result, position: position, write: write)
            }
            let share = SevenZipThreadShare(method: options.sevenZipMethod, isLongPole: oversized, requestedThreads: options.resolvedCompressionThreads,
                codecThreads: codecThreads, longPoleThreads: longPoleThreads)
            // 単一 stream の codec は一枠、片並列は実際の片数まで予約する。
            let pieces: Int
            switch currentMethod {
            case .lzma2:
                let width = try chunkSize ?? LZMAWriterConfiguration(options: options, size: size).pieceSize
                pieces = Int(min(UInt64(options.resolvedCompressionThreads), (size - 1) / UInt64(width) + 1))
            case .deflate:
                let width = try min(chunkSize ?? LZMAWriterConfiguration(options: WriterOptions(compressionThreads: options.resolvedCompressionThreads)).pieceSize, options.deflatePieceSize)
                pieces = Int(min(UInt64(options.resolvedCompressionThreads), (size - 1) / UInt64(width) + 1))
            case .bzip2:
                pieces = ParallelBzip2StreamEncoder.estimatedChunkCount(size: size, level: options.bzip2Level)
            case .lzma: pieces = share.finderThreads
            case .ppmd, .copy: pieces = 1
            }
            // 大きいfolderにも最低限の片並列を確保し、満杯窓から一枠だけで始めない。
            // 専用枠がないLZMAも、同じcodec予算からparserとfinderの二枠を確保する。
            let minimum = oversized ? max(share.finderThreads, min(pieces, max(1, (share.normalCodecs + 1) / 2))) : 1
            while share.mustWait(assigned: assignedThreads, minimum: minimum) {
                try pipeline.emitNext({ tag, result in try self.emit(tag, result, position: position, write: write) }, didEmit: didEmit)
            }
            var innerThreads = share.threads(pieces: pieces, assigned: assignedThreads, pending: pipeline.pendingCount)
            if options.sevenZipMethod == .bzip2, options.sevenZipSolid != .off, currentFilter != .none, !final, !oversized {
                // filterはfolder内で逐次。次folderがあるときは予約を分け、複数filterを同時に進める。
                innerThreads = min(innerThreads, max(1, codecThreads / min(4, folderThreads)))
            }
            let output = try OrderedEntrySpool(directory: directory, tag: "7z-folder", diskBacked: oversized,
                maximumLength: OrderedEntrySpool.sevenZipMaximumLength(size: size))
            let job = Job(input: assembly.input, size: size, output: output, aes: try makeEncryptor(), filter: currentFilter, method: currentMethod, files: indices.count,
                threads: innerThreads, name: records[indices[0]].name)
            SevenZipWriter.testingWillSubmit?(job.name, pipeline.pendingCount, oversized, innerThreads)
            let normalThreads = share.normalThreads(innerThreads)
            assignedThreads += normalThreads
            try pipeline.submit(job, tag: BlockTag(files: indices, streams: streams, threads: normalThreads, attribution: attribution), weight: min(size, parallelLimit), reserved: oversized,
                didEmit: didEmit) { tag, result in try self.emit(tag, result, position: position, write: write) }
            self.assembly = nil
            indices.removeAll(keepingCapacity: true)
            return
        }
        // 一folderだけなら出力spoolを省き、従来のstream encoderで直接出力する。
        try pipeline?.drain(didEmit: didEmit) { tag, result in try self.emit(tag, result, position: position, write: write) }
        let start = position()
        let read: (Int) throws -> Data = if let scratch = assembly.scratch { try Self.reader(scratch) } else { Self.reader(assembly.data) }
        var reported: UInt64 = 0
        var blockOptions = options
        blockOptions.sevenZipMethod = currentMethod
        let encoder = try SevenZipFolderEncoder.encode(size: size, options: blockOptions, chunkSize: chunkSize,
            aes: makeEncryptor(), filter: currentFilter,
            read: { count in
                let bytes = try read(count)
                // 巨大folderの待ち入力は一窓分の予約として報告する。
                let count = min(UInt64(bytes.count), parallelLimit - reported)
                reported += count
                if count > 0 { try didEmit?(count) }
                return bytes
            }, write: write)
        let range = start..<position()
        blocks.append(.init(files: indices, replacement: .init(folder: encoder.folder(size: size, substreamCount: indices.count),
            packs: [.init(range: 0..<range.byteLength)], streams: streams), range: range))
        assembly.scratch?.close(); self.assembly = nil; indices.removeAll(keepingCapacity: true)
    }

    /// 溜めた入力を先頭から読む。残りが足りる限り count byte、終わりでは空を返すのは、どちらの置き場所も同じ。
    private static func reader(_ data: Data) -> (Int) -> Data {
        var offset = data.startIndex
        return { count in
            let end = min(offset + count, data.endIndex)
            defer { offset = end }
            return data[offset..<end]
        }
    }
    private static func reader(_ scratch: ScratchFile) throws -> (Int) throws -> Data {
        try scratch.handle.seek(toOffset: 0)
        return { try FileRead.readChunk(scratch.handle.fileDescriptor, upTo: $0) }
    }

    private func emit(_ tag: BlockTag, _ result: EncodedBlock?, position: () -> UInt64,
                      write: (Data) throws -> Void) throws {
        // 出力が失敗しても同じ予約を返さない。外部writeを呼ぶ前に返却する。
        assignedThreads -= tag.threads
        do {
            try Task.checkCancellation()
            guard let result else { throw WriterError.invalidState }
            try tag.verification?.verifySource()
            var streams = tag.streams
            if tag.verification != nil {
                records[tag.files[0]].crc = result.crc
                streams[0].crc32 = result.crc
            }
            let scratch = result.output
            defer { scratch.close() }
            let start = position()
            try scratch.forEachChunk(write)
            let range = start..<position()
            blocks.append(.init(files: tag.files, replacement: .init(folder: result.folder,
                packs: [.init(range: 0..<range.byteLength)], streams: streams), range: range))
        } catch {
            if let attribution = tag.attribution {
                throw additionFailure(error, index: attribution.index, addition: attribution.addition)
            }
            throw error
        }
    }

    func appendedEntries(start: UInt64) -> [SevenZipWriter.AppendedEntry] {
        var definitions: [Int: (Int, Int)] = [:]
        for (index, block) in blocks.enumerated() {
            for (stream, file) in block.files.enumerated() { definitions[file] = (index, stream) }
        }
        var end = start
        return records.enumerated().map { index, record in
            if let (blockIndex, stream) = definitions[index] {
                let block = blocks[blockIndex]
                end = block.range.upperBound
                return .init(record: record, packRange: block.range, folder: stream == 0 ? block.replacement : nil,
                             folderSubstreamIndex: stream)
            }
            return .init(record: record, packRange: end..<end)
        }
    }

    func header(start: UInt64) throws -> Data {
        let plan = SevenZipEditPlan.make(model: .init(), filesByFolder: [], names: [], removed: [], renamed: [:],
            additions: records.count, reencrypt: false, currentPassword: nil, headerPassword: nil, options: options)
        let model = try plan.assemble(original: .init(), filesByFolder: [], replacements: [:], additions: appendedEntries(start: start)).model
        // writer の空書庫は従来と同じ二byte header。
        return records.isEmpty ? Data([1, 0]) : try SevenZipHeaderSerializer.header(model)
    }

    func abandon() {
        cancellation.cancel()
        pipeline?.abandonAndWait()
        assignedThreads = 0
        assembly?.scratch?.close(); assembly = nil
    }

    func drainPending(position: () -> UInt64, write: (Data) throws -> Void) throws {
        if let pipeline, pipeline.pendingCount > 0 {
            try pipeline.drain { tag, result in try self.emit(tag, result, position: position, write: write) }
        }
    }

    func clearBatchAttributions() {
        attribution = nil
        pipeline?.updatePendingTags { $0.attribution = nil }
    }
}
