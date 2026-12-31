// Independent implementation from RFC 8878; no zstd source consulted.
// https://www.rfc-editor.org/rfc/rfc8878 (frame, literals, sequences, entropy coding)
import Foundation

/// 一つの独立した RFC 8878 frame を有界メモリで同期符号化する。
/// .zst / tar.zst は独立 frame の並列化、ZIP method 93 は単一 frame の逐次出力に使う。
final class ZstdFrameEncoder {
    static let blockSize = 128 << 10
    let properties: ZstdEncoderProperties
    private let contentSize: UInt64?
    /// 使い終えるまで、この frame だけが所有する。終了・失敗で thread へ返し、以後は nil。
    private var workspace: ZstdWorkspace?
    private let capacity: Int
    private var blockStart = 0
    private var pendingCount = 0
    private var position = 0
    private var received: UInt64 = 0
    private var repeats = ZstdRepeatOffsets()
    private var checksum = ZstdXXH64()
    private var started = false
    private var finished = false
    private let collectProfile: Bool
    private(set) var profile = ZstdEncoderProfile()
    var pendingInputBytes: UInt64 { UInt64(pendingCount) }

    init(level: Int = 3, contentSize: UInt64? = nil, collectProfile: Bool = false) throws {
        properties = try .preset(level)
        self.contentSize = contentSize
        self.collectProfile = collectProfile
        capacity = 2 * properties.windowSize + Self.blockSize
        workspace = .take(properties: properties, contentSize: contentSize)
    }
    // 書き終えずに捨てられた frame の表は、次の frame が使う前に全て消す。
    deinit { workspace?.park() }

