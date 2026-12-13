import Foundation

/// The two formats share reviewed pitches, lyric ownership and the recording's
/// tempo map. Only the printable score rounds durations to written note values.
enum MusicNotationExport {
    private static let ppq = 480

    static func midiPitch(_ mark: Mark) -> Int? { pitch(mark)?.number }

    static func includes(_ row: Mark, duration: Double, confirmedOnly: Bool) -> Bool {
        notePitch(row, duration: duration, confirmedOnly: confirmedOnly) != nil
    }

    private struct Pitch {
        let number: Int
        let step: String
        let alter: Int
        let octave: Int

        init?(_ number: Int) {
            guard (0...127).contains(number) else { return nil }
            self.number = number
            let spelling = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"][number % 12]
            step = String(spelling.prefix(1))
            alter = spelling.hasSuffix("#") ? 1 : (spelling.hasSuffix("b") ? -1 : 0)
            octave = number / 12 - 1
        }

        init?(label: String) {
            let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = Int(text) {
                guard let pitch = Pitch(value) else { return nil }
                self = pitch
                return
            }
            let letter = text.prefix(1).uppercased()
            guard let base = ["C":0, "D":2, "E":4, "F":5, "G":7, "A":9, "B":11][letter] else { return nil }
            var suffix = text.dropFirst()
            let alteration: Int
            switch suffix.first {
            case "#", "♯": alteration = 1; suffix = suffix.dropFirst()
            case "b", "♭": alteration = -1; suffix = suffix.dropFirst()
            default: alteration = 0
            }
            guard let register = Int(suffix), (-1...9).contains(register) else { return nil }
            let value = (register + 1) * 12 + base + alteration
            guard (0...127).contains(value) else { return nil }
            number = value
            step = letter
            alter = alteration
            octave = register
        }
    }

    private static func pitch(_ mark: Mark) -> Pitch? {
        // A stale detection can still carry a fully reviewed pitch and time range.
        // musicEvidence strips its measurements so they cannot replace a correction.
        guard mark.kind == "melody_note", let note = mark.musicEvidence else { return nil }
        if let confirmed = note.fields["label"]?.confirmed { return Pitch(label: confirmed) }
        guard let midi = note.metrics["midi_note"], let number = Int(exactly: midi) else { return nil }
        return Pitch(number)
    }

    private static func notePitch(_ row: Mark, duration: Double, confirmedOnly: Bool) -> Pitch? {
        guard row.kind == "melody_note", row.start >= 0, row.end > row.start, row.end <= duration + 0.001 else { return nil }
        if confirmedOnly && !(row.startConfirmed && row.endConfirmed && row.fields["label"]?.confirmed != nil) { return nil }
        return pitch(row)
    }

    private struct Note {
        let pitch: Pitch
        let start: Int
        let end: Int
        let lyric: String?
    }

    private static func notes(_ song: SongRecord, grid: Grid, confirmedOnly: Bool) throws -> [Note] {
        var words: [String: String] = [:]
        var owners: [String: String] = [:]
        // A manual owner selects a word, but cannot override a parent line the
        // listener has since marked instrumental or unintelligible.
        for word in song.effectiveLyricWords {
            guard let field = word.fields["label"] else { continue }
            let text = confirmedOnly ? field.confirmed : field.value
            if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { words[word.id] = text }
        }
        if !confirmedOnly {
            for mark in song.marks where mark.kind == "word_music" && mark.analysisStale != true {
                guard mark.fields["label"]?.value != nil, mark.fields["content"]?.suggestionAvailable == true,
                      let ids = mark.relatedIDs, let word = ids.first, words[word] != nil else { continue }
                // Links also carry beat and line IDs. Only melody IDs are looked up below.
                for id in ids.dropFirst() { owners[id] = word }
            }
        }
        let rows = song.deliveryMarks.compactMap { row -> (Mark, Pitch)? in
            guard let pitch = notePitch(row, duration: song.duration, confirmedOnly: confirmedOnly) else { return nil }
            return (row, pitch)
        }.sorted { ($0.0.start, $0.0.id) < ($1.0.start, $1.0.id) }
        guard !rows.isEmpty else { throw StudioError.message("没有可导出的旋律音符，请核对音名和起止时间。") }
        var sung: Set<String> = []
        return rows.map { row, pitch in
            let start = grid.tick(row.start)
            let end = max(start + 1, grid.tick(min(song.duration, row.end)))
            var lyric: String?
            // An empty manual owner explicitly unlinks a syllable. A melisma
            // gets text at its first attack only, including across bar lines.
            if let id = row.fields["word_owner"]?.confirmed ?? owners[row.id], sung.insert(id).inserted {
                lyric = words[id]
            }
            return Note(pitch: pitch, start: start, end: end, lyric: lyric)
        }
    }

