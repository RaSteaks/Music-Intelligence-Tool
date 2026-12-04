import Foundation
import Testing
@testable import MusicIntelligenceTool

@MainActor
struct WholeSongPlanTests {
    @Test func plansMaximalAudioWindowsAndChargesOnlyNeededRounds() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try CloudAudio.testWAV().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var connection = ModelConnection()
        connection.model = "fixture"
        connection.maxAudioSeconds = 120
        var song = SongRecord(url: file, duration: 120)
        let other = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try CloudAudio.testWAV().write(to: other)
        defer { try? FileManager.default.removeItem(at: other) }
        song.stems["other"] = other.path
        let short = try WholeSongPlan.make(song: song, connection: connection, allowedStems: [], maximumRequests: 1)
        #expect(short.requestCount == 1 && !short.requiresSummary)
        #expect(short.windows.first?.audio == AnalysisRange(start: 0, end: 120))
        #expect(throws: CloudError.self) {
            try WholeSongPlan.make(song: song, connection: connection, allowedStems: [.other], maximumRequests: 1)
        }
        #expect(throws: CloudError.self) {
            try WholeSongPlan.make(song: song, connection: connection, allowedStems: [.vocals], maximumRequests: 2)
        }

        song.duration = 240
        song.marks = [Mark(kind: "section", start: 0, end: 116, source: "test")]
        let long = try WholeSongPlan.make(song: song, connection: connection, allowedStems: [.other], maximumRequests: 5)
        #expect(long.requestCount == 5 && long.requiresSummary)
        #expect(long.windows.first?.target == AnalysisRange(start: 0, end: 116))
        #expect(long.windows.first?.audio == AnalysisRange(start: 0, end: 119))
        #expect(long.windows.last?.target.end == 240)
        for (left, right) in zip(long.windows, long.windows.dropFirst()) {
            #expect(left.target.end == right.target.start && left.audio.end > right.audio.start)
        }
        #expect(long.windows.allSatisfy { $0.audio.duration <= 120 && $0.target.duration > 0 })

        // A generous service time limit must still fit the WAV byte ceiling.
        connection.maxAudioSeconds = 600
        let large = try WholeSongPlan.make(song: song, connection: connection, allowedStems: [], maximumRequests: 3)
        #expect(large.requiresSummary)
        #expect(large.windows.allSatisfy { $0.audio.duration * 96_000 + 4096 <= 20 * 1024 * 1024 })
    }
}
