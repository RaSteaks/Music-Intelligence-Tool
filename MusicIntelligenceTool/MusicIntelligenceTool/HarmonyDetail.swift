import Foundation
import SwiftUI

/// Derived from the current reviewed marks for both the inspector and the report.
/// Never write these hypotheses back to the user's chord or degree fields.
struct HarmonyReading: Codable, Equatable, Sendable {
    let chordID: String
    let start: Double
    let end: Double
    let label: String
    let reference: String?
    let function: String?
    let cadence: String?
    let secondaryDominant: String?
    let borrowing: String?
    let bass: String?
    let commonTones: String?
    let rhythm: String
    let evidenceIDs: [String]
    let previous: String?
    let next: String?
    let listenStart: Double
    let listenEnd: Double

    var summary: String {
        [reference, function, cadence, secondaryDominant, borrowing, bass, commonTones, rhythm]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

struct ChordSymbol {
    let root: Int
    let quality: String
    let slash: String?
    private static let intervals = [
        "": [0, 4, 7], "m": [0, 3, 7], "7": [0, 4, 7, 10], "m7": [0, 3, 7, 10],
        "maj7": [0, 4, 7, 11], "dim": [0, 3, 6], "aug": [0, 4, 8],
        "sus2": [0, 2, 7], "sus4": [0, 5, 7]
    ]
    var pitchClasses: Set<Int> { Set(Self.intervals[quality, default: []].map { (root + $0) % 12 }) }

    init?(_ label: String) {
        guard let (root, suffix) = SongRecord.pitchClass(label.trimmingCharacters(in: .whitespaces)) else { return nil }
        let parts = suffix.split(separator: "/", omittingEmptySubsequences: false)
        guard let first = parts.first, parts.count <= 2 else { return nil }
        let quality = String(first)
        guard Self.intervals[quality] != nil else { return nil }
        if parts.count == 2 {
            guard let (_, rest) = SongRecord.pitchClass(String(parts[1])), rest.isEmpty else { return nil }
        }
        self.root = root
        self.quality = quality
        slash = parts.count == 2 ? String(parts[1]) : nil
    }
}

private struct Tonality: Equatable {
    let tonic: Int
    let minor: Bool

    // Match the third and seventh as well as the root. For example, C7 in C
    // major may lead to IV, whereas Cmaj7 alone has no dominant seventh.
    func role(_ chord: ChordSymbol) -> (degree: String, function: String)? {
        switch (minor, (chord.root - tonic + 12) % 12, chord.quality) {
        case (false, 0, ""), (false, 0, "maj7"): return ("I", "主功能")
        case (true, 0, "m"), (true, 0, "m7"): return ("i", "主功能")
        case (false, 2, "m"), (false, 2, "m7"): return ("ii", "属前功能")
        case (true, 2, "dim"): return ("ii°", "属前功能")
        case (false, 4, "m"), (false, 4, "m7"): return ("iii", "中音和弦，功能待听")
        case (true, 3, ""), (true, 3, "maj7"): return ("III", "关系大调主和弦，功能待听")
        case (false, 5, ""), (false, 5, "maj7"): return ("IV", "下属功能")
        case (true, 5, "m"), (true, 5, "m7"): return ("iv", "下属功能")
        case (_, 7, ""), (_, 7, "7"): return ("V", "属功能")
        case (true, 7, "m"), (true, 7, "m7"): return ("v", "自然小调五级，缺少导音")
        case (false, 9, "m"), (false, 9, "m7"): return ("vi", "下中音和弦，功能待听")
        case (true, 8, ""), (true, 8, "maj7"): return ("VI", "下中音和弦，功能待听")
        case (true, 10, ""), (true, 10, "7"): return ("VII", "自然小调七级，功能待听")
        case (_, 11, "dim"): return ("vii°", "导音和弦，属功能")
        default: return nil
        }
    }
}

private struct ChordEvent {
    let mark: Mark
    let symbol: ChordSymbol?

    var lowNote: (pitch: Int, text: String)? {
        guard let symbol else { return nil }
        if let slash = symbol.slash, let (pitch, _) = SongRecord.pitchClass(slash) {
            return (pitch, slash + "（斜线标记）")
        }
        // A new chord name supersedes the old template's bass assignment.
        guard mark.fields["label"]?.suggested == mark.label, let pitch = mark.metrics["bass_pc"],
              let index = Int(exactly: pitch), (0..<12).contains(index) else { return nil }
        let notes = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
        return (index, notes[index] + "（低频峰）")
    }
}

private struct HarmonyContext {
    let chords: [ChordEvent]
    let keys: [Mark]
    let endings: [Mark]
    let grid: BeatTimeline
    let beatIDs: [String]
    let bars: [Mark]

    init(_ marks: [Mark]) {
        let relevant = marks.compactMap { row -> Mark? in
            guard ["chord", "key", "key_region", "section", "melody_phrase"].contains(row.kind),
                  row.start < row.end, let valid = row.musicEvidence else { return nil }
            // A legacy key profile of unknown scope cannot establish a local tonic.
            if row.kind == "key_region", row.source == "librosa key profile", valid.metrics["aggregate_key"] == nil {
                return nil
            }
            return valid
        }
        chords = relevant.filter { $0.kind == "chord" && $0.fields["label"]?.value != nil }
            .sorted { ($0.start, $0.end, $0.id) < ($1.start, $1.end, $1.id) }
            .map { ChordEvent(mark: $0, symbol: ChordSymbol($0.label)) }
        keys = relevant.filter { $0.kind == "key" || $0.kind == "key_region" }
        endings = relevant.filter { $0.kind == "melody_phrase" || ($0.kind == "section" && $0.source != "initial") }
        let timeline = BeatTimeline(marks)
        grid = timeline
        beatIDs = marks.filter { $0.kind == timeline.beatKind && $0.analysisStale != true }
            .sorted { $0.start < $1.start }.map(\.id)
        bars = marks.filter { $0.kind == "downbeat" && $0.analysisStale != true }.sorted { $0.start < $1.start }
    }

    /// Never pick one side of a modulation for a chord spanning conflicting
    /// regions. A partial local reference also blocks a fallback to the full key.
    func reference(for mark: Mark) -> (key: Tonality, text: String, ids: [String])? {
        let covering = keys.filter { $0.overlaps(mark.start..<mark.end) }
        let local = covering.filter { $0.kind == "key_region" && $0.metrics["aggregate_key"] != 1 }
        let selection = covering.filter { $0.kind == "key_region" && $0.metrics["aggregate_key"] == 1 }
        let options: [Mark]
        let scope: String
        if !local.isEmpty {
            options = local
            scope = "局部"
        } else if !selection.isEmpty {
            options = selection
            scope = "选区"
        } else {
            options = covering
            scope = "全曲"
        }
        let manual = options.filter { $0.fields["label"]?.confirmed != nil }
        let chosen = (manual.isEmpty ? options : manual).sorted { $0.start < $1.start }
        guard let first = chosen.first, Set(chosen.map(\.label)).count == 1,
              let (tonic, suffix) = SongRecord.pitchClass(first.label) else { return nil }
        var cursor = mark.start
        for item in chosen {
            guard item.start <= cursor else { return nil }
            cursor = max(cursor, item.end)
        }
        let mode = suffix.trimmingCharacters(in: .whitespaces)
        guard cursor >= mark.end, ["major", "minor", "大调", "小调", "m"].contains(mode) else { return nil }
        let key = Tonality(tonic: tonic, minor: ["minor", "小调", "m"].contains(mode))
        let text = scope + " " + first.label + (manual.isEmpty ? "（估计）" : "（已确认）")
        return (key, text, chosen.map(\.id))
    }

    func rhythm(at index: Int, evidence: inout [String]) -> String {
        let chord = chords[index].mark
        var parts = [String(format: "持续 %.2f 秒", chord.end - chord.start)]
        let beats = grid.beats
        let left = beats.partitionIndex { $0 > chord.start } - 1
        let right = beats.partitionIndex { $0 >= chord.end }
        if left >= 0, right < beats.count, left < right,
           beats[left + 1] > beats[left], beats[right] > beats[right - 1] {
            let pickup = (chord.start - beats[left]) / (beats[left + 1] - beats[left])
            let tail = (beats[right] - chord.end) / (beats[right] - beats[right - 1])
            parts.append(String(format: "%.2f 拍", Double(right - left) - pickup - tail))
            evidence += beatIDs[left...right]
        }

        // Only count changes inside a fully covered bar. Inversions alone do
        // not count, and the chord on the first beat is the starting harmony.
        let bar = grid.downbeats.partitionIndex { $0 > chord.start } - 1
        if bar >= 0, bar + 1 < bars.count {
            let start = bars[bar].start, end = bars[bar + 1].start
            var lo = index, hi = index
            while lo > 0 && chords[lo - 1].mark.end > start { lo -= 1 }
            while hi + 1 < chords.count && chords[hi + 1].mark.start < end { hi += 1 }
            let span = chords[lo...hi]
            if chords[lo].mark.start <= start, chords[hi].mark.end >= end,
               span.allSatisfy({ $0.symbol != nil }),
               zip(span, span.dropFirst()).allSatisfy({ abs($0.0.mark.end - $0.1.mark.start) < 0.001 }) {
                let changes = zip(span, span.dropFirst()).filter {
                    $0.0.symbol?.root != $0.1.symbol?.root || $0.0.symbol?.quality != $0.1.symbol?.quality
                }.count
                parts.append("起始小节内换和弦 \(changes) 次（不计转位）")
                evidence += [bars[bar].id, bars[bar + 1].id] + span.map(\.mark.id)
            }
        }
        return parts.joined(separator: " · ")
    }

    func reading(at index: Int) -> HarmonyReading {
        let event = chords[index], chord = event.mark
        let ref = reference(for: chord)
        var evidence = [chord.id] + (ref?.ids ?? [])
        // A gap, an overlap or an unparsed label interrupts the progression.
        func neighbor(_ offset: Int) -> ChordEvent? {
            let i = index + offset
            guard chords.indices.contains(i), event.symbol != nil, chords[i].symbol != nil else { return nil }
            let gap = offset < 0 ? chord.start - chords[i].mark.end : chords[i].mark.start - chord.end
            guard abs(gap) < 0.001 else { return nil }
            return chords[i]
        }
        let before = neighbor(-1), after = neighbor(1)
        if let before { evidence.append(before.mark.id) }
        if let after { evidence.append(after.mark.id) }
        var function: String?, cadence: String?, secondary: String?, borrowing: String?, bass: String?
        if let ref, let symbol = event.symbol {
            let key = ref.key
            if let role = key.role(symbol) {
                let suffix = ["7": "7", "m7": "7", "maj7": "maj7"][symbol.quality] ?? ""
                function = "\(role.degree)\(suffix) · \(role.function)" + (role.function.hasSuffix("待听") ? "" : "候选")
                if let before, let previous = before.symbol, let origin = reference(for: before.mark),
                   origin.key == key, let from = key.role(previous),
                   let boundary = endings.first(where: {
                       $0.start < chord.start && $0.end > chord.start && $0.end <= chord.end + 0.001
                   }) {
                    let type: String?
                    switch (from.degree, role.degree) {
                    case ("V", "I"), ("V", "i"): type = "正格终止"
                    case ("IV", "I"), ("iv", "i"): type = "变格终止"
                    case ("V", "vi"), ("V", "VI"): type = "阻碍终止"
                    case ("I", "V"), ("i", "V"), ("ii", "V"), ("ii°", "V"), ("IV", "V"), ("iv", "V"): type = "半终止"
                    default: type = nil
                    }
                    if let type {
                        let edge = boundary.kind == "section" ? "段末" : "旋律句末"
                        cadence = "\(type)候选 · \(before.mark.label) → \(chord.label) · \(edge)"
                        evidence += origin.ids + [boundary.id]
                    }
                }
            } else if ["", "7"].contains(symbol.quality), let after, let target = after.symbol,
                      (symbol.root - target.root + 12) % 12 == 7, target.root != key.tonic,
                      let destination = reference(for: after.mark), destination.key == key,
                      let role = key.role(target), target.quality != "dim" {
                let dominant = symbol.quality == "7" ? "V7" : "V"
                secondary = "副属候选 \(dominant)/\(role.degree) · \(chord.label) → \(after.mark.label)"
                evidence += destination.ids
            } else if let role = Tonality(tonic: key.tonic, minor: !key.minor).role(symbol) {
                let parallel = key.minor ? "同主音大调" : "同主音小调"
                borrowing = "借用候选 · \(parallel)的 \(role.degree) 级"
            }
        }
        if let note = event.lowNote {
            if let previous = before?.lowNote {
                let delta = abs(previous.pitch - note.pitch)
                bass = "低音线索 \(previous.text) → \(note.text) · 音级最短距离 \(min(delta, 12 - delta)) 半音"
            } else {
                bass = "低音线索 " + note.text
            }
        }
        // Common pitch classes do not imply a particular voice sustained a note.
        var commonTones: String?
        if let previous = before?.symbol, let current = event.symbol {
            let names = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
            let shared = previous.pitchClasses.intersection(current.pitchClasses).sorted().map { names[$0] }
            commonTones = "与前一和弦的共同音级 · " + (shared.isEmpty ? "无" : shared.joined(separator: "、"))
        }
        let rhythm = self.rhythm(at: index, evidence: &evidence)
        var seen = Set<String>()
        return HarmonyReading(chordID: chord.id, start: chord.start, end: chord.end, label: chord.label,
                              reference: ref?.text, function: function, cadence: cadence, secondaryDominant: secondary,
                              borrowing: borrowing, bass: bass, commonTones: commonTones, rhythm: rhythm,
                              evidenceIDs: evidence.filter { seen.insert($0).inserted },
                              previous: before?.mark.label, next: after?.mark.label, listenStart: before?.mark.start ?? chord.start,
                              listenEnd: after?.mark.end ?? chord.end)
    }
}

extension SongRecord {
    func harmonyReadings(for chordID: String? = nil) -> [HarmonyReading] {
        guard marks.contains(where: { $0.kind == "chord" }) else { return [] }
        let ignored = supersededMusicIDs
        let context = HarmonyContext(ignored.isEmpty ? marks : marks.filter { !ignored.contains($0.id) })
        return context.chords.indices.compactMap { index in
            if let chordID, context.chords[index].mark.id != chordID { return nil }
            return context.reading(at: index)
        }
    }
}

struct HarmonyDetail: View {
    let song: SongRecord
    let chord: Mark
    var onAudition: ((ClosedRange<Double>) -> Void)? = nil

    var body: some View {
        if let entry = (song.harmonyAnalysis ?? song.harmonyReadings(for: chord.id)).first(where: { $0.chordID == chord.id }) {
            VStack(alignment: .leading, spacing: 6) {
                Text([entry.previous, entry.label, entry.next].compactMap { $0 }.joined(separator: " → "))
                    .font(.headline)
                if let key = entry.reference {
                    Text(key)
                    if let function = entry.function { Text(function) }
                    if let cadence = entry.cadence { Text(cadence) }
                    if let secondary = entry.secondaryDominant { Text(secondary) }
                    if let borrowing = entry.borrowing { Text(borrowing) }
                } else {
                    Text("当前和弦缺少覆盖完整且一致的参照调，暂不推断功能。").foregroundStyle(.secondary)
                }
                Text(entry.rhythm)
                if let commonTones = entry.commonTones { Text(commonTones) }
                if let bass = entry.bass {
                    Text(bass)
                    Text("音级线索无法确定实际八度、声部及移动方向。").font(.caption).foregroundStyle(.secondary)
                }
                if let onAudition, entry.previous != nil || entry.next != nil {
                    Button("试听相邻和弦", systemImage: "play.fill") {
                        onAudition(entry.listenStart...entry.listenEnd)
                    }
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
