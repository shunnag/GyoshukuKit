// Independent implementation from RFC 8878; no zstd source consulted.
import CryptoKit
import Foundation
import XCTest
@testable import GyoshukuKit

/// 同じ thread で続けて作った frame が、何も残っていない thread で作った frame と一致することを確かめる。
final class ZstdWorkspaceTests: XCTestCase {
    private struct Input {
        let name: String
        let data: Data
        /// false は content size を渡さず、不揃いの長さで書き込む。
        var sized = true
    }
    private static let text = LZMAEncoderCorpus.text(size: 64 << 10)
    private static let binary = TestCorpus.random(16 << 10, alphabetMask: 63)
    private static func part(_ start: Int, _ count: Int) -> Data { text.subdata(in: start..<(start + count)) }

    /// 大小の入力を交互に並べる。大きい frame の直後の小さい frame が、残った位置を最も拾いやすい。
    private static let inputs: [Input] = {
        let block = ZstdFrameEncoder.blockSize
        // 二つ目の block で最初の text を参照する。
        let blocks = part(0, 8 << 10) + Data(repeating: 0, count: block - (12 << 10)) + part(0, 8 << 10) + binary.prefix(3000)
        // 段階ごとに違う niceLength と探索の深さを、長さの違う写しで分ける。
        var copies = part(0, 3 << 10)
        for (index, length) in [40, 70, 90, 110, 140, 175, 220, 300, 450, 600, 800, 1000].enumerated() {
            copies.append(binary.subdata(in: (index * 16)..<(index * 16 + 5)))
            copies.append(copies.subdata(in: (index * 37)..<(index * 37 + length)))
            copies.append(copies.subdata(in: (index * 37 + 1)..<(index * 37 + length / 2)))
        }
        return [
            Input(name: "empty", data: Data()), Input(name: "1", data: Data([0x5A])), Input(name: "3", data: part(0, 3)),
            Input(name: "4", data: part(0, 4)), Input(name: "9", data: part(0, 9)),
            Input(name: "text-1k", data: part(100, 1 << 10)), Input(name: "binary-2k", data: binary.prefix(2 << 10)),
            Input(name: "zeros-3k", data: Data(repeating: 0, count: 3 << 10)), Input(name: "text-4k", data: part(0, 4 << 10)),
            Input(name: "two-blocks", data: blocks), Input(name: "after-two-blocks", data: part(2 << 10, 4 << 10)),
            Input(name: "copies", data: copies), Input(name: "bits-8k", data: Data(binary.prefix(8 << 10).map { $0 & 1 })),
            Input(name: "one-block", data: blocks.prefix(block)), Input(name: "after-one-block", data: part(1 << 10, 3000), sized: false),
            Input(name: "copies-unsized", data: copies, sized: false), Input(name: "text-30k", data: part(9 << 10, 30 << 10)),
            Input(name: "text-1k-again", data: part(100, 1 << 10)),
        ]
    }()
    /// 最初の text が window の外へ出る入力と、その後の小さい入力。
    private static func longInputs(level: Int) throws -> [Input] {
        let window = try ZstdEncoderProperties.preset(level).windowSize
        // 1 MiB の window では、履歴の詰め直しの後まで続ける。
        let run = window == 1 << 20 ? 2 * window + ZstdFrameEncoder.blockSize : window
        let long = part(0, 6 << 10) + Data(repeating: 0, count: run) + part(0, 6 << 10) + part(5 << 10, 6 << 10)
        var result = [Input(name: "before-4k", data: part(0, 4 << 10)), Input(name: "beyond-window", data: long),
                      Input(name: "after-window-1k", data: part(0, 1 << 10)), Input(name: "after-window-empty", data: Data())]
        if window <= 4 << 20 { result.append(Input(name: "beyond-window-unsized", data: long, sized: false)) }
        return result + [Input(name: "after-long-4k", data: part(3 << 10, 4 << 10)), Input(name: "after-long-1", data: Data([0]))]
    }
    /// thread に残す window をちょうど埋める長さと、その前後の1 byte。後ろに小さい frame を続ける。
    /// 最後の block は先頭の text を参照し、一致を最後の byte まで続ける。1 byte 長い frame は window を確保し直す。
    private static let windowEdgeInputs: [Input] = {
        let limit = ZstdWorkspace.retainedTableBytes
        let head = part(0, 8 << 10), tail = binary.prefix(3000) + part(0, 8 << 10) + binary.prefix(9)
        return [limit - 1, limit, limit + 1].enumerated().flatMap { index, size in
            [Input(name: "\(size)", data: head + Data(repeating: 0, count: size - head.count - tail.count) + tail),
             Input(name: "after-\(size)", data: part(index * 100, (1 << 10) + index * 1500))]
        }
    }()

