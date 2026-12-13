import Foundation
import CryptoKit

extension SongRecord {
    static func motifSignature(_ notes: [Mark]) -> String {
        let inputs = notes.map { "\($0.id)/\($0.start)/\($0.end)/\(Double(MusicNotationExport.midiPitch($0) ?? -1))" }.joined(separator: "|")
        return SHA256.hash(data: Data(inputs.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Compare transposition-invariant pitch contours and relative inter-onset times.
    /// Sample both in note order. Adjacent candidate lengths allow a short ornament or omission.
    func motifMatches(in query: ClosedRange<Double>) throws -> [Mark] {
        guard query.lowerBound > 0 || query.upperBound < duration else { throw StudioError.message("请先选中一段乐句，在其余位置查找再现。") }
        // Keep the measured frequency in the record, but search the corrected
        // note sequence that the user hears in the roll and exports to MIDI.
        let notes = deliveryMarks.compactMap { row -> Mark? in
            guard row.kind == "melody_note", row.end > row.start, let pitch = MusicNotationExport.midiPitch(row) else { return nil }
            var effective = row
            effective.metrics["midi_note"] = Double(pitch)
            return effective
        }.sorted { $0.start < $1.start }
        let selected = notes.filter { query.contains(($0.start+$0.end)/2) }
        guard selected.count >= 3 else { throw StudioError.message("请选择至少三个已检出的旋律音符，可先运行「主导旋律与音域」。") }
        let reference = ArraySlice(selected)
        func signature(_ group: ArraySlice<Mark>) -> ([Double], [Double]) {
            let count = min(32, selected.count)
            let initial = group.first!, last = group.last!
            let duration = last.end-initial.start
            var pitch: [Double] = [], phase: [Double] = []
            for i in 0..<count {
                let position = Double(i*(group.count-1))/Double(count-1)
                let index = group.startIndex+Int(position)
                let fraction = position-Double(Int(position))
                let a = group[index], b = group[min(index+1,group.endIndex-1)]
                let value = a.metrics["midi_note"]! + fraction*(b.metrics["midi_note"]!-a.metrics["midi_note"]!)
                pitch.append(value-initial.metrics["midi_note"]!)
                phase.append((a.start + fraction*(b.start-a.start)-initial.start)/duration)
            }
            return (pitch, phase)
        }
        // Interpolation is only a coarse ranking. Verify with actual detected notes:
        // an ornament can be skipped, but it cannot create a fictitious intermediate pitch.
        func landmarks(_ group: ArraySlice<Mark>) -> [(pitch: Double, phase: Double)] {
            let first = group[group.startIndex], last = group[group.endIndex-1]
            let count = min(32, group.count)
            return (0..<count).map { i in
                let row = group[group.startIndex + i*(group.count-1)/(count-1)]
                return (row.metrics["midi_note"]! - first.metrics["midi_note"]!,
                        (row.start-first.start)/(last.end-first.start))
            }
        }
        let anchors = landmarks(reference)
        func matchedFraction(_ candidate: ArraySlice<Mark>) -> Double {
            let other = landmarks(candidate)
            var previous = Array(repeating: 0, count: other.count+1)
            for tone in anchors {
                var current = previous
                for (j, target) in other.enumerated() {
                    current[j+1] = max(previous[j+1], current[j])
                    if abs(tone.pitch-target.pitch) <= 0.75 && abs(tone.phase-target.phase) <= 0.22 {
                        current[j+1] = max(current[j+1], previous[j]+1)
                    }
                }
                previous = current
            }
            return Double(previous[other.count])/Double(max(anchors.count, other.count))
        }
        let (shape, timing) = signature(reference)
        guard (shape.max() ?? 0)-(shape.min() ?? 0) >= 1 else { throw StudioError.message("所选音符音高单一，请扩大选区以比较旋律轮廓。") }
        let span = selected.last!.end-selected[0].start
        var matches: [(score: Double, row: Mark)] = []
        for count in max(3,selected.count-1)...(selected.count+1) where count <= notes.count {
            for i in 0...(notes.count-count) {
                let group = notes[i..<(i+count)]
                let start = notes[i].start, end = notes[i+count-1].end
                guard (end <= query.lowerBound || start >= query.upperBound), (0.55...1.8).contains((end-start)/span) else { continue }
                let (pitches, phases) = signature(group)
                let intervalError = zip(shape,pitches).reduce(0.0) { $0+abs($1.0-$1.1) }/Double(shape.count)
                let rhythmError = zip(timing,phases).reduce(0.0) { $0+abs($1.0-$1.1) }/Double(shape.count)
                guard intervalError <= 1.25, rhythmError <= 0.17 else { continue }
                let concordance = matchedFraction(group)
                guard concordance >= 2.0/3.0 else { continue }
                let shift = notes[i].metrics["midi_note"]!-selected[0].metrics["midi_note"]!
                let row = Mark(id: "motif/\(query.lowerBound)/\(query.upperBound)/\(notes[i].id)/\(notes[i+count-1].id)",
                               kind: "motif_hit", start: start, end: end, source: "相对音程与音符时值检索",
                               fields: ["label": ReviewedText(suggested: "相似乐句 · \(Int(shift.rounded())) 半音")],
                               metrics: ["reference_start_s":query.lowerBound,"reference_end_s":query.upperBound,
                                         "transpose_semitones":shift,"interval_distance_semitones":intervalError,
                                         "onset_phase_error":rhythmError, "matching_note_fraction":concordance], relatedIDs: selected.map(\.id)+group.map(\.id))
                matches.append((intervalError+rhythmError*5+(1-concordance)*2+Double(abs(count-selected.count))*0.15, row))
            }
        }
        var result: [Mark] = []
        for match in matches.sorted(by: { ($0.score,$0.row.start) < ($1.score,$1.row.start) }) {
            if !result.contains(where: { $0.overlaps(match.row.start..<match.row.end) }) { result.append(match.row) }
            if result.count == 3 { break }
        }
        let byID = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0) })
        for i in result.indices {
            result[i].inputSignature = Self.motifSignature((result[i].relatedIDs ?? []).compactMap { byID[$0] })
        }
        return result
    }
}

extension Studio {
    func findMotif(in range: ClosedRange<Double>) async {
        guard let snapshot = song else { return }
        do {
            let matches = try await Task.detached(priority: .userInitiated) { try snapshot.motifMatches(in: range) }.value
            guard await edit({ doc in
                guard snapshot.trackID == doc.trackID,
                      snapshot.marks.filter({ $0.kind == "melody_note" }) == doc.marks.filter({ $0.kind == "melody_note" }) else {
                    throw StudioError.message("旋律输入已更改，请重新检索。")
                }
                doc.marks.removeAll { $0.kind == "motif_hit" && !$0.reviewed && $0.metrics["reference_start_s"] == range.lowerBound && $0.metrics["reference_end_s"] == range.upperBound }
                let retained = Set(doc.marks.filter { $0.kind == "motif_hit" }.map(\.id))
                doc.marks.append(contentsOf: matches.filter { !retained.contains($0.id) })
            }) else { return }
            if let first = matches.first { selected = first.id } else { notice = "在已有旋律覆盖范围内未找到可靠的其他出现位置。" }
        } catch { notice = error.localizedDescription }
    }
}
