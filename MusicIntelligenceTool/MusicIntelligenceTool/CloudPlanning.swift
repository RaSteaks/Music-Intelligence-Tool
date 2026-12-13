import Foundation

enum CloudAudioSource: String, Codable, CaseIterable, Identifiable {
    case original, vocals, drums, bass, other
    var id: Self { self }
    var title: String {
        switch self {
        case .original: "原曲"
        case .vocals: "人声轨"
        case .drums: "鼓轨"
        case .bass: "贝斯轨"
        case .other: "其他伴奏轨"
        }
    }
    var evidenceID: String { self == .original ? "audio" : "audio_" + rawValue }
}

struct CloudAudioReference: Codable, Equatable {
    var id: String
    var source: CloudAudioSource
    var range: AnalysisRange
}

struct CloudAudioAttachment {
    var reference: CloudAudioReference
    var data: Data
}

struct CloudTaskOptions: Codable, Equatable {
    var question = ""
    var focusRanges: [AnalysisRange] = []
    var audioSources: [CloudAudioSource] = []
    var inputInsightIDs: [String] = []
    var compactContext = false
    var missingRanges: [AnalysisRange] = []
    var listeningStage: ListeningStage?
    var targetRange: AnalysisRange?
    var inputRunIDs: [String]?

    func validate(task: CloudTaskKind, range: AnalysisRange, duration: Double) throws {
        let ranges = focusRanges.isEmpty ? [range] : focusRanges
        guard range.start.isFinite, range.end.isFinite, range.start >= 0, range.end <= duration, range.duration > 0,
              ranges.count <= 100, ranges.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= range.start && $0.end <= range.end && $0.duration > 0 }),
              Set(audioSources).count == audioSources.count,
              question.count <= 4000 else { throw CloudError.configuration("分析范围、音频来源或提示不合法。") }
        if task == .question && question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CloudError.configuration("请填写需要核对的提示。")
        }
        if task == .comparison {
            guard ranges.count == 2, ranges[0].end <= ranges[1].start, audioSources.isEmpty else {
                throw CloudError.configuration("请选择两个不同且不重叠的段落。段落比较仅发送这两段的数据和已有解读。")
            }
        }
        if task == .audio && audioSources.isEmpty { throw CloudError.configuration("请选择至少一种音频来源。") }
        if [.interpretation, .overview].contains(task) && !audioSources.isEmpty {
            throw CloudError.configuration("此任务只解读记录，不能携带音频。")
        }
    }
}

struct WholeSongPlan: Equatable {
    static let sourceChanged = CloudError.configuration("预览后的原曲文件已变化，请重新打开听析预览并核对音源。")

    struct Window: Equatable {
        let target: AnalysisRange
        let audio: AnalysisRange
    }

    let trackID: String
    let sourceStamp: SourceFileStamp
    let windows: [Window]
    let allowedStems: [CloudAudioSource]
    let maximumRequests: Int
    var requiresSummary: Bool { windows.count > 1 }
    var requestCount: Int { windows.count + (requiresSummary ? 1 : 0) + (allowedStems.isEmpty ? 0 : 1) }

    static func make(song: SongRecord, connection: ModelConnection, allowedStems: [CloudAudioSource],
                     maximumRequests: Int) throws -> Self {
        try connection.validate()
        guard song.duration.isFinite, song.duration > 0, (1...50).contains(maximumRequests) else {
            throw CloudError.configuration("整曲时长或请求上限无效；每批可允许 1–50 次请求。")
        }
        let available = Set(song.availableListeningStems)
        guard available.isSuperset(of: allowedStems), Set(allowedStems).count == allowedStems.count else {
            throw CloudError.configuration("请选择歌曲中已有的补听分轨。")
        }
        let limit = min(connection.maxAudioSeconds, CloudAudioReference.maximumPCMSeconds)
        let context = min(3, limit / 6)
        let boundaries = Set(song.sections.flatMap { [$0.start, $0.end] }).sorted()
        var windows: [Window] = []
        var cursor = 0.0
        // Only the target owns new findings. Neighbouring audio gives attacks and
        // releases crossing a boundary context without counting them twice.
        while cursor < song.duration {
            let audioStart = max(0, cursor - context)
            let proposedEnd = audioStart + limit
            // Uploaded duration is checked after subtracting the start. At a
            // fractional timestamp that subtraction can round one ULP over budget.
            let furthest = proposedEnd - audioStart > limit ? proposedEnd.nextDown : proposedEnd
            var stop = song.duration
            if furthest < song.duration {
                let ideal = furthest - context
                let tolerance = min(3, limit * 0.1)
                stop = boundaries.last { $0 <= ideal && $0 >= ideal - tolerance && $0 > cursor } ?? ideal
            }
            let target = AnalysisRange(start: cursor, end: stop)
            let audio = AnalysisRange(start: audioStart, end: min(song.duration, min(furthest, stop + context)))
            windows.append(Window(target: target, audio: audio))
            guard windows.count <= maximumRequests else {
                throw CloudError.configuration("整曲听析超过 \(maximumRequests) 次请求的预算，请调整连接时长或请求上限。")
            }
            cursor = stop
        }
        let plan = Self(trackID: song.trackID, sourceStamp: try song.sourceFileStamp(), windows: windows,
                        allowedStems: allowedStems, maximumRequests: maximumRequests)
        guard plan.requestCount <= maximumRequests else {
            throw CloudError.configuration("整曲听析最多需要 \(plan.requestCount) 次请求，超过所选上限 \(maximumRequests)。")
        }
        return plan
    }
}

