import SwiftUI

enum WorkspaceView: String, CaseIterable {
    case timeline = "波形编辑"
    case structure = "结构分析"
    case harmony = "和声研究"
    case melody = "旋律演唱"
    case arrangement = "编曲拆解"
    case comparison = "版本对照"
    case review = "人工校对"

    var icon: String {
        switch self {
        case .timeline: "waveform"
        case .structure: "rectangle.split.3x1"
        case .harmony: "music.quarternote.3"
        case .melody: "pianokeys"
        case .arrangement: "square.grid.3x3"
        case .comparison: "rectangle.split.2x1"
        case .review: "checklist"
        }
    }

    var category: String {
        switch self {
        case .harmony: "chord"
        case .melody: "melody"
        case .comparison: "repetition"
        default: "section"
        }
    }

    var tracks: Set<String> {
        switch self {
        case .structure: ["section", "downbeat", "repetition", "emotion", "note"]
        case .harmony: ["section", "chord", "beat", "downbeat", "pitch"]
        case .melody: ["section", "pitch", "beat", "lyric", "word"]
        case .arrangement: ["section", "event", "acoustic", "groove_hit", "note"]
        case .comparison: ["section", "downbeat", "repetition", "lyric", "chord"]
        case .review: ["section", "lyric", "word", "note", "event"]
        case .timeline: ["section", "note"]
        }
    }
}

/// Energy activity and named instruments deliberately use different rows.
/// A missing stem stays blank; no instrument identity is inferred from a stem.
struct ArrangementStudy: View {
    let studio: Studio
    let song: SongRecord
    let onSelect: (Mark) -> Void
    @State private var instrument = ""
    @State private var role = "主奏"
    @State private var focusedSection: String?
    private let sources: [CloudAudioSource] = [.vocals, .drums, .bass, .other]

