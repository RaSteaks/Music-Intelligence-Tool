import Foundation

extension Mark {
    // Energy measurements are usable only while the event is accepted. Older
    // records may omit the label entirely. An explicit clear is different.
    var activeEventSource: String? {
        guard kind == "event", analysisStale != true else { return nil }
        if let label = fields["label"], label.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { return nil }
        return fields["event_type"]?.value
    }

    var excludesSungText: Bool {
        let state = fields["vocal_state"]?.confirmed
        return state == "纯器乐" || state == "有演唱但听不清"
    }

    var hasConfirmedNoteContent: Bool {
        kind == "note" && fields["content"]?.confirmed?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// Human timing and text survive invalidation independently of measured pitches and other metrics.
    var musicEvidence: Mark? {
        if analysisStale != true {
            if let label = fields["label"], label.value?.isEmpty != false, !hasConfirmedNoteContent { return nil }
            return self
        }
        guard startConfirmed && endConfirmed else { return nil }
        if let label = fields["label"], label.confirmed?.isEmpty != false, !hasConfirmedNoteContent { return nil }
        var evidence = self
        evidence.metrics = [:]
        evidence.fields = fields.compactMapValues { field in
            field.confirmed.map { ReviewedText(confirmed: $0) }
        }
        return evidence
    }

    mutating func retainReview(from prior: Mark) {
        for (key, field) in prior.fields where field.confirmed != nil || field.rejected == true || field.hint != nil {
            var kept = field
            kept.suggested = fields[key]?.suggested
            fields[key] = kept
        }
        if prior.startConfirmed { start = prior.start; startConfirmed = true }
        if prior.endConfirmed { end = prior.end; endConfirmed = true }
        if end < start || (kind == "word" && start == end) {
            start = prior.start; end = prior.end; analysisStale = true
        }
    }

    func owningLyricID(in lines: [Mark]) -> String? {
        if let parent = relatedIDs?.first { return parent }
        // Older word records have no parent ID. Overlapping lyric lines cannot disambiguate them.
        let owners = lines.filter { $0.start <= start && start < $0.end }
        return owners.count == 1 ? owners[0].id : nil
    }
}

private struct BeatGrid {
    let beats: [Mark]
    let bars: [Double]

    init(_ groups: [String: [Mark]]) {
        let primary = groups["beat"] ?? []
        beats = primary.isEmpty ? groups["rhythm_beat"] ?? [] : primary
        bars = (groups["downbeat"] ?? []).map(\.start)
    }

    // Interpolate between actual successive beats, including tempo changes.
    func coordinate(_ time: Double) -> (position: Double, index: Int)? {
        var lo = 0, hi = beats.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if beats[mid].start <= time { lo = mid + 1 } else { hi = mid }
        }
        let i = lo - 1
        guard i >= 0 else { return nil }
        if time == beats[i].start { return (Double(i), i) }
        guard lo < beats.count, beats[lo].start > beats[i].start else { return nil }
        return (Double(i) + (time - beats[i].start) / (beats[lo].start - beats[i].start), i)
    }

    func addTiming(to row: inout Mark) {
        guard let begin = coordinate(row.start) else { return }
        row.metrics["beat_phase"] = begin.position - floor(begin.position)
        if let bar = bars.last(where: { $0 <= row.start }), let down = coordinate(bar),
           abs(down.position.rounded() - down.position) < 0.12 {
            row.metrics["bar_beat"] = 1 + begin.position - down.position.rounded()
        }
        let stop = coordinate(row.end)
        if let stop { row.metrics["duration_beats"] = stop.position - begin.position }
        let last = min(beats.count - 1, (stop?.index ?? begin.index) + 1)
        row.relatedIDs?.append(contentsOf: beats[begin.index...last].map(\.id))
    }
}