extension CloudAudioReference {
    // 24 kHz stereo PCM16, including space for WAV headers within the 20 MiB limit.
    static let maximumPCMSeconds = Double(20 * 1024 * 1024 - 4096) / 96000
}

struct CloudBatchPlan {
    var ranges: [AnalysisRange]
    var audioSources: [CloudAudioSource]
    var maximumRequests: Int
    var requestCount: Int { ranges.count + 1 }

    static func make(song: SongRecord, connection: ModelConnection, windowSeconds: Double,
                     audioSources: [CloudAudioSource], maximumRequests: Int) throws -> CloudBatchPlan {
        guard windowSeconds.isFinite, (1...600).contains(windowSeconds), (2...50).contains(maximumRequests),
              song.duration.isFinite, song.duration > 0, Set(audioSources).count == audioSources.count else {
            throw CloudError.configuration("窗口须为 1–600 秒，每批请求上限为 2–50 次。")
        }
        let sources = Double(max(1, audioSources.count))
        // Every attachment is 24 kHz stereo PCM16; reserve WAV headers inside
        // the same 20 MB payload ceiling enforced by the transport boundary.
        let audioLimit = min(connection.maxAudioSeconds, CloudAudioReference.maximumPCMSeconds) / sources
        let window = audioSources.isEmpty ? windowSeconds : min(windowSeconds, audioLimit)
        guard window >= 0.1 else { throw CloudError.configuration("音频上限过小，无法规划片段。") }
        let boundaries = Set([0, song.duration] + song.sections.flatMap { [$0.start, $0.end] })
            .filter { $0 >= 0 && $0 <= song.duration }.sorted()
        var ranges: [AnalysisRange] = []
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            var cursor = start
            while cursor < end - 0.000001 {
                let stop = min(end, cursor + window)
                ranges.append(AnalysisRange(start: cursor, end: stop))
                guard ranges.count + 1 <= maximumRequests else {
                    throw CloudError.configuration("整曲需要超过 \(maximumRequests) 次请求（含最终汇总）。请增大窗口或请求上限。")
                }
                cursor = stop
            }
        }
        return CloudBatchPlan(ranges: ranges, audioSources: audioSources, maximumRequests: maximumRequests)
    }
}

struct CloudBatch: Codable, Identifiable {
    var id = UUID().uuidString
    var createdAt = Date()
    var ranges: [AnalysisRange]
    var audioSources: [CloudAudioSource]
    var maximumRequests: Int
    var submittedRequests = 0
    var runIDs: [String] = []
    var summaryRunID: String?
    var status = "分析中"
    var message: String?
    var mode: String?
    var allowedStems: [CloudAudioSource]?
}