    /// emit is called as each block becomes available. The caller owns emitted Data.
    /// Completion, cancellation or any error (including emit) makes this instance terminal.
    func write(_ data: Data, finish: Bool = false, emit: (Data) throws -> Void) throws {
        guard !finished else { throw WriterError.invalidState }
        do {
            try Task.checkCancellation()
            let (size, overflow) = received.addingReportingOverflow(UInt64(data.count))
            guard !overflow else { throw WriterError.sizeOverflow }
            guard contentSize.map({ size <= $0 }) ?? true else { throw WriterError.sourceChanged("zstd content size") }
            if finish, let contentSize, size != contentSize { throw WriterError.sourceChanged("zstd content size") }
            if !started && (!data.isEmpty || finish) { try emit(header()); started = true }
            let storage = workspace!.window
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    try Task.checkCancellation()
                    if pendingCount == Self.blockSize { try block(last: false, emit: emit) }
                    let n = min(Self.blockSize - pendingCount, bytes.count - offset)
                    let source = bytes.baseAddress!.advanced(by: offset)
                    let start = collectProfile ? ProcessInfo.processInfo.systemUptime : 0
                    // Destination lies in the allocated sliding buffer, exactly n bytes initialized.
                    UnsafeMutableRawPointer(storage + blockStart + pendingCount).copyMemory(from: source, byteCount: n)
                    checksum.update(UnsafeRawBufferPointer(start: source, count: n))
                    if collectProfile { profile.inputAndChecksum += ProcessInfo.processInfo.systemUptime - start }
                    pendingCount += n; offset += n
                }
            }
            received = size
            if finish {
                try block(last: true, emit: emit)
                var trailer = Data(); zstdAppendLE(UInt64(UInt32(truncatingIfNeeded: checksum.digest())), bytes: 4, to: &trailer)
                try emit(trailer); finished = true
                if received <= UInt64(Self.blockSize) { workspace!.clearSingleBlock(count: Int(received)) }
                releaseWorkspace()
            }
        } catch { finished = true; releaseWorkspace(); throw error }
    }

    private func releaseWorkspace() { workspace?.park(); workspace = nil }

    /// A complete frame for a chunk. Independent instances are safe to run concurrently.
    static func encode(_ chunk: Data, level: Int = 3) throws -> Data {
        let encoder = try Self(level: level, contentSize: UInt64(chunk.count))
        var output = Data(); output.reserveCapacity(chunk.count)
        try encoder.write(chunk, finish: true) { output.append($0) }
        return output
    }

    private func header() -> Data {
        var result = Data([0x28,0xB5,0x2F,0xFD])
        let single = contentSize.map { $0 <= UInt64(properties.windowSize) } ?? false
        var flag = 0, fieldBytes = 0, storedSize: UInt64 = 0
        if let size = contentSize {
            if single && size < 256 { fieldBytes = 1; storedSize = size }
            else if (256...65791).contains(size) { flag = 1; fieldBytes = 2; storedSize = size - 256 }
            else if size <= UInt64(UInt32.max) { flag = 2; fieldBytes = 4; storedSize = size }
            else { flag = 3; fieldBytes = 8; storedSize = size }
        }
        result.append(UInt8((flag << 6) | (single ? 32 : 0) | 4))
        if !single { result.append(UInt8((properties.windowLog - 10) << 3)) }
        zstdAppendLE(storedSize, bytes: fieldBytes, to: &result)
        return result
    }
    /// 3 byte の header と count byte の中身を、合計の長さで一度だけ確保した Data に写す。header の size は RLE だけ中身と違う。
    private func assemble(type: Int, size: Int, count: Int, last: Bool, _ copy: (inout Data) -> Void) -> Data {
        let start = collectProfile ? ProcessInfo.processInfo.systemUptime : 0
        var output = Data(); output.reserveCapacity(3 + count)
        zstdAppendLE(UInt64((size << 3) | (type << 1) | (last ? 1 : 0)), bytes: 3, to: &output)
        copy(&output)
        assert(output.count == 3 + count)
        if collectProfile { profile.assembly += ProcessInfo.processInfo.systemUptime - start }
        return output
    }
    private func block(last: Bool, emit: (Data) throws -> Void) throws {
        try Task.checkCancellation()
        let workspace = workspace!, parser = workspace.parser, storage = workspace.window
        let n = pendingCount, bytes = storage + blockStart
        if position >= 1 << 31 {
            parser.finder.rebase(by: 1 << 30); position -= 1 << 30
        }
        // Previous block's last three bytes become searchable now that their hash has lookahead.
        if blockStart > 0 {
            for back in stride(from: min(3, blockStart), through: 1, by: -1) where n + back >= 4 {
                parser.finder.insert(bytes - back, position: position - back, available: n + back)
            }
        }
        let output: Data
        let rle = n > 0 && (1..<n).allSatisfy { bytes[$0] == bytes[0] }
        if rle {
            output = assemble(type: 1, size: n, count: 1, last: last) { $0.append(bytes[0]) }
            // RLE/raw blocks preserve repeat offsets and entropy state, but still enter the LZ history.
            for i in stride(from: 0, to: n, by: 4) { parser.finder.insert(bytes + i, position: position + i, available: n - i) }
        } else if n > 0 {
            var start = collectProfile ? ProcessInfo.processInfo.systemUptime : 0
            let sequences = parser.parse(UnsafePointer(bytes), count: n, position: position, repeats: repeats)
            if collectProfile { profile.matchAndParse += ProcessInfo.processInfo.systemUptime - start }
            start = collectProfile ? ProcessInfo.processInfo.systemUptime : 0
            var literalCount = 0
            let destination = UnsafeMutableRawPointer(workspace.literalBytes)
            sequences.withUnsafeBufferPointer { sequences in
                var cursor = 0
                for s in sequences {
                    assert(s.length >= 3)
                    if s.literals > 0 {
                        // 一致は3 byte以上。短い literal の広い copy も入力・予約内に収まる。
                        let target = destination.advanced(by: literalCount)
                        if s.literals <= 4 { target.copyMemory(from: bytes + cursor, byteCount: 4) }
                        else if s.literals <= 8 { target.copyMemory(from: bytes + cursor, byteCount: 8) }
                        else { target.copyMemory(from: bytes + cursor, byteCount: s.literals) }
                        literalCount += s.literals
                    }
                    cursor += s.literals + s.length
                }
                if cursor < n {
                    destination.advanced(by: literalCount).copyMemory(from: bytes + cursor, byteCount: n - cursor)
                    literalCount += n - cursor
                }
            }
            var proposedRepeats = repeats
            let literalTiming: ((Double, Double, Double) -> Void)? = collectProfile ? { [self] histogram, tables, bits in
                profile.literalHistogram += histogram; profile.literalTables += tables; profile.literalBits += bits
            } : nil
            let literals = ZstdHuffmanEncoder.literals(UnsafeRawBufferPointer(start: workspace.literalBytes, count: literalCount), workspace: workspace.literals, profile: literalTiming)
            if collectProfile { profile.literals += ProcessInfo.processInfo.systemUptime - start }
            start = collectProfile ? ProcessInfo.processInfo.systemUptime : 0
            let timing: ((Double, Double, Double) -> Void)? = collectProfile ? { [self] codes, tables, bits in
                profile.sequenceCodes += codes; profile.sequenceTables += tables; profile.sequenceBits += bits
            } : nil
            let section = ZstdSequences.encode(sequences, repeats: &proposedRepeats, workspace: workspace.sequences, fast: properties.strategy == .fast, profile: timing)
            if collectProfile { profile.sequences += ProcessInfo.processInfo.systemUptime - start }
            let size = literals.count + section.count
            if size < n && size <= Self.blockSize {
                output = assemble(type: 2, size: size, count: size, last: last) { $0.append(literals); $0.append(section) }
                parser.updatePrices(sequences, repeats: repeats); repeats = proposedRepeats
            } else {
                output = assemble(type: 0, size: n, count: n, last: last) { $0.append(bytes, count: n) }
            }
        } else {
            output = assemble(type: 0, size: 0, count: 0, last: last) { _ in }
        }
        try Task.checkCancellation()
        try emit(output)
        position += n; blockStart += n; pendingCount = 0
        if blockStart + Self.blockSize > capacity {
            let retained = min(blockStart, properties.windowSize)
            // Source starts beyond the retained target. Only initialized history is copied.
            UnsafeMutableRawPointer(storage).copyMemory(from: storage + blockStart - retained, byteCount: retained)
            blockStart = retained
        }
    }
}

