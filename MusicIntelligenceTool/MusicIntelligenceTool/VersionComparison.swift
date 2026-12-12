import Foundation

struct AudioFileStamp: Codable, Equatable {
    let size: Int
    let modified: Double

    init?(_ path: String) {
        guard let info = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let bytes = info.fileSize, let date = info.contentModificationDate else { return nil }
        size = bytes
        modified = date.timeIntervalSince1970
    }
}

struct VersionAnchor: Codable, Equatable {
    let a: Double
    let b: Double
    var manual: Bool?
}

struct VersionPassage: Identifiable, Codable, Equatable {
    var id = UUID().uuidString
    var a: AnalysisRange?
    var b: AnalysisRange?
    var confirmed: Bool
    var stale = false
    var anchors: [VersionAnchor] = []
    var similarity: Double?
    var shift: Int?
    var sectionA: String?
    var sectionB: String?
    var differences: [PassageDifference]?

    mutating func confirm(a newA: AnalysisRange?, b newB: AnalysisRange?, sectionA: String?, sectionB: String?) {
        if stale || a != newA || b != newB {
            // Automatic alignment describes the old pair. Manual points still synchronize
            // the recordings wherever both coordinates are strictly inside the edited pair.
            anchors = anchors.filter { point in
                guard point.manual == true, let newA, let newB else { return false }
                return newA.start < point.a && point.a < newA.end && newB.start < point.b && point.b < newB.end
            }
            shift = nil
            similarity = nil
            differences = nil
        }
        a = newA
        b = newB
        self.sectionA = sectionA
        self.sectionB = sectionB
        confirmed = true
        stale = false
    }

    func position(inB time: Double) -> Double? {
        guard !stale, let a, let b, a.interval.contains(time) else { return nil }
        let points = [VersionAnchor(a: a.start, b: b.start)] + anchors + [VersionAnchor(a: a.end, b: b.end)]
        for (left,right) in zip(points,points.dropFirst()) where left.a <= time && time < right.a {
            return left.b + (time-left.a)/(right.a-left.a)*(right.b-left.b)
        }
        return nil
    }
}

struct VersionComparison: Identifiable, Codable, Equatable {
    var id: String { trackID }
    var trackID: String
    var path: String
    var duration: Double
    var revisionA: Int
    var revisionB: Int?
    var fileA: AudioFileStamp?
    var fileB: AudioFileStamp?
    var passages: [VersionPassage] = []

    mutating func checkSections(owner: SongRecord, root: URL) {
        guard passages.contains(where: { $0.sectionA != nil || $0.sectionB != nil }) else { return }
        let sectionsA = owner.sections
        let sectionsB: [Mark]
        if trackID == owner.trackID { sectionsB = sectionsA }
        else if passages.contains(where: { $0.sectionB != nil }) {
            sectionsB = Studio.savedRecord(in: root, trackID: trackID)?.sections ?? []
        } else { sectionsB = [] }
        func changed(_ id: String?, _ range: AnalysisRange?, _ sections: [Mark]) -> Bool {
            guard let id, let range else { return false }
            return !sections.contains { $0.id == id && $0.start == range.start && $0.end == range.end }
        }
        for i in passages.indices {
            let p = passages[i]
            if changed(p.sectionA, p.a, sectionsA) || changed(p.sectionB, p.b, sectionsB) { passages[i].stale = true }
        }
    }

    mutating func refreshDifferences(owner: SongRecord) {
        guard trackID == owner.trackID else { return }
        for i in passages.indices {
            guard !passages[i].stale, let a = passages[i].a, let b = passages[i].b else {
                passages[i].differences = nil; continue
            }
            passages[i].differences = owner.passageDifferences(a,b)
        }
    }

    mutating func refreshFiles(owner: String) {
        let a = AudioFileStamp(owner), b = AudioFileStamp(path)
        if a != fileA || b != fileB {
            for i in passages.indices { passages[i].stale = true }
            fileA = a; fileB = b
        }
    }
}

extension Studio {
    func storeVersion(id: String, owner: String, creating initial: VersionComparison? = nil,
                      _ change: (inout VersionComparison, SongRecord) throws -> Void) async throws {
        // A search can finish during a manual save. Apply both to the latest passages
        // inside the writer so that an older snapshot cannot discard an anchor.
        try await updateRecord { record in
            guard record.trackID == owner else { throw StudioError.message("当前歌曲已切换。") }
            var entries = record.versionComparisons ?? []
            guard var version = entries.first(where: { $0.id == id }) ?? initial else {
                throw StudioError.message("对应录音已更改，请重新选择。")
            }
            try change(&version, record)
            entries.removeAll { $0.id == id }
            guard !entries.contains(where: { $0.id == version.id }) else {
                throw StudioError.message("这份录音已有单独保存的对应，请从已保存的版本打开。")
            }
            entries.append(version)
            record.versionComparisons = entries
        }
    }
}