extension SongRecord {
    var availableListeningStems: [CloudAudioSource] {
        CloudAudioSource.allCases.filter { source in
            guard source != .original, let path = stems[source.rawValue] else { return false }
            let resource = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isRegularFileKey, .isReadableKey])
            return resource?.isRegularFile == true && resource?.isReadable == true
        }
    }

    func listeningFindingIDs(from runIDs: Set<String>) -> [String] {
        marks.compactMap { row in
            guard row.kind == "insight", let id = row.fields["content"]?.origin?.runID, runIDs.contains(id) else { return nil }
            return row.id
        }.sorted()
    }

    func currentInsightIDs(in ranges: [AnalysisRange]) -> [String] {
        let excluded = Set((cloudRuns ?? []).lazy.filter { $0.task == .overview || $0.task == .comparison }.map(\.id))
        return marks.lazy.filter { row in
            guard row.kind == "insight", ranges.contains(where: { row.overlaps($0.interval) }) else { return false }
            if let id = row.fields["label"]?.origin?.runID, excluded.contains(id) { return false }
            return ["label", "content"].contains { row.fields[$0]?.value?.isEmpty == false }
        }.map(\.id).sorted()
    }

    /// These are explicitly named interval means, not integrated LUFS. Coverage
    /// accompanies every statistic so missing samples never become silence.
    func sectionMetrics(in range: AnalysisRange) -> [String: Double] {
        sectionMetrics(in: [range])
    }

    func sectionMetrics(in ranges: [AnalysisRange], containedSamplesOnly: Bool = false, includingEmotion: Bool = false,
                        includingArrangement: Bool = false) -> [String: Double] {
        let selected = Self.mergedRanges(ranges)
        let duration = selected.reduce(0) { $0 + $1.duration }
        guard duration > 0 else { return [:] }
        var result: [String: Double] = [:]
        var measurements = ["short_lufs", "rms", "low_share", "onsets_per_s", "centroid_hz"].map { ("acoustic", $0) } + [("tempo", "tempo_bpm"), ("pitch", "midi_pitch")]
        if includingEmotion { measurements += [("emotion", "valence"), ("emotion", "arousal")] }
        // Keep local arrangement views independent of existing remote request snapshots.
        if includingArrangement { measurements += [("acoustic", "mid_share"), ("acoustic", "high_share"), ("acoustic", "side_share")] }
        for (kind, key) in measurements {
            let samples = marks.filter { row in
                row.kind == kind && row.analysisStale != true && selected.contains { scope in
                    containedSamplesOnly ? scope.contains(row) : row.overlaps(scope.interval)
                }
            }
            var sum = 0.0, weight = 0.0
            for sample in samples {
                guard let value = sample.metrics[key] else { continue }
                let length = selected.reduce(0.0) { $0 + max(0, min(sample.end, $1.end) - max(sample.start, $1.start)) }
                if length > 0 { sum += value * length; weight += length }
            }
            if weight > 0 {
                result["mean_" + key] = sum / weight
                result["coverage_" + key] = min(1, weight / duration)
            }
        }
        let sources = ["vocals", "drums", "bass", "silence"] + (includingArrangement ? ["other"] : [])
        for source in sources {
            let measured = (coverage?["events"] ?? []).filter { $0.source == source }
                .flatMap { span in selected.map { AnalysisRange(start: max($0.start, span.start), end: min($0.end, span.end)) } }
                .filter { $0.duration > 0 }
            let covered = Self.unionDuration(measured)
            guard covered > 0 else { continue }
            let active = marks.filter { $0.activeEventSource == source }
                .flatMap { row in measured.map { AnalysisRange(start: max(row.start, $0.start), end: min(row.end, $0.end)) } }
                .filter { $0.duration > 0 }
            result[source + "_activity_fraction"] = min(1, Self.unionDuration(active) / covered)
            result[source + "_coverage"] = min(1, covered / duration)
        }
        if includingArrangement {
            // With complete common coverage, summing time fractions equals the
            // time average of simultaneous active stems. Missing tracks are unknown.
            let tracks = ["vocals", "drums", "bass", "other"]
            if tracks.allSatisfy({ result[$0 + "_coverage", default: 0] >= 0.99999 }) {
                result["mean_active_stems"] = tracks.reduce(0.0) { $0 + result[$1 + "_activity_fraction", default: 0] }
            }
        }
        return result
    }

    private static func unionDuration(_ ranges: [AnalysisRange]) -> Double {
        mergedRanges(ranges).reduce(0) { $0 + $1.duration }
    }

    static func mergedRanges(_ ranges: [AnalysisRange]) -> [AnalysisRange] {
        var merged: [AnalysisRange] = []
        for range in ranges.filter({ $0.duration > 0 }).sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, range.start <= last.end { merged[merged.count - 1].end = max(last.end, range.end) }
            else { merged.append(range) }
        }
        return merged
    }

    func unanalyzedRanges(in range: AnalysisRange, runIDs: Set<String>? = nil) -> [AnalysisRange] {
        let measured = (cloudRuns ?? []).filter { run in
            (runIDs == nil || runIDs?.contains(run.id) == true) && [.audio, .interpretation].contains(run.task) && ["完成", "无可靠结果"].contains(run.status)
        }.flatMap { $0.options?.focusRanges.isEmpty == false ? $0.options?.focusRanges ?? [] : [$0.range] }
            .map { AnalysisRange(start: max(range.start, $0.start), end: min(range.end, $0.end)) }
        return range.excluding(Self.mergedRanges(measured))
    }
}