    var body: some View {
        let sections = song.sections
        let parts = song.marks.filter { $0.kind == "note" && $0.fields["part_role"]?.confirmed != nil && !$0.label.isEmpty }
        let focus = sections.first { $0.id == focusedSection } ?? sections.first
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("声部与段落").font(.headline)
                Text("点段名试听原曲，点声部格独听分轨。上行为实测范围内的活动占比，下行为测量覆盖。")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 5, verticalSpacing: 5) {
                        GridRow {
                            Text("活动占比").font(.caption)
                            ForEach(sections) { section in
                                Button {
                                    audition(section, source: .original)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(section.label).lineLimit(1)
                                        Text(clockText(section.start)).font(.caption.monospacedDigit())
                                    }.frame(width: 92, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(focus?.id == section.id ? Tone.sound.color : .primary)
                            }
                        }
                        ForEach(sources) { source in
                            GridRow {
                                Text(source.title).font(.caption)
                                ForEach(sections) { section in
                                    activityCell(section, source: source)
                                }
                            }
                        }
                        GridRow {
                            Text("平均活动轨数").font(.caption)
                            ForEach(sections) { section in
                                let value = song.sectionAnalyses?[section.id]?.metrics["mean_active_stems"]
                                Text(value.map { String(format: "%.2f / 4", $0) } ?? "—")
                                    .monospacedDigit().frame(width: 92).help("仅在四条分轨均覆盖整个段落时计算")
                            }
                        }
                        ForEach(Array(Set(parts.map(\.label))).sorted(), id: \.self) { name in
                            GridRow {
                                Label(name, systemImage: "pencil").lineLimit(1).frame(maxWidth: 100)
                                ForEach(sections) { section in
                                    let tags = parts.filter { $0.label == name && $0.overlaps(section.start..<section.end) }
                                    let roles = Set(tags.compactMap { $0.fields["part_role"]?.confirmed }).sorted()
                                    Button(roles.isEmpty ? "—" : roles.joined(separator: "、")) {
                                        if let part = tags.first { onSelect(part); studio.audition(part.timeRange) }
                                    }
                                    .frame(width: 92).buttonStyle(.plain).foregroundStyle(Tone.human.color)
                                    .disabled(tags.isEmpty)
                                }
                            }
                        }
                    }.font(.callout)
                }
                Text("未测量的轨道请先运行「结构 · 节拍 · 分轨」和「声部活动与停顿」。串音、残响可能影响活动判断。")
                    .font(.caption).foregroundStyle(.secondary)
                if let section = focus {
                    Divider()
                    let metrics = song.sectionAnalyses?[section.id]?.metrics ?? [:]
                    sectionDetails(section, metrics: metrics)
                    Divider()
                    manualPart(section)
                    ForEach(parts.filter { $0.overlaps(section.start..<section.end) }) { part in
                        Button("\(part.label) · \(part.fields["part_role"]?.confirmed ?? "") · \(timeRangeText(part.timeRange))") {
                            onSelect(part)
                        }.buttonStyle(.link)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 8)
        }
        .onAppear { focusedSection = selectedSection }
        .onChange(of: studio.selected) { focusedSection = selectedSection }
        .controlSize(.small)
    }

    private var selectedSection: String? {
        guard let row = studio.row else { return nil }
        return song.sections.first { $0.start <= row.start && row.start < $0.end }?.id
    }

    private func audition(_ section: Mark, source: CloudAudioSource) {
        focusedSection = section.id
        onSelect(section)
        let stem = source == .original ? "原曲" : source.rawValue
        studio.chooseStem(stem)
        if studio.stem == stem { studio.audition(section.timeRange) }
    }

    private func activityCell(_ section: Mark, source: CloudAudioSource) -> some View {
        let metrics = song.sectionAnalyses?[section.id]?.metrics ?? [:]
        let fraction = metrics[source.rawValue + "_activity_fraction"]
        let coverage = metrics[source.rawValue + "_coverage"]
        let available = song.stems[source.rawValue] != nil
        return Button { audition(section, source: source) } label: {
            VStack(spacing: 1) {
                if let fraction, let coverage {
                    Text(String(format: "%.0f%%", fraction * 100)).fontWeight(.medium)
                    Text(String(format: "覆盖 %.0f%%", coverage * 100)).font(.caption2)
                } else {
                    Text(available ? "未测量" : "缺分轨").font(.caption)
                }
            }
            .monospacedDigit()
            .frame(width: 92, height: 40)
            .background(Tone.sound.color.opacity(0.05 + (fraction ?? 0) * 0.32), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain).disabled(!available)
        .accessibilityLabel(section.label + " " + source.title)
        .accessibilityValue(fraction.map { String(format: "活动 %.0f%%，覆盖 %.0f%%", $0 * 100, (coverage ?? 0) * 100) } ?? "未测量")
    }

    @ViewBuilder private func sectionDetails(_ section: Mark, metrics: [String: Double]) -> some View {
        HStack {
            Text(section.label).font(.headline)
            Text(timeRangeText(section.timeRange)).font(.caption.monospacedDigit())
            Spacer()
            Button("听原曲") { audition(section, source: .original) }
        }
        if let previous = song.sections.last(where: { $0.end == section.start }),
           let last = song.sectionAnalyses?[previous.id]?.metrics {
            let changes = sources.compactMap { source -> String? in
                let field = source.rawValue + "_activity_fraction"
                let coverage = source.rawValue + "_coverage"
                guard last[coverage, default: 0] >= 0.99999, metrics[coverage, default: 0] >= 0.99999,
                      let before = last[field], let now = metrics[field],
                      song.coverage?["events"]?.contains(where: {
                          $0.source == source.rawValue && $0.start <= previous.start && $0.end >= section.end
                      }) == true else { return nil }
                return source.title + String(format: " %+.0f", (now - before) * 100)
            }
            if !changes.isEmpty {
                Text("较「\(previous.label)」活动占比变化（百分点） · " + changes.joined(separator: "，"))
                    .font(.callout.monospacedDigit())
                Button("听段落交界") {
                    studio.chooseStem("原曲")
                    studio.audition(max(previous.start, section.start - 3)...min(section.end, section.start + 3))
                }
            }
        }
        let keys = ["short_lufs", "onsets_per_s", "low_share", "mid_share", "high_share", "centroid_hz", "side_share"]
        if keys.contains(where: { metrics["mean_" + $0] != nil }) {
            ForEach(keys, id: \.self) { key in
                if let mean = metrics["mean_" + key], let covered = metrics["coverage_" + key] {
                    HStack {
                        Text(ReviewCard.metricText(key, value: mean))
                        Spacer()
                        Text(String(format: "覆盖 %.0f%%", covered * 100)).foregroundStyle(.secondary)
                    }.font(.callout.monospacedDigit())
                }
            }
            Text("按覆盖时长取区间均值。侧声道能量反映左右声道差异，单声道或无有效信号时留空。")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("运行「声学特征」后可查看频段分布、短时响度、起音密度和声道差异。").font(.caption)
        }
        let events = song.marks.filter { $0.activeEventSource != nil && $0.overlaps(section.start..<section.end) }
            .sorted { $0.start < $1.start }
        if !events.isEmpty {
            DisclosureGroup("活动区间与停顿 · \(events.count)") {
                ForEach(events) { event in
                    Button("\(event.label) · \(timeRangeText(event.timeRange))") {
                        onSelect(event)
                        studio.audition(event.timeRange)
                    }.buttonStyle(.link)
                }
            }
        }
    }

    private func manualPart(_ section: Mark) -> some View {
        let range = studio.selection ?? section.timeRange
        let name = instrument.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            Text("人工声部标注 · " + timeRangeText(range)).font(.callout.weight(.medium))
            HStack {
                TextField("如钢琴、弦乐、叠唱", text: $instrument)
                Picker("作用", selection: $role) {
                    ForEach(["主奏", "伴奏", "铺底", "和声", "加花", "节奏"], id: \.self) { Text($0) }
                }.labelsHidden().fixedSize()
                Button("标注") {
                    var part = Mark.manual("note", from: range.lowerBound, to: range.upperBound, label: name)
                    part.fields["part_role"] = ReviewedText(confirmed: role)
                    Task {
                        if await studio.edit({ $0.marks.append(part) }) {
                            instrument = ""
                            onSelect(part)
                        }
                    }
                }.disabled(name.isEmpty || range.upperBound <= range.lowerBound)
            }
            Text("优先采用波形选区。无选区时使用当前段落，保存为可编辑的人工注释。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
