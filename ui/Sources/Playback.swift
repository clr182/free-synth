import AVFoundation

/// What the mixer needs to know about a clip.
struct MixTrack: Sendable {
    let id: UUID
    let url: URL
    /// Where the clip starts on the timeline.
    let offset: TimeInterval
    /// The part of the file the clip plays: where it starts, and how long it is.
    let start: TimeInterval
    let length: TimeInterval
    let volume: Float
    /// Left to right, -1 to 1.
    var pan: Float = 0
    /// Seconds over which the clip fades in at its start and out at its end.
    var fadeIn: TimeInterval = 0
    var fadeOut: TimeInterval = 0
}

/// How loud the mix and each clip have been since they were last asked.
/// Written from the audio threads and read from the main one.
final class MeterStore: @unchecked Sendable {
    private let lock = NSLock()
    private var master: (left: Float, right: Float) = (0, 0)
    private var clips: [UUID: Float] = [:]

    func note(master left: Float, _ right: Float) {
        lock.lock()
        master = (max(master.left, left), max(master.right, right))
        lock.unlock()
    }

    func note(clip id: UUID, _ peak: Float) {
        lock.lock()
        clips[id] = max(clips[id] ?? 0, peak)
        lock.unlock()
    }

    /// The loudest moments since the last call, which starts the count again.
    func take() -> (master: (left: Float, right: Float), clips: [UUID: Float]) {
        lock.lock()
        defer {
            master = (0, 0)
            clips = [:]
            lock.unlock()
        }
        return (master, clips)
    }

    /// The loudest sample in each channel of a buffer; a mono buffer counts for both sides.
    static func peaks(of buffer: AVAudioPCMBuffer) -> (left: Float, right: Float) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return (0, 0) }
        func peak(_ channel: Int) -> Float {
            var peak: Float = 0
            for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channels[channel][frame])) }
            return peak
        }
        let left = peak(0)
        return (left, buffer.format.channelCount > 1 ? peak(1) : left)
    }
}

/// Where the playhead is, given how long the transport has been running.
enum Transport {
    /// With a loop, the timeline runs to the loop's end and then keeps
    /// jumping back to its start. `elapsed` may be negative, before the start.
    static func position(origin: TimeInterval, elapsed: TimeInterval, loop: ClosedRange<TimeInterval>?) -> TimeInterval {
        guard let loop, loop.upperBound - loop.lowerBound > 0 else { return origin + elapsed }
        let firstPass = loop.upperBound - origin
        if elapsed < firstPass { return origin + elapsed }
        return loop.lowerBound + (elapsed - firstPass).truncatingRemainder(dividingBy: loop.upperBound - loop.lowerBound)
    }
}

/// The metronome. Its click is worked out sample by sample from the
/// timeline position, so nothing needs scheduling and it can't drift.
struct Click: Sendable {
    var tempo: Double
    /// The place on the timeline that is heard when the transport starts.
    var origin: TimeInterval
    /// When it sounds, in seconds from the transport's start. A count-in
    /// begins before zero; a click for the count-in alone ends at zero.
    var from: TimeInterval
    var until: TimeInterval
    var loop: ClosedRange<TimeInterval>?
    var volume: Float

    static let length = 0.03

    /// The click's level at a moment `elapsed` seconds from the transport's
    /// start. Beats are counted from the start of the timeline, in 4/4, and
    /// the first beat of each bar is higher and louder.
    func sample(at elapsed: TimeInterval) -> Float {
        guard elapsed >= from, elapsed < until, tempo > 0 else { return 0 }
        let beat = 60 / tempo
        let position = Transport.position(origin: origin, elapsed: elapsed, loop: loop)
        let count = (position / beat + 1e-9).rounded(.down)
        let since = position - count * beat
        guard since >= 0, since < Click.length else { return 0 }
        let downbeat = Int(count) % 4 == 0
        let fade = Float(1 - since / Click.length)
        return volume * (downbeat ? 1 : 0.6) * fade * fade * Float(sin(2 * Double.pi * (downbeat ? 1760 : 1175) * since))
    }
}