    private struct Meter: Equatable {
        let numerator: Int
        let denominator: Int
        let pulses: Int
        var pulseTicks: Int { ppq * 4 * numerator / denominator / pulses }
        var measureTicks: Int { pulseTicks * pulses }
    }

    private struct Bar {
        let tick: Int
        let meter: Meter?
    }

    private struct Tempo {
        let tick: Int
        let secondsPerQuarter: Double
    }

    private struct Grid {
        let times: [Double]
        var anchors: [Tempo] = []
        var tempos: [Tempo] = []
        var bars: [Bar] = []
        var description = ""

        init(_ song: SongRecord) {
            let timeline = BeatTimeline(song.marks.filter { $0.isBeatPoint && $0.fields["label"]?.rejected != true })
            let beats = timeline.beats.enumerated().compactMap { i, t in
                t >= 0 && t < song.duration && (i == 0 || t > timeline.beats[i - 1]) ? t : nil
            }
            let summaries = song.marks.filter {
                $0.kind == "rhythm_summary" && $0.start <= 0.001 && $0.end >= song.duration - 0.001
            }
            let summary = summaries.first { $0.analysisStale != true && $0.fields["label"]?.rejected != true }
            // Editing bars invalidates the old measured tempo and pulse statistics,
            // but an explicit whole-song meter remains the user's notation default.
            let confirmed = summary?.fields["meter"]?.confirmed ?? summaries.compactMap { $0.fields["meter"]?.confirmed }.first
            var signature: (top: Int, bottom: Int)?
            // Only an explicit signature supplies the denominator. Never parse
            // one of the alternatives embedded in the model's explanatory text.
            if let confirmed {
                let parts = confirmed.components(separatedBy: "/").map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2, let top = Int(parts[0]), let bottom = Int(parts[1]),
                   (1...32).contains(top), [1, 2, 4, 8, 16].contains(bottom) { signature = (top, bottom) }
            }
            let reported = summary?.metrics["beats_per_bar"].flatMap { Int(exactly: $0) }
            let count = summary?.fields["meter"]?.rejected == true ? nil : reported.flatMap { (1...32).contains($0) ? $0 : nil }
            let starts = beats.indices.filter { timeline.isDownbeat(beats[$0]) }
            let pairs = zip(starts, starts.dropFirst())
            let counts = pairs.map { $0.1 - $0.0 }
            // A 6/8 grid may mark two dotted quarters or six eighths. Prefer
            // complete bars as evidence of the pulse unit over summary statistics.
            let compound = signature.flatMap { meter -> Int? in
                guard meter.top >= 6, meter.top.isMultiple(of: 3) else { return nil }
                return meter.top / 3
            }
            let defaultMeter: Meter?
            if let signature {
                let matching = counts.first { $0 == signature.top || $0 == compound }
                let grouped = compound != nil && (matching ?? count) == compound
                defaultMeter = Meter(numerator: signature.top, denominator: signature.bottom,
                                     pulses: grouped ? signature.top / 3 : signature.top)
            } else {
                defaultMeter = count.map { Meter(numerator: $0, denominator: 4, pulses: $0) }
            }
            // Count only spans bounded by two actual downbeats. Neither the
            // pickup nor the trailing fragment establishes a local meter change.
            var localMeter = false
            var changes: [Int: Meter] = [:]
            for (first, next) in pairs {
                let pulses = next - first
                guard (1...32).contains(pulses) else { continue }
                if let signature, pulses == signature.top || pulses == compound {
                    changes[first] = Meter(numerator: signature.top, denominator: signature.bottom, pulses: pulses)
                    continue
                }
                let grouped = defaultMeter?.pulses != defaultMeter?.numerator
                changes[first] = Meter(numerator: grouped ? pulses * 3 : pulses,
                                       denominator: signature?.bottom ?? 4, pulses: pulses)
                if signature != nil { localMeter = true }
            }
            if localMeter, let last = starts.last { changes[last] = defaultMeter }
            var current = starts.first.flatMap { changes[$0] } ?? defaultMeter
            let bpm = [song.bpm, summary?.metrics["tempo_bpm"]].compactMap { $0 }.first { (1...2400).contains($0) }
            let period = beats.count >= 2 ? beats[1] - beats[0] : 60 / (bpm ?? 60)
            let firstSeconds = period * Double(ppq) / Double(current?.pulseTicks ?? ppq)
            times = beats.isEmpty ? [0] : beats
            var tick = Int((times[0] * Double(ppq) / firstSeconds).rounded())
            var seconds = firstSeconds
            for i in times.indices {
                if let change = changes[i] { current = change }
                if timeline.isDownbeat(times[i]) { bars.append(Bar(tick: tick, meter: current)) }
                let length = current?.pulseTicks ?? ppq
                if i + 1 < times.count { seconds = (times[i + 1] - times[i]) * Double(ppq) / Double(length) }
                anchors.append(Tempo(tick: tick, secondsPerQuarter: seconds))
                if tempos.last.map({ abs($0.secondsPerQuarter - seconds) > 0.0000005 }) ?? true {
                    tempos.append(Tempo(tick: i == 0 ? 0 : tick, secondsPerQuarter: seconds))
                }
                tick += length
            }
            if bars.isEmpty { bars.append(Bar(tick: 0, meter: current)) }
            if beats.count >= 2 { description = "按拍点变速，首尾沿用相邻拍速。" }
            else if let bpm { description = String(format: "按全曲参考速度 %.2f BPM 记谱。", bpm) }
            else { description = "无可用拍速，以每秒一拍作为时间参照。" }
            if let signature, localMeter {
                description += "全曲参考 \(signature.top)/\(signature.bottom)。局部变拍按完整小节内的拍点数推断，沿用参考分母。"
            } else if signature == nil {
                description += bars.contains { $0.meter != nil } ? "按检测拍数分小节，四分音符为记谱假设。" : "拍号未知，按自由拍记谱。"
            }
        }

