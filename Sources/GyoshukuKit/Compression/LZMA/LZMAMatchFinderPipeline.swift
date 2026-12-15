private import Darwin
import Foundation
import Synchronization

/// window は session 中不変。push / compact は pause の待合せ後にだけ変更する。
final class LZMAMatchFinderPipeline: @unchecked Sendable {
    static let blockSize = 4096
    static let slots = 2
    private static let runFlag: UInt32 = 1 << 31
    static let memorySize = slots * (blockSize * 274 * MemoryLayout<LZMAMatch>.stride
        + (blockSize + 1) * MemoryLayout<UInt32>.stride) + (512 << 10) + 4096
        + 274 * MemoryLayout<LZMAMatch>.stride // pairBuffer
    @TaskLocal static var testingWorkerActivity: (@Sendable (Bool) -> Void)?
    @TaskLocal static var testingDidFindBlock: (@Sendable () -> Void)?
    private static let workers = Mutex((starts: 0, live: 0))
    static var testingWorkerCounts: (starts: Int, live: Int) { workers.withLock { $0 } }

    private let condition = NSCondition()
    private let window: UnsafeMutablePointer<UInt8>
    private var finder: LZMAMatchFinder
    private let buffers: [UnsafeMutablePointer<LZMAMatch>]
    private let offsets: [UnsafeMutablePointer<UInt32>]
    /// 対の走査の後の位置の候補。worker Thread だけが使う。
    private let pairBuffer: UnsafeMutablePointer<LZMAMatch>
    private var ready = [false, false]
    private var counts = [0, 0]
    private var writeSlot = 0
    // 下記 reader の三値は呼出側だけが操作する。
    private var readSlot = 0, readIndex = 0, readCount = 0
    private var next = 0, limit = 0, safeEnd = 0, requested = 0
    private var active = false, working = false, stopping = false, exited = false
    private var thread: Thread?
    private(set) var splitChain = false
    private let activity = testingWorkerActivity
    private let didFindBlock = testingDidFindBlock

    init(finder: LZMAMatchFinder, window: UnsafeMutablePointer<UInt8>) throws {
        self.finder = finder; self.window = window
        var buffers: [UnsafeMutablePointer<LZMAMatch>] = []
        var offsets: [UnsafeMutablePointer<UInt32>] = []
        do {
            for _ in 0..<Self.slots {
                buffers.append(try lzmaAllocate(LZMAMatch.self, count: Self.blockSize * (finder.tree ? 274 : 272)))
                offsets.append(try lzmaAllocate(UInt32.self, count: finder.tree ? Self.blockSize + 1 : Self.blockSize * 3))
            }
            pairBuffer = try lzmaAllocate(LZMAMatch.self, count: 274)
        } catch {
            for p in buffers { free(p) }; for p in offsets { free(p) }
            throw error
        }
        self.buffers = buffers; self.offsets = offsets
        startThread()
    }

    private func startThread() {
        let worker = Thread { [self] in run() }
        worker.name = "GyoshukuKit.LZMA.finder"
        worker.stackSize = 512 << 10
        // GCD の cooperative pool を使わず、呼出側と同じ QoS を保つ。
        switch qos_class_self() {
        case QOS_CLASS_USER_INTERACTIVE: worker.qualityOfService = .userInteractive
        case QOS_CLASS_USER_INITIATED: worker.qualityOfService = .userInitiated
        case QOS_CLASS_UTILITY: worker.qualityOfService = .utility
        case QOS_CLASS_BACKGROUND: worker.qualityOfService = .background
        default: worker.qualityOfService = .default
        }
        thread = worker
        worker.start()
    }

    deinit {
        // owner は window / hash の解放前に必ず stopAndWait を呼ぶ。
        for p in buffers { free(p) }; for p in offsets { free(p) }; free(pairBuffer)
    }

    private func hasRepeats(limit: Int) -> Bool {
        let sample = min(Self.blockSize, limit)
        guard sample >= 128 else { return true }
        let seen = offsets[0]
        var remaining = sample / 64
        for index in (limit - sample)...(limit - 4) {
            let word = UnsafeRawPointer(window + index).loadUnaligned(as: UInt32.self)
            let bucket = Int((word &* 0x9E37_79B1) >> 20)
            if seen[bucket] == word {
                remaining -= 1
                if remaining == 0 { return true }
            }
            seen[bucket] = word
        }
        return false
    }

    func begin(limit: Int, fixedLimit: Bool) {
        condition.lock()
        // sizeMismatchは入力を変更しない検査エラー。join後も状態を保ち、再入力を受け付ける。
        if exited { stopping = false; exited = false; startThread() }
        if next == 0 && !finder.tree { splitChain = hasRepeats(limit: limit) }
        self.limit = limit
        safeEnd = fixedLimit ? limit : max(0, limit - 272)
        active = true
        condition.broadcast(); condition.unlock()
    }

    func pause() {
        condition.lock(); active = false
        condition.broadcast()
        while working { condition.wait() }
        condition.unlock()
    }