/// 一つの frame が使う表と buffer。使い終えた分を thread ごとに一つだけ残し、同じ段階の次の frame が引き継ぐ。
///
/// 使用中は thread の slot から外して frame が所有する。emit の中で別の frame を始めても、write の間に
/// 実行 thread が替わっても、二つの frame が同じ表を使うことはない。残した分は thread の終了時に解放する。
final class ZstdWorkspace {
    /// frame の長さに比例する表（木の link、parser の node と sequence、入力の window）を thread に残す上限。
    /// 越えた表は frame の終わりに一つずつ解放する。段階で決まる hash と row の表は大きさに依らず残す。
    static let retainedTableBytes = 1 << 20
    let properties: ZstdEncoderProperties
    let parser: ZstdParser
    let literals = ZstdHuffmanEncoder.Workspace()
    let sequences = ZstdSequences.Workspace(capacity: ZstdFrameEncoder.blockSize / 3)
    let literalBytes: UnsafeMutablePointer<UInt8>
    private var windowStorage: UnsafeMutablePointer<UInt8>?
    private var windowCapacity = 0
    var window: UnsafeMutablePointer<UInt8> { windowStorage! }
    // 使い始めに false にし、書いた所を消し終えた時だけ戻す。失敗や中断で返った表は false のまま残る。
    private(set) var isClear = false

    private init(properties: ZstdEncoderProperties, contentSize: Int) {
        self.properties = properties
        parser = ZstdParser(properties: properties, positions: contentSize)
        literalBytes = .allocate(capacity: ZstdFrameEncoder.blockSize)
        reserveWindow(contentSize: contentSize)
    }
    deinit { literalBytes.deallocate(); windowStorage?.deallocate() }

    // 履歴の詰め直しは常に window 二つ分を基準にする。それに届かない短い frame は全長が収まればよい。
    private func reserveWindow(contentSize: Int) {
        let capacity = contentSize <= Self.retainedTableBytes ? Self.retainedTableBytes
            : 2 * properties.windowSize + ZstdFrameEncoder.blockSize
        guard capacity > windowCapacity else { return }
        windowStorage?.deallocate()
        windowStorage = .allocate(capacity: capacity); windowCapacity = capacity
    }