enum Mixing {
    /// How much of a clip's level gets through at a moment `time` seconds
    /// into it. The fades follow a quarter of a sine wave, so that one clip
    /// fading out as another fades in keeps a steady level between them.
    static func fade(_ track: MixTrack, at time: TimeInterval) -> Float {
        var gain = 1.0
        // Fades that would overlap are shortened to meet in the middle.
        let scale = track.fadeIn + track.fadeOut > track.length ? track.length / (track.fadeIn + track.fadeOut) : 1
        let fadeIn = track.fadeIn * scale
        let fadeOut = track.fadeOut * scale
        if fadeIn > 0, time < fadeIn { gain *= sin(Double.pi / 2 * max(0, time) / fadeIn) }
        if fadeOut > 0, time > track.length - fadeOut { gain *= sin(Double.pi / 2 * max(0, track.length - time) / fadeOut) }
        return Float(gain)
    }

    /// Queues the stretch of a clip between two places on the timeline, to
    /// begin `clock` seconds into the players' own time. The middle of the
    /// clip plays from its file on `player`. The parts under a fade are read
    /// into memory, shaped, and played on `fades`, a second player kept for
    /// them: a player that has to go from memory to a file part-way through
    /// isn't always ready in time, and drops out for a moment. Every part
    /// has its own start time, to the sample.
    ///
    /// - Parameter reader: a second handle on the same file, for reading the
    ///   faded parts. The player reads `file` on its own thread, so the two
    ///   must not share one.
    @discardableResult
    static func queue(_ file: AVAudioFile, for track: MixTrack, from start: TimeInterval, to end: TimeInterval,
                      on player: AVAudioPlayerNode, fades: AVAudioPlayerNode?, at clock: TimeInterval,
                      reader: AVAudioFile?, cache: inout [AVAudioFramePosition: AVAudioPCMBuffer]) -> Bool {
        let rate = file.processingFormat.sampleRate
        func frame(_ time: TimeInterval) -> AVAudioFramePosition {
            min(file.length, max(0, AVAudioFramePosition(((track.start + time) * rate).rounded())))
        }
        let from = max(0, start - track.offset)
        let to = min(track.length, end - track.offset)
        guard to > from else { return false }
        let scale = track.fadeIn + track.fadeOut > track.length ? track.length / (track.fadeIn + track.fadeOut) : 1
        // The clip in three parts: fading in, plain, and fading out.
        let edges = [0, track.fadeIn * scale, track.length - track.fadeOut * scale, track.length]
        let begins = AVAudioFramePosition((clock * rate).rounded())
        let origin = frame(from)
        var queued = false
        for part in 0..<3 {
            let first = frame(max(from, edges[part]))
            let last = frame(min(to, edges[part + 1]))
            guard last > first else { continue }
            let count = AVAudioFrameCount(last - first)
            let when = AVAudioTime(sampleTime: begins + first - origin, atRate: rate)
            if part == 1 {
                player.scheduleSegment(file, startingFrame: first, frameCount: count, at: when)
            } else if let reader, let fades {
                // A faded part. The same stretch comes round again on every pass of a loop, so keep it.
                var buffer = cache[first]
                if buffer == nil || buffer?.frameLength != count {
                    guard let fresh = read(reader, from: first, count: count),
                          let channels = fresh.floatChannelData else { continue }
                    let base = frame(0)
                    for index in 0..<Int(fresh.frameLength) {
                        let gain = fade(track, at: Double(first - base + AVAudioFramePosition(index)) / rate)
                        for channel in 0..<Int(file.processingFormat.channelCount) { channels[channel][index] *= gain }
                    }
                    cache[first] = fresh
                    buffer = fresh
                }
                if let buffer { fades.scheduleBuffer(buffer, at: when) }
            } else {
                player.scheduleSegment(file, startingFrame: first, frameCount: count, at: when)
            }
            queued = true
        }
        return queued
    }

