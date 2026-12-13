import SwiftUI
import Combine
import AVFoundation

struct VersionComparisonSheet: View {
    let studio: Studio
    let ownerID: String
    let sameSong: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: String?
    @State private var aStart: Double
    @State private var aEnd: Double
    @State private var bStart = 0.0
    @State private var bEnd = 0.0
    @State private var kind = "pair"
    @State private var bSections: [Mark] = []
    @State private var review: PassageReview?
    @State private var message: String?
    @State private var updating = false
    @State private var editingID: String?
    @State private var anchorID: String?
    @State private var anchorA = 0.0
    @State private var anchorB = 0.0
    @State private var process: Process?
    @State private var preview: AVAudioPlayer?
    @State private var previewBounds: AnalysisRange?
    @State private var previewB = false
    @State private var previewID: String?
    @State private var playhead = 0.0
    private let timer = Timer.publish(every: 0.12, on: .main, in: .common).autoconnect()

    init(studio: Studio, song: SongRecord, sameSong: Bool) {
        self.studio = studio
        self.ownerID = song.trackID
        self.sameSong = sameSong
        let range = studio.selection ?? studio.row?.timeRange ?? 0...min(8,song.duration)
        _aStart = State(initialValue: range.lowerBound)
        _aEnd = State(initialValue: range.upperBound)
        _selectedID = State(initialValue: sameSong ? song.trackID : song.versionComparisons?.first(where: { $0.trackID != song.trackID })?.id)
    }

