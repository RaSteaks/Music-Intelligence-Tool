import Foundation

extension Array where Element == Double {
    /// First matching index in sorted times, or endIndex if all times precede the boundary.
    func partitionIndex(where matches: (Double) -> Bool) -> Int {
        var low = startIndex
        var high = endIndex
        while low < high {
            let mid = low + (high - low) / 2
            if matches(self[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}

extension Mark {
    var isBeatPoint: Bool { kind == "beat" || kind == "rhythm_beat" || kind == "downbeat" }
}

/// The ruler, snapping, click track and editor use one grid. Never interleave
/// fallback detections with a primary grid, even during a partial rhythm rerun.
struct BeatTimeline: Equatable {
    let beatKind: String
    let beats: [Double]
    let downbeats: [Double]
    // The harmonic worker can use local fallback points even when a primary
    // grid elsewhere in the song hides them from snapping and playback.
    let fallbackBeats: [Double]
    let locked: Bool

    init(_ marks: [Mark], locked: Bool = false) {
        let points = marks.filter { $0.isBeatPoint && $0.analysisStale != true }
        let primary = points.filter { $0.kind == "beat" }.map(\.start).sorted()
        fallbackBeats = points.filter { $0.kind == "rhythm_beat" }.map(\.start).sorted()
        self.locked = locked
        beatKind = primary.isEmpty ? "rhythm_beat" : "beat"
        beats = primary.isEmpty ? fallbackBeats : primary
        downbeats = points.filter { $0.kind == "downbeat" }.map(\.start).sorted()
    }

    func nearestIndex(to time: Double) -> Int? {
        guard !beats.isEmpty else { return nil }
        let right = beats.partitionIndex { $0 >= time }
        if right == 0 { return 0 }
        if right == beats.count || time - beats[right - 1] <= beats[right] - time { return right - 1 }
        return right
    }

    func isDownbeat(_ beat: Double) -> Bool {
        let index = downbeats.partitionIndex { $0 >= beat - 0.01 }
        return index < downbeats.count && downbeats[index] <= beat + 0.01
    }

    /// Mirror the harmonic worker's choice of interior chord boundaries.
    /// Empty means it uses the fixed half-second windows for this selection.
    func harmonyBeats(in range: Range<Double>) -> [Double] {
        let interior = { (time: Double) in range.lowerBound < time && time < range.upperBound }
        let primary = beatKind == "beat" ? beats.filter(interior) : []
        if locked || primary.count >= 2 { return primary }
        let local = fallbackBeats.filter(interior)
        return local.count >= 2 ? local : []
    }

    /// Beat lengths vary in live performances. Do not extrapolate over the
    /// unmeasured lead-in or tail, even if the song has a global BPM.
    func coordinate(at time: Double) -> Double? {
        let right = beats.partitionIndex { $0 > time }
        guard right > 0 else { return nil }
        let left = right - 1
        if time == beats[left] { return Double(left) }
        guard right < beats.count else { return nil }
        return Double(left) + (time - beats[left]) / (beats[right] - beats[left])
    }

    func position(at time: Double) -> String? {
        let bar = downbeats.partitionIndex { $0 > time } - 1
        guard bar >= 0 else { return nil }
        let beat = beats.partitionIndex { $0 > time } - beats.partitionIndex { $0 >= downbeats[bar] - 0.01 }
        return "第 \(bar + 1) 小节" + (beat > 0 ? "第 \(beat) 拍" : "")
    }
}

enum BeatEdit {
    case lock(Bool)
    case insert(Double)
    case move(from: Double, to: Double)
    case remove(Double)
    case downbeat(Double, enabled: Bool)
    case regroup(first: Double, count: Int, selection: Range<Double>?)
    case fill(range: Range<Double>, bpm: Double, count: Int)
}

extension SongRecord {
    mutating func editBeats(_ edit: BeatEdit) throws {
        if case .lock(false) = edit {
            beatGridLocked = nil
            return
        }
        let grid = BeatTimeline(marks)
        // A locked fallback becomes the primary input to every worker. Preserve
        // detection sources and IDs, marking only the actual edits as human.
        var points = marks.filter { $0.kind == grid.beatKind && $0.analysisStale != true }.sorted { $0.start < $1.start }
        var bars = marks.filter { $0.kind == "downbeat" && $0.analysisStale != true }
        func point(_ time: Double, kind: String = "beat") -> Mark {
            Mark(kind: kind, start: time, end: time, source: "user", startConfirmed: true, endConfirmed: true)
        }
        func index(of time: Double) throws -> Int {
            guard let index = grid.beats.firstIndex(of: time) else { throw StudioError.message("拍点已变化，请重新选择。") }
            return index
        }
        // Leave a small gap between adjacent clicks and keep beat order stable.
        func check(_ time: Double, after left: Double?, before right: Double?) throws {
            guard time >= 0, time < duration else { throw StudioError.message("拍点应位于歌曲内，不能落在曲终。") }
            if let left, time - left < 0.05 { throw StudioError.message("请与前一拍至少相隔 50 毫秒。") }
            if let right, right - time < 0.05 { throw StudioError.message("请与后一拍至少相隔 50 毫秒。") }
        }

        switch edit {
        case .lock:
            guard !points.isEmpty else { throw StudioError.message("请先添加拍点。") }
        case .insert(let time):
            let i = grid.beats.partitionIndex { $0 >= time }
            try check(time, after: i > 0 ? points[i-1].start : nil, before: i < points.count ? points[i].start : nil)
            points.insert(point(time), at: i)
        case .move(let old, let time):
            let i = try index(of: old)
            try check(time, after: i > 0 ? points[i-1].start : nil, before: i+1 < points.count ? points[i+1].start : nil)
            points[i].start = time
            points[i].end = time
            points[i].startConfirmed = true
            points[i].endConfirmed = true
            for j in bars.indices where abs(bars[j].start - old) <= 0.01 {
                bars[j].start = time
                bars[j].end = time
                bars[j].startConfirmed = true
                bars[j].endConfirmed = true
            }
        case .remove(let time):
            points.remove(at: try index(of: time))
            bars.removeAll { abs($0.start - time) <= 0.01 }
        case .downbeat(let time, let enabled):
            _ = try index(of: time)
            bars.removeAll { abs($0.start - time) <= 0.01 }
            if enabled { bars.append(point(time, kind: "downbeat")) }
        case .regroup(let first, let count, let selection):
            let start = try index(of: first)
            // With no selection, beats before bar one are a pickup. A selection
            // can instead change the meter locally without renumbering the intro.
            bars.removeAll { selection?.contains($0.start) ?? true }
            for i in stride(from: start, to: points.count, by: count) {
                let time = points[i].start
                if let selection, !selection.contains(time) { break }
                bars.append(point(time, kind: "downbeat"))
            }
        case .fill(let range, let bpm, let count):
            guard (20...400).contains(bpm), range.lowerBound >= 0, range.upperBound <= duration, !range.isEmpty else {
                throw StudioError.message("请选择有效区间，并输入 20 至 400 之间的 BPM。")
            }
            points.removeAll { range.contains($0.start) }
            bars.removeAll { range.contains($0.start) }
            let i = points.firstIndex { $0.start >= range.lowerBound } ?? points.count
            let right = i < points.count ? points[i].start : nil
            var generated: [Mark] = []
            // Compute each position from its index so rounding cannot accumulate.
            for n in 0...Int(ceil((range.upperBound - range.lowerBound) * bpm / 60)) {
                let time = range.lowerBound + Double(n) * 60 / bpm
                guard time < range.upperBound else { break }
                try check(time, after: i > 0 ? points[i-1].start : nil, before: right)
                generated.append(point(time))
                if n.isMultiple(of: count) { bars.append(point(time, kind: "downbeat")) }
            }
            points.insert(contentsOf: generated, at: i)
        }
        for i in points.indices {
            points[i].kind = "beat"
            let interval = i > 0 ? points[i].start - points[i-1].start : 0
            points[i].metrics["local_bpm"] = interval > 0 ? 60 / interval : nil
        }
        marks.removeAll { $0.isBeatPoint }
        marks += points
        marks += bars.sorted { $0.start < $1.start }
        beatGridLocked = true
    }

    mutating func invalidateBeatDependents(previous: BeatTimeline) {
        let grid = BeatTimeline(marks, locked: beatGridLocked == true)
        let changedBeats = Set(previous.beats).symmetricDifference(grid.beats)
        let oldHidden = previous.beatKind == "beat" ? previous.fallbackBeats : []
        let newHidden = grid.beatKind == "beat" ? grid.fallbackBeats : []
        let trackingChanged = previous.locked != grid.locked || previous.beatKind != grid.beatKind
        // In a sparse selection, locking can change the decoder's fallback
        // policy without moving any visible point. Check the last measured scope.
        if trackingChanged || oldHidden != newHidden {
            let harmony = completedRanges?["harmony"]?.interval ?? 0..<duration
            if previous.harmonyBeats(in: harmony) != grid.harmonyBeats(in: harmony), changedBeats.isEmpty {
                invalidateAnalysis(.harmony, kinds: ["chord"], in: harmony)
            }
            let rhythm = completedRanges?["rhythm"]?.interval ?? 0..<duration
            if grid.beats.lazy.filter(rhythm.contains).prefix(5).count < 5 {
                invalidateAnalysis(.rhythm, kinds: ["tempo", "rhythm_summary"], in: rhythm)
            }
        }
        // Several local tracker runs may remain even though completedRanges
        // only remembers the latest. Retire the spans that supplied lost points.
        if oldHidden != newHidden {
            let changed = Set(oldHidden).symmetricDifference(newHidden).sorted()
            let summaries = marks.filter { row in
                guard row.kind == "rhythm_summary", row.analysisStale != true else { return false }
                let i = changed.partitionIndex { $0 >= row.start }
                return i < changed.count && changed[i] < row.end
            }
            var spans = summaries.map { AnalysisRange(start: $0.start, end: $0.end) }
            for point in changed {
                let i = grid.beats.partitionIndex { $0 >= point }
                spans.append(AnalysisRange(start: i > 0 ? grid.beats[i - 1] : 0,
                                           end: i < grid.beats.count ? grid.beats[i] : duration))
            }
            for span in Self.mergedRanges(spans) {
                invalidateAnalysis(.rhythm, kinds: ["tempo", "rhythm_summary"], in: span.interval)
                invalidateAnalysis(.harmony, kinds: ["chord"], in: span.interval)
            }
        }
        guard !changedBeats.isEmpty || previous.downbeats != grid.downbeats else { return }

        // A boundary can change both adjacent chord windows. The key profile
        // comes from the audio itself and remains valid. Tempo windows use up
        // to eight adjacent intervals and can regroup after a single deletion.
        if let first = changedBeats.min(), let last = changedBeats.max() {
            let left = grid.beats.last { $0 < first } ?? 0
            let right = grid.beats.first { $0 > last } ?? duration
            invalidateAnalysis(.harmony, kinds: ["chord"], in: left..<right)
            invalidateAnalysis(.rhythm, kinds: ["tempo", "rhythm_summary"])
            // Pairing tolerance depends on the local beat interval. Keep the
            // remaining measured coverage available to passage comparisons.
            invalidateAnalysis(.groove, in: left..<right)
        } else {
            invalidateAnalysis(.rhythm, kinds: ["rhythm_summary"])
        }

        // Moving just a bar line changes beat numbers, not the measured attacks
        // or their pairing. Reuse the saved beat phase without re-running audio.
        for i in marks.indices where marks[i].kind == "groove_hit" && marks[i].analysisStale != true {
            let time = marks[i].start
            marks[i].metrics.removeValue(forKey: "bar_beat")
            let barIndex = grid.downbeats.partitionIndex { $0 > time } - 1
            guard barIndex >= 0, let phase = marks[i].metrics["beat_phase"],
                  let start = marks[i].metrics["beat_start_s"] else { continue }
            let bar = grid.downbeats[barIndex]
            let first = grid.beats.partitionIndex { $0 >= bar - 0.03 }
            let beat = grid.beats.partitionIndex { $0 >= start }
            if first <= beat, beat < grid.beats.count, abs(grid.beats[first] - bar) < 0.08 {
                marks[i].metrics["bar_beat"] = Double(1 + beat - first) + phase
            }
        }
    }
}
