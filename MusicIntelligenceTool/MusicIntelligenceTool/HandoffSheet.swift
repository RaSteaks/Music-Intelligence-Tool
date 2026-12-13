import SwiftUI

/// All previews and exports use the revision captured when the sheet opened.
struct HandoffSheet: View {
    let studio: Studio
    let song: SongRecord
    let catalog: CatalogIndex
    var onReview: (Mark) -> Void = { _ in }
    let onCopy: () -> Bool
    let onExported: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var category = "section"
    @State private var professional = false

    var body: some View {
        let groups = CatalogCategory.all.map { (category: $0, items: catalog.items($0.id)) }
            .filter { !$0.items.isEmpty }
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                RecordPortrait(record: song, size: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text("导出与分享").font(.title2.weight(.semibold))
                    Text(URL(fileURLWithPath: song.path).deletingPathExtension().lastPathComponent)
                        .font(Typeface.songti(15, bold: true)).lineLimit(2)
                }
                Spacer()
                Text("第 \(song.revision) 版 · \(durationText(song.duration))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Picker("交付方式", selection: $professional) {
                Text("完整记录与 AI 交接").tag(false)
                Text("乐谱、歌词与报告").tag(true)
            }.labelsHidden().pickerStyle(.segmented)
            if professional {
                ProfessionalExportView(song: song, onReview: onReview, onExported: onExported)
            } else {
                archive(groups)
            }
        }
        .padding(20)
        .frame(width: 620, height: 510)
    }

    @ViewBuilder private func archive(_ groups: [(category: CatalogCategory, items: [Mark])]) -> some View {
        Text("目录条目 · 已确认 \(catalog.confirmed) · 待核对 \(catalog.pending) · 已拒绝 \(catalog.rejected)")
            .font(.callout.monospacedDigit()).accessibilityIdentifier("deliveryReviewCounts")
        HStack {
            Picker("预览内容", selection: $category) {
                ForEach(groups, id: \.category.id) { group in
                    Text("\(group.category.title) · \(group.items.count) 条").tag(group.category.id)
                }
            }
            .fixedSize().accessibilityIdentifier("deliveryCategory")
            Spacer()
        }
        Divider()
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                let items = groups.first { $0.category.id == category }?.items ?? groups.first?.items ?? []
                ForEach(items) { row in
                    preview(row)
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("deliveryPreview")
        Divider()
        Text("导出和分享包含本版完整记录，包括尚待核对的内容与分析来源。发送使用本机 Claude Code Channel。")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            Button("关闭", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Spacer(minLength: 8)
            Button("复制交接文本") { if onCopy() { dismiss() } }
            Button("发送给 Claude Code") {
                Task { await studio.sendToAgent(song) }
                dismiss()
            }
            .disabled(studio.sendingToAgent)
            .accessibilityIdentifier("sendToAgent")
            Button("导出 JSON…") {
                if let url = studio.exportJSON(song) {
                    onExported(url)
                    dismiss()
                }
            }
            .buttonStyle(.borderedProminent).accessibilityIdentifier("exportJSON")
        }
        .controlSize(.small)
    }

    private func preview(_ row: Mark) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(timeRangeText(row.timeRange)) · \(row.reviewStatus.title)")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Text(row.displayName).font(.callout.weight(.medium)).textSelection(.enabled)
            let detail = row.kind == "section" ? song.sectionAnalyses?[row.id]?.summary ?? song.summary(for: row) : row.fields["content"]?.value ?? ""
            if !detail.isEmpty && detail != row.displayName {
                Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("deliveryItem-\(row.id)")
    }
}