        func tick(_ seconds: Double) -> Int {
            let i = max(0, times.partitionIndex { $0 > seconds } - 1)
            let delta = (seconds - times[i]) * Double(ppq) / anchors[i].secondsPerQuarter
            return max(0, anchors[i].tick + Int(delta.rounded()))
        }
    }

    static func midi(song: SongRecord, confirmedOnly: Bool) throws -> Data {
        let grid = Grid(song)
        let melody = try notes(song, grid: grid, confirmedOnly: confirmedOnly)
        var events: [(tick: Int, bytes: [UInt8])] = []
        func variableLength(_ value: Int) -> [UInt8] {
            var bytes = [UInt8(value & 0x7F)]
            var remaining = value >> 7
            while remaining > 0 {
                bytes.append(UInt8(remaining & 0x7F) | 0x80)
                remaining >>= 7
            }
            return Array(bytes.reversed())
        }
        func text(_ value: String, type: UInt8, at tick: Int) {
            let bytes = Array(value.utf8)
            events.append((tick, [0xFF, type] + variableLength(bytes.count) + bytes))
        }
        text("Melody", type: 0x03, at: 0)
        text(grid.description, type: 0x01, at: 0)
        for tempo in grid.tempos {
            let micros = Int((tempo.secondsPerQuarter * 1_000_000).rounded())
            guard (1...0xFFFFFF).contains(micros) else {
                throw StudioError.message("拍点间隔超出 MIDI 速度范围，请先核对拍网。")
            }
            events.append((tempo.tick, [0xFF, 0x51, 3, UInt8(micros >> 16), UInt8((micros >> 8) & 255), UInt8(micros & 255)]))
        }
        var previous: Meter?
        for bar in grid.bars {
            guard let meter = bar.meter, meter != previous else { continue }
            // A compound whole-note pulse would require 288 MIDI clocks. In
            // that case the click field can only describe its subdivisions.
            let clocks = 24 * meter.pulseTicks / ppq
            events.append((bar.tick, [0xFF, 0x58, 4, UInt8(meter.numerator),
                                     UInt8(meter.denominator.trailingZeroBitCount), UInt8(clocks > 255 ? clocks / 3 : clocks), 8]))
            previous = meter
        }
        var ends: [Int: Int] = [:]
        for note in melody {
            let key = UInt8(note.pitch.number)
            guard note.start >= (ends[note.pitch.number] ?? 0) else {
                throw StudioError.message("同一音高的旋律音符互相重叠，请先调整起止时间。")
            }
            ends[note.pitch.number] = note.end
            if let lyric = note.lyric { text(lyric, type: 0x05, at: note.start) }
            events.append((note.start, [0x90, key, 88]))
            events.append((note.end, [0x80, key, 0]))
        }
        // A stable sort retains note-off before the next attack of the same key.
        // Type 0 keeps tempo, lyrics and the single melody channel on one track.
        events.append((max(grid.tick(song.duration), ends.values.max() ?? 0), [0xFF, 0x2F, 0]))
        var track = Data()
        var tick = 0
        for event in events.sorted(by: { $0.tick < $1.tick }) {
            guard event.tick - tick <= 0x0FFFFFFF else { throw StudioError.message("事件间隔超出 MIDI 可表示的范围。") }
            track.append(contentsOf: variableLength(event.tick - tick))
            track.append(contentsOf: event.bytes)
            tick = event.tick
        }
        var file = Data("MThd".utf8)
        file.append(contentsOf: [0, 0, 0, 6, 0, 0, 0, 1, UInt8(ppq >> 8), UInt8(ppq & 255)])
        file.append(Data("MTrk".utf8))
        var size = UInt32(track.count).bigEndian
        withUnsafeBytes(of: &size) { file.append(contentsOf: $0) }
        file.append(track)
        return file
    }