    private static func encode(_ input: Input, level: Int) throws -> Data {
        if input.sized { return try ZstdFrameEncoder.encode(input.data, level: level) }
        let encoder = try ZstdFrameEncoder(level: level)
        var output = Data(), offset = 0, piece = 1
        while offset < input.data.count {
            let end = min(input.data.count, offset + piece)
            try encoder.write(input.data.subdata(in: offset..<end)) { output.append($0) }
            offset = end; piece = piece * 7 + 3
        }
        try encoder.write(Data(), finish: true) { output.append($0) }
        return output
    }
    private static func encodeOnNewThread(_ input: Input, level: Int) throws -> Data {
        let thread = SingleThread()
        defer { thread.join() }
        return try thread.run { try encode(input, level: level) }
    }

    /// 一つの thread で続けて作り、frame ごとに新しい thread の出力と、全体を変更前の出力と比べる。
    private func verify(_ inputs: [Input], level: Int, pinned: String) throws {
        let thread = SingleThread()
        defer { thread.join() }
        let outputs = try thread.run { try inputs.map { try Self.encode($0, level: level) } }
        var hash = SHA256()
        for (input, output) in zip(inputs, outputs) {
            XCTAssertEqual(output, try Self.encodeOnNewThread(input, level: level), "level \(level), \(input.name)")
            withUnsafeBytes(of: UInt64(output.count).littleEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: output)
        }
        XCTAssertEqual(hash.finalize().map { String(format: "%02x", $0) }.joined(), pinned, "level \(level)")
    }

    func testMixedSizesOnOneThreadMatchNewThreadsAndPinnedOutput() throws {
        for level in 1...19 { try verify(Self.inputs, level: level, pinned: Self.pinned[level - 1]) }
    }
    func testFramesBeyondTheWindowOnOneThreadMatchNewThreadsAndPinnedOutput() throws {
        for level in [1, 3, 6, 9, 13, 19] { try verify(Self.longInputs(level: level), level: level, pinned: Self.pinnedLong[level - 1]) }
    }
    func testFramesBeyondTheWindowOnOneThreadMatchNewThreadsAndPinnedOutputFullSize() throws {
        try OptInGate.flag("GYOSHUKU_LARGE_ENCODER_TESTS")
        for level in 1...19 { try verify(Self.longInputs(level: level), level: level, pinned: Self.pinnedLong[level - 1]) }
    }
    /// 方式ごとに一つの段階で、window の確保の境目を同じ thread で行き来する。
    func testFramesAtTheRetainedWindowEdgeMatchNewThreadsAndPinnedOutput() throws {
        for (level, pinned) in Self.pinnedWindowEdge { try verify(Self.windowEdgeInputs, level: level, pinned: pinned) }
    }

    func testLevelChangesOnOneThreadMatchNewThreads() throws {
        let inputs = Self.inputs.filter { ["text-4k", "copies", "bits-8k"].contains($0.name) }
        XCTAssertEqual(inputs.count, 3)
        let thread = SingleThread()
        defer { thread.join() }
        // 表の寸法が同じで探索の深さだけが違う組と、方式が違う組の両方を往復する。
        for (step, level) in [13, 14, 13, 1, 19, 2, 9, 10, 9, 3, 12, 11, 6, 7, 8, 4, 5, 4, 16, 1, 1].enumerated() {
            for input in inputs {
                let output = try thread.run { try Self.encode(input, level: level) }
                XCTAssertEqual(output, try Self.encodeOnNewThread(input, level: level), "step \(step), level \(level), \(input.name)")
            }
        }
    }

