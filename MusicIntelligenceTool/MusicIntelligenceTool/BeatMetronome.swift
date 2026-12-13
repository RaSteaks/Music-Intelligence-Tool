import AVFoundation
import Foundation

@MainActor
final class BeatMetronome {
    private struct Click {
        let player: AVAudioPlayer
        let accent: Bool
        var availableAt: TimeInterval = 0
    }

    private var clicks: [Click] = []
    private var nextBeat: Int?

    func reset() {
        for index in clicks.indices {
            clicks[index].player.stop()
            clicks[index].availableAt = 0
        }
        nextBeat = nil
    }

    func update(player: AVAudioPlayer, grid: BeatTimeline, until end: Double) throws {
        let beats = grid.beats
        let position = player.currentTime
        guard player.isPlaying, position < end, !beats.isEmpty else { reset(); return }
        // Shortening a loop can leave a click queued beyond its new exit.
        if let nextBeat, nextBeat > 0, beats[nextBeat - 1] >= end { reset() }

        // Allow one late display frame on start. Never replay a backlog after a stall.
        let earliest = position - 0.025
        var index = nextBeat ?? beats.partitionIndex { $0 >= earliest }
        let deviceTime = player.deviceCurrentTime
        // The hidden-window clock ticks every 100 ms. Schedule ahead on the audio
        // device clock so that the UI refresh rate doesn't set the click timing.
        while index < beats.count, beats[index] < min(end, position + 0.2) {
            let beat = beats[index]
            if beat >= earliest {
                try schedule(accent: grid.isDownbeat(beat), at: deviceTime + (beat - position), clock: player)
            }
            index += 1
        }
        nextBeat = index
    }

    private func schedule(accent: Bool, at time: TimeInterval, clock: AVAudioPlayer) throws {
        // A player scheduled for a future beat must stay reserved even before it starts.
        let now = clock.deviceCurrentTime
        let index = clicks.firstIndex { $0.accent == accent && $0.availableAt <= now } ?? clicks.count
        if index == clicks.count {
            let player = try AVAudioPlayer(data: Self.tone(accent: accent))
            clicks.append(Click(player: player, accent: accent))
        }
        let sound = clicks[index].player
        sound.currentTime = 0
        let start = clock.deviceCurrentTime
        let played = time > start ? sound.play(atTime: time) : sound.play()
        guard played else { throw StudioError.message("无法播放节拍器，请检查音频输出。") }
        clicks[index].availableAt = max(start, time) + sound.duration
    }

    private static func tone(accent: Bool) -> Data {
        // 40 ms of mono PCM16 with a soft attack and a tail that reaches zero.
        let rate = 24_000
        let count = rate / 25
        let frequency = accent ? 1_440.0 : 960.0
        let amplitude = accent ? 14_000.0 : 10_000.0
        var data = Data("RIFF".utf8)
        func integer<T: FixedWidthInteger>(_ number: T) {
            var value = number.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        integer(UInt32(36 + count * 2))
        data.append(Data("WAVEfmt ".utf8))
        integer(UInt32(16)); integer(UInt16(1)); integer(UInt16(1))
        integer(UInt32(rate)); integer(UInt32(rate * 2))
        integer(UInt16(2)); integer(UInt16(16))
        data.append(Data("data".utf8))
        integer(UInt32(count * 2))
        for index in 0..<count {
            let t = Double(index) / Double(rate)
            let fade = 1 - Double(index) / Double(count - 1)
            let envelope = min(1, t * 1_000) * fade * fade * fade
            integer(Int16(sin(2 * .pi * frequency * t) * amplitude * envelope))
        }
        return data
    }
}