extension SongRecord {
    // A rerun can leave both a fully reviewed note/chord and a replacement
    // suggestion with slightly different boundaries. Keep both in the archive,
    // but never let the latter play or print over the user's interval.
    var supersededMusicIDs: Set<String> {
        var ignored = Set<String>()
        for kind in ["melody_note", "chord"] {
            let entries = marks.filter { $0.kind == kind && $0.start < $0.end }
            let confirmed = entries.filter {
                $0.startConfirmed && $0.endConfirmed &&
                $0.fields["label"]?.confirmed?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
            guard !confirmed.isEmpty else { continue }
            let protected = Self.mergedRanges(confirmed.map { AnalysisRange(start: $0.start, end: $0.end) })
            let ends = protected.map(\.end)
            let reviewed = Set(confirmed.map(\.id))
            for row in entries where !reviewed.contains(row.id) && row.analysisStale != true {
                let i = ends.partitionIndex { $0 > row.start }
                if i < protected.count, protected[i].start < row.end { ignored.insert(row.id) }
            }
        }
        return ignored
    }

    /// Use the same snapshot for the preview, table, report, MIDI and MusicXML.
    /// Only confirmed values with their own timing survive an expired measurement.
    var deliveryMarks: [Mark] {
        let ignored = supersededMusicIDs
        let kinds: Set<String> = ["section", "lyric", "chord", "event", "note", "melody_note"]
        return marks.compactMap { row in
            guard kinds.contains(row.kind), !ignored.contains(row.id) else { return nil }
            return row.analysisStale == true ? row.musicEvidence : row
        }
    }

    /// Resolve parentage against all lines before filtering. Otherwise a word
    /// in an overlapping instrumental line could migrate to another singer.
    var effectiveLyricWords: [Mark] {
        let lines = marks.filter { $0.kind == "lyric" }
        let active = Set(lines.compactMap { line -> String? in
            guard !line.excludesSungText, let valid = line.musicEvidence,
                  valid.fields["label"]?.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return nil }
            return line.id
        })
        return marks.filter { word in
            guard word.kind == "word", word.analysisStale != true,
                  word.fields["label"]?.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  let parent = word.owningLyricID(in: lines) else { return false }
            return active.contains(parent)
        }
    }

