import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum DeliveryFormat: String, CaseIterable {
    case pdf = "分析报告 · PDF"
    case midi = "旋律与速度 · MIDI"
    case score = "单声部乐谱 · MusicXML"
    case lrc = "同步歌词 · LRC"
    case srt = "歌词字幕 · SRT"
    case csv = "标注表 · CSV"
    case tsv = "标注表 · TSV"

    var suffix: String {
        switch self {
        case .pdf: "pdf"
        case .midi: "mid"
        case .score: "musicxml"
        case .lrc: "lrc"
        case .srt: "srt"
        case .csv: "csv"
        case .tsv: "tsv"
        }
    }

    var isTable: Bool { self == .csv || self == .tsv }
    var isNotation: Bool { self == .midi || self == .score }
    var isLyrics: Bool { self == .lrc || self == .srt }
}

private enum TableCategory: String, CaseIterable {
    case all, section, chord, lyric, event, note, melody_note
    @MainActor var title: String { ReviewCard.kindTitles[rawValue] ?? "全部六类" }
}

/// Keep the eligibility rule shared by the preview and writer. A reviewed
/// title in the catalogue does not certify the timing of a subtitle or note.
private struct DeliverySelection {
    let format: DeliveryFormat
    let confirmedOnly: Bool
    let rows: [Mark]
    let omitted: [(mark: Mark, reason: String)]

