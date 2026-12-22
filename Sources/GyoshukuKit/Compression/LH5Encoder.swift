import Foundation

// KaitoKit の LHAStaticHuffmanDecoder が読む -lh5- / -lh6- / -lh7- 文法の逆変換。
// 辞書と最大一致長は LHa for UNIX header.doc.md、文法は既存 LH5 と task の parameter に基づく。
// https://github.com/jca02266/lha/blob/master/header.doc.md
// https://github.com/fragglet/lhasa/blob/master/doc/lha.1
// dictionary は block を跨いで維持し、Huffman 木だけを command 数ごとに作り直す。
enum LH5Encoder {
    private typealias Chain = SIMD4<UInt32>

    static let blockCommands = 32_768
    // command 以外の一つの block の最大は、count 16・長さの木 254・command の長さ 9 + 510 × 25・位置の木 226 の計 13,255 bit。
    // 端数の 1 byte と、最後に置く 8 byte の余りも含めて切り上げる。
    private static let maximumHeaderBytes = 2048

    struct Configuration: Sendable {
        let method: LHACompressionMethod
        let probeCount: Int
        let lazyMatching: Bool
        var windowSize: Int { method.windowSize }
        var positionSymbols: Int { method.dictionaryBits + 1 }
        var positionCountBits: Int { method == .lh5 ? 4 : 5 }

        init(method: LHACompressionMethod = .lh5, level: Int = 6) {
            precondition((1...9).contains(level))
            self.method = method
            probeCount = 8 << (level - 1)
            lazyMatching = level >= 8
        }
    }

    struct Command {
        private let code: UInt16
        private let encodedPosition: UInt16
        var symbol: Int { Int(code) }
        var position: Int { Int(encodedPosition) }
        var positionSymbol: Int { position == 0 ? 0 : Int.bitWidth - position.leadingZeroBitCount }

        init(symbol: Int, position: Int) {
            code = UInt16(symbol)
            encodedPosition = UInt16(position)
        }
    }

    static func encode(_ input: Data) throws -> Data {
        try encode(input, configuration: Configuration())
    }

    static func encode(_ input: Data, configuration: Configuration) throws -> Data {
        if configuration.method == .stored { return input }
        var bits = Bits()
        try write(input, configuration: configuration, to: &bits)
        return bits.finish()
    }