    /// Reads a stretch of a file into memory, whole. One read can come back
    /// short, so it carries on until it has every frame asked for.
    private static func read(_ file: AVAudioFile, from first: AVAudioFramePosition, count: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        let format = file.processingFormat
        guard let whole = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: min(count, 32768)),
              let into = whole.floatChannelData else { return nil }
        file.framePosition = first
        var filled: AVAudioFrameCount = 0
        while filled < count {
            guard (try? file.read(into: chunk, frameCount: min(chunk.frameCapacity, count - filled))) != nil,
                  chunk.frameLength > 0, let from = chunk.floatChannelData else { break }
            for channel in 0..<Int(format.channelCount) {
                memcpy(into[channel] + Int(filled), from[channel], Int(chunk.frameLength) * MemoryLayout<Float>.size)
            }
            filled += chunk.frameLength
        }
        guard filled == count else { return nil }
        whole.frameLength = count
        return whole
    }

    /// A second handle on a clip's file, if the clip has fades to read.
    private static func reader(for file: AVAudioFile, _ track: MixTrack) -> AVAudioFile? {
        track.fadeIn > 0 || track.fadeOut > 0 ? try? AVAudioFile(forReading: file.url) : nil
    }

    /// Queues the part of a clip that lies at or after `position` on the
    /// timeline. Returns false if the clip has already ended by then.
    static func schedule(_ file: AVAudioFile, for track: MixTrack, on player: AVAudioPlayerNode,
                         fades: AVAudioPlayerNode? = nil, from position: TimeInterval) -> Bool {
        var cache: [AVAudioFramePosition: AVAudioPCMBuffer] = [:]
        // A clip that begins later than `position` waits on the player's own clock.
        return queue(file, for: track, from: max(position, track.offset), to: track.offset + track.length,
                     on: player, fades: fades, at: max(0, track.offset - position),
                     reader: fades == nil ? nil : reader(for: file, track), cache: &cache)
    }

    /// Queues a clip for looped playback: from `position` to the end of the
    /// loop once, then the whole loop `passes` times over. Each piece is
    /// given its own time on the player's clock, so the gaps between them
    /// are silence and every pass begins on the same sample.
    static func scheduleLoop(_ file: AVAudioFile, for track: MixTrack, on player: AVAudioPlayerNode,
                             fades: AVAudioPlayerNode? = nil, from position: TimeInterval,
                             loop: ClosedRange<TimeInterval>, passes: Int) -> Bool {
        let length = loop.upperBound - loop.lowerBound
        let firstPass = loop.upperBound - position
        var cache: [AVAudioFramePosition: AVAudioPCMBuffer] = [:]
        let reader = fades == nil ? nil : reader(for: file, track)
        var queued = false
        for pass in 0...passes {
            // The stretch of the timeline this pass plays, and when it begins on the player's clock.
            let from = pass == 0 ? position : loop.lowerBound
            let begins = pass == 0 ? 0 : firstPass + Double(pass - 1) * length
            let start = max(from, track.offset)
            let end = min(loop.upperBound, track.offset + track.length)
            guard end - start > 0 else { continue }
            if queue(file, for: track, from: start, to: end, on: player, fades: fades, at: begins + start - from,
                     reader: reader, cache: &cache) {
                queued = true
            }
        }
        return queued
    }

    /// Renders every track into one stereo 24-bit WAV, faster than real time.
    /// Returns the mix's peak level, where anything above 1 has clipped.
    static func export(_ tracks: [MixTrack], to url: URL, master: Float = 1) throws -> Float {
        let files = try tracks.map { try AVAudioFile(forReading: $0.url) }
        let rate = files.map(\.processingFormat.sampleRate).max() ?? 48000
        let end = tracks.map { $0.offset + $0.length }.max() ?? 0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        // Each clip has a player for its file, and a second for its faded ends.
        var players: [(file: AVAudioPlayerNode, fades: AVAudioPlayerNode)] = []
        for (track, file) in zip(tracks, files) {
            let pair = (file: AVAudioPlayerNode(), fades: AVAudioPlayerNode())
            for player in [pair.file, pair.fades] {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
                player.volume = track.volume
                player.pan = track.pan
            }
            players.append(pair)
        }
        engine.mainMixerNode.outputVolume = master
        try engine.start()
        for ((track, file), pair) in zip(zip(tracks, files), players) {
            if schedule(file, for: track, on: pair.file, fades: pair.fades, from: 0) {
                pair.file.play()
                pair.fades.play()
            }
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let output = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat,
                                            frameCapacity: engine.manualRenderingMaximumFrameCount) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let total = AVAudioFramePosition((end * rate).rounded(.up))
        var peak: Float = 0
        while engine.manualRenderingSampleTime < total {
            let count = AVAudioFrameCount(min(Int64(buffer.frameCapacity), total - engine.manualRenderingSampleTime))
            guard try engine.renderOffline(count, to: buffer) == .success else {
                throw CocoaError(.fileWriteUnknown)
            }
            if let channels = buffer.floatChannelData {
                for channel in 0..<Int(format.channelCount) {
                    for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channels[channel][frame])) }
                }
            }
            try output.write(from: buffer)
        }
        engine.stop()
        return peak
    }
}

/// Plays the session's tracks together through the Mac's current output.
@MainActor
final class Playback {
    private let engine = AVAudioEngine()
    /// For each clip, the player for its file and the one for its faded ends.
    private var players: [UUID: [AVAudioPlayerNode]] = [:]
    private var clickNode: AVAudioSourceNode?
    private var running = false
    private var metered = false