    init(song: SongRecord, format: DeliveryFormat, category: TableCategory, confirmedOnly: Bool) {
        self.format = format
        self.confirmedOnly = confirmedOnly
        let kinds: Set<String>
        if format.isNotation { kinds = ["melody_note"] }
        else if format.isLyrics { kinds = ["lyric"] }
        else if format.isTable && category != .all { kinds = [category.rawValue] }
        else { kinds = Set(TableCategory.allCases.dropFirst().map(\.rawValue)) }
        var ready: [Mark] = []
        var skipped: [(Mark, String)] = []
        let available = Dictionary(uniqueKeysWithValues: song.deliveryMarks.map { ($0.id, $0) })
        for original in song.marks.filter({ kinds.contains($0.kind) }).sorted(by: { ($0.start, $0.end, $0.id) < ($1.start, $1.end, $1.id) }) {
            guard let row = available[original.id] else {
                let reason = original.analysisStale == true ? "分析待更新，需确认内容和起止时间" : "与已确认的音符或和弦重叠"
                skipped.append((original, reason))
                continue
            }
            let label = row.fields["label"]
            if label?.origin?.stale == true && label?.confirmed == nil && !row.hasConfirmedNoteContent {
                skipped.append((row, "分析待更新"))
            } else if label?.rejected == true && label?.confirmed == nil && !row.hasConfirmedNoteContent {
                skipped.append((row, "已拒绝"))
            } else if row.kind == "lyric" && row.excludesSungText {
                skipped.append((row, "没有可交付的唱词"))
            } else if row.start < 0 || row.end > song.duration + 0.001 || row.end < row.start || (row.start == row.end && row.kind != "note") {
                skipped.append((row, "时间无效"))
            } else if confirmedOnly && !row.hasConfirmedNoteContent && label?.confirmed?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                skipped.append((row, "名称或唱词未确认"))
            } else if confirmedOnly && (!row.startConfirmed || (format != .lrc && !row.endConfirmed)) {
                skipped.append((row, format == .lrc ? "入点未确认" : "起止时间未确认"))
            } else if format.isNotation && !MusicNotationExport.includes(row, duration: song.duration, confirmedOnly: confirmedOnly) {
                skipped.append((row, "请将音名改为 C4、F♯4 等或 MIDI 音高编号"))
            } else if !format.isNotation && !row.hasConfirmedNoteContent && label?.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                skipped.append((row, "缺少名称或唱词"))
            } else if format == .srt && Int((row.start * 1000).rounded()) == Int((row.end * 1000).rounded()) {
                skipped.append((row, "不足一个字幕时间单位"))
            } else {
                ready.append(row)
            }
        }
        rows = ready
        omitted = skipped
    }

    var explanation: String {
        if format.isNotation {
            return "音符按有效音名和起止时间筛选。速度沿用拍网，缺少拍号分母时会注明记谱假设。仅已校对时，歌词还需人工确认字词并指定音符归属。"
        }
        if format == .lrc { return "以百分之一秒记录每句入点。仅已校对时要求唱词和入点均已确认。" }
        if format == .pdf && !confirmedOnly { return "按已有数据附上分段、声学测量、声部活动、和声与演唱候选及同曲差异。未测量部分留空。" }
        return "仅已校对时要求名称或唱词及起止时间已确认，注释可只确认正文。未勾选时可包含有效候选。"
    }

    func timestamp(_ seconds: Double) -> String {
        if format == .lrc {
            let n = Int((seconds * 100).rounded())
            return String(format: "[%02d:%02d.%02d]", n / 6000, n / 100 % 60, n % 100)
        }
        let n = Int((seconds * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", n / 3600000, n / 60000 % 60, n / 1000 % 60, n % 1000)
    }

    func rangeText(_ row: Mark) -> String {
        if format == .lrc { return timestamp(row.start) }
        if format == .srt { return timestamp(row.start) + " --> " + timestamp(row.end) }
        return String(format: "%.3f – %.3f 秒", row.start, row.end)
    }

    func textData(revision: Int) -> Data {
        let text: String
        if format.isLyrics {
            text = rows.enumerated().map { i, row in
                let lyric = row.label.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
                if format == .lrc { return timestamp(row.start) + lyric }
                return "\(i + 1)\n" + rangeText(row) + "\n" + lyric + "\n"
            }.joined(separator: "\n") + "\n"
        } else {
            let separator = format == .csv ? "," : "\t"
            func cell(_ field: String) -> String {
                // Sheet applications can evaluate user-provided lyric and note text as formulas.
                let trimmed = field.trimmingCharacters(in: .whitespacesAndNewlines)
                let safe = trimmed.first.map { "=+-@".contains($0) } == true ? "'" + field : field
                if format == .tsv {
                    return safe.components(separatedBy: .newlines).joined(separator: " ").replacingOccurrences(of: "\t", with: " ")
                }
                return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            let header = ["revision", "id", "type", "start_s", "end_s", "label", "content", "part_role",
                          "label_source", "start_source", "end_source"]
            var lines = [header.joined(separator: separator)]
            for row in rows {
                let content = row.fields["content"]
                let label = row.fields["label"]
                let name = (confirmedOnly ? label?.confirmed : label?.value) ?? ""
                let labelSource = label?.confirmed != nil ? "user" : row.source
                let columns = [String(revision), row.id, row.kind, String(row.start), String(row.end), name,
                               (confirmedOnly ? content?.confirmed : content?.value) ?? "", row.fields["part_role"]?.confirmed ?? "",
                               name.isEmpty ? "" : labelSource,
                               row.startConfirmed ? "user" : row.source, row.endConfirmed ? "user" : row.source]
                lines.append(columns.map(cell).joined(separator: separator))
            }
            text = lines.joined(separator: "\r\n") + "\r\n"
        }
        return Data(text.utf8)
    }
}

struct ProfessionalExportView: View {
    let song: SongRecord
    let onReview: (Mark) -> Void
    let onExported: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var format = DeliveryFormat.pdf
    @State private var category = TableCategory.all
    @State private var confirmedOnly = false
    @State private var showOmitted = false
    @State private var exporting = false
    @State private var failure: String?

    var body: some View {
        let selection = DeliverySelection(song: song, format: format, category: category, confirmedOnly: confirmedOnly)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("格式", selection: $format) {
                    ForEach(DeliveryFormat.allCases, id: \.self) { Text($0.rawValue) }
                }.fixedSize()
                if format.isTable {
                    Picker("内容", selection: $category) {
                        ForEach(TableCategory.allCases, id: \.self) { Text($0.title) }
                    }.fixedSize()
                }
                Spacer()
                Toggle("仅已校对", isOn: $confirmedOnly)
            }
            Text(selection.explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("预览", selection: $showOmitted) {
                Text("将导出 · \(selection.rows.count)").tag(false)
                Text("未采用 · \(selection.omitted.count)").tag(true)
            }.labelsHidden().pickerStyle(.segmented)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if showOmitted {
                        ForEach(selection.omitted, id: \.mark.id) { item in
                            preview(item.mark, detail: item.reason, selection: selection)
                        }
                    } else {
                        ForEach(selection.rows) { row in
                            let label = row.hasConfirmedNoteContent || row.fields["label"]?.confirmed != nil ? "人工确认" : row.source
                            let timing = row.startConfirmed && (format == .lrc || row.endConfirmed)
                            preview(row, detail: label + (timing ? " · 时间已确认" : " · 时间待核对"), selection: selection)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if showOmitted && selection.omitted.isEmpty {
                    Text("当前范围没有被排除的条目。").foregroundStyle(.secondary)
                } else if !showOmitted && selection.rows.isEmpty {
                    Text("暂无可导出的条目。可查看未采用原因，或先运行对应分析。").foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Button("关闭", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if exporting { ProgressView().controlSize(.small) }
                Button("导出 " + format.suffix.uppercased() + "…") { export(selection) }
                    .buttonStyle(.borderedProminent).disabled(selection.rows.isEmpty)
            }
        }
        .disabled(exporting)
        .controlSize(.small)
        .onChange(of: format) { showOmitted = false }
        .alert("无法导出", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("确定") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func preview(_ row: Mark, detail: String, selection: DeliverySelection) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(selection.rangeText(row) + " · " + (ReviewCard.kindTitles[row.kind] ?? row.kind))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if row.hasConfirmedNoteContent, (confirmedOnly ? row.fields["label"]?.confirmed : row.fields["label"]?.value)?.isEmpty != false {
                    Text(row.fields["content"]?.confirmed ?? "").lineLimit(2).textSelection(.enabled)
                } else {
                    Text(row.displayName).lineLimit(2).textSelection(.enabled)
                }
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("去校对") { dismiss(); onReview(row) }
        }
    }

    private func export(_ selection: DeliverySelection) {
        let panel = NSSavePanel()
        let suffix = selection.format.suffix
        if let type = UTType(filenameExtension: suffix) { panel.allowedContentTypes = [type] }
        let name = URL(fileURLWithPath: song.path).deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = "\(name).r\(song.revision).\(suffix)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exporting = true
        Task {
            defer { exporting = false }
            do {
                // Use the captured revision even when another analysis finishes during the save panel.
                let report = selection.format == .pdf
                    ? try AnalysisReport.pdf(song: song, rows: selection.rows, confirmedOnly: selection.confirmedOnly) : nil
                try await Task.detached(priority: .userInitiated) { [song] in
                    let data: Data
                    switch selection.format {
                    case .pdf:
                        guard let report else { throw StudioError.message("无法生成分析报告。") }
                        data = report
                    case .midi: data = try MusicNotationExport.midi(song: song, confirmedOnly: selection.confirmedOnly)
                    case .score: data = try MusicNotationExport.musicXML(song: song, confirmedOnly: selection.confirmedOnly)
                    default: data = selection.textData(revision: song.revision)
                    }
                    try data.write(to: url, options: .atomic)
                }.value
                onExported(url)
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }
}
