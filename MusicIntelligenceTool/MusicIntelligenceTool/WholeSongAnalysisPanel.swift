import SwiftUI

struct WholeSongAnalysisPanel: View {
    let studio: Studio
    @Environment(\.dismiss) private var dismiss
    @State private var connectionID: String
    @State private var summaryID: String
    @State private var allowedStems = Set<CloudAudioSource>()
    @State private var maximumRequests = 20
    @State private var force = false
    @State private var error: String?
    @State private var previewedSource: SourceFileStamp?

    init(studio: Studio) {
        self.studio = studio
        let config = studio.externalModels.configuration
        let defaultAudio = config.audioConnectionID ?? config.connections.first(where: \.audioAvailable)?.id ?? config.connections.first?.id ?? ""
        _connectionID = State(initialValue: defaultAudio)
        _summaryID = State(initialValue: config.suggestedTextConnectionID ?? defaultAudio)
    }

    var body: some View {
        let connections = studio.externalModels.configuration.connections
        let connection = connections.first { $0.id == connectionID }
        let summary = connections.first { $0.id == summaryID }
        let stems = studio.song?.availableListeningStems ?? []
        let result = Result {
            guard let connection, let song = studio.song else { throw CloudError.configuration("请先选择歌曲与音频连接。") }
            let plan = try WholeSongPlan.make(song: song, connection: connection,
                                              allowedStems: stems.filter { allowedStems.contains($0) },
                                              maximumRequests: maximumRequests)
            if let previewedSource, previewedSource != plan.sourceStamp { throw WholeSongPlan.sourceChanged }
            return plan
        }
        let plan = try? result.get()
        Form {
            Section("原曲") {
                if let song = studio.song {
                    LabeledContent("歌曲", value: URL(fileURLWithPath: song.path).lastPathComponent)
                    LabeledContent("完整时长", value: clockText(song.duration))
                }
                CloudConnectionPicker(title: "音频模型", connections: connections, selection: $connectionID)
                if plan?.requiresSummary == true {
                    CloudConnectionPicker(title: "分段后的文字汇总", connections: connections, selection: $summaryID)
                }
                Stepper("请求预算：最多 \(maximumRequests) 次", value: $maximumRequests, in: 1...50)
            }
            Section("允许按疑点补听的分轨") {
                if stems.isEmpty {
                    Text("此歌曲尚无可用分轨，仍可听析完整原曲。").foregroundStyle(.secondary)
                } else {
                    ForEach(stems) { stem in
                        Toggle(stem.title, isOn: Binding(get: { allowedStems.contains(stem) }, set: { selected in
                            if selected { allowedStems.insert(stem) } else { allowedStems.remove(stem) }
                        }))
                    }
                    Text("初次只发送原曲。遇到疑点时，最多追加一次，发送一条已勾选分轨中的相关时段。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("发送预览") {
                if let connection {
                    Text("音频接收方：\(connection.baseURL)\n模型：\(connection.model)").textSelection(.enabled)
                    if !connection.audioAvailable {
                        Text("请在设置中为此连接测试音频能力，或选择支持音频的连接。").foregroundStyle(.orange)
                    }
                    switch result {
                    case .success(let plan):
                        preview(plan)
                        if plan.requiresSummary, let summary {
                            Text("文字汇总接收方：\(summary.baseURL)\n模型：\(summary.model)").textSelection(.enabled)
                        }
                    case .failure(let failure):
                        Text(failure.localizedDescription).foregroundStyle(.orange)
                    }
                    Toggle("重新调用模型（不复用已有结果）", isOn: $force)
                } else {
                    Text(connections.isEmpty ? "请先到设置 → 外部模型添加连接。" : "请选择音频模型。")
                }
            }
        }
        .formStyle(.grouped)
        if let error { Text(error).foregroundStyle(.red) }
        HStack {
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Spacer()
            Button("开始整曲听析") {
                guard let connection, let plan else { return }
                studio.startWholeSong(connectionID: connection.id, summaryConnectionID: plan.requiresSummary ? summary?.id : nil,
                                      plan: plan, force: force)
                if studio.cloudRunning { dismiss() } else { error = studio.notice }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("startWholeSongAnalysis")
            .disabled(plan == nil || connection?.audioAvailable != true || (plan?.requiresSummary == true && summary == nil) || studio.cloudRunning)
        }
        .onChange(of: connectionID) { error = nil }
        .onChange(of: maximumRequests) { error = nil }
        .onChange(of: allowedStems) { error = nil }
        .onChange(of: plan?.sourceStamp, initial: true) {
            // A redraw or a budget change must not silently accept another recording.
            if previewedSource == nil { previewedSource = plan?.sourceStamp }
        }
    }

    @ViewBuilder private func preview(_ plan: WholeSongPlan) -> some View {
        if plan.requiresSummary {
            Text("连续发送 \(plan.windows.count) 段原曲，再汇总各段结果。")
            DisclosureGroup("查看每次音频范围") {
                ForEach(plan.windows, id: \.target.start) { window in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("负责分析 " + clockText(window.target.start) + " — " + clockText(window.target.end))
                        Text("实际发送 " + clockText(window.audio.start) + " — " + clockText(window.audio.end))
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption.monospacedDigit())
                }
            }
        } else if let window = plan.windows.first {
            Text("一次发送完整原曲 · " + clockText(window.audio.start) + " — " + clockText(window.audio.end))
                .accessibilityIdentifier("wholeSongSinglePreview")
        }
        if !plan.allowedStems.isEmpty {
            Text("可补听一次：" + plan.allowedStems.map(\.title).joined(separator: "、"))
        }
        Text("最多提交 \(plan.requestCount) 次请求。缓存命中会减少调用，费用按服务商规则计算。")
            .font(.caption).foregroundStyle(.secondary)
    }
}

struct WholeSongStatus: View {
    let batch: CloudBatch
    let analysis: WholeSongAnalysis
    let overviews: [Mark]
    let onSelect: (Mark) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("最近的整曲听析 · " + batch.status).font(.headline)
            Text("原曲已处理 " + clockText(analysis.heardRanges.reduce(0) { $0 + $1.duration }) +
                 " · 有发现的时长 " + clockText(analysis.findingRanges.reduce(0) { $0 + $1.duration }))
                .font(.callout.monospacedDigit())
            if !analysis.missingRanges.isEmpty {
                Text("尚未处理：" + analysis.missingRanges.map { clockText($0.start) + " — " + clockText($0.end) }.joined(separator: "、"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if analysis.findingIDs.isEmpty && overviews.isEmpty && !analysis.heardRanges.isEmpty {
                Text("已处理的原曲暂未得到可靠发现。").font(.caption)
            }
            ForEach(overviews) { item in
                Button("查看全曲概览 · " + item.displayName) { onSelect(item) }
                    .buttonStyle(.link)
            }
            if !analysis.questions.isEmpty {
                DisclosureGroup("听辨疑点与补听（\(analysis.questions.count)）") {
                    Text(analysis.questions.map { item in
                        let detail = item.detail
                        return clockText(detail.range.start) + " — " + clockText(detail.range.end) + " · " + detail.source.title +
                            "\n" + detail.question + "\n" + (item.verdict.map(listeningVerdictTitle) ?? "待核对")
                    }.joined(separator: "\n\n"))
                    .font(.caption)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

func listeningVerdictTitle(_ verdict: String) -> String {
    switch verdict {
    case "supported": "支持原判断"
    case "corrected": "修正原判断"
    case "unresolved": "仍无法判断"
    default: verdict
    }
}