    /// WhisperX creates new IDs on every pass. Carry saved IDs across a realignment so that
    /// note ownership and reviewed word-music links still refer to the same sung word.
    func alignedWordPredecessors(for incoming: [Mark], replacing previous: [Mark], lyrics: [Mark]) -> [String: Mark] {
        struct Token: Hashable {
            let lyric: String?
            let text: String
        }
        func tokens(_ rows: [Mark]) -> [Token: [Mark]] {
            var groups: [Token: [Mark]] = [:]
            for word in rows.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) where word.kind == "word" {
                guard let label = word.fields["label"], let text = (label.suggested ?? label.confirmed)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { continue }
                groups[Token(lyric: word.owningLyricID(in: lyrics), text: text), default: []].append(word)
            }
            return groups
        }
        let oldGroups = tokens(previous)
        var matches: [String: Mark] = [:]
        for (token, fresh) in tokens(incoming) {
            guard let old = oldGroups[token] else { continue }
            if token.lyric != nil && old.count == fresh.count {
                // The occurrence order distinguishes repeated syllables even if their timing moved.
                for (before, after) in zip(old, fresh) { matches[after.id] = before }
            } else {
                // Without a stable occurrence count or parent line, only reuse unambiguous overlaps.
                for after in fresh {
                    let candidates = old.filter { $0.overlaps(after.start..<after.end) }
                    guard candidates.count == 1, let before = candidates.first,
                          fresh.filter({ $0.overlaps(before.start..<before.end) }).count == 1 else { continue }
                    matches[after.id] = before
                }
            }
        }
        return matches
    }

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
        let active = marks.filter { $0.activeEventSource == "vocals" }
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

    static let musicalDetailKinds: Set<String> = ["local_degree", "word_music", "emotion_turn"]

    mutating func migrateLegacyKeyRegions() {
        // Older workers used the same kind and source for a selection-wide key and its regions.
        // Only the most recent successful run has saved bounds. Reviewed rows can predate that run.
        let last = completedRanges?[AnalysisJob.harmony.rawValue]
        let hasExplicitAggregate = marks.contains {
            $0.kind == "key_region" && $0.metrics["aggregate_key"] == 1 && $0.start == last?.start && $0.end == last?.end
        }
        var unresolved = false
        for i in marks.indices {
            let row = marks[i]
            guard row.kind == "key_region", row.source == "librosa key profile", row.metrics["aggregate_key"] == nil else { continue }
            let span = AnalysisRange(start: row.start, end: row.end)
            if !row.startConfirmed && !row.endConfirmed && span.duration < 4 {
                // The regional estimator never measured windows shorter than four seconds.
                marks[i].metrics["aggregate_key"] = 1
            } else if !row.reviewed, row.analysisStale != true, let last, last.encloses(span),
                      span != last || (last.start == 0 && last.end == duration) || hasExplicitAggregate {
                marks[i].metrics["aggregate_key"] = 0
            } else {
                unresolved = true
            }
        }
        if unresolved, ["完成", "无可靠结果"].contains(status["harmony"]) { status["harmony"] = "待更新" }
    }

    /// Build relationships after the owning jobs have merged their results, so every link is
    /// to the saved ID (including retained human edits), never to a discarded worker ID.
    mutating func refreshMusicalDetails() {
        let inputs: Set<String> = ["chord","key_region","lyric","melody_note","beat","rhythm_beat","downbeat","emotion","acoustic","insight"]
        let ignored = supersededMusicIDs
        let evidence = marks.compactMap { row -> Mark? in
            guard inputs.contains(row.kind), !ignored.contains(row.id) else { return nil }
            if row.kind == "key_region" {
                // Unclassified legacy profiles remain available for review in the record.
                if row.metrics["aggregate_key"] == 1 || (row.source == "librosa key profile" && row.metrics["aggregate_key"] != 0) { return nil }
            }
            return row.musicEvidence
        }
        let groups = Dictionary(grouping: evidence + effectiveLyricWords, by: \.kind)
            .mapValues { $0.sorted { ($0.start, $0.id) < ($1.start, $1.id) } }
        let generated = Self.localDegrees(groups) + Self.wordMusic(groups) + Self.emotionTurns(groups)
        let old = marks.filter { Self.musicalDetailKinds.contains($0.kind) }
        let previous = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        let freshIDs = Set(generated.map(\.id))
        marks.removeAll { Self.musicalDetailKinds.contains($0.kind) }
        for var row in generated {
            if let prior = previous[row.id], prior.reviewed { row.retainReview(from: prior) }
            marks.append(row)
        }
        // Old confirmed observations remain available when their source marks disappear.
        for var row in old where row.reviewed && !freshIDs.contains(row.id) {
            row.analysisStale = true
            marks.append(row)
        }
        let validNotes = Dictionary(uniqueKeysWithValues: (groups["melody_note"] ?? []).filter { MusicNotationExport.midiPitch($0) != nil }.map { ($0.id, $0) })
        for index in marks.indices where marks[index].kind == "motif_hit" {
            let ids = marks[index].relatedIDs ?? []
            let notes = ids.compactMap { validNotes[$0] }
            marks[index].analysisStale = notes.count != ids.count || marks[index].inputSignature != Self.motifSignature(notes)
        }
    }

    static func pitchClass(_ label: String) -> (Int, Substring)? {
        let spelling = label.replacingOccurrences(of: "♭", with: "b").replacingOccurrences(of: "♯", with: "#")
        guard let first = spelling.first, let base = ["C":0,"D":2,"E":4,"F":5,"G":7,"A":9,"B":11][String(first)] else { return nil }
        var suffix = spelling.dropFirst()
        var value = base
        if suffix.first == "#" || suffix.first == "b" {
            value += suffix.first == "#" ? 1 : -1
            suffix = suffix.dropFirst()
        }
        return ((value+12)%12, suffix)
    }

    private static func localDegrees(_ groups: [String: [Mark]]) -> [Mark] {
        let keys = groups["key_region"] ?? []
        var result: [Mark] = []
        for chord in groups["chord"] ?? [] {
            guard let symbol = ChordSymbol(chord.label) else { continue }
            let quality = symbol.quality
            let choices = keys.filter { $0.overlaps(chord.start..<chord.end) }
            let edges = Set(choices.flatMap { [max(chord.start, $0.start), min(chord.end, $0.end)] }).sorted()
            for (start, end) in zip(edges, edges.dropFirst()) where start < end {
                let covering = choices.filter { $0.start <= start && $0.end >= end }
                let human = covering.filter { $0.fields["label"]?.confirmed != nil }
                let refs = human.isEmpty ? covering : human
                guard Set(refs.map(\.label)).count == 1, let key = refs.first,
                      let (tonic, suffix) = pitchClass(key.label) else { continue }
                let mode = suffix.trimmingCharacters(in: .whitespaces)
                guard ["major","minor","大调","小调","m"].contains(mode) else { continue }
                let scales = ["minor","小调","m"].contains(mode) ? ["I","♭II","II","III","♯III","IV","♯IV","V","VI","♯VI","VII","♯VII"]
                    : ["I","♭II","II","♭III","III","IV","♯IV","V","♭VI","VI","♭VII","VII"]
                var degree = scales[(symbol.root-tonic+12)%12]
                if ["m","m7","dim"].contains(quality) { degree = degree.lowercased() }
                degree += ["dim":"°","aug":"+","7":"7","m7":"7","maj7":"maj7","sus2":"sus2","sus4":"sus4"][quality] ?? ""
                result.append(Mark(id: "degree/\(chord.id)/\(key.id)/\(start)", kind: "local_degree", start: start, end: end,
                                   source: "局部调性与和弦", fields: ["label": ReviewedText(suggested: "\(chord.label) · \(degree)"),
                                   "degree": ReviewedText(suggested: degree), "degree_key": ReviewedText(suggested: key.label)],
                                   relatedIDs: [chord.id, key.id]))
            }
        }
        return result
    }

    private static func wordMusic(_ groups: [String: [Mark]]) -> [Mark] {
        let words = (groups["word"] ?? []).filter { $0.fields["label"]?.value?.isEmpty == false }
        guard !words.isEmpty else { return [] }
        let grid = BeatGrid(groups)
        let notes = (groups["melody_note"] ?? []).filter {
            $0.fields["label"]?.value?.isEmpty == false && ($0.fields["audio_source"]?.value == "vocals" || $0.fields["word_owner"]?.confirmed != nil)
        }
        var assigned: [String: [Mark]] = [:]
        var first = 0, lastAssigned = 0
        for note in notes {
            if let manual = note.fields["word_owner"]?.confirmed {
                if !manual.isEmpty { assigned[manual, default: []].append(note) }
                continue
            }
            while first < words.count && words[first].end <= note.start-0.06 { first += 1 }
            var best: Int?, bestScore = 0.0
            // Keep the sung order through overlapping word boundaries. For similar
            // overlaps the word whose articulation is nearest the note attack wins.
            for i in max(first,lastAssigned)..<words.count {
                let word = words[i]
                if word.start >= note.end+0.06 { break }
                let overlap = max(0, min(note.end, word.end) - max(note.start, word.start))
                let onsetSupport = max(0, 0.06-abs(word.start-note.start))
                let score = overlap + onsetSupport*0.5
                if score > bestScore { best = i; bestScore = score }
            }
            if let best {
                lastAssigned = best
                assigned[words[best].id, default: []].append(note)
            }
        }
        let lines = groups["lyric"] ?? []
        return words.map { word in
            let matches = assigned[word.id] ?? []
            let line = lines.first { word.relatedIDs?.contains($0.id) == true }
                ?? lines.first { $0.start <= word.start && word.start < $0.end }
            var ids = [word.id] + matches.map(\.id)
            if let line { ids.append(line.id) }
            var row = Mark(id: "word-music/\(word.id)", kind: "word_music", start: word.start, end: word.end,
                           source: "字词、音符与拍点", fields: ["label": ReviewedText(suggested: word.label)],
                           metrics: ["duration_s": word.end-word.start], relatedIDs: ids)
            grid.addTiming(to: &row)
            if !matches.isEmpty {
                row.metrics["note_count"] = Double(matches.count)
                row.fields["content"] = ReviewedText(suggested: matches.map(\.label).joined(separator: " → "))
            }
            return row
        }
    }

    private static func emotionTurns(_ groups: [String: [Mark]]) -> [Mark] {
        let windows = groups["emotion"] ?? []
        var result: [Mark] = []
        for (i, after) in windows.enumerated() {
            let adjacent = i > 0 && abs(windows[i-1].end-after.start) < 0.1
            // A lyric contrast also stands on its own when there is just one measured window.
            let before = adjacent ? windows[i-1] : after
            guard let a = before.metrics["arousal"], let b = after.metrics["arousal"],
                  let v = before.metrics["valence"], let w = after.metrics["valence"] else { continue }
            let moodChanged = before.emotionName != after.emotionName
            let lyrics = (groups["lyric"] ?? []).filter { $0.overlaps(after.start..<after.end) }
            let polarity = Set(lyrics.compactMap { $0.fields["lyric_polarity"]?.confirmed })
            let contrast: String?
            if polarity == ["偏明朗"] && w < 4 { contrast = "歌词表达偏明朗，音乐听感偏低沉" }
            else if polarity == ["偏低沉"] && w > 6 { contrast = "歌词表达偏低沉，音乐听感偏明朗" }
            else { contrast = nil }
            let changed = abs(b-a) >= 1 || abs(w-v) >= 1 || moodChanged
            guard changed || contrast != nil else { continue }
            // An isolated short excursion is a window observation. A following window
            // at the new level supplies independent evidence of a sustained transition.
            var persistent = false
            if i+1 < windows.count {
                let next = windows[i+1]
                if abs(after.end-next.start) < 0.1, let c = next.metrics["arousal"], let x = next.metrics["valence"] {
                    persistent = (abs(b-a) >= 1 && (b-a)*(c-a) > 0 && abs(c-a) >= abs(b-a)/2)
                        || (abs(w-v) >= 1 && (w-v)*(x-v) > 0 && abs(x-v) >= abs(w-v)/2)
                        || (moodChanged && next.emotionName == after.emotionName)
                }
            }
            let label = moodChanged ? "\(before.emotionName) → \(after.emotionName)" : (abs(b-a) >= abs(w-v) ? (b > a ? "唤醒度上升" : "唤醒度下降") : (w > v ? "效价上升" : "效价下降"))
            let lyricIDs = Set(lyrics.map(\.id))
            let interpretations = (groups["insight"] ?? []).filter { insight in
                let refs = insight.fields["content"]?.origin?.evidenceIDs ?? insight.relatedIDs ?? []
                return insight.fields["category"]?.value == "lyric" && insight.fields["content"]?.confirmed?.isEmpty == false &&
                    insight.overlaps(after.start..<after.end) && !lyricIDs.isDisjoint(with: refs)
            }
            let readings = (lyrics.compactMap { $0.fields["lyric_meaning"]?.confirmed }
                + interpretations.compactMap { $0.fields["content"]?.confirmed }).filter { !$0.isEmpty }
            var fields = ["label": ReviewedText(suggested: label), "audio_source": ReviewedText(suggested: "original")]
            fields["content"] = ReviewedText(suggested: persistent ? "听感变化延续至下一窗口" : "相邻窗口的观察，时间范围供试听核对")
            if let contrast {
                fields["label"] = ReviewedText(suggested: changed ? label : "词乐反差候选")
                fields["contrast"] = ReviewedText(suggested: contrast)
            }
            if !readings.isEmpty { fields["lyric_meaning"] = ReviewedText(suggested: readings.joined(separator: " / ")) }
            var metrics: [String: Double] = [:]
            if adjacent {
                metrics = ["before_start_s": before.start, "before_end_s": before.end, "delta_arousal": b-a, "delta_valence": w-v]
            } else {
                fields["content"] = ReviewedText(suggested: "同一范围内的原曲听感与人工歌词标注")
            }
            let sound = groups["acoustic"] ?? []
            for metric in ["short_lufs","onsets_per_s"] {
                func average(_ window: Mark) -> Double? {
                    var sum = 0.0, measured = 0.0
                    for row in sound where row.overlaps(window.start..<window.end) {
                        guard let n = row.metrics[metric] else { continue }
                        let d = min(row.end,window.end)-max(row.start,window.start)
                        sum += n*d; measured += d
                    }
                    return measured >= (window.end-window.start)/2 && measured > 0 ? sum/measured : nil
                }
                if adjacent, let left = average(before), let right = average(after) { metrics["delta_"+metric] = right-left }
            }
            var evidence = adjacent ? [before.id, after.id] : [after.id]
            if persistent { evidence.append(windows[i+1].id) }
            evidence += lyrics.map(\.id)
            evidence += interpretations.map(\.id)
            result.append(Mark(id: "turn/\(before.id)/\(after.id)", kind: "emotion_turn", start: after.start, end: after.end,
                               source: "相邻原曲情绪窗口", fields: fields, metrics: metrics,
                               relatedIDs: evidence))
        }
        return result
    }
}

private extension Mark {
    var emotionName: String { fields["label"]?.value ?? kind }
}
