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

    fileprivate var alignmentPoints: [VersionAnchor] {
        guard !stale, let a, let b else { return [] }
        return [VersionAnchor(a: a.start, b: b.start)] + anchors + [VersionAnchor(a: a.end, b: b.end)]
    }

    func position(inB time: Double) -> Double? {
        let points = alignmentPoints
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
            let passage = passages[i]
            guard !passage.stale, passage.a != nil, passage.b != nil else {
                passages[i].differences = nil; continue
            }
            passages[i].differences = owner.passageDifferences(passage)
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
    /// A span can be measured without producing a positive activity mark.
    var activityCoverage: AnalysisCoverage?
}

struct PassageReview {
    var findings: [PassageDifference] = []
    var compared: [String] = []
    var unavailable: String?

    var summary: String {
        if let unavailable { return unavailable }
        if compared.isEmpty {
            return "缺少两段都可用的分析依据。请检查拍点、旋律、和弦、声学或声部活动的覆盖范围。"
        }
        let result = findings.isEmpty ? "未见达到提示阈值的差异" : "有 \(findings.count) 处候选差异，建议交替试听"
        return "已比较" + compared.joined(separator: "、") + "。" + result + "。"
    }
}

extension SongRecord {
    func passageDifferences(_ passage: VersionPassage) -> [PassageDifference] {
        passageReview(passage).findings
    }

    func passageReview(_ passage: VersionPassage) -> PassageReview {
        guard !passage.stale, let a = passage.a, let b = passage.b,
              a.end > a.start, b.end > b.start, !a.interval.overlaps(b.interval) else {
            return PassageReview(unavailable: "请选择同曲中两个有效且不重叠的片段。")
        }
        let downbeats = Array(Set(marks.filter { $0.kind == "downbeat" && $0.musicEvidence != nil }.map(\.start))).sorted()
        func bars(in range: AnalysisRange) -> [AnalysisRange] {
            let boundaries = downbeats.filter { range.start <= $0 && $0 <= range.end }
            return zip(boundaries,boundaries.dropFirst()).map { AnalysisRange(start:$0.0,end:$0.1) }
        }
        let barsA = bars(in: a), barsB = bars(in: b)
        let windows = passage.comparisonWindows(barsA, barsB)
        let liveWords = Set(effectiveLyricWords.map(\.id))
        let words = marks.filter { row in
            guard row.kind == "word_music", let word = row.relatedIDs?.first else { return false }
            return liveWords.contains(word)
        }.compactMap(\.musicEvidence).sorted { $0.start < $1.start }
        func lastWord(in range: AnalysisRange) -> Mark? {
            // A clipped final word must not promote the previous word to the ending.
            guard let word = words.last(where: { $0.overlaps(range.interval) }),
                  range.start <= word.start, word.start < word.end, word.end <= range.end else { return nil }
            return word
        }
        func matchingOnsets(_ left: Mark, _ right: Mark, durationInBeats: Double) -> Bool {
            // Compare the attack, not the release: a longer held note is the difference we seek.
            // Allow half a local beat of onset variation, capped at 250 ms for slow passages.
            let tolerance = min(0.25, (right.end - right.start) / (2 * durationInBeats))
            guard let projected = passage.position(inB: left.start),
                  abs(projected - right.start) <= tolerance else { return false }
            // When either attack is in a complete bar, require its counterpart to match.
            // A trailing partial bar can still support an onset comparison on its own.
            if barsA.contains(where: { $0.interval.contains(left.start) }) ||
                barsB.contains(where: { $0.interval.contains(right.start) }) {
                return windows.contains { $0.a.interval.contains(left.start) && $0.b.interval.contains(right.start) }
            }
            return true
        }
        var review = PassageReview()
        if let left = lastWord(in: a), let right = lastWord(in: b), left.label == right.label,
           let x = left.metrics["duration_beats"], let y = right.metrics["duration_beats"], x > 0, y > 0,
           matchingOnsets(left, right, durationInBeats: y) {
            review.compared.append("末字时长")
            if abs(y-x) >= 0.25 {
                review.findings.append(PassageDifference(kind: "word", text: String(format: "末字「%@」在 A 唱 %.2f 拍，在 B 唱 %.2f 拍", left.label,x,y),
                    a: AnalysisRange(start:left.start,end:left.end), b: AnalysisRange(start:right.start,end:right.end),
                    evidenceA: [left.id], evidenceB: [right.id]))
            }
        }
        guard let first = windows.first else {
            if review.compared.isEmpty {
                review.unavailable = "暂时无法对齐。请核对两段的小节第一拍，或在已保存的对应中添加同步点。"
            }
            return review
        }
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
            var comparable = false
            for pair in windows where covered(pair.a) && covered(pair.b) {
                comparable = true
                let left = hits.filter { $0.metrics[key].map(pair.a.interval.contains) == true }
                let right = hits.filter { $0.metrics[key].map(pair.b.interval.contains) == true }
                let delta = abs(right.count-left.count)
                guard delta > (strongest?.count ?? 0) else { continue }
                let text = "\(pair.place)的\(name)轨起音 · A \(left.count) 次，B \(right.count) 次"
                // A measured zero is supported by the coverage summary even when there are no hit IDs.
                func evidence(_ events: [Mark], in range: AnalysisRange) -> [String] {
                    events.map(\.id) + summaries.filter { $0.overlaps(range.interval) }.map(\.id)
                }
                strongest = (delta, PassageDifference(kind: source, text: text, a: pair.a, b: pair.b,
                    evidenceA: evidence(left,in:pair.a), evidenceB: evidence(right,in:pair.b)))
            }
            if comparable { review.compared.append(name + "起音") }
            if let strongest { review.findings.append(strongest.finding) }
        }