    func compact(by drop: Int) {
        condition.lock()
        next -= drop; limit -= drop; safeEnd -= drop; requested -= drop
        condition.unlock()
    }

    func stopAndWait() {
        condition.lock(); stopping = true; active = false
        condition.broadcast()
        while !exited { condition.wait() }
        condition.unlock()
        thread = nil
    }

    @inline(__always) func matches(at position: Int, into result: UnsafeMutablePointer<LZMAMatch>) -> Int {
        acquire(through: position + 1)
        let starts = offsets[readSlot]
        let start = Int(starts[readIndex] & ~Self.runFlag), end = starts[readIndex + 1]
        let count: Int
        if end & Self.runFlag != 0 {
            result[0] = LZMAMatch(length: finder.niceLen, distance: 1)
            count = 1
        } else {
            count = Int(end) - start
            if count > 0 { result.update(from: buffers[readSlot] + start, count: count) }
        }
        readIndex += 1
        if readIndex == readCount { recycle() }
        return count
    }

    @inline(__always) func chainHeads(at position: Int) -> LZMAMatchFinder.Heads {
        acquire(through: position + 1)
        let heads = offsets[readSlot]
        let short = Self.blockSize + readIndex * 2
        let result = (heads[short], heads[short + 1], heads[readIndex])
        readIndex += 1
        if readIndex == readCount { recycle() }
        return result
    }

    func skip(from position: Int, to target: Int, limit: Int, finder: inout LZMAMatchFinder) {
        var position = position
        while position < target {
            acquire(through: target)
            let count = min(target - position, readCount - readIndex)
            if splitChain {
                let links = max(0, min(count, limit - position - 3))
                finder.skipChain(UnsafePointer(offsets[readSlot] + readIndex), count: links)
                for _ in links..<count { finder.advance(.links) }
            }
            readIndex += count; position += count
            if readIndex == readCount { recycle() }
        }
    }

    @inline(__always) private func acquire(through target: Int) {
        if readCount > 0 { return }
        condition.lock()
        requested = max(requested, target)
        condition.broadcast()
        while !ready[readSlot] { condition.wait() }
        readCount = counts[readSlot]
        condition.unlock()
    }

    private func recycle() {
        condition.lock(); ready[readSlot] = false
        readSlot = (readSlot + 1) % Self.slots; readIndex = 0; readCount = 0
        condition.broadcast(); condition.unlock()
    }

    private func run() {
        // hot loopの状態はThreadのstackへ置き、class propertyの排他アクセスを位置ごとに行わない。
        var finder = self.finder
        let pairBuffer = self.pairBuffer
        Self.workers.withLock { $0.starts += 1; $0.live += 1 }
        activity?(true)
        condition.lock()
        while !stopping {
            let bound = max(safeEnd, requested)
            guard active && !ready[writeSlot] && next < bound else {
                condition.wait(); continue
            }
            let slot = writeSlot, start = next, end = min(bound, start + Self.blockSize)
            let availableEnd = limit
            working = true
            condition.unlock()
            let starts = offsets[slot]
            if splitChain {
                for index in 0..<(end - start) {
                    let available = availableEnd - start - index
                    let heads = available >= 4 ? finder.updateHeads(UnsafePointer(window + start + index), available: available) : (0, 0, 0)
                    starts[index] = heads.2
                    starts[Self.blockSize + index * 2] = heads.0
                    starts[Self.blockSize + index * 2 + 1] = heads.1
                    finder.advance(.heads)
                }
            } else {
                let output = buffers[slot]
                var used = 0
                starts[0] = 0
                var position = start
                while position < end {
                    if position + 1 < end, let (a, b) = finder.treeMatchesPair(UnsafePointer(window + position),
                            available: availableEnd - position, into: output + used, second: pairBuffer, record: true,
                            extendMatches: false, recordShortMatches: false) {
                        used += a
                        starts[position - start + 1] = UInt32(used)
                        if b > 0 { (output + used).update(from: pairBuffer, count: b) }
                        used += b
                        starts[position - start + 2] = UInt32(used)
                        position += 2
                        continue
                    }
                    if finder.tree, end - position >= 8, window[position] == window[position + 1] {
                        let steps = finder.advanceRun(UnsafePointer(window + position), available: availableEnd - position, count: end - position)
                        if steps > 0 {
                            (starts + (position - start + 1)).update(repeating: Self.runFlag | UInt32(used), count: steps)
                            position += steps
                            continue
                        }
                    }
                    used += finder.matches(UnsafePointer(window + position), available: availableEnd - position,
                        into: output + used, extendMatches: false, recordShortMatches: !finder.tree)
                    starts[position - start + 1] = UInt32(used)
                    position += 1
                }
            }
            didFindBlock?()
            condition.lock()
            next = end; counts[slot] = end - start; ready[slot] = true
            writeSlot = (slot + 1) % Self.slots
            working = false
            condition.broadcast()
        }
        self.finder = finder
        condition.unlock()
        activity?(false)
        Self.workers.withLock { $0.live -= 1 }
        condition.lock(); exited = true; condition.broadcast(); condition.unlock()
    }
}