    // Swift の thread dictionary に依存せず、worker の終了時に解放する。
    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        precondition(pthread_key_create(&key, { Unmanaged<ZstdWorkspace>.fromOpaque($0).release() }) == 0)
        return key
    }()

    /// 新しい frame の表。contentSize は frame がそれより長くならないことを呼出側が保証する時だけ渡す。
    static func take(properties: ZstdEncoderProperties, contentSize: UInt64?) -> ZstdWorkspace {
        let contentSize = Int(clamping: contentSize ?? .max)
        if let parked = pthread_getspecific(key) {
            precondition(pthread_setspecific(key, nil) == 0)
            let workspace = Unmanaged<ZstdWorkspace>.fromOpaque(parked).takeRetainedValue()
            if workspace.properties.level == properties.level {
                workspace.prepare(contentSize: contentSize)
                return workspace
            }
            // 寸法も探索の深さも段階だけで決まる。違う段階の分は、二つを同時に持たないよう先に解放する。
        }
        return ZstdWorkspace(properties: properties, contentSize: contentSize)
    }
    private func prepare(contentSize: Int) {
        if !isClear { parser.finder.clear() }
        isClear = false
        parser.resetPrices()
        parser.finder.reserveLinks(positions: contentSize)
        reserveWindow(contentSize: contentSize)
    }

    /// 一つの block だけで正常に終わった frame が書いた表を消す。入力はまだ window の先頭にある。
    func clearSingleBlock(count: Int) {
        // 1位置の散らばった書込を、連続した64 byteの消去と同じ費用と見積もる。長い frame は次に使う時に全体を消す。
        guard 64 * count <= parser.finder.tableBytes else { return }
        parser.finder.clear(inserted: window, count: count)
        isClear = true
    }

    /// 現在の thread に残す。既に別の frame の分があれば、こちらを捨てる。
    func park() {
        guard pthread_getspecific(Self.key) == nil else { return }
        parser.releaseLargeTables()
        if windowCapacity > Self.retainedTableBytes { windowStorage?.deallocate(); windowStorage = nil; windowCapacity = 0 }
        let retained = Unmanaged.passRetained(self)
        // 登録できなければ残さないだけで、frame の結果は変わらない。
        if pthread_setspecific(Self.key, retained.toOpaque()) != 0 { retained.release() }
    }

    /// 試験用。現在の thread に残っている分。
    static var parked: ZstdWorkspace? {
        pthread_getspecific(key).map { Unmanaged<ZstdWorkspace>.fromOpaque($0).takeUnretainedValue() }
    }
    /// 試験用。確保している byte 数。malloc の管理領域と、13 KiB の固定の頻度表は含めない。
    var allocatedBytes: Int {
        parser.allocatedBytes + sequences.capacity * 2 * MemoryLayout<Int>.stride + ZstdFrameEncoder.blockSize + windowCapacity
    }
}

struct ZstdEncoderProfile {
    var inputAndChecksum = 0.0
    var matchAndParse = 0.0
    var literals = 0.0
    var literalHistogram = 0.0
    var literalTables = 0.0
    var literalBits = 0.0
    var sequences = 0.0
    var sequenceCodes = 0.0
    var sequenceTables = 0.0
    var sequenceBits = 0.0
    var assembly = 0.0
    func report(corpus: String, level: Int) -> String {
        String(format: "ZSTD-PROFILE\t%@\t%d\tinput+xxh64=%.6f\tmatch+parse=%.6f\tliterals=%.6f\tsequences=%.6f\tcodes=%.6f\ttables=%.6f\tbits=%.6f\tliteral-histogram=%.6f\tliteral-tables=%.6f\tliteral-bits=%.6f\tassembly=%.6f",
               corpus, level, inputAndChecksum, matchAndParse, literals, sequences, sequenceCodes, sequenceTables, sequenceBits, literalHistogram, literalTables, literalBits, assembly)
    }
}