    private var owner: SongRecord? { studio.song?.trackID == ownerID ? studio.song : nil }
    private var comparison: VersionComparison? { owner?.versionComparisons?.first { $0.id == selectedID } }
    private var validA: Bool { aStart >= 0 && aStart < aEnd && aEnd <= (owner?.duration ?? 0) }
    private var validB: Bool { bStart >= 0 && bStart < bEnd && bEnd <= (comparison?.duration ?? 0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(sameSong ? "同曲两段对照" : "比较录音版本").font(.title2.bold())
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if let owner {
                Text("A · " + URL(fileURLWithPath: owner.path).lastPathComponent).lineLimit(1)
                if !sameSong {
                    HStack {
                        Button("选择录音 B…") { chooseFile() }
                        if let comparison, !FileManager.default.fileExists(atPath: comparison.path) {
                            Button("重新定位 B…") { chooseFile(replacing: comparison) }
                        }
                        if let versions = owner.versionComparisons, versions.contains(where: { $0.trackID != ownerID }) {
                            Menu("已保存的版本") {
                                ForEach(versions.filter { $0.trackID != ownerID }) { version in
                                    Button(URL(fileURLWithPath: version.path).lastPathComponent) {
                                        perform { try await selectVersion(version) }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if let item = comparison {
                Text("B · " + URL(fileURLWithPath: item.path).lastPathComponent).lineLimit(1)
                Picker("片段关系", selection: $kind) {
                    Text("两处对应").tag("pair"); Text("仅 A 有").tag("a"); Text("仅 B 有").tag("b")
                }.pickerStyle(.segmented)
                if kind != "b" { rangeEditor("A", start: $aStart, end: $aEnd, sideB: false) }
                if kind != "a" { rangeEditor("B", start: $bStart, end: $bEnd, sideB: true) }
                if preview != nil {
                    HStack {
                        Text("试听 \(previewB ? "B" : "A") · \(clockText(playhead))").monospacedDigit()
                        Button("停止试听") { stopPreview() }
                    }.font(.caption)
                }
                HStack {
                    Button(editingID == nil ? "保存人工对应" : "保存区间修改") {
                        perform { try await addPassage() }
                    }.disabled((kind != "b" && !validA) || (kind != "a" && !validB))
                    if process == nil {
                        Button("在 B 中找相似片段") { search(item) }.disabled(!validA || kind != "pair")
                    } else { ProgressView().controlSize(.small); Button("取消查找") { cancelSearch() } }
                }
                if sameSong, kind == "pair", validA, validB, let owner {
                    differencePreview(owner: owner, item: item)
                }
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        ForEach(item.passages) { passage in
                            passageRow(passage, in: item)
                        }
                    }
                }
            } else { Spacer() }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        .disabled(updating)
        .padding(20).frame(minWidth: 570, idealWidth: 660, minHeight: 480, idealHeight: 540)
        .onAppear {
            if studio.playing { studio.togglePlayback() }
            if sameSong, let owner { perform { try await load(URL(fileURLWithPath: owner.path)) } }
            else if let comparison { perform { try await selectVersion(comparison) } }
        }
        .onDisappear { cancelSearch(); stopPreview() }
        .onReceive(timer) { _ in
            guard let preview, let bounds = previewBounds else { return }
            if preview.currentTime >= bounds.end || !preview.isPlaying {
                preview.currentTime = bounds.start
                preview.play()
            }
            playhead = preview.currentTime
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        guard !updating else { return }
        updating = true
        Task {
            defer { updating = false }
            do { try await action() }
            catch { message = error.localizedDescription }
        }
    }

    private func rangeEditor(_ title: String, start: Binding<Double>, end: Binding<Double>, sideB: Bool) -> some View {
        HStack {
            Text(title).font(.headline)
            let sections = sideB ? bSections : owner?.sections ?? []
            if !sections.isEmpty {
                Menu("选段") {
                    ForEach(sections) { section in
                        Button(section.label + " · " + timeRangeText(section.timeRange)) {
                            start.wrappedValue = section.start
                            end.wrappedValue = section.end
                        }
                    }
                }.fixedSize()
            }
            TextField("起点秒", value: start, format: .number).frame(width: 78)
            Text("到")
            TextField("终点秒", value: end, format: .number).frame(width: 78)
            Button("试听") { play(sideB, range: AnalysisRange(start: start.wrappedValue,end: end.wrappedValue)) }
                .disabled(sideB ? !validB : !validA)
            if preview != nil && previewB == sideB {
                Button("取入点") { start.wrappedValue = playhead }
                Button("取出点") { end.wrappedValue = playhead }
            }
        }.controlSize(.small)
    }

    private func differencePreview(owner: SongRecord, item: VersionComparison) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                Text(review?.summary ?? "正在比较两段的可用依据…")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(review?.findings ?? []) { finding in differenceRow(finding) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 44, maxHeight: review?.findings.isEmpty == false ? 165 : 54)
        .task(id: "\(owner.revision)/\(editingID ?? "")/\(aStart)/\(aEnd)/\(bStart)/\(bEnd)") {
            let a = AnalysisRange(start: aStart, end: aEnd), b = AnalysisRange(start: bStart, end: bEnd)
            var draft = VersionPassage(a: a, b: b, confirmed: false)
            if let target = editingID ?? item.matchingPair(a: a, b: b)?.id {
                guard let saved = item.passages.first(where: { $0.id == target }) else {
                    review = PassageReview(unavailable: "对应区间已变化，请重新核对。")
                    return
                }
                draft = saved
                draft.confirm(a: a, b: b, sectionA: saved.sectionA, sectionB: saved.sectionB)
            }
            review = nil
            let result = await Task.detached(priority: .userInitiated) { [draft] in
                owner.passageReview(draft)
            }.value
            if !Task.isCancelled { review = result }
        }
    }

    private func differenceRow(_ finding: PassageDifference) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(finding.text).font(.callout)
            HStack {
                Button("听 A · " + timeRangeText(finding.a.start...finding.a.end)) { play(false, range: finding.a) }
                Button("听 B · " + timeRangeText(finding.b.start...finding.b.end)) { play(true, range: finding.b) }
            }.controlSize(.small)
        }
    }

    private func passageRow(_ passage: VersionPassage, in item: VersionComparison) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            let a = passage.a.map { timeRangeText($0.start...$0.end) } ?? "无对应"
            let b = passage.b.map { timeRangeText($0.start...$0.end) } ?? "无对应"
            Text("A \(a)   ↔   B \(b)").font(.callout.monospacedDigit())
            HStack {
                Text(passage.stale ? "待复核" : passage.confirmed ? "人工确认" : "自动候选").font(.caption)
                if let shift = passage.shift { Text("移调 \(shift) 半音").font(.caption) }
                if let range = passage.a { Button("听 A") { play(false, range: range, passage: passage) } }
                if let range = passage.b { Button("听 B") { play(true, range: range, passage: passage) } }
                Menu("调整") {
                    Button("修改对应区间") {
                        editingID = passage.id
                        kind = passage.a == nil ? "b" : passage.b == nil ? "a" : "pair"
                        if let a = passage.a { aStart = a.start; aEnd = a.end }
                        if let b = passage.b { bStart = b.start; bEnd = b.end }
                    }
                    if let a = passage.a, let b = passage.b, !passage.stale {
                        Button("设片段内同步点") {
                            anchorID = passage.id
                            anchorA = (a.start+a.end)/2
                            anchorB = passage.position(inB: anchorA) ?? (b.start+b.end)/2
                        }
                    }
                }.fixedSize()
                if !passage.confirmed || passage.stale {
                    Button("确认") {
                        perform {
                            try await studio.storeVersion(id: item.id, owner: ownerID) { version, _ in
                                guard let i = version.passages.firstIndex(where: { $0.id == passage.id }) else { return }
                                let current = version.passages[i]
                                version.passages[i].confirm(a: current.a, b: current.b,
                                                            sectionA: current.stale ? nil : current.sectionA,
                                                            sectionB: current.stale ? nil : current.sectionB)
                            }
                        }
                    }
                }
                Button("移除") {
                    perform {
                        try await studio.storeVersion(id: item.id, owner: ownerID) { version, _ in
                            version.passages.removeAll { $0.id == passage.id }
                        }
                    }
                }
            }.controlSize(.small)
            if anchorID == passage.id { anchorEditor(for: passage, in: item) }
            if let findings = passage.differences, !findings.isEmpty {
                DisclosureGroup("试听差异依据 · \(findings.count)") {
                    ForEach(findings) { difference in differenceRow(difference) }
                }
            }
        }
    }

    private func anchorEditor(for passage: VersionPassage, in item: VersionComparison) -> some View {
        HStack {
            Text("同步点 A")
            TextField("A 秒数", value: $anchorA, format: .number).frame(width: 68)
            Text("B")
            TextField("B 秒数", value: $anchorB, format: .number).frame(width: 68)
            if previewID == passage.id {
                Button("取试听位置") { if previewB { anchorB = playhead } else { anchorA = playhead } }
            }
            Button("保存") {
                guard let a = passage.a, let b = passage.b, a.start < anchorA, anchorA < a.end,
                      b.start < anchorB, anchorB < b.end else { message = "同步点需要位于各自片段内部。"; return }
                var manual = passage.anchors.filter { $0.manual == true && $0.a != anchorA }
                manual.append(VersionAnchor(a: anchorA, b: anchorB, manual: true))
                manual.sort { $0.a < $1.a }
                guard zip(manual,manual.dropFirst()).allSatisfy({ $0.0.b < $0.1.b }) else {
                    message = "同步点需要在两个版本中保持相同顺序。"; return
                }
                perform {
                    try await studio.storeVersion(id: item.id, owner: ownerID) { version, _ in
                        guard let i = version.passages.firstIndex(where: { $0.id == passage.id }),
                              !version.passages[i].stale else { throw StudioError.message("对应区间已变化，请重新核对。") }
                        version.passages[i].anchors = manual
                        version.passages[i].confirmed = true
                    }
                    anchorID = nil
                    message = "已保存人工同步点。"
                }
            }
            Button("取消") { anchorID = nil }
        }.font(.caption).controlSize(.small)
    }

    private func chooseFile(replacing existing: VersionComparison? = nil) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Studio.audioContentTypes
        if panel.runModal() == .OK, let file = panel.url {
            perform { try await load(file, replacing: existing) }
        }
    }

    private func load(_ url: URL, replacing missing: VersionComparison? = nil) async throws {
        guard let owner else { return }
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        let duration = try AVAudioPlayer(contentsOf: file).duration
        guard duration > 0 else { throw StudioError.message("录音没有可试听的时长。") }
        let imported = SongRecord(url: file, duration: duration)
        let existing = missing ?? owner.versionComparisons?.first { $0.id == imported.trackID }
        var item = existing ?? VersionComparison(trackID: imported.trackID, path: file.path, duration: duration,
                                                revisionA: owner.revision)
        item.duration = duration
        item.trackID = imported.trackID
        item.path = file.path
        try await selectVersion(item, replacing: missing?.id)
    }

    @concurrent nonisolated private static func savedVersion(in root: URL, trackID: String) async -> SongRecord? {
        Studio.savedRecord(in: root, trackID: trackID)
    }

    private func selectVersion(_ value: VersionComparison, replacing previousID: String? = nil) async throws {
        guard let owner else { return }
        stopPreview(); cancelSearch()
        var item = value
        item.refreshFiles(owner: owner.path)
        let savedB = item.id == ownerID ? owner : await Self.savedVersion(in: studio.root, trackID: item.id)
        let existing = owner.versionComparisons?.first { $0.id == item.id }
        if existing == nil { item.revisionB = savedB?.revision }
        if previousID != nil || existing != item {
            try await studio.storeVersion(id: previousID ?? item.id, owner: ownerID, creating: item) { version, _ in
                // Refresh path metadata only. The writer rechecks both file stamps
                // and invalidates old passages while saving the current record.
                version.trackID = item.id
                version.path = item.path
                version.duration = item.duration
                version.revisionB = item.revisionB
            }
        }
        selectedID = item.id
        editingID = nil; anchorID = nil
        bSections = savedB?.sections ?? []
        bStart = 0; bEnd = min(item.duration,max(1,aEnd-aStart))
        if sameSong {
            // Use an existing repeat first. It gives the user a meaningful pair on opening the sheet.
            let a = aStart..<aEnd
            if let match = owner.marks.first(where: { mark in
                guard mark.kind == "repetition", let evidence = mark.musicEvidence, let lo = evidence.metrics["reference_start_s"],
                      let hi = evidence.metrics["reference_end_s"], lo < hi else { return false }
                return (lo..<hi).overlaps(a) && !mark.overlaps(a)
            }) {
                bStart = match.start; bEnd = match.end
            } else if let next = owner.sections.first(where: { !$0.overlaps(a) }) {
                bStart = next.start; bEnd = next.end
            }
        }
        message = item.passages.isEmpty ? "指定两个范围后可交替试听、保存对应或查找候选。" : nil
    }

    private func addPassage() async throws {
        guard let item = comparison else { return }
        let a = kind == "b" ? nil : AnalysisRange(start: aStart,end: aEnd)
        let b = kind == "a" ? nil : AnalysisRange(start: bStart,end: bEnd)
        if sameSong, let a, let b, a.interval.overlaps(b.interval) { message = "请选择同曲中两个不重叠的乐段。"; return }
        let revisionB = item.id == ownerID ? nil : await Self.savedVersion(in: studio.root, trackID: item.id)?.revision
        try await studio.storeVersion(id: item.id, owner: ownerID) { version, owner in
            if version.passages.contains(where: { $0.id != editingID && $0.confirmed && !$0.stale && $0.a == a && $0.b == b }) {
                throw StudioError.message("这组对应已经保存。")
            }
            let sectionA = owner.sections.first { $0.start == a?.start && $0.end == a?.end }?.id
            let sectionB = bSections.first { $0.start == b?.start && $0.end == b?.end }?.id
            // Confirm the candidate used by the preview in place. If a search has
            // replaced it while waiting for the writer, let the user review the new alignment.
            let candidateID = item.matchingPair(a: a, b: b)?.id
            if editingID == nil && candidateID != version.matchingPair(a: a, b: b)?.id {
                throw StudioError.message("候选对应已变化，请重新核对。")
            }
            if let target = editingID ?? candidateID {
                guard let index = version.passages.firstIndex(where: { $0.id == target }) else {
                    throw StudioError.message("对应区间已变化，请重新核对。")
                }
                version.passages[index].confirm(a: a, b: b, sectionA: sectionA, sectionB: sectionB)
                // Explicit edits take precedence over any other automatic match at the new coordinates.
                version.passages.removeAll { !$0.confirmed && !$0.stale && $0.a == a && $0.b == b }
            } else {
                version.passages.append(VersionPassage(a: a, b: b, confirmed: true, sectionA: sectionA, sectionB: sectionB))
            }
            version.revisionA = owner.revision
            version.revisionB = item.id == ownerID ? owner.revision : revisionB
        }
        editingID = nil
        message = "已保存对应区间。"
    }

    private func play(_ sideB: Bool, range: AnalysisRange, passage: VersionPassage? = nil) {
        guard let owner, let item = comparison else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: sideB ? item.path : owner.path))
            guard range.start >= 0, range.start < range.end, range.end <= player.duration+0.02 else { throw StudioError.message("试听范围超出当前录音。") }
            var start = range.start
            if let passage, previewID == passage.id, let previous = preview?.currentTime, previewB != sideB {
                if sideB { start = passage.position(inB: previous) ?? start }
                else if let a = passage.a, let b = passage.b, !passage.stale {
                    var inverse = passage
                    inverse.a = b; inverse.b = a; inverse.anchors = passage.anchors.map { VersionAnchor(a:$0.b,b:$0.a) }
                    start = inverse.position(inB: previous) ?? start
                }
            }
            stopPreview()
            player.currentTime = start
            guard player.play() else { throw StudioError.message("无法播放所选录音。") }
            preview = player; previewBounds = range; previewB = sideB; previewID = passage?.id; playhead = start
        } catch { message = "无法试听，请核对录音位置和所选范围。 " + error.localizedDescription }
    }

    private func stopPreview() {
        preview?.stop(); preview = nil; previewBounds = nil; previewID = nil
    }

    private func cancelSearch() {
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    private func search(_ item: VersionComparison) {
        guard let owner, validA else { return }
        let a = AnalysisRange(start:aStart,end:aEnd)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".json")
        let stampA = AudioFileStamp(owner.path), stampB = AudioFileStamp(item.path)
        struct Match: Decodable { let b: AnalysisRange; let anchors: [VersionAnchor]; let similarity: Double; let shift: Int }
        do {
            let task = try Runtime.process("version_alignment", args: [owner.path,item.path,String(a.start),String(a.end),String(item.duration),out.path])
            task.terminationHandler = { completed in
                Task { @MainActor in
                    defer { try? FileManager.default.removeItem(at: out) }
                    guard process === completed else { return }
                    process = nil
                    do {
                        guard completed.terminationStatus == 0 else { throw StudioError.message("对齐失败，请检查两份录音及基础分析环境。") }
                        let matches = try JSONDecoder().decode([Match].self, from: Data(contentsOf: out))
                        try await studio.storeVersion(id: item.id, owner: ownerID) { current, record in
                            guard selectedID == item.id, stampA == AudioFileStamp(record.path),
                                  stampB == AudioFileStamp(current.path) else { throw StudioError.message("录音已变化，请重新查找。") }
                            current.passages.removeAll { !$0.confirmed && $0.a == a }
                            let section = record.sections.first { $0.start == a.start && $0.end == a.end }?.id
                            for match in matches where match.b.start >= 0 && match.b.start < match.b.end && match.b.end <= current.duration {
                                if sameSong && match.b.start < a.end && a.start < match.b.end { continue }
                                // Manual pairs and manual omissions own both of their intervals.
                                if current.passages.contains(where: { $0.confirmed && !$0.stale &&
                                    ($0.a?.interval.overlaps(a.interval) == true || $0.b?.interval.overlaps(match.b.interval) == true) }) { continue }
                                current.passages.append(VersionPassage(a:a,b:match.b,confirmed:false,anchors:match.anchors,
                                    similarity:match.similarity,shift:match.shift,sectionA:section))
                            }
                        }
                        if let current = comparison, current.id == item.id {
                            message = current.passages.contains { !$0.confirmed && $0.a == a } ? "已找到候选，请交替试听核对。" : "此范围没有可靠的新对应。"
                        }
                    } catch { message = error.localizedDescription }
                }
            }
            process = task
            try task.run()
            message = nil
        } catch { process = nil; message = error.localizedDescription }
    }
}

private extension VersionComparison {
    func matchingPair(a: AnalysisRange?, b: AnalysisRange?) -> VersionPassage? {
        guard let a, let b else { return nil }
        let matches = passages.filter { !$0.stale && $0.a == a && $0.b == b }
        // Older records can contain both a candidate and a manually saved copy.
        return matches.first(where: \.confirmed) ?? matches.first
    }
}
