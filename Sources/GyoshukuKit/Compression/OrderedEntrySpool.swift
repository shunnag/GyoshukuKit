import Foundation

/// 小さい結果はメモリに保持し、上限を超えたら unlink 済み file へ移す。
/// worker が所有する間だけ変更し、完了後は emit 側へ所有権を渡す。
final class OrderedEntrySpool: @unchecked Sendable {
    static let memoryLimit = 1 << 20
    private let directory: URL
    private let tag: String
    private let maximumLength: UInt64
    private let reserve = ScratchFile.testingFreeSpaceReserve
    private let created = ScratchFile.testingCreated
    private var buffer = Data()
    private(set) var scratch: ScratchFile?
    private(set) var length: UInt64 = 0

    init(directory: URL, tag: String, diskBacked: Bool = false, maximumLength: UInt64 = .max) throws {
        self.directory = directory
        self.tag = tag
        self.maximumLength = maximumLength
        if diskBacked { scratch = try ScratchFile(directory: directory, tag: tag, pathExtension: "spool") }
    }

    func append(_ bytes: Data) throws {
        guard !bytes.isEmpty else { return }
        guard UInt64(bytes.count) <= maximumLength - length else { throw WriterError.sizeOverflow }
        if scratch == nil, bytes.count > Self.memoryLimit - buffer.count {
            scratch = try ScratchFile.$testingFreeSpaceReserve.withValue(reserve) {
                try ScratchFile.$testingCreated.withValue(created) {
                    try ScratchFile(directory: directory, tag: tag, pathExtension: "spool")
                }
            }
            try scratch!.append(buffer)
            buffer = Data()
        }
        if let scratch { try scratch.append(bytes) }
        else { buffer.append(bytes) }
        length = try checkedAdd(length, UInt64(bytes.count))
    }

    func forEachChunk(_ emit: (Data) throws -> Void) throws {
        if let scratch { try scratch.forEachChunk(emit) }
        else if !buffer.isEmpty { try emit(buffer) }
    }

    func close() { scratch?.close(); buffer = Data() }

    // 空き容量には依存しない固定の膨張上限。PPMdの最大orderでのescapeとAES終端にも余裕を置く。
    // 上限は確定入力長に比例し、巨大入力でも全体をメモリへ載せない。
    static func sevenZipMaximumLength(size: UInt64) -> UInt64 {
        let (body, overflow) = size.multipliedReportingOverflow(by: 256)
        let (total, endOverflow) = body.addingReportingOverflow(UInt64(memoryLimit))
        return overflow || endOverflow ? .max : total
    }
}