    // streaming の入力は、既に出力した history を window 一つ分まで先頭に含めてよい。その prefix は match の
    // 種にするだけで、再出力しない。各方式の block に byte padding は無いので、bit writer は入力を跨いで保つ。
    static func write(_ input: Data, startingAt initialOffset: Int = 0,
                      configuration: Configuration = Configuration(), to bits: inout Bits) throws {
        try Task.checkCancellation()
        let windowSize = configuration.windowSize
        guard configuration.method != .stored, input.count <= UInt32.max,
              initialOffset >= 0, initialOffset <= windowSize, initialOffset <= input.count else {
            throw WriterError.invalidState
        }
        guard initialOffset < input.count else { return }
        let workspace = Workspace.current(windowSize: windowSize)
        defer { withExtendedLifetime(workspace) {} }
        try input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let heads = workspace.emptyHeads(), previous = workspace.previous
            var commands: [Command] = []
            commands.reserveCapacity(blockCommands)
            var offset = initialOffset
            for index in 0..<initialOffset where index + 2 < bytes.count {
                let bucket = hash(bytes, index)
                insert(index, at: bucket, mask: windowSize - 1, heads: heads, previous: previous)
            }
            var checkpoint = initialOffset, wideMatches = false, longMatches = 0
            while offset < bytes.count {
                if offset >= checkpoint {
                    try Task.checkCancellation()
                    checkpoint = offset + 4096
                }
                var match = (length: 2, distance: 0)
                if offset + 2 < bytes.count {
                    let bucket = hash(bytes, offset)
                    match = findMatch(bytes, at: offset, head: heads[bucket], previous: previous,
                                      configuration: configuration, wide: wideMatches)
                    insert(offset, at: bucket, mask: windowSize - 1, heads: heads, previous: previous)
                }
                if configuration.lazyMatching, match.distance > 0, match.length < 256,
                   offset + 3 < bytes.count {
                    let next = findMatch(bytes, at: offset + 1, head: heads[hash(bytes, offset + 1)], previous: previous,
                                         configuration: configuration, wide: wideMatches)
                    if next.length > match.length { match = (2, 0) }
                }
                if match.length >= 8 && longMatches < 2 {
                    longMatches += 1
                    if longMatches == 2 { wideMatches = true }
                }
                let consumed: Int
                if match.distance > 0 {
                    commands.append(Command(symbol: match.length + 253, position: match.distance - 1))
                    consumed = match.length
                } else {
                    commands.append(Command(symbol: Int(bytes[offset]), position: 0))
                    consumed = 1
                }
                // match で飛ばす byte も登録し、次の探索から dictionary 全体を参照できるようにする。
                var start = offset + 1
                if match.distance == 1, consumed >= 10 {
                    let bucket = hash(bytes, start)
                    for index in start..<(start + Chain.scalarCount) {
                        insert(index, at: bucket, mask: windowSize - 1, heads: heads, previous: previous)
                    }
                    let end = offset + consumed - 2
                    var group = heads[bucket]
                    for index in (start + Chain.scalarCount)..<end {
                        previous[index & (windowSize - 1)] = group
                        group &+= 1
                    }
                    heads[bucket] = group
                    start = end
                }
                for index in start..<(offset + consumed) where index + 2 < bytes.count {
                    let bucket = hash(bytes, index)
                    insert(index, at: bucket, mask: windowSize - 1, heads: heads, previous: previous)
                }
                offset += consumed
                if commands.count == blockCommands {
                    try writeBlock(commands, configuration: configuration, to: &bits)
                    commands.removeAll(keepingCapacity: true)
                }
            }
            if !commands.isEmpty { try writeBlock(commands, configuration: configuration, to: &bits) }
            try Task.checkCancellation()
            workspace.clearHeads(after: bytes)
        }
    }

    /// 一致探索の表。thread ごとに一組を保ち、入力のたびの確保と 1 MiB の消去を省く。
    /// `previous` は今の入力が登録した位置からだけ辿るので、前の入力の値を消さずに使える。
    private final class Workspace {
        private static let bucketCount = 65_536
        // 表全体の消去より、登録した位置の hash を求め直して消す方が安いと見なす入力の上限。
        private static let selectiveClearLimit = 16_384

        // pthread key は初期化後に変わらず、値は各 thread の destructor が解放する。
        nonisolated(unsafe) private static var key: pthread_key_t = {
            var key = pthread_key_t()
            precondition(pthread_key_create(&key, { value in
                Unmanaged<Workspace>.fromOpaque(value).release()
            }) == 0)
            return key
        }()

        let previous: UnsafeMutablePointer<Chain>
        private let heads: UnsafeMutablePointer<Chain>
        private let windowSize: Int
        // 全 bucket が空と確かめた時だけ true。throw で終わった入力や大きい入力の後は false のまま残る。
        private var headsAreEmpty = false

        private init(windowSize: Int) {
            self.windowSize = windowSize
            heads = .allocate(capacity: Self.bucketCount)
            previous = .allocate(capacity: windowSize)
        }

        deinit { heads.deallocate(); previous.deallocate() }

        static func current(windowSize: Int) -> Workspace {
            let cached = pthread_getspecific(key).map { Unmanaged<Workspace>.fromOpaque($0).takeUnretainedValue() }
            if let cached, cached.windowSize == windowSize { return cached }
            let workspace = Workspace(windowSize: windowSize)
            let retained = Unmanaged.passRetained(workspace)
            guard pthread_setspecific(key, retained.toOpaque()) == 0 else {
                // thread に預けられなければ、この入力だけで使って解放する。
                retained.release()
                return workspace
            }
            if let cached { Unmanaged.passUnretained(cached).release() }
            return workspace
        }

        func emptyHeads() -> UnsafeMutablePointer<Chain> {
            if !headsAreEmpty { memset(heads, 0, Self.bucketCount * MemoryLayout<Chain>.stride) }
            headsAreEmpty = false
            return heads
        }

        /// 最後まで登録した入力にだけ呼ぶ。履歴の prefix を含む全位置の bucket を空へ戻す。
        func clearHeads(after bytes: UnsafeBufferPointer<UInt8>) {
            guard bytes.count <= Self.selectiveClearLimit else { return }
            for index in 0..<max(0, bytes.count - 2) { heads[LH5Encoder.hash(bytes, index)] = .zero }
            headsAreEmpty = true
        }
    }

    @inline(__always)
    private static func insert(_ index: Int, at bucket: Int, mask: Int,
                               heads: UnsafeMutablePointer<Chain>, previous: UnsafeMutablePointer<Chain>) {
        let old = heads[bucket]
        previous[index & mask] = old
        heads[bucket] = Chain(UInt32(truncatingIfNeeded: index + 1), old[0], old[1], old[2])
    }

    @inline(__always)
    private static func findMatch(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int,
                                  head: Chain, previous: UnsafePointer<Chain>,
                                  configuration: Configuration, wide: Bool) -> (length: Int, distance: Int) {
        let maximum = min(256, bytes.count - offset)
        var length = 2, distance = 0
        var group = head
        let oldest = max(0, offset - configuration.windowSize)
        let base = UnsafeRawPointer(bytes.baseAddress!)
        let prefix = base.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
        var probes = 0
        // chain は絶対位置の降順。古い位置で止め、ring の再利用を循環にしない。
        // level ごとの候補数で打ち切るため、衝突の多い入力でも探索量は入力長に比例する。
        while probes < configuration.probeCount {
            for lane in 0..<Chain.scalarCount {
                let candidate = Int(group[lane]) - 1
                if candidate < oldest { return (length, distance) }
                if base.loadUnaligned(fromByteOffset: candidate + length - 1, as: UInt16.self) ==
                    base.loadUnaligned(fromByteOffset: offset + length - 1, as: UInt16.self),
                   base.loadUnaligned(fromByteOffset: candidate, as: UInt16.self) == prefix {
                    // distance より長い一致も許す。decoder の前向きコピーで同じ byte が再生される。
                    let count = matchLength(bytes, candidate: candidate, offset: offset, maximum: maximum, wide: wide)
                    if count > length {
                        length = count
                        distance = offset - candidate
                        if length == maximum { return (length, distance) }
                    }
                }
            }
            group = previous[(Int(group[3]) - 1) & (configuration.windowSize - 1)]
            probes += Chain.scalarCount
        }
        return (length, distance)
    }

    @inline(__always) private static func matchLength(_ bytes: UnsafeBufferPointer<UInt8>, candidate: Int,
                                                      offset: Int, maximum: Int, wide: Bool) -> Int {
        var count = 2
        if !wide {
            while count < maximum, bytes[candidate + count] == bytes[offset + count] { count += 1 }
            return count
        }
        let base = bytes.baseAddress!
        while count + 8 <= maximum {
            let difference = UInt64(littleEndian: UnsafeRawPointer(base + candidate + count).loadUnaligned(as: UInt64.self))
                ^ UInt64(littleEndian: UnsafeRawPointer(base + offset + count).loadUnaligned(as: UInt64.self))
            if difference != 0 { return count + difference.trailingZeroBitCount / 8 }
            count += 8
        }
        while count < maximum, bytes[candidate + count] == bytes[offset + count] { count += 1 }
        return count
    }

    private static func hash(_ bytes: UnsafeBufferPointer<UInt8>, _ offset: Int) -> Int {
        let value = UInt32(bytes[offset]) << 16 | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2])
        return Int((value &* 0x1E35_A7BD) >> 16)
    }

    static func writeBlock(_ commands: [Command], configuration: Configuration = Configuration(), to bits: inout Bits) throws {
        try Task.checkCancellation()
        var commandFrequencies = [Int](repeating: 0, count: 510)
        var positionFrequencies = [Int](repeating: 0, count: configuration.positionSymbols)
        for command in commands {
            commandFrequencies[command.symbol] += 1
            if command.symbol >= 256 { positionFrequencies[command.positionSymbol] += 1 }
        }
        let commandTree = Huffman(commandFrequencies)
        let positionTree = Huffman(positionFrequencies)
        // 一つの command は command 符号 16・位置符号 16・位置の下位 15 bit の計 47 bit 以下で、6 byte に収まる。
        try bits.emit(maximumBytes: maximumHeaderBytes + commands.count * 6) { output in
            output.write(commands.count, count: 16)
            if let symbol = commandTree.constant {
                // count=0 は「空の木」ではなく固定 symbol。実際の command は 0 bit になる。
                writeLengths(Huffman([Int](repeating: 0, count: 19)), countBits: 5, special: true, to: &output)
                output.write(0, count: 9)
                output.write(symbol, count: 9)
            } else {
                let lengths = commandLengths(commandTree.lengths)
                var frequencies = [Int](repeating: 0, count: 19)
                for token in lengths { frequencies[token.symbol] += 1 }
                let lengthTree = Huffman(frequencies)
                writeLengths(lengthTree, countBits: 5, special: true, to: &output)
                output.write(commandTree.count, count: 9)
                for token in lengths {
                    lengthTree.write(token.symbol, to: &output)
                    output.write(token.extra, count: token.bits)
                }
            }
            // LH5 は NP=14・count 4 bit、LH6 は NP=16・count 5 bit、LH7 は NP=17・count 5 bit。
            writeLengths(positionTree, countBits: configuration.positionCountBits, special: false, to: &output)
            try writeCommands(commands, commandCodes: commandTree.codes, positionCodes: positionTree.codes, to: &output)
        }
        // block 間に byte padding は入れない。次の 16 bit count は直後の bit から始まる。
    }

    private static func writeCommands(_ commands: [Command], commandCodes: [UInt32], positionCodes: [UInt32],
                                      to output: inout Bits.Emitter) throws {
        // 書込状態を register に置くため、loop の間は local へ移す。
        var emitter = output
        defer { output = emitter }
        // symbol は、同じ command から頻度を数えた時に両方の表の範囲内と確かめている。
        try commands.withUnsafeBufferPointer { commands in
            try commandCodes.withUnsafeBufferPointer { commandCodes in
                try positionCodes.withUnsafeBufferPointer { positionCodes in
                    for start in stride(from: 0, to: commands.count, by: 4096) {
                        try Task.checkCancellation()
                        for index in start..<min(start + 4096, commands.count) {
                            let command = commands[index]
                            let code = commandCodes[command.symbol]
                            var value = Int(code >> Huffman.lengthBits), count = Int(code & Huffman.lengthMask)
                            if command.symbol >= 256 {
                                let symbol = command.positionSymbol
                                let code = positionCodes[symbol]
                                let length = Int(code & Huffman.lengthMask), extra = max(0, symbol - 1)
                                value = value &<< length | Int(code >> Huffman.lengthBits)
                                // 位置 symbol は bit 長なので、最上位の 1 を除いた下位 symbol - 1 bit だけを続ける。
                                value = value &<< extra | (command.position & ((1 &<< extra) - 1))
                                count += length + extra
                            }
                            emitter.write(value, count: count)
                        }
                    }
                }
            }
        }
    }

    struct LengthToken {
        let symbol: Int
        var extra = 0
        var bits = 0
    }

    static func commandLengths(_ lengths: [Int]) -> [LengthToken] {
        let count = (lengths.lastIndex { $0 != 0 } ?? -1) + 1
        var result: [LengthToken] = []
        var index = 0
        while index < count {
            if lengths[index] > 0 {
                result.append(LengthToken(symbol: lengths[index] + 2))
                index += 1
            } else {
                let start = index
                while index < count, lengths[index] == 0 { index += 1 }
                let run = index - start
                switch run {
                case 1...2:
                    for _ in 0..<run { result.append(LengthToken(symbol: 0)) }
                case 3...18:
                    result.append(LengthToken(symbol: 1, extra: run - 3, bits: 4))
                case 19:
                    // 4 bit escape は最大 18、9 bit escape は最小 20。19 は 1+18 に分ける。
                    result.append(LengthToken(symbol: 0))
                    result.append(LengthToken(symbol: 1, extra: 15, bits: 4))
                default:
                    result.append(LengthToken(symbol: 2, extra: run - 20, bits: 9))
                }
            }
        }
        return result
    }

    private static func writeLengths(_ tree: Huffman, countBits: Int, special: Bool, to bits: inout Bits.Emitter) {
        if let symbol = tree.constant {
            bits.write(0, count: countBits)
            bits.write(symbol, count: countBits)
            return
        }
        bits.write(tree.count, count: countBits)
        var index = 0
        while index < tree.count {
            let length = tree.lengths[index]
            if length < 7 {
                bits.write(length, count: 3)
            } else {
                bits.write(7, count: 3)
                for _ in 7..<length { bits.write(1, count: 1) }
                bits.write(0, count: 1)
            }
            index += 1
            if special, index == 3 {
                let start = index
                while index < min(6, tree.count), tree.lengths[index] == 0 { index += 1 }
                // NT の index 3 にだけ存在する 2 bit のゼロ省略。省略数 0 の場合も欄が必要。
                bits.write(index - start, count: 2)
            }
        }
    }

    struct Bits {
        struct Remainder: Sendable {
            let value: UInt64
            let count: Int
        }

        /// 予約済みの領域へ MSB first で書く。毎回 8 byte を置き、完了した byte の数だけ進む。
        struct Emitter {
            fileprivate var destination: UnsafeMutableRawPointer
            fileprivate var pending: UInt64
            fileprivate var available: Int

            @inline(__always) mutating func write(_ value: Int, count: Int) {
                assert((0...56).contains(count) && value >= 0 && value >> count == 0 && available < 8)
                pending = pending &<< count | UInt64(truncatingIfNeeded: value)
                available &+= count
                // 未完了の bit と続きの 0 も置くが、次の書込が上書きする。available が 0 なら何を置いても進まない。
                destination.storeBytes(of: (pending &<< (64 &- available)).bigEndian, as: UInt64.self)
                destination += available &>> 3
                available &= 7
            }
        }

        private var bytes: [UInt8] = []
        private var pending: UInt64 = 0
        private var available = 0

        /// `maximumBytes` を一度に予約し、直前の端数 bit から続ける。最後に置く 8 byte の余りも上限に含める。
        mutating func emit(maximumBytes: Int, _ body: (inout Emitter) throws -> Void) throws {
            var pending = self.pending, available = self.available
            try bytes.append(addingCapacity: maximumBytes) { output in
                try output.withUnsafeMutableBufferPointer { buffer, count in
                    let start = UnsafeMutableRawPointer(buffer.baseAddress!)
                    var emitter = Emitter(destination: start, pending: pending, available: available)
                    try body(&emitter)
                    count = emitter.destination - start
                    assert(count + 8 <= maximumBytes)
                    pending = emitter.pending
                    available = emitter.available
                }
            }
            self.pending = pending
            self.available = available
        }

        var remainder: Remainder { Remainder(value: pending & ((1 << available) - 1), count: available) }

        mutating func append(_ completeBytes: Data, remainder: Remainder) {
            precondition((0..<8).contains(remainder.count) && remainder.value < (1 << remainder.count))
            if available == 0 {
                bytes.append(contentsOf: completeBytes)
            } else if !completeBytes.isEmpty {
                let start = bytes.count, count = completeBytes.count
                bytes.reserveCapacity(start + count + 1)
                bytes.append(contentsOf: repeatElement(UInt8(0), count: count))
                let available = self.available
                var pending = self.pending
                completeBytes.withUnsafeBytes { input in
                    bytes.withUnsafeMutableBufferPointer { output in
                        let source = input.baseAddress!, destination = UnsafeMutableRawPointer(output.baseAddress!.advanced(by: start))
                        // MSB first の64 bitをまとめて継ぐ。先頭の端数だけを上位へ差し込む。
                        let mask = UInt64((1 << available) - 1)
                        var offset = 0
                        while count - offset >= 8 {
                            let word = UInt64(bigEndian: source.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                            let merged = (pending << (64 - available)) | (word >> available)
                            destination.storeBytes(of: merged.bigEndian, toByteOffset: offset, as: UInt64.self)
                            pending = word & mask
                            offset += 8
                        }
                        let inputBytes = source.assumingMemoryBound(to: UInt8.self)
                        let outputBytes = destination.assumingMemoryBound(to: UInt8.self)
                        while offset < count {
                            let byte = inputBytes[offset]
                            outputBytes[offset] = UInt8(truncatingIfNeeded: (pending << (8 - available)) | UInt64(byte >> available))
                            pending = UInt64(byte) & mask
                            offset += 1
                        }
                    }
                }
                self.pending = pending
            }
            write(Int(remainder.value), count: remainder.count)
        }

        mutating func write(_ value: Int, count: Int) {
            guard count > 0 else { return }
            // LHA は MSB first。canonical code を反転する deflate の規約とは異なる。
            pending = (pending << count) | UInt64(value)
            available += count
            while available >= 8 {
                available -= 8
                bytes.append(UInt8(truncatingIfNeeded: pending >> available))
            }
        }

        mutating func finish() -> Data {
            if available > 0 { write(0, count: 8 - available) }
            return takeCompleteBytes()
        }

        mutating func takeCompleteBytes() -> Data {
            let result = Data(bytes)
            bytes.removeAll(keepingCapacity: true)
            return result
        }
    }

    struct Huffman {
        static let lengthBits: UInt32 = 5
        static let lengthMask: UInt32 = 31

        let lengths: [Int]
        // 符号を上位、その長さを下位 5 bit に置く。使わない symbol と固定 symbol は 0(0 bit)。
        let codes: [UInt32]
        let constant: Int?
        var count: Int { (lengths.lastIndex { $0 != 0 } ?? -1) + 1 }

        init(_ frequencies: [Int]) {
            let symbols = frequencies.indices.filter { frequencies[$0] > 0 }.sorted {
                frequencies[$0] == frequencies[$1] ? $0 < $1 : frequencies[$0] < frequencies[$1]
            }
            if symbols.count <= 1 {
                constant = symbols.first ?? 0
                lengths = [Int](repeating: 0, count: frequencies.count)
                codes = [UInt32](repeating: 0, count: frequencies.count)
                return
            }
            constant = nil
            lengths = Self.limitedLengths(frequencies, symbols: symbols)
            var counts = [Int](repeating: 0, count: 17)
            for length in lengths where length > 0 { counts[length] += 1 }
            var next = [Int](repeating: 0, count: 17)
            for length in 1...16 { next[length] = (next[length - 1] + counts[length - 1]) << 1 }
            var codes = [UInt32](repeating: 0, count: frequencies.count)
            // 同じ長さは symbol 昇順に連番を割り当て、reader の canonical table と一致させる。
            for symbol in lengths.indices where lengths[symbol] > 0 {
                let length = lengths[symbol]
                codes[symbol] = UInt32(next[length]) << Self.lengthBits | UInt32(length)
                next[length] += 1
            }
            self.codes = codes
        }

        func write(_ symbol: Int, to bits: inout Bits.Emitter) {
            bits.write(Int(codes[symbol] >> Self.lengthBits), count: Int(codes[symbol] & Self.lengthMask))
        }

        private struct Package {
            let weight: Int
            let symbol: Int
            var left = -1
            var right = -1
        }

        private static func limitedLengths(_ frequencies: [Int], symbols: [Int]) -> [Int] {
            // package-merge の 16 段で長さ制限を直接解く。深い木を単に 16 に丸めると
            // Kraft の等式を壊し、複数 symbol に同じ bit 列を割り当ててしまう。
            var nodes = symbols.map { Package(weight: frequencies[$0], symbol: $0) }
            let leaves = Array(nodes.indices)
            var list = leaves
            for _ in 1..<16 {
                var packages: [Int] = []
                for index in stride(from: 0, to: list.count - 1, by: 2) {
                    let left = list[index]
                    let right = list[index + 1]
                    packages.append(nodes.count)
                    nodes.append(Package(weight: nodes[left].weight + nodes[right].weight,
                                         symbol: -1, left: left, right: right))
                }
                // 隣り合う最小二個を束ねた列も重み順なので、再 sort せず線形に merge できる。
                var merged: [Int] = []
                var leaf = 0
                var package = 0
                while leaf < leaves.count || package < packages.count {
                    if leaf < leaves.count,
                       package == packages.count || nodes[leaves[leaf]].weight <= nodes[packages[package]].weight {
                        merged.append(leaves[leaf])
                        leaf += 1
                    } else {
                        merged.append(packages[package])
                        package += 1
                    }
                }
                list = merged
            }
            // 最上段の 2n-2 個を展開し、各 leaf が現れた回数を符号長にする。
            var pending = Array(list.prefix(2 * symbols.count - 2))
            var lengths = [Int](repeating: 0, count: frequencies.count)
            while let index = pending.popLast() {
                let node = nodes[index]
                if node.symbol >= 0 {
                    lengths[node.symbol] += 1
                } else {
                    pending.append(node.left)
                    pending.append(node.right)
                }
            }
            return lengths
        }
    }
}
