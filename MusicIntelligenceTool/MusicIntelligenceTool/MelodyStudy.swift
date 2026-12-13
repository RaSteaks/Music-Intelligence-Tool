import SwiftUI

extension SongRecord {
    func melodyStudySummary(in range: ClosedRange<Double>) -> [String] {
        MelodySnapshot(song: self, range: range).summary
    }
}

private enum MelodyFacet: String, CaseIterable {
    case notes = "音程与节奏"
    case words = "字词唱法"
    case sustain = "长音与颤音"
    case glide = "滑音"
    case gap = "换气空隙"
}

private struct MelodyObservation: Identifiable {
    let id: String
    let range: ClosedRange<Double>
    let title: String
    let detail: String
}

private func pitchName(_ midi: Int) -> String {
    let names = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
    return names[(midi % 12 + 12) % 12] + String(Int(floor(Double(midi) / 12)) - 1)
}

private func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
    let i = Double(sorted.count - 1) * fraction
    let lower = Int(i)
    return sorted[lower] + (sorted[Int(ceil(i))] - sorted[lower]) * (i - Double(lower))
}

/// The roll and the report use the same saved revision. Keep measured frames
/// independent of reviewed note names so correcting a note never moves the curve.
private struct MelodySnapshot {
    struct Pitch {
        let row: Mark
        let midi: Double
        var vocal: Bool { row.fields["audio_source"]?.value == "vocals" || row.source.hasSuffix("/ vocals") }
        var source: String {
            if vocal { return "人声轨" }
            if row.fields["audio_source"]?.value == "original" || row.source.hasSuffix("/ mix") { return "原曲" }
            return row.source
        }
    }

    let grid: BeatTimeline
    let frames: [Pitch]
    let notes: [Pitch]
    let lyrics: [Mark]
    var summary: [String] = []
    var observations: [MelodyFacet: [MelodyObservation]] = [:]

    init(song: SongRecord, range: ClosedRange<Double>) {
        grid = BeatTimeline(song.marks)
        let scope = range.lowerBound..<range.upperBound
        let words = song.effectiveLyricWords.filter { $0.overlaps(scope) }
        let visible = song.deliveryMarks.filter { $0.overlaps(scope) }
        let lines = visible.filter { $0.kind == "lyric" && !$0.excludesSungText && $0.musicEvidence != nil }
        lyrics = (words + lines).sorted { $0.start < $1.start }
        frames = song.marks.compactMap { row -> Pitch? in
            guard row.kind == "pitch", row.overlaps(scope), row.analysisStale != true,
                  let midi = row.metrics["midi_pitch"] else { return nil }
            return Pitch(row: row, midi: midi)
        }.sorted { $0.row.start < $1.row.start }
        notes = visible.compactMap { row -> Pitch? in
            guard row.kind == "melody_note", let midi = MusicNotationExport.midiPitch(row) else { return nil }
            return Pitch(row: row, midi: Double(midi))
        }.sorted { $0.row.start < $1.row.start }
        guard !scope.isEmpty, !frames.isEmpty || !notes.isEmpty else { return }
        if !frames.isEmpty {
            let pitches = frames.map(\.midi).sorted()
            let low = pitchName(Int(percentile(pitches, 0.1).rounded()))
            let high = pitchName(Int(percentile(pitches, 0.9).rounded()))
            let voiced = frames.reduce(0.0) {
                $0 + min(scope.upperBound, $1.row.end) - max(scope.lowerBound, $1.row.start)
            }
            let sources = Set(frames.map(\.source)).sorted().joined(separator: "、")
            summary.append("核心音区 \(low)–\(high)（音高帧 P10–P90） · \(sources)" +
                String(format: " · 检出音高的时长占 %.1f%%", 100 * voiced / (scope.upperBound - scope.lowerBound)))
        }
        measureNotes(in: scope)
        measureWords(song, ids: Set(words.map(\.id)), in: scope)
        measureContours(coverage: song.coverage?["melody"] ?? [])
        let slides = observations[.glide]?.count ?? 0
        let gaps = observations[.gap]?.count ?? 0
        if slides + gaps > 0 {
            summary.append("待试听线索 · 滑音 \(slides) 处、人声换气空隙 \(gaps) 处。音高漏检、声部交替或分轨串音可能影响判断。")
        }
    }

