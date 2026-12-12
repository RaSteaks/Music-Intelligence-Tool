import AVFoundation
import Foundation
import Testing
@testable import MusicIntelligenceTool

@MainActor
struct AudioDropTests {
    @Test func waveformPreservesStereoPeaksAcrossReadBoundaries() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: file) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 72_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData)
        for channel in 0..<2 { samples[channel].update(repeating: 0, count: 72_000) }
        // Three frames per bin. The first read ends between two peaks in the same bin.
        samples[0][16_383] = -0.75
        samples[1][16_384] = 0.25
        samples[1][16_386] = -0.5
        samples[0][71_999] = 1
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        try AVAudioFile(forWriting: file, settings: settings).write(from: buffer)

        let peaks = try await Studio.waveform(file)
        try #require(peaks.count == 24_000)
        #expect(peaks[5_461] == 0.75 && peaks[5_462] == 0.5 && peaks.last == 1)
        #expect(peaks.filter { $0 != 0 }.count == 3)
    }

    @Test func emotionWindowsRetainModelEvidenceAndLegacyCorrections() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var record = SongRecord(url: fixture.first, duration: 48)
        let old = Mark(kind: "emotion", start: 0, end: 16, source: "Music2Emo",
                       fields: ["label": ReviewedText(suggested: "advertising、calm", confirmed: "", hint: "再听段尾")],
                       metrics: ["valence": 5.2, "arousal": 3.1])
        record.marks.append(old)
        try record.save(in: fixture.library)
        let studio = Studio(root: fixture.library)
        try studio.open(fixture.first)
        let upgraded = try #require(studio.song?.marks.first { $0.id == old.id })
        #expect(upgraded.label == "" && upgraded.fields["label"]?.hint == "再听段尾")
        #expect(upgraded.fields["label"]?.suggested == "平静")
        #expect(upgraded.fields["mood"]?.value?.contains("较舒缓") == true)
        #expect(upgraded.fields["content"]?.value?.contains("advertising、calm") == true)
        #expect(upgraded.modelTags == ["advertising", "calm"])
        let reopened = Studio(root: fixture.library)
        try reopened.open(fixture.first)
        #expect(reopened.song?.revision == studio.song?.revision)

        let fresh = Mark(kind: "emotion", start: 16, end: 24, source: "Music2Emo",
                         fields: ["label": ReviewedText(suggested: "advertising、background、dream、happy、hopeful、uplifting")],
                         metrics: ["valence": 6.7, "arousal": 5.8])
        var themeOnly = fresh
        themeOnly.id = UUID().uuidString
        themeOnly.start = 24; themeOnly.end = 32
        themeOnly.fields["label"] = ReviewedText(suggested: "christmas")
        record.apply(JobResult(marks: [fresh, themeOnly]), job: .emotion, range: 16..<32)
        let windows = record.marks.filter { $0.kind == "emotion" && $0.start >= 16 }
        #expect(windows.map(\.label) == ["梦幻、欢快、充满希望", "偏明朗 · 激动程度适中"])
        #expect(windows.first?.fields["content"]?.value?.contains("昂扬") == true)
    }

    @Test func importSwitchAndReopenPreserveEdits() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let studio = Studio(root: fixture.library)
        #expect(studio.openDroppedAudio([fixture.first]))
        try await waitForWaveform(studio)
        #expect(studio.song?.path == fixture.first.standardizedFileURL.resolvingSymlinksInPath().path)
        #expect(studio.song?.duration ?? 0 > 0)
        await studio.edit { $0.marks[0].fields["label"] = ReviewedText(confirmed: "手工段落") }

        let reopened = Studio(root: fixture.library)
        #expect(reopened.openDroppedAudio([fixture.first]))
        try await waitForWaveform(reopened)
        #expect(reopened.row?.label == "手工段落")
        #expect(reopened.song?.revision == studio.song?.revision)
        let firstID = studio.song?.trackID
        studio.seek(3)
        studio.seek(8)
        studio.togglePlayback()
        #expect(studio.playing)
        #expect(abs(studio.position - 8) < 0.5)
        studio.seek(14)
        #expect(abs(studio.position - 14) < 0.5)
        studio.togglePlayback()
        studio.selection = 2...5
        studio.zoom = 3

        #expect(studio.openDroppedAudio([fixture.second]))
        try await waitForWaveform(studio)
        #expect(studio.song?.trackID != firstID)
        #expect(studio.song?.path == fixture.second.standardizedFileURL.resolvingSymlinksInPath().path)
        #expect(studio.cursor == 0)
        #expect(studio.selection == nil)
        #expect(studio.zoom == 1)
        #expect(!studio.playing)
    }

    @Test func invalidImportsAndBusyStatePreserveCurrentSong() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let studio = Studio(root: fixture.library)
        #expect(studio.openDroppedAudio([fixture.first]))
        try await waitForWaveform(studio)
        let trackID = studio.song?.trackID
        studio.selection = 2...5
        let text = fixture.root.appendingPathComponent("notes.txt")
        let corrupt = fixture.root.appendingPathComponent("broken.wav")
        try Data("not an audio file".utf8).write(to: text)
        try Data("not an audio file".utf8).write(to: corrupt)
        let remote = try #require(URL(string: "https://example.invalid/song.wav"))
        for urls in [[], [fixture.first, fixture.second], [text], [corrupt], [remote],
                     [fixture.root.appendingPathComponent("missing.wav")]] {
            studio.notice = nil
            #expect(!studio.openDroppedAudio(urls))
            #expect(studio.notice != nil)
            #expect(studio.song?.trackID == trackID)
            #expect(studio.selection == 2...5)
        }
        studio.activeJob = .structure
        defer { studio.activeJob = nil }
        studio.seek(8)
        #expect(!studio.openDroppedAudio([fixture.second]))
        #expect(studio.notice == "请等待当前分析或取消后切换歌曲。")
        #expect(studio.song?.trackID == trackID)
        #expect(studio.openDroppedAudio([fixture.first]))
        #expect(studio.cursor == 8)
    }

    private func waitForWaveform(_ studio: Studio) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while studio.peaks.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!studio.peaks.isEmpty)
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var library: URL { root.appendingPathComponent("library") }
        var first: URL { root.appendingPathComponent("first.wav") }
        var second: URL { root.appendingPathComponent("拖入音频.WAV") }

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let study = try #require(Bundle.main.url(forResource: "Study", withExtension: "wav"))
            try FileManager.default.copyItem(at: study, to: first)
            try FileManager.default.copyItem(at: study, to: second)
        }
    }
}
