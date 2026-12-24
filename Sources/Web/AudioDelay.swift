import Foundation

/// The delay line of a DelayNode. Writing and reading are separate so that a
/// delay on a cycle can play before its input for the same block is known.
struct AudioDelay: AudioEffect {
    /// One ring per channel, in whole blocks.
    private var channels: [[Float]] = [[]]
    private let capacity: Int
    /// Where the next block goes.
    private var cursor = 0
    /// Frames until the last audible input has left the ring.
    private var remaining = 0

    init(maximum seconds: Double, sampleRate: Double) {
        let quantum = AudioGraph.quantum
        // Room for the longest delay behind a block and for interpolation.
        let longest = max(Int((seconds * sampleRate).rounded(.up)), quantum) + quantum + 1
        capacity = (longest + quantum - 1) / quantum * quantum
    }

    var isRinging: Bool { remaining > 0 }

    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        process(input, delay: block.params[0], sampleRate: block.sampleRate)
    }

    mutating func process(_ input: AudioBus, delay: AudioGraph.Signal, sampleRate: Double) -> AudioBus {
        let start = cursor
        write(input)
        return read(from: start, delay: delay, sampleRate: sampleRate)
    }

    mutating func write(_ input: AudioBus) {
        let quantum = AudioGraph.quantum
        defer { cursor = (cursor + quantum) % capacity }
        guard !input.isSilent else {
            guard remaining > 0 else { return }
            remaining = max(remaining - quantum, 0)
            for channel in channels.indices {
                for index in cursor..<cursor + quantum { channels[channel][index] = 0 }
            }
            return
        }
        if channels[0].isEmpty {
            channels = Array(repeating: [Float](repeating: 0, count: capacity), count: input.channelCount)
        } else if input.channelCount != channels.count {
            remix(to: input.channelCount)
        }
        remaining = capacity
        for channel in channels.indices {
            for offset in 0..<quantum {
                let sample = input[channel, offset]
                // A decaying feedback loop must reach zero instead of lingering
                // in values too small to be represented in full precision.
                channels[channel][cursor + offset] = sample.isSubnormal ? 0 : sample
            }
        }
    }

    /// Samples already in the line adopt the channel layout that now prevails.
    private mutating func remix(to count: Int) {
        let quantum = AudioGraph.quantum
        var remixed = Array(repeating: [Float](repeating: 0, count: capacity), count: count)
        for start in stride(from: 0, to: capacity, by: quantum) {
            var block = AudioBus(channelCount: channels.count)
            block.samples = channels.flatMap { $0[start..<start + quantum] }
            let mixed = block.mixed(to: count)
            for channel in remixed.indices {
                remixed[channel].replaceSubrange(start..<start + quantum, with: mixed.channel(channel))
            }
        }
        channels = remixed
    }

    /// Read a block that is about to be written. On a cycle the delay cannot be
    /// shorter than one block.
    func read(delay: AudioGraph.Signal, sampleRate: Double, isOnCycle: Bool) -> AudioBus {
        read(
            from: cursor,
            delay: delay,
            sampleRate: sampleRate,
            minimum: isOnCycle ? Double(AudioGraph.quantum) : 0
        )
    }

    private func read(
        from start: Int,
        delay: AudioGraph.Signal,
        sampleRate: Double,
        minimum: Double = 0
    ) -> AudioBus {
        guard isRinging else { return .silence }
        var output = AudioBus(channelCount: channels.count)
        func position(_ offset: Int) -> Double {
            let frames = Double(delay[offset]) * sampleRate
            // A single-precision time misses a whole frame by a rounding error.
            let nearest = frames.rounded()
            let isWhole = abs(frames - nearest) <= Double(Float(frames).ulp)
            return max(isWhole ? nearest : frames, minimum)
        }
        var distance = position(0)
        for offset in 0..<AudioGraph.quantum {
            if !delay.isConstant { distance = position(offset) }
            let place = Double(start + offset + capacity) - distance
            let index = Int(place)
            let fraction = Float(place - Double(index))
            for channel in channels.indices {
                let lower = channels[channel][index % capacity]
                guard fraction > 0 else {
                    output[channel, offset] = lower
                    continue
                }
                output[channel, offset] =
                    lower + (channels[channel][(index + 1) % capacity] - lower) * fraction
            }
        }
        return output
    }
}