    private mutating func measureWords(_ song: SongRecord, ids: Set<String>, in scope: Range<Double>) {
        let pitches = Dictionary(uniqueKeysWithValues: notes.map { ($0.row.id, $0) })
        let links = song.marks.filter { $0.kind == "word_music" && $0.start >= scope.lowerBound && $0.end <= scope.upperBound }
            .compactMap(\.musicEvidence).sorted { $0.start < $1.start }
        var multiple = 0
        for link in links {
            guard let wordID = link.relatedIDs?.first, ids.contains(wordID) else { continue }
            let sung = (link.relatedIDs ?? []).compactMap { pitches[$0] }
            guard !sung.isEmpty else { continue }
            if sung.count > 1 { multiple += 1 }
            var parts = [sung.map { pitchName(Int($0.midi)) }.joined(separator: " → ")]
            if let beat = link.metrics["bar_beat"] { parts.append(String(format: "小节内第 %.2f 拍进入", beat)) }
            if let length = link.metrics["duration_beats"] { parts.append(String(format: "持续 %.2f 拍", length)) }
            observations[.words, default: []].append(MelodyObservation(id: link.id, range: link.timeRange,
                title: link.label, detail: parts.joined(separator: " · ")))
        }
        if let matched = observations[.words] {
            summary.append("已关联音符的字词 \(matched.count) 个，其中一字或一词多音 \(multiple) 处。")
        }
    }

    private mutating func measureNotes(in scope: Range<Double>) {
        // Draw crossing notes, but exclude them from duration and interval statistics.
        let whole = notes.filter { scope.lowerBound <= $0.row.start && $0.row.end <= scope.upperBound }
        guard !whole.isEmpty else { return }
        let frameStarts = frames.map { $0.row.start }
        var intervals: [Double] = []
        var lengths: [Double] = []
        var modulations = 0
        for (index, note) in whole.enumerated() {
            let row = note.row
            let duration = row.end - row.start
            let name = pitchName(Int(note.midi))
            var detail = [note.source, String(format: "%.2f 秒", duration)]
            if index > 0 {
                let previous = whole[index - 1]
                // Match the worker's phrase break. Never infer a melodic leap from a source switch.
                if previous.source == note.source, row.start >= previous.row.end - 0.001, row.start - previous.row.end < 0.35 {
                    let delta = note.midi - previous.midi
                    intervals.append(abs(delta))
                    detail.append(String(format: "较前音 %+.0f 半音 · 起音相隔 %.2f 秒", delta, row.start - previous.row.start))
                }
            }
            if let begin = grid.coordinate(at: row.start), let beat = grid.nearestIndex(to: row.start) {
                if let end = grid.coordinate(at: row.end), end > begin {
                    lengths.append(end - begin)
                    detail.append(String(format: "%.2f 拍", end - begin))
                }
                detail.append(String(format: "距最近拍 %+.0f ms", (row.start - grid.beats[beat]) * 1_000))
            }
            observations[.notes, default: []].append(MelodyObservation(id: row.id, range: row.timeRange,
                title: name, detail: detail.joined(separator: " · ")))

            guard duration >= 0.8 else { continue }
            let first = frameStarts.partitionIndex { $0 >= row.start - 0.001 }
            let end = frameStarts.partitionIndex { $0 >= row.end }
            let samples = frames[first..<end].filter { $0.source == note.source && $0.row.end <= row.end + 0.001 }
            let covered = samples.reduce(0.0) { $0 + ($1.row.end - $1.row.start) }
            guard covered >= duration * 0.9, samples.count >= 12 else { continue }
            let pitches = samples.map(\.midi).sorted()
            let spread = 100 * (percentile(pitches, 0.9) - percentile(pitches, 0.1))
            var description = String(format: "%.2f 秒 · 音高波动 P90−P10 为 %.0f 音分", duration, spread)
            if let rate = row.metrics["vibrato_hz"] {
                description += String(format: " · 周期调制 %.1f Hz，颤音候选", rate)
                modulations += 1
            }
            observations[.sustain, default: []].append(MelodyObservation(id: row.id, range: row.timeRange,
                title: name, detail: "\(note.source) · " + description))
        }
        var rhythm = ["完整音符 \(whole.count) 个"]
        if !intervals.isEmpty {
            rhythm.append(String(format: "句内音程中位跨度 %.1f 半音", percentile(intervals.sorted(), 0.5)))
        }
        if !lengths.isEmpty {
            rhythm.append(String(format: "时值中位数 %.2f 拍（%d 个）", percentile(lengths.sorted(), 0.5), lengths.count))
        }
        summary.append(rhythm.joined(separator: " · "))
        if let held = observations[.sustain] {
            var text = "可测长音 \(held.count) 个（≥ 0.8 秒，音高覆盖 ≥ 90%）"
            if modulations > 0 { text += " · 其中 \(modulations) 个有周期调制线索" }
            summary.append(text)
        }
    }

