import Foundation

extension SongRecord {
    mutating func setMelodySource(_ source: String, in range: ClosedRange<Double>) {
        guard range.lowerBound < range.upperBound else { return }
        let existing = marks.filter { $0.kind == "melody_source" && $0.overlaps(range.lowerBound..<range.upperBound) }
        marks.removeAll { $0.kind == "melody_source" && $0.overlaps(range.lowerBound..<range.upperBound) }
        // Keep the user's source choice on either side of a narrower replacement.
        for old in existing {
            if old.start < range.lowerBound {
                var left = old; left.end = range.lowerBound; marks.append(left)
            }
            if old.end > range.upperBound {
                var right = old; right.id = UUID().uuidString; right.start = range.upperBound; marks.append(right)
            }
        }
        if !existing.isEmpty || source == "original" || source == "vocals" { invalidateAnalysis(.melody, in: range.lowerBound..<range.upperBound) }
        if source == "original" || source == "vocals" {
            var row = Mark.manual("melody_source", from: range.lowerBound, to: range.upperBound,
                                  label: source == "original" ? "固定原曲" : "固定人声轨")
            row.fields["audio_source"] = ReviewedText(confirmed: source)
            marks.append(row)
        }
    }

    var melodyVocalActivity: [AnalysisRange] {
        let active = marks.filter { $0.kind == "event" && $0.analysisStale != true && $0.fields["event_type"]?.value == "vocals" }
            .map { AnalysisRange(start: $0.start, end: $0.end) }
        let fixed = Self.mergedRanges(marks.filter {
            $0.kind == "melody_source" && ["original", "vocals"].contains($0.fields["audio_source"]?.confirmed)
        }.map { AnalysisRange(start: $0.start, end: $0.end) })
        return Self.mergedRanges(active).flatMap { $0.excluding(fixed) }
    }

    mutating func invalidateMelody(afterVocalActivity previous: [AnalysisRange]) {
        guard status["melody"] != nil else { return }
        let measured = coverage?["melody"]
        // A mix-only analysis without a vocal stem never used vocal activity. Legacy runs
        // without coverage are handled conservatively.
        if let measured, !measured.contains(where: { $0.source == "vocals" }) { return }
        let current = melodyVocalActivity
        guard current != previous else { return }
        // Each boundary toggles membership in a union. The unmatched boundaries delimit
        // exactly the spans where the old and new effective activity disagree.
        let oldEdges = Set(previous.flatMap { [$0.start, $0.end] })
        let edges = oldEdges.symmetricDifference(current.flatMap { [$0.start, $0.end] }).sorted()
        var analyzed = (measured ?? []).map { AnalysisRange(start: $0.start, end: $0.end) }
        if let last = completedRanges?["melody"] { analyzed.append(last) }
        if measured == nil {
            analyzed += marks.filter { AnalysisJob.melody.kinds.contains($0.kind) }.map { AnalysisRange(start: $0.start, end: $0.end) }
        }
        for i in stride(from: 0, to: edges.count, by: 2) {
            let changed = edges[i]..<edges[i + 1]
            if analyzed.isEmpty || analyzed.contains(where: { $0.interval.overlaps(changed) }) {
                invalidateAnalysis(.melody, in: changed)
            }
        }
    }
}