        // Never bridge a skipped bar or a one-sided insertion. Use the longest
        // uninterrupted matched run for statistics, and individual bars for chords.
        var run = first, best = first
        for window in windows.dropFirst() {
            if run.a.end == window.a.start && run.b.end == window.b.start {
                run.a.end = window.a.end
                run.b.end = window.b.end
                run.place = "连续对应小节"
            } else {
                run = window
            }
            if min(run.a.duration, run.b.duration) > min(best.a.duration, best.b.duration) { best = run }
        }
        let ignored = supersededMusicIDs
        let relevant = marks.compactMap { row -> Mark? in
            guard ["melody_note", "chord", "acoustic", "event", "downbeat", "section"].contains(row.kind),
                  !ignored.contains(row.id), row.overlaps(a.interval) || row.overlaps(b.interval) else { return nil }
            return row.musicEvidence
        }.sorted { $0.start < $1.start }
        let groups = Dictionary(grouping: relevant, by: \.kind)
        review.comparePeaks(groups["melody_note"] ?? [], coverage: coverage?["melody"] ?? [], in: best)
        review.compareChords(groups["chord"] ?? [], shift: passage.shift ?? 0, in: windows)
        var scoped = self
        scoped.marks = (groups["acoustic"] ?? []) + (groups["event"] ?? [])
        review.compareSound(scoped, boundaries: (groups["downbeat"] ?? []) + (groups["section"] ?? []), in: best)
        return review
    }
}

private extension PassageReview {
    typealias Window = VersionPassage.ComparisonWindow

    mutating func comparePeaks(_ notes: [Mark], coverage: [AnalysisCoverage], in window: Window) {
        func peak(_ range: AnalysisRange) -> (pitch: Int, label: String, source: String, ids: [String])? {
            let rows = notes.filter { $0.overlaps(range.interval) }
            guard let source = rows.first?.fields["audio_source"]?.value,
                  source == "original" || source == "vocals",
                  rows.allSatisfy({ $0.fields["audio_source"]?.value == source }) else { return nil }
            let measured = coverage.filter { $0.source == source }.map { AnalysisRange(start: $0.start, end: $0.end) }
            guard range.excluding(SongRecord.mergedRanges(measured)).isEmpty else { return nil }
            var highest: (pitch: Int, label: String, duration: Double)?
            for row in rows {
                guard let pitch = MusicNotationExport.midiPitch(row) else { return nil }
                let duration = min(row.end, range.end) - max(row.start, range.start)
                if (pitch, duration) > (highest?.pitch ?? -1, highest?.duration ?? 0) {
                    highest = (pitch, row.label, duration)
                }
            }
            // Do not let a few milliseconds of the preceding note set a peak.
            guard let highest, highest.duration >= 0.1 else { return nil }
            return (highest.pitch, highest.label, source, rows.map(\.id))
        }
        guard let left = peak(window.a), let right = peak(window.b), left.source == right.source else { return }
        compared.append("旋律最高音")
        let delta = right.pitch - left.pitch
        guard abs(delta) >= 2 else { return }
        let source = left.source == "vocals" ? "人声轨" : "原曲"
        let direction = delta > 0 ? "高" : "低"
        let text = "\(window.place)的\(source)旋律最高音 · A \(left.label)，B \(right.label)，B \(direction) \(abs(delta)) 半音（绝对音高）"
        findings.append(PassageDifference(kind: "melody_peak", text: text, a: window.a, b: window.b,
                                          evidenceA: left.ids, evidenceB: right.ids))
    }