    private mutating func measureContours(coverage: [AnalysisCoverage]) {
        guard !frames.isEmpty else { return }
        // A smooth glide needs multiple consecutive steps. A jump, missing frame or
        // changed source breaks the run even if both sides point in the same direction.
        var start = 0
        var direction = 0.0
        for i in 1...frames.count {
            let left = frames[i - 1]
            let right = i < frames.count ? frames[i] : nil
            var next = 0.0
            if let right, left.source == right.source {
                let gap = right.row.start - left.row.end
                let step = right.midi - left.midi
                if abs(gap) <= 0.001, (0.05...0.9).contains(abs(step)) {
                    next = step.sign == .minus ? -1 : 1
                }
                // No pitch is not proof of a breath. Require measured vocal coverage
                // across the silence, with no intervening mix frames or uncovered seam.
                if left.vocal, right.vocal, (0.2...1.5).contains(gap),
                   coverage.contains(where: { $0.source == "vocals" && $0.start <= left.row.end && $0.end >= right.row.start }) {
                    observations[.gap, default: []].append(MelodyObservation(id: left.row.id,
                        range: left.row.end...right.row.start, title: "换气候选",
                        detail: String(format: "人声轨 %.2f 秒无有效音高，可能是休止、辅音或漏检", gap)))
                }
            }
            guard next != direction else { continue }
            let first = frames[start]
            let delta = left.midi - first.midi
            if direction != 0, i - start >= 4, abs(delta) >= 1, left.row.end - first.row.start <= 0.75 {
                observations[.glide, default: []].append(MelodyObservation(id: first.row.id,
                    range: first.row.start...left.row.end, title: delta > 0 ? "上滑候选" : "下滑候选",
                    detail: first.source + String(format: " · %+.1f 半音 · %.2f 秒", delta, left.row.end - first.row.start)))
            }
            start = i - 1
            direction = next
        }
    }
}

struct MelodyStudy: View {
    let studio: Studio
    let song: SongRecord
    let range: ClosedRange<Double>
    @State private var result: MelodySnapshot?
    @State private var facet = MelodyFacet.notes
    @State private var start = 0.0
    @State private var span = 12.0
    @State private var displayedRange: ClosedRange<Double>?

