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
    private var observer: NSObjectProtocol?

    /// Called if the output device changes underneath us (headphones unplugged, say).
    var onInterruption: (() -> Void)?

    var isRunning: Bool { !players.isEmpty }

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
    func start(_ tracks: [MixTrack], from position: TimeInterval, atHostTime hostTime: UInt64) throws {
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

        engine.prepare()
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
        let when = AVAudioTime(hostTime: hostTime)
        for (player, file, track) in pending {
            if Mixing.schedule(file, for: track, on: player, from: position) {
                player.play(at: when)
            }
        }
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
        engine.stop()
    }
}