    static func musicXML(song: SongRecord, confirmedOnly: Bool) throws -> Data {
        let grid = Grid(song)
        let melody = try Self.notes(song, grid: grid, confirmedOnly: confirmedOnly)
        var last = 0
        for note in melody {
            guard note.start >= last else {
                throw StudioError.message("单声部乐谱中有重叠的旋律音符，请先调整起止时间。")
            }
            guard (0...9).contains(note.pitch.octave) else { throw StudioError.message("音符超出 MusicXML 的八度范围，可改用 MIDI。") }
            last = note.end
        }
        // Choose the coarsest resolution that retains every attack. Rounding
        // absolute boundaries once keeps adjacent notes contiguous at all tempi.
        func rounded(_ tick: Int, _ divisions: Int) -> Int { (tick * divisions + ppq / 2) / ppq }
        guard let divisions = [8, 16, 32].first(where: { d in
            melody.allSatisfy { rounded($0.start, d) < rounded($0.end, d) }
        }) else { throw StudioError.message("旋律中有短于可记谱精度的音符，请调整时值或改用 MIDI。") }
        let notes = melody.map {
            Note(pitch: $0.pitch, start: rounded($0.start, divisions), end: rounded($0.end, divisions), lyric: $0.lyric)
        }
        let end = max(rounded(grid.tick(song.duration), divisions), rounded(last, divisions))
        let firstBar = rounded(grid.bars[0].tick, divisions)
        var meter = grid.bars[0].meter
        let initialLength = rounded(meter?.measureTicks ?? ppq * 4, divisions)
        let pickup = firstBar % initialLength
        var measure = pickup == 0 ? 1 : 0
        var barIndex = 0, tempoIndex = 0, noteIndex = 0
        var cursor = 0
        let title = URL(fileURLWithPath: song.path).deletingPathExtension().lastPathComponent
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <score-partwise version="4.0">
        <work><work-title>\(escaped(title))</work-title></work>
        <part-list><score-part id="P1"><part-name>Melody</part-name></score-part></part-list>
        <part id="P1">
        """
        while cursor < end {
            let previous = meter
            while barIndex < grid.bars.count, rounded(grid.bars[barIndex].tick, divisions) <= cursor {
                meter = grid.bars[barIndex].meter
                barIndex += 1
            }
            let length = rounded(meter?.measureTicks ?? ppq * 4, divisions)
            let boundary = barIndex < grid.bars.count ? rounded(grid.bars[barIndex].tick, divisions) : end
            let stop = min(end, boundary, cursor == 0 && pickup > 0 ? pickup : cursor + length)
            let partial = stop - cursor < length || meter == nil
            xml += "\n<measure number=\"\(measure)\"\(partial ? " implicit=\"yes\"" : "")>"
            if cursor == 0 || previous != meter {
                xml += "<attributes>"
                if cursor == 0 { xml += "<divisions>\(divisions)</divisions>" }
                if let meter {
                    xml += "<time><beats>\(meter.numerator)</beats><beat-type>\(meter.denominator)</beat-type></time>"
                } else {
                    xml += "<time><senza-misura/></time>"
                }
                if cursor == 0 { xml += "<clef><sign>G</sign><line>2</line></clef>" }
                xml += "</attributes>"
            }
            if cursor == 0 {
                xml += "<direction><direction-type><words>\(grid.description)</words></direction-type></direction>"
            }
            while tempoIndex < grid.tempos.count {
                let tempo = grid.tempos[tempoIndex]
                let position = rounded(tempo.tick, divisions)
                guard position < stop else { break }
                let bpm = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), 60 / tempo.secondsPerQuarter)
                xml += "<sound tempo=\"\(bpm)\"><offset>\(position - cursor)</offset></sound>"
                tempoIndex += 1
            }
            let start = cursor
            while cursor < stop {
                let upcoming = noteIndex < notes.count ? notes[noteIndex] : nil
                let note = upcoming.flatMap { $0.start <= cursor ? $0 : nil }
                let limit = min(stop, note?.end ?? upcoming?.start ?? stop)
                if note == nil && cursor == start && limit == stop && !partial {
                    xml += "<note><rest measure=\"yes\"/><duration>\(length)</duration></note>"
                } else {
                    xml += notation(note, from: cursor, to: limit, divisions: divisions)
                }
                cursor = limit
                if note?.end == limit { noteIndex += 1 }
            }
            xml += "</measure>"
            measure += 1
        }
        return Data((xml + "\n</part></score-partwise>\n").utf8)
    }

    private static func notation(_ note: Note?, from start: Int, to end: Int, divisions: Int) -> String {
        let names = ["whole", "half", "quarter", "eighth", "16th", "32nd", "64th", "128th"]
        var result = ""
        var cursor = start
        while cursor < end {
            var index = 0, length = divisions * 4
            while length > end - cursor { index += 1; length /= 2 }
            let dotted = length > 1 && length + length / 2 <= end - cursor
            if dotted { length += length / 2 }
            result += "<note>"
            var ties: [String] = []
            if let note {
                let pitch = note.pitch
                result += "<pitch><step>\(pitch.step)</step>"
                if pitch.alter != 0 { result += "<alter>\(pitch.alter)</alter>" }
                result += "<octave>\(pitch.octave)</octave></pitch>"
                if note.start < cursor { ties.append("stop") }
                if note.end > cursor + length { ties.append("start") }
            } else {
                result += "<rest/>"
            }
            result += "<duration>\(length)</duration>"
            for tie in ties { result += "<tie type=\"\(tie)\"/>" }
            result += "<type>\(names[index])</type>"
            if dotted { result += "<dot/>" }
            if !ties.isEmpty {
                result += "<notations>"
                for tie in ties { result += "<tied type=\"\(tie)\"/>" }
                result += "</notations>"
            }
            if let note, cursor == note.start, let lyric = note.lyric {
                result += "<lyric><text>\(escaped(lyric))</text></lyric>"
            }
            result += "</note>"
            cursor += length
        }
        return result
    }

    private static func escaped(_ text: String) -> String {
        var valid = ""
        for scalar in text.unicodeScalars {
            if scalar.value < 32 && ![9, 10, 13].contains(scalar.value) { continue }
            if scalar.value != 0xFFFE && scalar.value != 0xFFFF { valid.unicodeScalars.append(scalar) }
        }
        return valid.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}