    var body: some View {
        Group {
            if let result {
                if result.summary.isEmpty {
                    ContentUnavailableView("本段暂无有效旋律", systemImage: "pianokeys",
                        description: Text("请在「分析」中运行「主导旋律与音域」，或选择有音高的片段。"))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(result.summary, id: \.self) { text in
                                Text(text).font(.callout.monospacedDigit())
                            }
                            controls
                            MelodyRoll(studio: studio, data: result, window: window)
                            Text("色块为音符，青线为检测音高。点击音符循环试听，点击空白定位。")
                                .font(.caption).foregroundStyle(.secondary)
                            Divider()
                            observations(result)
                        }
                        .padding(.trailing, 8)
                    }
                }
            } else {
                ProgressView("整理旋律与拍位…")
            }
        }
        .task(id: "\(song.trackID)/\(song.revision)/\(range.lowerBound)/\(range.upperBound)") {
            result = nil
            // Refresh the measurements after a correction without losing the
            // current scroll position in a long performance.
            if displayedRange != range {
                displayedRange = range
                start = range.lowerBound
            }
            let snapshot = await Task.detached(priority: .userInitiated) { [song, range] in
                MelodySnapshot(song: song, range: range)
            }.value
            if !Task.isCancelled { result = snapshot }
        }
    }

    private var window: ClosedRange<Double> {
        guard span > 0 else { return range }
        let lower = max(range.lowerBound, min(start, range.upperBound - span))
        return lower...min(range.upperBound, lower + span)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    Picker("显示范围", selection: $span) {
                        Text("4 秒").tag(4.0)
                        Text("12 秒").tag(12.0)
                        Text("全部").tag(0.0)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    Button("定位播放头") { start = studio.position - span / 2 }.disabled(span == 0)
                    Button("循环本窗") { studio.audition(window) }
                    Button(studio.playing ? "暂停" : "播放") { studio.togglePlayback() }
                    if song.stems["vocals"] != nil {
                        Button(studio.stem == "vocals" ? "切回原曲" : "听人声") {
                            studio.chooseStem(studio.stem == "vocals" ? "原曲" : "vocals")
                        }
                    }
                }.controlSize(.small)
            }
            HStack {
                Text(timeRangeText(window)).font(.caption.monospacedDigit())
                if span > 0, range.upperBound - span > range.lowerBound {
                    Slider(value: Binding(get: { window.lowerBound }, set: { start = $0 }),
                           in: range.lowerBound...(range.upperBound - span))
                        .controlSize(.small).accessibilityLabel("移动钢琴卷帘窗口")
                }
            }
        }
    }

    private func observations(_ data: MelodySnapshot) -> some View {
        let rows = data.observations[facet] ?? []
        return VStack(alignment: .leading, spacing: 8) {
            Picker("旋律详情", selection: $facet) {
                ForEach(MelodyFacet.allCases, id: \.self) { part in
                    Text("\(part.rawValue) \(data.observations[part]?.count ?? 0)").tag(part)
                }
            }.pickerStyle(.menu).fixedSize()
            Group {
                switch facet {
                case .notes:
                    Text("按相邻实测拍点折算。起音偏移为音符起点减最近拍，正值表示在拍后。音高帧约 50 ms，切分和弱起也会产生偏移。")
                case .words:
                    Text("依据字词对齐、人声旋律及人工归属。可在「字词与拍点」中调整错配。")
                case .sustain:
                    Text("波动取中间 80% 音高帧的跨度。周期调制可能来自颤音、乐器或提取误差。旧记录需重跑旋律以定位到单个长音。")
                case .glide:
                    Text("同一音源中至少四帧连续同向移动，累计至少一个半音。连奏、快速经过音也可能产生相似轨迹。")
                case .gap:
                    Text("仅列出人声轨连续测量范围内 0.2 至 1.5 秒的无音高空隙。试听包含前后文，请听辨呼吸声。")
                }
            }.font(.caption).foregroundStyle(.secondary)
            if rows.isEmpty {
                Text("本段未找到符合条件的记录。").foregroundStyle(.secondary)
            }
            LazyVStack(spacing: 0) {
                ForEach(rows) { row in
                    Button {
                        start = row.range.lowerBound - span / 3
                        let padding = facet == .gap ? 0.45 : 0.15
                        studio.audition(max(range.lowerBound, row.range.lowerBound - padding)...min(range.upperBound, row.range.upperBound + padding))
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "play.circle").foregroundStyle(Tone.sound.color)
                            Text(clockText(row.range.lowerBound)).monospacedDigit()
                            Text(row.title).fontWeight(.medium)
                            Text(row.detail).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .font(.callout).padding(.vertical, 7).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("循环试听 " + timeRangeText(row.range))
                    Divider()
                }
            }
        }
    }
}

private struct MelodyRoll: View {
    let studio: Studio
    let data: MelodySnapshot
    let window: ClosedRange<Double>
    private let keys: CGFloat = 42

