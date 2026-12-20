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
    /// Queues the part of a clip that lies at or after `position` on the
    /// timeline. Returns false if the clip has already ended by then.
    static func schedule(_ file: AVAudioFile, for track: MixTrack, on player: AVAudioPlayerNode,
                         from position: TimeInterval) -> Bool {
        let rate = file.processingFormat.sampleRate
        let first = max(0, AVAudioFramePosition((track.start * rate).rounded()))
        let last = min(file.length, AVAudioFramePosition(((track.start + track.length) * rate).rounded()))
        let startFrame = first + max(0, AVAudioFramePosition(((position - track.offset) * rate).rounded()))
        guard startFrame < last else { return false }

        // A clip that begins later than `position` waits on the player's own clock.
        let delay = max(0, track.offset - position)
        let when = delay > 0 ? AVAudioTime(sampleTime: AVAudioFramePosition((delay * rate).rounded()), atRate: rate) : nil
        player.scheduleSegment(file, startingFrame: startFrame,
                               frameCount: AVAudioFrameCount(last - startFrame), at: when)
        return true
    }

    /// Queues a clip for looped playback: from `position` to the end of the
    /// loop once, then the whole loop `passes` times over. Each piece is
    /// given its own time on the player's clock, so the gaps between them
    /// are silence and every pass begins on the same sample.
    static func scheduleLoop(_ file: AVAudioFile, for track: MixTrack, on player: AVAudioPlayerNode,
                             from position: TimeInterval, loop: ClosedRange<TimeInterval>, passes: Int) -> Bool {
        let rate = file.processingFormat.sampleRate
        let length = loop.upperBound - loop.lowerBound
        let firstPass = loop.upperBound - position
        var queued = false
        for pass in 0...passes {
            // The stretch of the timeline this pass plays, and when it begins on the player's clock.
            let from = pass == 0 ? position : loop.lowerBound
            let begins = pass == 0 ? 0 : firstPass + Double(pass - 1) * length
            let start = max(from, track.offset)
            let end = min(loop.upperBound, track.offset + track.length)
            guard end - start > 0 else { continue }
            let first = max(0, AVAudioFramePosition(((track.start + start - track.offset) * rate).rounded()))
            let last = min(file.length, AVAudioFramePosition(((track.start + end - track.offset) * rate).rounded()))
            guard last > first else { continue }
            let when = AVAudioTime(sampleTime: AVAudioFramePosition(((begins + start - from) * rate).rounded()), atRate: rate)
            player.scheduleSegment(file, startingFrame: first, frameCount: AVAudioFrameCount(last - first), at: when)
            queued = true
        }
        return queued
    }

    /// Renders every track into one stereo 24-bit WAV, faster than real time.
    /// Returns the mix's peak level, where anything above 1 has clipped.
    static func export(_ tracks: [MixTrack], to url: URL) throws -> Float {
        let files = try tracks.map { try AVAudioFile(forReading: $0.url) }
        let rate = files.map(\.processingFormat.sampleRate).max() ?? 48000
        let end = tracks.map { $0.offset + $0.length }.max() ?? 0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        var players: [AVAudioPlayerNode] = []
        for (track, file) in zip(tracks, files) {
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
            player.volume = track.volume
            players.append(player)
        }
        try engine.start()
        for ((track, file), player) in zip(zip(tracks, files), players) {
            if schedule(file, for: track, on: player, from: 0) { player.play() }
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
    private var players: [UUID: AVAudioPlayerNode] = [:]
    private var clickNode: AVAudioSourceNode?
    private var running = false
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
        var pending: [(AVAudioPlayerNode, AVAudioFile, MixTrack)] = []
        for track in tracks {
            let file = try AVAudioFile(forReading: track.url)
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
            player.volume = track.volume
            players[track.id] = player
            pending.append((player, file, track))
        }
        if let click { addClick(click, startingAt: hostTime) }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
        running = true
        let when = AVAudioTime(hostTime: hostTime)
        for (player, file, track) in pending {
            let queued: Bool
            if let loop {
                // Enough passes to play for an hour; then playback simply ends.
                let passes = min(4000, Int((3600 / (loop.upperBound - loop.lowerBound)).rounded(.up)))
                queued = Mixing.scheduleLoop(file, for: track, on: player, from: position, loop: loop, passes: passes)
            } else {
                queued = Mixing.schedule(file, for: track, on: player, from: position)
            }
            if queued { player.play(at: when) }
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

    func setVolume(_ volume: Float, for id: UUID) {
        players[id]?.volume = volume
    }

    func stop() {
        for player in players.values {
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