    /// How loud the mix and each clip are, for the meters.
    let meters = MeterStore()

    /// The level of everything together. 1 is unchanged.
    var masterVolume: Float = 1 {
        didSet { engine.mainMixerNode.outputVolume = masterVolume }
    }
    private var observer: NSObjectProtocol?

    /// Called if the output device changes underneath us (headphones unplugged, say).
    var onInterruption: (() -> Void)?

    var isRunning: Bool { running }

    /// Seconds between handing audio to the output device and hearing it.
    var outputLatency: TimeInterval { engine.outputNode.presentationLatency }

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                self.onInterruption?()
            }
        }
    }

    /// Starts every track from `position` on the timeline, all at the same
    /// host time so they stay in step with each other and with a recording.
    /// With a loop, playback keeps returning to the loop's start. With a
    /// click, the metronome sounds too; there may be no tracks at all.
    func start(_ tracks: [MixTrack], from position: TimeInterval, atHostTime hostTime: UInt64,
               loop: ClosedRange<TimeInterval>? = nil, click: Click? = nil) throws {
        stop()
        var pending: [(file: AVAudioPlayerNode, fades: AVAudioPlayerNode, AVAudioFile, MixTrack)] = []
        for track in tracks {
            let file = try AVAudioFile(forReading: track.url)
            let pair = [AVAudioPlayerNode(), AVAudioPlayerNode()]
            // Listen in on each clip, and on the mix, for the meters.
            let id = track.id
            let meters = meters
            for player in pair {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
                player.volume = track.volume
                player.pan = track.pan
                player.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                    let peak = MeterStore.peaks(of: buffer)
                    meters.note(clip: id, max(peak.left, peak.right))
                }
            }
            players[track.id] = pair
            pending.append((pair[0], pair[1], file, track))
        }
        if let click { addClick(click, startingAt: hostTime) }
        engine.mainMixerNode.outputVolume = masterVolume
        let meters = meters
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            let peak = MeterStore.peaks(of: buffer)
            meters.note(master: peak.left, peak.right)
        }
        metered = true

        engine.prepare()
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
        running = true
        let when = AVAudioTime(hostTime: hostTime)
        for (player, fades, file, track) in pending {
            let queued: Bool
            if let loop {
                // Enough passes to play for an hour; then playback simply ends.
                let passes = min(4000, Int((3600 / (loop.upperBound - loop.lowerBound)).rounded(.up)))
                queued = Mixing.scheduleLoop(file, for: track, on: player, fades: fades, from: position,
                                             loop: loop, passes: passes)
            } else {
                queued = Mixing.schedule(file, for: track, on: player, fades: fades, from: position)
            }
            if queued {
                player.play(at: when)
                fades.play(at: when)
            }
        }
    }

    /// Adds the metronome: a source that asks `click` for each sample, by
    /// the time on the Mac's clock at which that sample will be played.
    private func addClick(_ click: Click, startingAt hostTime: UInt64) {
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard rate > 0, let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let secondsPerTick = Double(timebase.numer) / Double(timebase.denom) / 1e9
        let node = AVAudioSourceNode(format: format) { silence, timestamp, frames, buffers -> OSStatus in
            let list = UnsafeMutableAudioBufferListPointer(buffers)
            guard let out = list.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            guard timestamp.pointee.mFlags.contains(.hostTimeValid) else {
                for frame in 0..<Int(frames) { out[frame] = 0 }
                silence.pointee = true
                return noErr
            }
            let now = timestamp.pointee.mHostTime
            let elapsed = now >= hostTime ? Double(now - hostTime) * secondsPerTick
                                          : -Double(hostTime - now) * secondsPerTick
            for frame in 0..<Int(frames) {
                out[frame] = click.sample(at: elapsed + Double(frame) / rate)
            }
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        clickNode = node
    }

    func setVolume(_ volume: Float, pan: Float, for id: UUID) {
        for player in players[id] ?? [] {
            player.volume = volume
            player.pan = pan
        }
    }

    func stop() {
        if metered {
            engine.mainMixerNode.removeTap(onBus: 0)
            metered = false
        }
        for player in players.values.joined() {
            player.removeTap(onBus: 0)
            player.stop()
            engine.detach(player)
        }
        players.removeAll()
        if let clickNode {
            engine.detach(clickNode)
            self.clickNode = nil
        }
        running = false
        engine.stop()
    }
}