    /// 1〜4 KiB の frame は書いた所だけを消して残り、それ以外は次に使う時に全体を消す。どちらも表は確保直後と同じになる。
    func testReturnedTablesAreZeroBeforeTheNextFrame() throws {
        for level in 1...19 {
            let properties = try ZstdEncoderProperties.preset(level)
            let thread = SingleThread()
            defer { thread.join() }
            for input in Self.inputs {
                let (clear, zero) = try thread.run {
                    _ = try Self.encode(input, level: level)
                    let clear = try XCTUnwrap(ZstdWorkspace.parked).isClear
                    // 次の frame と同じ手順で受け取る。消したと記録された表は、ここでは消し直さない。
                    let workspace = ZstdWorkspace.take(properties: properties, contentSize: 0)
                    XCTAssertNil(ZstdWorkspace.parked)
                    defer { workspace.park() }
                    return (clear, workspace.parser.finder.tablesAreZero)
                }
                XCTAssertTrue(zero, "level \(level), \(input.name)")
                if input.data.count <= 4 << 10 { XCTAssertTrue(clear, "level \(level), \(input.name)") }
                if input.data.count > ZstdFrameEncoder.blockSize { XCTAssertFalse(clear, "level \(level), \(input.name)") }
            }
        }
    }

    /// 出力先の失敗・長さの不一致・書き終えない破棄の後は、挿入した位置が分からない。次の frame は全体を消してから使う。
    func testFramesAfterAbortedFramesMatchNewThreads() throws {
        let block = ZstdFrameEncoder.blockSize
        let large = Self.text.prefix(8 << 10) + Data(repeating: 0, count: block) + Self.text.prefix(8 << 10)
        let next = Input(name: "next", data: Self.text.subdata(in: (1 << 10)..<(5 << 10)))
        for level in 1...19 {
            let expected = try Self.encodeOnNewThread(next, level: level)
            let thread = SingleThread()
            defer { thread.join() }
            func check(_ label: String, _ abort: @escaping () throws -> Void) throws {
                let output = try thread.run {
                    try abort()
                    XCTAssertEqual(ZstdWorkspace.parked?.isClear, false, "level \(level), \(label)")
                    return try Self.encode(next, level: level)
                }
                XCTAssertEqual(output, expected, "level \(level), \(label)")
            }
            // 二 block の frame は header・block・block・checksum、一 block なら header・block・checksum の順に出す。
            for (input, outputs) in [(large, 4), (next.data, 3)] {
                for failing in 0..<outputs {
                    try check("emit \(failing) of \(outputs)") {
                        let encoder = try ZstdFrameEncoder(level: level, contentSize: UInt64(input.count))
                        var emitted = 0
                        XCTAssertThrowsError(try encoder.write(input, finish: true) { _ in
                            if emitted == failing { throw CocoaError(.fileWriteOutOfSpace) }
                            emitted += 1
                        }) { XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteOutOfSpace) }
                        XCTAssertEqual(emitted, failing)
                        XCTAssertThrowsError(try encoder.write(Data(), finish: true) { _ in }) {
                            XCTAssertEqual($0 as? WriterError, .invalidState)
                        }
                    }
                }
            }
            try check("content size") {
                let encoder = try ZstdFrameEncoder(level: level, contentSize: UInt64(large.count))
                try encoder.write(large) { _ in }
                XCTAssertThrowsError(try encoder.write(Data([1])) { _ in }) {
                    XCTAssertEqual($0 as? WriterError, .sourceChanged("zstd content size"))
                }
            }
            try check("abandoned") {
                let encoder = try ZstdFrameEncoder(level: level)
                try encoder.write(large) { _ in }
            }
        }
    }

    func testFramesAfterCancelledFramesMatchNewThreads() async throws {
        let input = Self.text.prefix(8 << 10) + Data(repeating: 0, count: ZstdFrameEncoder.blockSize) + Self.text.prefix(8 << 10)
        let next = Input(name: "next", data: Self.text.subdata(in: (1 << 10)..<(5 << 10)))
        let thread = SingleThread()
        defer { thread.join() }
        for level in [1, 3, 6, 9, 12, 13, 19] {
            let cancelled = await Task(executorPreference: thread) {
                do {
                    let encoder = try ZstdFrameEncoder(level: level, contentSize: UInt64(input.count))
                    var emitted = 0
                    try encoder.write(input, finish: true) { _ in
                        emitted += 1
                        // header と最初の block を出した後、二つ目の block の前で止まる。
                        if emitted == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                    }
                    return false
                } catch { return error is CancellationError }
            }.value
            XCTAssertTrue(cancelled, "level \(level)")
            let output = try thread.run {
                XCTAssertEqual(ZstdWorkspace.parked?.isClear, false, "level \(level)")
                return try Self.encode(next, level: level)
            }
            XCTAssertEqual(output, try Self.encodeOnNewThread(next, level: level), "level \(level)")
        }
    }

    /// 書きかけの frame がある間に同じ thread で別の frame を始めても、write ごとに thread が替わっても表を共有しない。
    func testInterleavedAndMigratingFramesMatchNewThreads() throws {
        let first = Self.text.prefix(12 << 10) + Data(repeating: 0, count: ZstdFrameEncoder.blockSize) + Self.text.prefix(12 << 10)
        let second = Input(name: "second", data: Self.text.subdata(in: (2 << 10)..<(6 << 10)))
        for level in [1, 3, 7, 9, 12, 13, 19] {
            let expected = try Self.encodeOnNewThread(Input(name: "first", data: first), level: level)
            let expectedSecond = try Self.encodeOnNewThread(second, level: level)
            let thread = SingleThread(), other = SingleThread()
            defer { thread.join(); other.join() }
            let nested = try thread.run {
                let encoder = try ZstdFrameEncoder(level: level, contentSize: UInt64(first.count))
                var output = Data()
                try encoder.write(first, finish: true) {
                    output.append($0)
                    XCTAssertEqual(try Self.encode(second, level: level), expectedSecond, "level \(level)")
                }
                return output
            }
            XCTAssertEqual(nested, expected, "level \(level)")

            let encoder = try thread.run { try ZstdFrameEncoder(level: level, contentSize: UInt64(first.count)) }
            var output = Data()
            for (index, start) in stride(from: 0, to: first.count, by: 50_000).enumerated() {
                try (index % 2 == 0 ? thread : other).run {
                    XCTAssertEqual(try Self.encode(second, level: level), expectedSecond, "level \(level)")
                    try encoder.write(first.subdata(in: start..<min(first.count, start + 50_000))) { output.append($0) }
                }
            }
            try other.run { try encoder.write(Data(), finish: true) { output.append($0) } }
            XCTAssertEqual(output, expected, "level \(level)")
            for thread in [thread, other] {
                XCTAssertEqual(try thread.run { try Self.encode(second, level: level) }, expectedSecond, "level \(level)")
            }
        }
    }

    func testThreadExitReleasesTheWorkspace() throws {
        let inputs = [Self.text.prefix(4 << 10), Self.text.prefix(4 << 10) + Data(repeating: 0, count: 200 << 10)]
        for round in 0..<76 {
            let level = 1 + round % 19
            weak var left: ZstdWorkspace?
            let thread = SingleThread()
            try thread.run {
                _ = try ZstdFrameEncoder.encode(inputs[round % 2], level: level)
                left = ZstdWorkspace.parked
            }
            XCTAssertNotNil(left, "level \(level)")
            XCTAssertEqual(left?.properties.level, level)
            thread.join()
            XCTAssertNil(left, "level \(level)")
        }
    }

    /// 休んでいる thread に残すのは、段階で決まる表と固定長の buffer、上限までの frame 長に比例する表だけ。
    func testParkedAndLiveMemoryStayWithinTheDocumentedLimits() throws {
        let limit = ZstdWorkspace.retainedTableBytes
        // link・node・sequence・window のそれぞれの上限、価格表、sequence の作業表、literal、探索の候補。
        let proportional = 4 * limit + 8, fixed = (512 << 10) + 4 + 43_690 * 16 + (128 << 10)
        for level in 1...19 {
            let configuration = try ZstdWriterConfiguration(options: WriterOptions(zstdLevel: level), streaming: true, physicalMemory: 8 << 30)
            let properties = configuration.properties
            let scratch = 2 * (properties.depth + 4) * 16
            let thread = SingleThread()
            defer { thread.join() }
            for input in Self.inputs where input.data.count >= 4 << 10 {
                let (parked, tables) = try thread.run {
                    _ = try Self.encode(input, level: level)
                    let workspace = try XCTUnwrap(ZstdWorkspace.parked)
                    return (workspace.allocatedBytes, workspace.parser.finder.tableBytes)
                }
                XCTAssertLessThanOrEqual(parked, tables + proportional + fixed + scratch, "level \(level), \(input.name)")
                XCTAssertLessThanOrEqual(UInt64(parked), configuration.memoryPerThread, "level \(level), \(input.name)")
            }
            // 使用中の最大。node と sequence は最大の block を読む時に最も大きい。
            let live = try thread.run {
                let workspace = ZstdWorkspace.take(properties: properties, contentSize: nil)
                defer { workspace.park() }
                return workspace.allocatedBytes
            }
            let nodes = properties.strategy == .optimal ? (ZstdFrameEncoder.blockSize + 1) * 48 : 0
            XCTAssertLessThanOrEqual(UInt64(live + nodes + 65_536 * 24), configuration.memoryPerThread, "level \(level)")
        }
    }

    /// 作業領域を thread ごとに持ち回る前（2415abe）の出力。各 frame の長さと byte 列を順に繋いだ SHA-256。
    private static let pinned = [
        "628b07cfa48176998fffb3f133204cacca4492d5626737db1a4ba39db257547c",
        "9ac489c04e39dc6660b84404790cdae2d8ef4c1600f379e027e41e1a622a8a67",
        "fdcfbd933f728bb4144ee772eb3031afc3be6c44406c304de96c548f1df33fde",
        "8eeb66a0f4458c838e3b0e5806e8dd5c0096b8fdf356990bb3ad1a3f4383c928",
        "8eeb66a0f4458c838e3b0e5806e8dd5c0096b8fdf356990bb3ad1a3f4383c928",
        "d755ae19cf6f215158244b5d107fc45f8a297e9c2de5873b21d2dd7eccac622d",
        "b391b63c4150867198e950bd5980b9db597a68ff15a5e82107177dc5026a2a68",
        "9d98221e38aa57eda458cdab15c97da407e6cc54151fa32c4799325ac0182cf8",
        "7847996b80dfb43b166350dabf2f23a2fcbd0d22559028d1ecddd9308e47a1ca",
        "63022450699f4ddd5f3aebbce596740dfdca7209924e270a60b809a0b11082ab",
        "3a02919a503ba35b80b3324fe51ae1b4327d0508fde89a5482cdc5164b567563",
        "3a02919a503ba35b80b3324fe51ae1b4327d0508fde89a5482cdc5164b567563",
        "0fd4fe0bf2c10627e01982c0f20fb9168d6092b014b381ce514013a9b7739f85",
        "7ff8eec113c32d1cba33f3e333771469cab6a00acfc08b879be6e935a9de3eeb",
        "8236d43fc6ad2002d2ba363358667b761909d397fd293b1cdf1572814aecff62",
        "59a28c553927d137fe783cd5f83ecf30b65fdb7c29c6e5c4c31b1febed06e24d",
        "ea8e1b0717a0445eb42731a840bd134281e05d5e3cc7aa5531ff32e95fd37bd0",
        "97d0c149ecd754c3966c42fc9b0397b5b4d887fd8f41cd4089c96119cc89251a",
        "bcb5a3d643fcd569b4a6ae998744e1b9f8fcfde3522e5255364dd18f14b0223f",
    ]
    private static let pinnedLong = [
        "dd5fe2c6327a6a21ad69ae58a68d568fcd9470ee264bc6ce17acfbedc4a1a284",
        "e695e38b584303ed377439f68289d0b141d7f71ba91b1824b59145d1e5113e86",
        "1a512d54e78f08baffb4d85a626fd7c7fe948b7f018b5b7e35540499155bf1bd",
        "1a512d54e78f08baffb4d85a626fd7c7fe948b7f018b5b7e35540499155bf1bd",
        "1a512d54e78f08baffb4d85a626fd7c7fe948b7f018b5b7e35540499155bf1bd",
        "3e8ed048e1a3662481b64dcc0b7d0d28911a9d1484323fa332d811f025e0cd4f",
        "8ddb490317fbad4e3588e4df25ebfbacb65a582267295be49c7375e9c11f4379",
        "f15f07cec80a22993a2e67dacb8bf72d551c99b240d6e4faadaa0532ea2c6f22",
        "f43e8a70045ddd9d1d9272a928b8d5924bac4c0e1142287f091b12b087622f41",
        "f43e8a70045ddd9d1d9272a928b8d5924bac4c0e1142287f091b12b087622f41",
        "5804de17d5e7d63be52628055af7c359211c9d002b1aaaf4fb7aea56d7c6406c",
        "5804de17d5e7d63be52628055af7c359211c9d002b1aaaf4fb7aea56d7c6406c",
        "002ff10fa43d507bf90e5284912e461fa33bc8d7f11f00c88a4218d523b36c0a",
        "002ff10fa43d507bf90e5284912e461fa33bc8d7f11f00c88a4218d523b36c0a",
        "002ff10fa43d507bf90e5284912e461fa33bc8d7f11f00c88a4218d523b36c0a",
        "002ff10fa43d507bf90e5284912e461fa33bc8d7f11f00c88a4218d523b36c0a",
        "002ff10fa43d507bf90e5284912e461fa33bc8d7f11f00c88a4218d523b36c0a",
        "002ff10fa43d507bf90e5284912e461fa33bc8d7f11f00c88a4218d523b36c0a",
        "002ff10fa43d507bf90e5284912e461fa33bc8d7f11f00c88a4218d523b36c0a",
    ]
    private static let pinnedWindowEdge = [
        (1, "6acc87be67dbb0f4a51dbdf50414215078de1f398e9663a5184c2f0775ded618"),
        (3, "72af6da7bd8f6a101b54f32ca6778bd0149d360046e2c87fe2aac57da73b8f19"),
        (6, "26f931b7109dd28b14c4b2e6974be0f0b4a906bf233d23da2acfe0aac4685ab9"),
        (9, "92fbc6d48865f30b7abb06b7cff023a40a270ca262db57538d026dec87366022"),
        (13, "b311c4d788b1e0e38b54a582b715ae6d86ceadafb418d36aa148723253b99be8"),
    ]
}