    var body: some View {
        GeometryReader { geometry in
            let visible = window.lowerBound..<window.upperBound
            let notes = data.notes.filter { $0.row.overlaps(visible) }
            let frames = data.frames.filter { $0.row.overlaps(visible) }
            let pitches = frames.map(\.midi) + notes.map(\.midi)
            let bottom = Int(floor(pitches.min() ?? 60)) - 1
            let top = max(bottom + 12, Int(ceil(pitches.max() ?? 71)) + 1)
            let height = (geometry.size.height - 58) / CGFloat(top - bottom + 1)
            let width = max(1, geometry.size.width - keys)
            let step = width / max(0.001, window.upperBound - window.lowerBound)
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    func x(_ time: Double) -> CGFloat { keys + (time - window.lowerBound) * step }
                    func y(_ midi: Double) -> CGFloat { 18 + (Double(top) - midi + 0.5) * height }
                    let baseline = size.height - 40
                    for midi in bottom...top {
                        let center = y(Double(midi))
                        let black = [1, 3, 6, 8, 10].contains(midi % 12)
                        let row = CGRect(x: 0, y: center - height / 2, width: size.width, height: height)
                        context.fill(Path(row), with: .color(black ? Tone.stripe.color : Tone.paper.color))
                        let key = CGRect(x: 0, y: row.minY, width: keys - 1, height: height - 0.5)
                        context.fill(Path(key), with: .color(black ? Tone.ink.color : Tone.paper.color))
                        if midi % 12 == 0 || height >= 13 {
                            let label = Text(pitchName(midi)).font(.system(size: 10).monospacedDigit())
                                .foregroundColor(black ? Tone.paper.color : Tone.ink.color)
                            context.draw(label, at: CGPoint(x: keys / 2, y: center))
                        }
                    }
                    let count = max(1, Int(width / 90))
                    for i in 0..<count {
                        let time = window.lowerBound + (window.upperBound - window.lowerBound) * Double(i) / Double(count)
                        context.draw(Text(clockText(time)).font(.caption2.monospacedDigit()),
                                     at: CGPoint(x: x(time), y: 8), anchor: .leading)
                    }
                    context.clip(to: Path(CGRect(x: keys, y: 18, width: width, height: size.height - 18)))
                    for beat in data.grid.beats where visible.contains(beat) {
                        let strong = data.grid.isDownbeat(beat)
                        let mark = CGRect(x: x(beat), y: 18, width: strong ? 1.4 : 0.7, height: baseline - 18)
                        context.fill(Path(mark), with: .color(Tone.ink.color.opacity(strong ? 0.35 : 0.12)))
                    }
                    for note in notes {
                        let rect = CGRect(x: x(note.row.start), y: y(note.midi) - height * 0.39,
                            width: max(1, x(note.row.end) - x(note.row.start) - 0.8), height: height * 0.78)
                        let tone = note.row.provenance == .confirmed ? Tone.human : Tone.machine
                        context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(tone.color.opacity(0.55)))
                    }
                    var curve = Path()
                    var previous: MelodySnapshot.Pitch?
                    for frame in frames {
                        if let previous, previous.source == frame.source,
                           abs(previous.row.end - frame.row.start) <= 0.001, abs(previous.midi - frame.midi) < 2 {
                            curve.addLine(to: CGPoint(x: x(frame.row.start), y: y(frame.midi)))
                        } else {
                            curve.move(to: CGPoint(x: x(frame.row.start), y: y(frame.midi)))
                        }
                        curve.addLine(to: CGPoint(x: x(frame.row.end), y: y(frame.midi)))
                        previous = frame
                    }
                    context.stroke(curve, with: .color(Tone.sound.color), lineWidth: 1.6)
                    for label in data.lyrics where label.overlaps(visible) {
                        let left = max(keys, x(label.start))
                        let space = min(size.width, x(label.end)) - left
                        guard space >= 10 else { continue }
                        let rect = CGRect(x: left, y: baseline + (label.kind == "word" ? 0 : 19), width: space, height: 18)
                        context.draw(Text(label.label).font(Typeface.songti(12)), in: rect)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { point in
                    guard point.x >= keys else { return }
                    let time = min(window.upperBound, window.lowerBound + (point.x - keys) / step)
                    let midi = Double(top) + 0.5 - (point.y - 18) / height
                    if let note = notes.first(where: { $0.row.start <= time && time < $0.row.end && abs($0.midi - midi) <= 0.5 }) {
                        studio.selected = note.row.id
                        studio.audition(max(window.lowerBound, note.row.start)...min(window.upperBound, note.row.end))
                    } else {
                        if studio.auditionRange != nil { studio.loop = false }
                        studio.seek(time)
                    }
                }
                MelodyCursor(studio: studio, range: window, step: step, keys: keys)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: 288)
        .accessibilityLabel("旋律钢琴卷帘，" + timeRangeText(window))
    }
}

// Keep frame-by-frame cursor updates independent of the static pitch canvas.
private struct MelodyCursor: View {
    let studio: Studio
    let range: ClosedRange<Double>
    let step: CGFloat
    let keys: CGFloat

    var body: some View {
        if range.contains(studio.cursor) {
            Rectangle().fill(Tone.human.color).frame(width: 1)
                .offset(x: keys + (studio.cursor - range.lowerBound) * step)
        }
    }
}
