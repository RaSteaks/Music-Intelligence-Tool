import Foundation
import Testing
@testable import MusicIntelligenceTool

@MainActor
struct CatalogIndexTests {
    @Test func sharedFindingsCountOnceAndSnapshotsFollowTrackRevisions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var song = SongRecord(url: root.appendingPathComponent("first.wav"), duration: 12)
        let event = Mark(kind: "event", start: 8, end: 9, source: "fixture")
        let origin = SuggestionOrigin(runID: "comparison", provider: "fixture", model: "fixture", evidenceIDs: [], uncertainty: "")
        let shared = Mark(kind: "insight", start: 2, end: 4, source: "fixture",
                          fields: ["category": ReviewedText(suggested: "event"),
                                   "label": ReviewedText(confirmed: "鼓进入", origin: origin)])
        song.marks += [event, shared, Mark(kind: "pitch", start: 1, end: 1.05, source: "fixture")]
        song.cloudBatches = [CloudBatch(ranges: [], audioSources: [], maximumRequests: 2,
                                        runIDs: [origin.runID], mode: "models")]
        let cache = CatalogCache()
        let snapshot = cache.index(for: song)
        #expect(snapshot.items("event") == [shared, event])
        #expect(snapshot.position(event.id, in: "event") == 1)
        for tab in ["event", "insight", "models"] {
            #expect(snapshot.item(shared.id, in: tab) == shared)
            #expect(snapshot.confirmedCount(tab) == 1)
        }
        // The section and automatic event need review. The pitch series is not a catalog entry.
        #expect(snapshot.confirmed == 1 && snapshot.pending == 2 && snapshot.rejected == 0)

        song.marks.removeAll { $0.id == shared.id }
        try song.save(in: root)
        #expect(cache.index(for: song).items("event") == [event])
        #expect(snapshot.items("models") == [shared])

        var other = SongRecord(url: root.appendingPathComponent("other.wav"), duration: 12)
        try other.save(in: root)
        #expect(cache.index(for: other).items("event").isEmpty)
    }
}