    // Compare sounded roots and qualities, ignoring enharmonic spelling,
    // inversions and consecutive duplicates. Never infer across a missing chord.
    mutating func compareChords(_ chords: [Mark], shift: Int, in windows: [Window]) {
        guard !chords.isEmpty else { return }
        func progression(_ range: AnalysisRange, transpose: Int) -> (codes: [String], labels: [String], ids: [String])? {
            let rows = chords.filter { $0.overlaps(range.interval) }
            var cursor = range.start
            var codes: [String] = [], labels: [String] = []
            for row in rows {
                let start = max(range.start, row.start), end = min(range.end, row.end)
                guard abs(start - cursor) < 0.001, end > start, let chord = ChordSymbol(row.label) else { return nil }
                let code = String((chord.root + transpose + 12) % 12) + "/" + chord.quality
                if code != codes.last {
                    // A sliver clipped by the aligned edge can be a timing error.
                    guard end - start >= 0.2 else { return nil }
                    codes.append(code)
                    labels.append(row.label)
                }
                cursor = end
            }
            guard !codes.isEmpty, abs(cursor - range.end) < 0.001 else { return nil }
            return (codes, labels, rows.map(\.id))
        }
        var comparable = false
        for window in windows {
            guard let left = progression(window.a, transpose: shift),
                  let right = progression(window.b, transpose: 0) else { continue }
            comparable = true
            guard left.codes != right.codes else { continue }
            let common = zip(left.codes, right.codes).prefix { $0.0 == $0.1 }.count
            func excerpt(_ labels: [String]) -> String {
                let start = max(0, common - 2), end = min(labels.count, common + 3)
                return (start > 0 ? "… " : "") + labels[start..<end].joined(separator: " → ") + (end < labels.count ? " …" : "")
            }
            let alignment = shift == 0 ? "" : "（已考虑移调 \(shift) 半音）"
            let text = "\(window.place)的和弦进行候选\(alignment) · A \(excerpt(left.labels))，B \(excerpt(right.labels))"
            findings.append(PassageDifference(kind: "chord_progression", text: text, a: window.a, b: window.b,
                                              evidenceA: left.ids, evidenceB: right.ids))
            break
        }
        if comparable { compared.append("和弦进行") }
    }