/// Both intervals and their evidence belong to the same original recording. A musical
/// observation remains a local suggestion even when a listener confirms the A/B anchors.
struct PassageDifference: Codable, Equatable, Identifiable {
    var id: String { "\(kind)/\(a.start)/\(b.start)" }
    let kind: String
    let text: String
    let a: AnalysisRange
    let b: AnalysisRange
    let evidenceA: [String]
    let evidenceB: [String]
}

extension SongRecord {
    func passageDifferences(_ a: AnalysisRange, _ b: AnalysisRange) -> [PassageDifference] {
        guard a.end > a.start, b.end > b.start, !a.interval.overlaps(b.interval) else { return [] }
        let words = marks.filter { $0.kind == "word_music" }.compactMap(\.musicEvidence).sorted { $0.start < $1.start }
        func lastWord(in range: AnalysisRange) -> Mark? {
            words.last { range.start <= $0.start && $0.end <= range.end }
        }
        var findings: [PassageDifference] = []
        if let left = lastWord(in: a), let right = lastWord(in: b), left.label == right.label,
           let x = left.metrics["duration_beats"], let y = right.metrics["duration_beats"], abs(y-x) >= 0.25 {
            findings.append(PassageDifference(kind: "word", text: String(format: "末字「%@」在 A 唱 %.2f 拍，在 B 唱 %.2f 拍", left.label,x,y),
                a: AnalysisRange(start:left.start,end:left.end), b: AnalysisRange(start:right.start,end:right.end),
                evidenceA: [left.id], evidenceB: [right.id]))
        }
        let downbeats = Array(Set(marks.filter { $0.kind == "downbeat" && $0.musicEvidence != nil }.map(\.start))).sorted()
        func bars(in range: AnalysisRange) -> [AnalysisRange] {
            let boundaries = downbeats.filter { range.start <= $0 && $0 <= range.end }
            return zip(boundaries,boundaries.dropFirst()).map { AnalysisRange(start:$0.0,end:$0.1) }
        }
        let barsA = bars(in: a), barsB = bars(in: b)
        let commonBars = Array(zip(barsA,barsB))
        let windows = commonBars.isEmpty ? [(a,b)] : commonBars
        let hits = marks.filter { $0.kind == "groove_hit" }.compactMap(\.musicEvidence)
        let summaries = marks.filter { $0.kind == "groove_summary" }.compactMap(\.musicEvidence)
        for source in ["drums","bass"] {
            let measured = (coverage?["groove"] ?? []).filter { $0.source == source }.sorted { $0.start < $1.start }
            func covered(_ range: AnalysisRange) -> Bool {
                var end = range.start
                for piece in measured where piece.end > end {
                    if piece.start > end+0.001 { break }
                    end = max(piece.end,end)
                    if end >= range.end-0.001 { return true }
                }
                return false
            }
            let key = source == "drums" ? "drum_s" : "bass_s"
            let name = source == "drums" ? "鼓" : "贝斯"
            var strongest: (count: Int, finding: PassageDifference)?
            for (i,pair) in windows.enumerated() where covered(pair.0) && covered(pair.1) {
                let left = hits.filter { $0.metrics[key].map(pair.0.interval.contains) == true }
                let right = hits.filter { $0.metrics[key].map(pair.1.interval.contains) == true }
                let delta = abs(right.count-left.count)
                guard delta > (strongest?.count ?? 0) else { continue }
                let place = commonBars.isEmpty ? "所选区间" : "第 \(i+1) 个完整小节"
                let text = "\(place)的\(name)轨起音 · A \(left.count) 次，B \(right.count) 次"
                // A measured zero is supported by the coverage summary even when there are no hit IDs.
                func evidence(_ events: [Mark], in range: AnalysisRange) -> [String] {
                    events.map(\.id) + summaries.filter { $0.overlaps(range.interval) }.map(\.id)
                }
                strongest = (delta, PassageDifference(kind: source, text: text, a: pair.0, b: pair.1,
                    evidenceA: evidence(left,in:pair.0), evidenceB: evidence(right,in:pair.1)))
            }
            if let strongest { findings.append(strongest.finding) }
        }
        return findings
    }
}