/// closure と Task の job を、一つの pthread だけで順に動かす。join は thread の終了処理まで待つ。
private final class SingleThread: TaskExecutor, @unchecked Sendable {
    private final class Queue: @unchecked Sendable {
        private let condition = NSCondition()
        private var jobs: [() -> Void] = []
        private var stopped = false

        func submit(_ job: @escaping () -> Void) {
            condition.lock(); defer { condition.unlock() }
            precondition(!stopped)
            jobs.append(job); condition.signal()
        }
        func stop() {
            condition.lock(); defer { condition.unlock() }
            stopped = true; condition.signal()
        }
        private func next() -> (() -> Void)? {
            condition.lock(); defer { condition.unlock() }
            while jobs.isEmpty && !stopped { condition.wait() }
            return jobs.isEmpty ? nil : jobs.removeFirst()
        }
        func loop() { while let job = next() { autoreleasepool { job() } } }
    }
    private let queue = Queue()
    private let thread: pthread_t

    init() {
        var thread: pthread_t?
        let status = pthread_create(&thread, nil, { raw in
            Unmanaged<Queue>.fromOpaque(raw).takeRetainedValue().loop()
            return nil
        }, Unmanaged.passRetained(queue).toOpaque())
        precondition(status == 0)
        self.thread = thread!
    }
    func join() { queue.stop(); pthread_join(thread, nil) }

    func run<T>(_ body: @escaping () throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        var result: Result<T, Error>?
        queue.submit { result = Result { try body() }; done.signal() }
        done.wait()
        return try result!.get()
    }
    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.submit { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}
