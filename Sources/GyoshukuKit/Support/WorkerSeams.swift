import Foundation

/// worker の本体が読む試験の差替え。GCD の thread は TaskLocal を継承しないので、作った時点の値を投入側の thread で取り込み、
/// worker の本体を `bind` で包んで束縛し直す。取り込む時点は、これを持つ窓・job・spool を作る時点になる。
/// 試験の外では全て nil で、束縛しても読む側の動作は変わらない。
///
/// 全ての差替えを運ぶわけではない。ここに無いもの（`LZMAWriterConfiguration.testingPieceSize` など）は worker から見えない。
/// `FileJob` は自分の差替えを自分で取り込む。
struct WorkerSeams: Sendable {
    private let scratchReserve = ScratchFile.testingFreeSpaceReserve
    private let scratchCreated = ScratchFile.testingCreated
    private let bzip2Encoder = ParallelBzip2StreamEncoder.testingEncoder
    private let workerRead = SevenZipWriter.testingWorkerRead
    private let randomBytes = EncryptionPrimitives.testingRandomBytes
    private let assistance = LZMAWriterConfiguration.testingAssistance

    /// body の間だけ、取り込んだ値を元の名前で見せる。取り込んだ時に無かった差替えは、body の thread にあっても見せない。
    func bind<T>(_ body: () throws -> T) rethrows -> T {
        try ScratchFile.$testingFreeSpaceReserve.withValue(scratchReserve) {
            try ScratchFile.$testingCreated.withValue(scratchCreated) {
                try ParallelBzip2StreamEncoder.$testingEncoder.withValue(bzip2Encoder) {
                    try SevenZipWriter.$testingWorkerRead.withValue(workerRead) {
                        try EncryptionPrimitives.$testingRandomBytes.withValue(randomBytes) {
                            try LZMAWriterConfiguration.$testingAssistance.withValue(assistance, operation: body)
                        }
                    }
                }
            }
        }
    }
}