    mutating func compareSound(_ song: SongRecord, boundaries: [Mark], in window: Window) {
        let left = song.sectionMetrics(in: [window.a], includingArrangement: true)
        let right = song.sectionMetrics(in: [window.b], includingArrangement: true)
        func completeSamples(in range: AnalysisRange) -> [Mark]? {
            let rows = song.marks.filter { $0.kind == "acoustic" && $0.metrics["short_lufs"] != nil && $0.overlaps(range.interval) }
            // Overlapping reruns must not mask a gap in the total sample weight.
            var cursor = range.start
            for row in rows {
                guard abs(max(row.start, range.start) - cursor) < 0.001 else { return nil }
                cursor = min(range.end, row.end)
            }
            return abs(cursor - range.end) < 0.001 ? rows : nil
        }
        // Require at least one full short-term window. An interval mean is
        // duration-weighted in sectionMetrics and is not integrated loudness.
        if min(window.a.duration, window.b.duration) >= 3,
           let a = completeSamples(in: window.a), let b = completeSamples(in: window.b),
           Set((a + b).map(\.source)).count == 1,
           let x = left["mean_short_lufs"], let y = right["mean_short_lufs"] {
            compared.append("短时响度")
            if abs(y - x) >= 2 {
                let text = window.place + String(format: "的短时响度均值 · A %.1f，B %.1f LUFS，相差 %.1f LU", x, y, abs(y - x))
                findings.append(PassageDifference(kind: "short_lufs", text: text, a: window.a, b: window.b,
                                                  evidenceA: a.map(\.id), evidenceB: b.map(\.id)))
            }
        }

        // Activity thresholds adapt to the loudest part of an analysis run.
        // A single measured span covering both sides establishes a shared gate
        // and allows a genuine zero to be distinguished from missing coverage.
        var strongest: (delta: Double, finding: PassageDifference)?
        var comparable = false
        for (source, name) in [("vocals", "人声"), ("drums", "鼓"), ("bass", "贝斯"), ("other", "其他伴奏")] {
            guard let coverage = song.coverage?["events"]?.first(where: {
                $0.source == source && $0.start <= min(window.a.start, window.b.start) && $0.end >= max(window.a.end, window.b.end)
            }), let x = left[source + "_activity_fraction"], let y = right[source + "_activity_fraction"] else { continue }
            comparable = true
            let delta = abs(y - x)
            guard delta >= 0.25, delta > (strongest?.delta ?? 0) else { continue }
            func evidence(in range: AnalysisRange) -> [String] {
                let active = song.marks.filter {
                    $0.activeEventSource == source && $0.overlaps(range.interval)
                }
                // A measured zero has no onset ID. Use actual timeline references
                // to the covered interval, never a made-up event identifier.
                if !active.isEmpty { return active.map(\.id) }
                return boundaries.filter { $0.start == range.start || $0.end == range.end }.map(\.id)
            }
            let text = window.place + "的" + name + String(format: "轨活动占比候选 · A %.0f%%，B %.0f%%", x * 100, y * 100)
            strongest = (delta, PassageDifference(kind: "activity_" + source, text: text, a: window.a, b: window.b,
                                                 evidenceA: evidence(in: window.a), evidenceB: evidence(in: window.b),
                                                 activityCoverage: coverage))
        }
        if comparable { compared.append("声部活动") }
        if let strongest { findings.append(strongest.finding) }
    }
}

fileprivate extension VersionPassage {
    typealias ComparisonWindow = (a: AnalysisRange, b: AnalysisRange, place: String)

    func comparisonWindows(_ barsA: [AnalysisRange], _ barsB: [AnalysisRange]) -> [ComparisonWindow] {
        guard let a, let b else { return [] }
        if barsA.isEmpty && barsB.isEmpty {
            // Without bars, raw counts are comparable only over equal exposure. Permit
            // millisecond rounding, but no stretch or offset at any synchronization point.
            guard alignmentPoints.allSatisfy({ abs(($0.a - a.start) - ($0.b - b.start)) <= 0.001 }) else { return [] }
            return [(a, b, "所选区间")]
        }

        // A point can lie inside a bar. Assign each whole bar once by its midpoint.
        // An extra bar invalidates only the span up to the next synchronization point.
        func indices(_ bars: [AnalysisRange], from start: Double, to end: Double) -> [Int] {
            bars.indices.filter { index in
                let middle = (bars[index].start + bars[index].end) / 2
                return start <= middle && middle < end
            }
        }
        let points = alignmentPoints
        var windows: [ComparisonWindow] = []
        for (from, to) in zip(points, points.dropFirst()) {
            let indicesA = indices(barsA, from: from.a, to: to.a)
            let indicesB = indices(barsB, from: from.b, to: to.b)
            guard indicesA.count == indicesB.count else { continue }
            for (i, j) in zip(indicesA, indicesB) {
                let left = barsA[i], right = barsB[j]
                // Equal counts can still hide a shifted pickup or a missed downbeat.
                // Require both edges to land within a quarter of the corresponding bar.
                guard let start = position(inB: left.start),
                      let end = left.end == a.end ? b.end : position(inB: left.end),
                      abs(start - right.start) <= right.duration / 4,
                      abs(end - right.end) <= right.duration / 4 else { continue }
                let place = i == j ? "第 \(i+1) 个完整小节" : "A 第 \(i+1) 个与 B 第 \(j+1) 个完整小节"
                windows.append((left, right, place))
            }
        }
        return windows
    }
}
