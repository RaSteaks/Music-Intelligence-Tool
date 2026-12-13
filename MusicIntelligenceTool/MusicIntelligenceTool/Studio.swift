import Accelerate
import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers
import Observation

enum StudioError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

enum Runtime {
    static let toolPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    static var root: URL {
        if let path = ProcessInfo.processInfo.environment["MIT_RUNTIME"] ?? UserDefaults.standard.string(forKey: "runtime") {
            return URL(fileURLWithPath: path)
        }
        #if DEBUG
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: source.appendingPathComponent(".venv/bin/python").path) { return source }
        #endif
        return URL.applicationSupportDirectory.appendingPathComponent("MusicIntelligenceTool/Runtime")
    }
    static func process(_ script: String, args: [String], python: String = ".venv/bin/python", root: URL = Runtime.root) throws -> Process {
        guard let file = Bundle.main.url(forResource: script, withExtension: "py") else {
            throw StudioError.message("应用缺少脚本 \(script)")
        }
        let executable = root.appendingPathComponent(python)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw StudioError.message("Python 环境尚未安装，请运行 script/setup.sh，或选择已有运行环境。")
        }
        let p = Process()
        p.executableURL = executable
        p.arguments = [file.path] + args
        var environment = ProcessInfo.processInfo.environment.merging([
            "PATH": executable.deletingLastPathComponent().path + ":" + toolPath,
            "PYTHONUNBUFFERED": "1", "PYTHONDONTWRITEBYTECODE": "1",
            "TOKENIZERS_PARALLELISM": "false"
        ]) { _, new in new }
        // Python.org installations can lack OpenSSL's CA bundle. Use macOS's
        // CA file for the workers and their children unless the user set one.
        let systemCA = "/etc/ssl/cert.pem"
        if environment["SSL_CERT_FILE"] == nil, environment["SSL_CERT_DIR"] == nil,
           FileManager.default.isReadableFile(atPath: systemCA) {
            environment["SSL_CERT_FILE"] = systemCA
        }
        p.environment = environment
        return p
    }
}

/// A track the user opened, kept per library so the record shelf can render it from its saved analysis.
struct RecentTrack: Codable, Equatable, Identifiable {
    var trackID: String
    var path: String
    var openedAt: Date
    var id: String { trackID }
    var title: String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
}

struct LocalAnalysisResult: Identifiable {
    let id = UUID()
    let jobs: [AnalysisJob]
    let states: [AnalysisJob: String]
    let range: ClosedRange<Double>
    let cancelled: Bool
}

@MainActor @Observable
final class Studio {
    static let audioContentTypes = ["wav", "mp3", "flac", "m4a"].compactMap { UTType(filenameExtension: $0) }
    let modelEnvironment: ModelEnvironment
    let externalModels: ExternalModels
    let root: URL
    var song: SongRecord? {
        didSet {
            refreshSelection()
            let timeline = BeatTimeline(song?.marks ?? [], locked: song?.beatGridLocked == true)
            if timeline != beatTimeline {
                metronome.reset()
                beatTimeline = timeline
                if timeline.beats.isEmpty { metronomeEnabled = false }
            }
        }
    }
    private(set) var beatTimeline = BeatTimeline([])
    private let metronome = BeatMetronome()
    var metronomeEnabled = false {
        didSet {
            if metronomeEnabled { scheduleClicks() }
            else { metronome.reset() }
        }
    }
    var selected: String? {
        didSet { refreshSelection() }
    }
    private(set) var row: Mark?
    private(set) var inPoint: Double?
    private(set) var outPoint: Double?
    var selection: ClosedRange<Double>? {
        get {
            guard let inPoint, let outPoint else { return nil }
            return inPoint...outPoint
        }
        set {
            clearAudition()
            inPoint = newValue?.lowerBound
            outPoint = newValue?.upperBound
        }
    }
    var peaks: [Float] = []
    var zoom = 1.0
    var snap = true
    var loop = false {
        didSet { if !loop { auditionRange = nil } }
    }
    private(set) var auditionRange: ClosedRange<Double>?
    var cursor = 0.0
    var playing = false
    var stem = "原曲"
    var visibleKinds: Set<String> = ["section", "note"]
    /// Event sub-lanes ("event:vocals" …) hidden one at a time while the event track itself stays on.
    var hiddenLanes: Set<String> = []
    /// First data lane shown when more lanes are on than the canvas can fit.
    var laneScroll = 0
    var notice: String?
    var serviceStatus = "未启动"
    private var agentSendID: UUID?
    var sendingToAgent: Bool { agentSendID != nil }
    private(set) var agentSendStatus: String?
    static var channelEndpoint: URL {
        let port = ProcessInfo.processInfo.environment["MIT_CHANNEL_PORT"].flatMap(Int.init) ?? 18766
        return URL(string: "http://127.0.0.1:\(port)/handoff")!
    }
    static let defaultMCPPort = 18765
    /// MIT_MCP_PORT (used by tests) overrides the port chosen in Settings.
    static let portOverride = ProcessInfo.processInfo.environment["MIT_MCP_PORT"].flatMap { Int($0) }
    private(set) var mcpPort = portOverride ?? (UserDefaults.standard.object(forKey: "mcpPort") as? Int) ?? defaultMCPPort
    var mcpEndpoint: String { "http://127.0.0.1:\(mcpPort)/mcp" }
    var activeJob: AnalysisJob?
    private(set) var activeAnalysisRange: ClosedRange<Double>?
    private(set) var lastAnalysisResult: LocalAnalysisResult?
    private var analysisTask: Task<Void, Never>?
    private(set) var isSaving = false
    @ObservationIgnored private var writeWaiters: [CheckedContinuation<Void, Never>] = []
    private var player: AVAudioPlayer?
    private var worker: Process?
    private var service: Process?
    private var serviceReader: FileHandle?
    private var serviceInput: FileHandle?
    private enum UndoEntry {
        case marks(prior: [Mark], affected: Set<String>)
        case grid(GridUndo)
    }
    private var history: [UndoEntry] = []
    // A save revision changes on every undo and edit. Only later worker writes
    // supersede the measurements captured by earlier grid edits.
    @ObservationIgnored private var gridAnalysisRevision = 0

    private struct GridUndo {
        let analysisRevision: Int
        let points: [Mark]
        let locked: Bool?
        var jobs: [String: (status: String?, range: AnalysisRange?, coverage: [AnalysisCoverage]?)] = [:]
        var changed: [String: (stale: Bool?, barBeat: Double?)] = [:]
        var splitAttacks = Set<String>()
        var runs: [String: String] = [:]
        var batches = Set<String>()

        init(before: SongRecord, after: SongRecord, analysisRevision: Int) {
            self.analysisRevision = analysisRevision
            points = before.marks.filter(\.isBeatPoint)
            locked = before.beatGridLocked
            for key in ["rhythm", "harmony", "groove"] {
                if before.status[key] != after.status[key] || before.completedRanges?[key] != after.completedRanges?[key] ||
                    before.coverage?[key] != after.coverage?[key] {
                    jobs[key] = (before.status[key], before.completedRanges?[key], before.coverage?[key])
                }
            }
            // Keep the delta by ID, including any single attacks split off
            // from pairs that straddle the affected beat interval.
            let kinds: Set<String> = ["chord", "rhythm_summary", "tempo", "groove_hit", "groove_summary"]
            let previous = Dictionary(uniqueKeysWithValues: before.marks.lazy.filter { kinds.contains($0.kind) }
                .map { ($0.id, ($0.analysisStale, $0.metrics["bar_beat"])) })
            for row in after.marks where kinds.contains(row.kind) {
                if let old = previous[row.id], old.0 != row.analysisStale || old.1 != row.metrics["bar_beat"] {
                    changed[row.id] = old
                }
                if row.kind == "groove_hit", previous[row.id] == nil { splitAttacks.insert(row.id) }
            }
            let staleRuns = Set((after.cloudRuns ?? []).filter { $0.status == "待更新" }.map(\.id))
            for run in before.cloudRuns ?? [] where run.hasCurrentResult && staleRuns.contains(run.id) {
                runs[run.id] = run.status
            }
            for batch in before.cloudBatches ?? [] where batch.status == "完成" && batch.runIDs.contains(where: { runs[$0] != nil }) {
                batches.insert(batch.id)
            }
        }

        func restoreDependents(in record: inout SongRecord) {
            if !splitAttacks.isEmpty { record.marks.removeAll { splitAttacks.contains($0.id) } }
            for (key, job) in jobs {
                record.status[key] = job.status
                record.completedRanges?[key] = job.range
                record.coverage?[key] = job.coverage
            }
            for i in record.marks.indices {
                if let old = changed[record.marks[i].id] {
                    record.marks[i].analysisStale = old.stale
                    record.marks[i].metrics["bar_beat"] = old.barBeat
                }
                guard !runs.isEmpty else { continue }
                for (key, field) in record.marks[i].fields {
                    if let origin = field.origin, origin.stale, runs[origin.runID] != nil {
                        record.marks[i].fields[key]?.origin?.stale = false
                    }
                }
            }
            // Re-arm only runs invalidated by this edit. The normal save path
            // verifies their input fingerprints and dependencies before publication.
            for (i, run) in (record.cloudRuns ?? []).enumerated() where run.status == "待更新" {
                if let status = runs[run.id] { record.cloudRuns?[i].status = status }
            }
            for (i, batch) in (record.cloudBatches ?? []).enumerated() where batch.status == "待更新" && batches.contains(batch.id) {
                record.cloudBatches?[i].status = "完成"
            }
        }
    }
    private var peakTask: Task<Void, Never>?
    private var cloudTask: Task<Void, Never>?
    var cloudProgress: String?
    private(set) var completedComparisonID: String?
    var cloudRunning: Bool { cloudTask != nil }
    private(set) var recents: [RecentTrack] = []
    private var recentsFile: URL { root.appendingPathComponent("recents.json") }

    init(root: URL? = nil, credentials: CloudCredentialStore = KeychainCredentials()) {
        let custom = ProcessInfo.processInfo.environment["MIT_LIBRARY"].map { URL(fileURLWithPath: $0) }
        self.root = root ?? custom ?? URL.applicationSupportDirectory.appendingPathComponent("MusicIntelligenceTool/Tracks")
        modelEnvironment = ModelEnvironment(cacheDirectory: self.root.appendingPathComponent(".environment"))
        externalModels = ExternalModels(directory: self.root.appendingPathComponent(".external-models"), credentials: credentials)
        recents = (try? JSONDecoder().decode([RecentTrack].self, from: Data(contentsOf: recentsFile))) ?? []
    }

    // Loop playback reads this every display tick. Look up the ID only when its inputs change.
    private func refreshSelection() {
        row = selected.flatMap { id in song?.marks.first { $0.id == id } }
    }
    var canUndo: Bool { !history.isEmpty }
    var position: Double { playing ? player?.currentTime ?? cursor : cursor }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.audioContentTypes
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await waitForPendingWrites()
                do { try open(url) } catch { notice = error.localizedDescription }
            }
        }
    }

    func openDroppedAudio(_ urls: [URL]) -> Bool {
        guard urls.count == 1 else {
            notice = "请一次拖入一个音频文件。"
            return false
        }
        let url = urls[0]
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension.lowercased()),
              Self.audioContentTypes.contains(where: { type.conforms(to: $0) }) else {
            notice = "请拖入本地音频文件，支持 WAV、MP3、FLAC 或 M4A。"
            return false
        }
        if isSaving, activeJob == nil, !cloudRunning {
            // Accept the drop without blocking the event loop while an edit finishes.
            Task {
                await waitForPendingWrites()
                do { try open(url) } catch { notice = error.localizedDescription }
            }
            return true
        }
        do {
            // Use the same import path so drops preserve saved edits and respect active analysis jobs.
            try open(url)
            return true
        } catch {
            notice = error.localizedDescription
            return false
        }
    }

    func open(_ url: URL) throws {
        let path = url.standardizedFileURL.resolvingSymlinksInPath()
        if song?.path == path.path { return }
        guard activeJob == nil, !cloudRunning else { throw StudioError.message("请等待当前分析或取消后切换歌曲。") }
        guard !isSaving else { throw StudioError.message("正在保存当前歌曲，请稍后再切换。") }
        let audio = try AVAudioPlayer(contentsOf: path)
        guard audio.duration > 0 else { throw StudioError.message("文件没有可播放的音频。") }
        var record = SongRecord(url: path, duration: audio.duration)
        let dir = root.appendingPathComponent(record.trackID)
        let file = dir.appendingPathComponent("analysis.json")
        var needsSave = true
        if FileManager.default.fileExists(atPath: file.path) {
            record = try JSONDecoder().decode(SongRecord.self, from: Data(contentsOf: file))
            let previousVersions = record.versionComparisons
            if let versions = previousVersions {
                record.versionComparisons = versions.map { value in
                    var updated = value
                    updated.refreshFiles(owner: path.path)
                    updated.checkSections(owner: record, root: root)
                    updated.refreshDifferences(owner: record)
                    return updated
                }
            }
            let previousStatus = record.status
            let previousCloudStatus = record.cloudRuns?.map(\.status)
            let previousBatchStatus = record.cloudBatches?.map(\.status)
            let previousMarks = record.marks
            for index in record.marks.indices where record.marks[index].kind == "emotion" {
                record.marks[index].describeMusic2EmoWindow()
            }
            for (key, state) in record.status where state == "分析中" { record.status[key] = "已中断" }
            for index in record.cloudRuns?.indices ?? 0..<0 {
                if ["准备中", "分析中"].contains(record.cloudRuns?[index].status ?? "") {
                    record.cloudRuns?[index].status = "已中断"
                    record.cloudRuns?[index].message = "应用退出前的请求未确认完成；如已提交，可能仍产生费用。"
                }
            }
            for index in record.cloudBatches?.indices ?? 0..<0 where record.cloudBatches?[index].status == "分析中" {
                record.cloudBatches?[index].status = "已中断"
                record.cloudBatches?[index].message = "批次已中断；已完成片段保留，重新运行可复用有效缓存。"
            }
            record.reconcileCloudResults()
            needsSave = record.versionComparisons != previousVersions || record.schemaVersion < SongRecord.currentSchemaVersion ||
                record.sectionAnalyses == nil || record.harmonyAnalysis == nil || record.status != previousStatus ||
                record.cloudRuns?.map(\.status) != previousCloudStatus || record.cloudBatches?.map(\.status) != previousBatchStatus ||
                record.marks != previousMarks
        } else if path == Bundle.main.url(forResource: "Study", withExtension: "wav")?.standardizedFileURL.resolvingSymlinksInPath(),
                  let example = Bundle.main.url(forResource: "Study", withExtension: "json") {
            record.marks = try JSONDecoder().decode(SongRecord.self, from: Data(contentsOf: example)).marks
        }
        // Save only when recovery or a legacy result upgrade changed the record.
        if needsSave { try record.save(in: root) }
        metronomeEnabled = false
        player?.stop()
        player = audio
        song = record
        remember(record)
        // Invalidate old receipts even when switching away and back to the same track.
        // The agent can still read the previous snapshot, but it no longer owns this workspace's status.
        agentSendID = nil
        agentSendStatus = nil
        lastAnalysisResult = nil
        completedComparisonID = nil
        selected = record.sections.first?.id
        playing = false
        stem = "原曲"
        cursor = 0
        zoom = 1
        selection = nil
        history = []
        gridAnalysisRevision = 0
        peaks = []
        peakTask?.cancel()
        peakTask = Task { [weak self] in
            do {
                let bins = try await Self.waveform(path)
                if !Task.isCancelled { self?.peaks = bins }
            } catch { if !Task.isCancelled { self?.notice = error.localizedDescription } }
        }
    }

    private func remember(_ record: SongRecord) {
        recents.removeAll { $0.trackID == record.trackID }
        recents.insert(RecentTrack(trackID: record.trackID, path: record.path, openedAt: Date()), at: 0)
        recents = Array(recents.prefix(12))
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder().encode(recents).write(to: recentsFile, options: .atomic)
        } catch { /* The shelf is a convenience; failing to save it must not block opening a song. */ }
    }

    func openRecent(_ recent: RecentTrack) {
        guard FileManager.default.fileExists(atPath: recent.path) else {
            notice = "找不到原音频文件：" + recent.path
            return
        }
        do { try open(URL(fileURLWithPath: recent.path)) } catch { notice = error.localizedDescription }
    }

    /// Reads a saved record for the shelf without opening it.
    nonisolated static func savedRecord(in root: URL, trackID: String) -> SongRecord? {
        let file = root.appendingPathComponent(trackID).appendingPathComponent("analysis.json")
        return try? JSONDecoder().decode(SongRecord.self, from: Data(contentsOf: file))
    }

    @discardableResult func openStudy() -> Bool {
        guard let url = Bundle.main.url(forResource: "Study", withExtension: "wav") else { return false }
        do { try open(url); return true } catch { notice = error.localizedDescription; return false }
    }

    @concurrent nonisolated static func waveform(_ url: URL) async throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let count = max(1, min(24000, Int(file.length)))
        var bins = [Float](repeating: 0, count: count)
        let size = AVAudioFrameCount(16384)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: size) else { return bins }
        var index: Int64 = 0
        while index < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: size)
            guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { break }
            // A decoder can refine its length while reading compressed audio.
            let frames = file.length
            let channelCount = Int(buffer.format.channelCount)
            let start = index, stop = index + Int64(buffer.frameLength)
            // Samples assigned to bin k by floor(frame * count / frames) end
            // just before ceil((k + 1) * frames / count). A bin may span reads.
            while index < stop {
                let bin = min(count - 1, Int(index * Int64(count) / frames))
                let boundary = (Int64(bin + 1) * frames + Int64(count - 1)) / Int64(count)
                let next = bin == count - 1 ? stop : min(stop, boundary)
                let offset = Int(index - start)
                for ch in 0..<channelCount {
                    var peak: Float = 0
                    vDSP_maxmgv(channels[ch] + offset, 1, &peak, vDSP_Length(next - index))
                    bins[bin] = max(bins[bin], peak)
                }
                index = next
            }
        }
        return bins
    }

    func seek(_ t: Double) {
        cursor = max(0, min(song?.duration ?? 0, t))
        // A paused scrub only moves the editor cursor. Position the decoder once when playback starts.
        if playing {
            metronome.reset()
            player?.currentTime = cursor
            scheduleClicks()
        }
    }
    func markPoint(_ edge: CueEdge) {
        guard song != nil else { return }
        let time = position
        if edge == .entry {
            // An explicit in-point starts a fresh pair, even inside the previous selection.
            outPoint = nil
        } else if let outPoint, time > outPoint {
            inPoint = outPoint
        } else if inPoint == nil || time < (inPoint ?? 0) {
            // Start at zero for the first out-point, or when marking before the current in-point.
            inPoint = 0
        }
        setPoint(edge, at: time)
    }
    func setPoint(_ edge: CueEdge, at time: Double) {
        guard let song else { return }
        clearAudition()
        let t = min(song.duration, max(0, time))
        // Handle edits preserve the opposite endpoint unless it would invert the range.
        switch edge {
        case .entry:
            if let outPoint, t > outPoint { self.outPoint = nil }
            inPoint = t
        case .exit:
            if let inPoint, t < inPoint { self.inPoint = nil }
            outPoint = t
        }
    }
    func togglePlayback() {
        guard let player else { return }
        if playing { cursor = player.currentTime; player.pause(); playing = false; metronome.reset() }
        else {
            if loop, let range = loopRange, !range.contains(cursor) { seek(range.lowerBound) }
            if cursor >= player.duration { seek(0) }
            player.currentTime = cursor
            playing = player.play()
            scheduleClicks()
        }
    }
    private func scheduleClicks() {
        guard metronomeEnabled, playing, let player else { return }
        var end = player.duration
        if loop, let range = loopRange, range.lowerBound < range.upperBound { end = min(end, range.upperBound) }
        do {
            try metronome.update(player: player, grid: beatTimeline, until: end)
        } catch {
            metronomeEnabled = false
            notice = error.localizedDescription
        }
    }
    var loopRange: ClosedRange<Double>? { auditionRange ?? selection ?? row?.timeRange }

    /// Listening to an item must not replace the cue points used by editing and analysis.
    func audition(_ range: ClosedRange<Double>) {
        guard range.lowerBound < range.upperBound else { return }
        auditionRange = range
        loop = true
        seek(range.lowerBound)
        if !playing { togglePlayback() }
    }

    private func clearAudition(pause: Bool = false) {
        guard auditionRange != nil else { return }
        loop = false
        if pause && playing { togglePlayback() }
    }
    func tick() {
        guard playing, let player else { return }
        if loop, let r = loopRange, r.upperBound > r.lowerBound,
           !player.isPlaying || player.currentTime >= r.upperBound { seek(r.lowerBound); player.play() }
        else if !player.isPlaying { playing = false; metronome.reset(); seek(0) }
        else { cursor = player.currentTime }
        scheduleClicks()
    }
    func chooseStem(_ name: String) {
        guard let song, let path = name == "原曲" ? song.path : song.stems[name] else { return }
        do {
            let next = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
            next.currentTime = position
            metronome.reset()
            player?.stop()
            player = next
            stem = name
            if playing { playing = next.play(); scheduleClicks() }
        } catch { notice = error.localizedDescription }
    }

    // Reserve the writer BEFORE taking a snapshot. Main-actor isolation alone allows
    // another edit to read an old revision while the first one is being encoded.
    private func beginWrite() async {
        if isSaving {
            await withCheckedContinuation { writeWaiters.append($0) }
        } else {
            isSaving = true
        }
    }

    private func endWrite() {
        if writeWaiters.isEmpty { isSaving = false }
        else { writeWaiters.removeFirst().resume() }
    }

    // Publication follows the atomic write, including when a job is cancelled mid-save.
    @discardableResult private func persist(_ record: SongRecord) async throws -> SongRecord {
        let saved = try await record.saved(in: root, previous: song)
        song = saved
        return saved
    }

    @discardableResult func updateRecord(_ update: @MainActor (inout SongRecord) async throws -> Void) async throws -> SongRecord {
        await beginWrite()
        defer { endWrite() }
        guard var current = song else { throw StudioError.message("歌曲已关闭。") }
        let previousStatus = current.status
        try await update(&current)
        let saved = try await persist(current)
        if [AnalysisJob.structure, .rhythm, .harmony, .groove].contains(where: {
            $0 == activeJob || previousStatus[$0.rawValue] != saved.status[$0.rawValue]
        }) {
            gridAnalysisRevision = saved.revision
        }
        return saved
    }

    /// A no-op is safe to continue from, but a failed save must leave any draft open.
    @discardableResult func edit(_ change: (inout SongRecord) throws -> Void) async -> Bool {
        await beginWrite()
        defer { endWrite() }
        guard var current = song else { return false }
        let old = current.marks
        do { try change(&current) }
        catch { notice = error.localizedDescription; return false }
        guard old != current.marks else { return true }
        // Most edits only change fields in place. Avoid building two full mark
        // dictionaries for these edits, while keeping undo independent of ordering.
        var changed = Set<String>()
        if old.count == current.marks.count && zip(old, current.marks).allSatisfy({ $0.id == $1.id }) {
            for (before, after) in zip(old, current.marks) where before != after { changed.insert(before.id) }
        } else {
            var previous = Dictionary(uniqueKeysWithValues: old.lazy.map { ($0.id, $0) })
            for mark in current.marks {
                if previous.removeValue(forKey: mark.id) != mark { changed.insert(mark.id) }
            }
            changed.formUnion(previous.keys)
        }
        let prior = old.filter { changed.contains($0.id) }
        if let song, prior.contains(where: { $0.kind == "event" }) ||
            current.marks.contains(where: { $0.kind == "event" && changed.contains($0.id) }) {
            current.invalidateMelody(afterVocalActivity: song.melodyVocalActivity)
        }
        if old.filter({ $0.kind == "section" }).map(\.end) != current.sections.map(\.end) {
            current.invalidateAnalysis(.emotion)
            current.invalidateAnalysis(.repetition)
            current.invalidateAnalysis(.harmony, kinds: ["key_region", "modulation"])
        }
        do {
            try await persist(current)
            history.append(.marks(prior: prior, affected: changed))
            return true
        } catch { notice = error.localizedDescription; return false }
    }
    func editBeatGrid(_ edit: BeatEdit) async {
        await beginWrite()
        defer { endWrite() }
        guard let previous = song else { return }
        var current = previous
        // A grid includes the absence of deleted beats. Restore all its points together
        // on undo, even if an unlocked analysis has since produced different IDs.
        do {
            try current.editBeats(edit)
            current.invalidateBeatDependents(previous: beatTimeline)
            let saved = try await persist(current)
            history.append(.grid(GridUndo(before: previous, after: saved, analysisRevision: gridAnalysisRevision)))
            visibleKinds.formUnion(["beat", "downbeat"])
            if !playing, case .move(_, let time) = edit { seek(time) }
        } catch { notice = error.localizedDescription }
    }

    /// Returns whether an edit was actually undone, so the caller can confirm it.
    @discardableResult func undo() async -> Bool {
        await beginWrite()
        defer { endWrite() }
        guard let entry = history.last, var current = song else { return false }
        switch entry {
        case .marks(let prior, let affected):
            current.marks.removeAll { affected.contains($0.id) }
            current.marks += prior
            if let song, prior.contains(where: { $0.kind == "event" }) ||
                song.marks.contains(where: { affected.contains($0.id) && $0.kind == "event" }) {
                current.invalidateMelody(afterVocalActivity: song.melodyVocalActivity)
            }
        case .grid(let grid):
            current.marks.removeAll { $0.isBeatPoint }
            current.marks += grid.points
            current.beatGridLocked = grid.locked
            if grid.analysisRevision == gridAnalysisRevision {
                grid.restoreDependents(in: &current)
            } else {
                current.invalidateBeatDependents(previous: beatTimeline)
            }
        }
        do {
            try await persist(current)
            history.removeLast()
            if row == nil { selected = current.sections.first?.id }
            return true
        } catch { notice = error.localizedDescription; return false }
    }
    func select(_ mark: Mark) {
        clearAudition(pause: true)
        selected = mark.id
        seek(mark.start)
    }

    func deselect() {
        clearAudition(pause: true)
        selected = nil
    }

    func deleteSection(_ id: String) async {
        var neighbour: String?
        await edit { neighbour = $0.deleteSection(id) }
        if selected == id, row == nil { clearAudition(pause: true); selected = neighbour }
    }

    func deleteMark(_ id: String) async {
        guard let mark = song?.marks.first(where: { $0.id == id }) else { return }
        if mark.kind == "section" {
            await deleteSection(id)
            return
        }
        await edit { doc in
            guard let index = doc.marks.firstIndex(where: { $0.id == id }) else { return }
            let removed = doc.marks.remove(at: index)
            if removed.kind == "lyric" {
                // Word alignment belongs to the removed text and must share its undo entry.
                doc.invalidateWords(from: removed.start, to: removed.end)
            }
        }
        if selected == id, row == nil { deselect() }
    }

    @discardableResult func add(_ kind: String, in range: ClosedRange<Double>? = nil, label: String = "") async -> Bool {
        let previousSelection = selected
        let a = range?.lowerBound ?? inPoint ?? outPoint ?? position
        let b = range?.upperBound ?? outPoint ?? a
        if kind == "section" {
            guard await edit({ doc in
                for t in [a, b] {
                    if let part = doc.sections.first(where: { $0.start < t && t < $0.end }) { doc.split(part.id, at: t) }
                }
            }) else { return false }
            if selected == previousSelection { selected = song?.sections.first(where: { $0.start == a })?.id }
        } else {
            let row = Mark.manual(kind, from: a, to: b, label: label)
            guard await edit({ $0.marks.append(row) }) else { return false }
            if selected == previousSelection {
                clearAudition(pause: true)
                selected = row.id
            }
            visibleKinds.insert(kind)
        }
        return true
    }
    /// Sends `snapshot` when given (the revision the handoff preview showed), otherwise the current song.
    func sendToAgent(_ snapshot: SongRecord? = nil) async {
        guard !sendingToAgent, let song = snapshot ?? self.song else { return }
        let endpoint = Self.channelEndpoint
        // Capture the clicked revision before awaiting: analysis and edits may continue during delivery.
        let sendID = UUID()
        agentSendID = sendID
        agentSendStatus = "正在发送完整分析记录…"
        defer {
            // An older request must not unlock the send button for a newer handoff.
            if agentSendID == sendID { agentSendID = nil }
        }
        struct Receipt: Decodable {
            var handoff_id: String
            var status: String
        }
        do {
            var request = URLRequest(url: endpoint, timeoutInterval: 3)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try await Task.detached(priority: .userInitiated) { try JSONEncoder().encode(song) }.value
            guard agentSendID == sendID else { return }
            let (data, response) = try await URLSession.shared.data(for: request)
            guard agentSendID == sendID else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 202 else {
                throw StudioError.message("音乐接收服务未接受记录，请检查 Claude Code 的 Channel 配置后重试。")
            }
            let receipt = try JSONDecoder().decode(Receipt.self, from: data)
            agentSendStatus = "已通知 Claude Code，等待读取完整记录…"
            let statusURL = endpoint.appendingPathComponent(receipt.handoff_id)
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(500))
                guard agentSendID == sendID else { return }
                let (statusData, statusResponse) = try await URLSession.shared.data(for: URLRequest(url: statusURL, timeoutInterval: 3))
                guard agentSendID == sendID else { return }
                guard (statusResponse as? HTTPURLResponse)?.statusCode == 200 else {
                    throw StudioError.message("音乐接收服务已重启或交接记录已失效，请重新发送。")
                }
                let delivery = try JSONDecoder().decode(Receipt.self, from: statusData)
                if delivery.status == "read" {
                    agentSendStatus = "Claude Code 已读取完整记录（修订 \(song.revision)）"
                    return
                }
                if delivery.status == "reading" { agentSendStatus = "Claude Code 正在读取完整记录…" }
            }
            // Channels do not acknowledge notifications. A queued event must never look like confirmed delivery.
            agentSendStatus = "已通知 Claude Code，尚未确认读取；请检查 Channel 是否启用。"
        } catch {
            guard agentSendID == sendID else { return }
            agentSendStatus = "未确认发送，请检查 Claude Code 连接后重试。"
            notice = "无法确认 Claude Code 已读取记录。请先启动音乐接收服务，再重试。\n" + error.localizedDescription
        }
    }

    /// Returns the written file, or nil when cancelled or failed (failures raise a notice).
    @discardableResult func exportJSON(_ snapshot: SongRecord? = nil) -> URL? {
        guard let song = snapshot ?? song else { return nil }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = URL(fileURLWithPath: song.path).deletingPathExtension().lastPathComponent + ".analysis.json"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(song).write(to: url, options: .atomic)
            return url
        } catch { notice = error.localizedDescription; return nil }
    }

    func run(_ jobs: [AnalysisJob], range: ClosedRange<Double>? = nil, skipCompleted: Bool = false, melodySource: String = "follow") {
        guard !jobs.isEmpty, activeJob == nil, !modelEnvironment.isModifyingFiles, let song else { return }
        let whole = 0...song.duration
        let requested = range ?? whole
        // MCP needs an immediate running/ready answer. Later jobs are rechecked
        // at the front of the queue because an upstream result can invalidate them.
        guard let first = jobs.firstIndex(where: { !skipCompleted || !song.hasCompleted($0, in: $0.requiresWholeTrack ? whole : requested) }) else { return }
        lastAnalysisResult = nil
        activeJob = jobs[first]
        analysisTask = Task {
            defer { analysisTask = nil; activeJob = nil; activeAnalysisRange = nil }
            if jobs.contains(.melody), melodySource != "follow" {
                guard await edit({ $0.setMelodySource(melodySource, in: requested) }) else { return }
            }
            var started: [AnalysisJob] = []
            var states: [AnalysisJob: String] = [:]
            for job in jobs[first...] {
                if Task.isCancelled { break }
                let bounds = job.requiresWholeTrack ? whole : requested
                if skipCompleted, self.song?.hasCompleted(job, in: bounds) == true { continue }
                started.append(job)
                activeJob = job
                activeAnalysisRange = bounds
                do {
                    guard bounds.upperBound > bounds.lowerBound else { throw StudioError.message("请选择有时长的区间。") }
                    let source = try await updateRecord { $0.status[job.rawValue] = "分析中" }
                    try Task.checkCancellation()
                    let result = try await analyze(job, in: bounds, source: source)
                    let saved = try await updateRecord { current in
                        try Task.checkCancellation()
                        Self.merge(result, job: job, bounds: bounds, source: source, into: &current)
                    }
                    states[job] = saved.status[job.rawValue]
                } catch {
                    let status = Task.isCancelled ? "已取消" : "失败 · " + error.localizedDescription
                    do {
                        try await updateRecord { $0.status[job.rawValue] = status }
                        states[job] = status
                    } catch {
                        states[job] = "未保存结果"
                        notice = error.localizedDescription
                    }
                }
            }
            let actual = started.allSatisfy(\.requiresWholeTrack) ? whole : requested
            lastAnalysisResult = LocalAnalysisResult(jobs: started, states: states, range: actual, cancelled: Task.isCancelled)
        }
    }

    // Compare the exact input revision with the latest saved edits, after acquiring
    // the writer. Edits made while Python was running must survive the merge.
    private static func merge(_ result: JobResult, job: AnalysisJob, bounds: ClosedRange<Double>,
                              source doc: SongRecord, into current: inout SongRecord) {
        func inputMarks(_ record: SongRecord) -> [Mark] {
            let scope = bounds.lowerBound..<bounds.upperBound
            switch job {
            case .alignment: return record.marks.filter { $0.kind == "lyric" && $0.start >= bounds.lowerBound && $0.end <= bounds.upperBound }
            case .melody: return record.marks.filter { $0.kind == "melody_source" && $0.overlaps(scope) }
            default: return []
            }
        }
        let sourceMarks = inputMarks(doc)
        func sourceActivity(_ record: SongRecord) -> [AnalysisRange] {
            guard job == .melody, record.stems["vocals"] != nil else { return [] }
            return record.melodyVocalActivity.compactMap { span in
                let overlap = AnalysisRange(start: max(span.start, bounds.lowerBound), end: min(span.end, bounds.upperBound))
                return overlap.duration > 0 ? overlap : nil
            }
        }
        let previousActivity = sourceActivity(doc)
        let scope = bounds.lowerBound..<bounds.upperBound
        if job == .rhythm || job == .harmony || job == .groove {
            let before = BeatTimeline(doc.marks, locked: doc.beatGridLocked == true)
            let after = BeatTimeline(current.marks, locked: current.beatGridLocked == true)
            // Groove pairing uses neighbours outside the requested range. A bar-only
            // edit must not discard an unrelated chord analysis still in flight.
            if job == .groove && (before.beats != after.beats || before.downbeats != after.downbeats) {
                current.invalidateAnalysis(.groove, in: scope)
                return
            }
            let trackingChanged = doc.beatGridLocked != current.beatGridLocked || before.beatKind != after.beatKind
            if job == .rhythm && (trackingChanged || before.beats != after.beats || before.downbeats != after.downbeats) {
                current.invalidateAnalysis(.rhythm, kinds: ["tempo", "rhythm_summary"], in: scope)
                return
            }
            if job == .harmony && before.harmonyBeats(in: scope) != after.harmonyBeats(in: scope) {
                current.invalidateAnalysis(.harmony, kinds: ["chord"], in: scope)
                return
            }
        }
        guard sourceMarks == inputMarks(current), previousActivity == sourceActivity(current) else {
            current.invalidateAnalysis(job, in: scope)
            return
        }
        current.apply(result, job: job, range: scope)
        if [.emotion, .repetition, .harmony].contains(job),
           doc.sections.map({ [$0.start, $0.end] }) != current.sections.map({ [$0.start, $0.end] }) {
            current.invalidateAnalysis(job)
        }
    }

    private func analyze(_ job: AnalysisJob, in bounds: ClosedRange<Double>, source doc: SongRecord) async throws -> JobResult {
        let dir = root.appendingPathComponent(doc.trackID)
        let runID = UUID().uuidString
        // Pin the committed file before yielding to another edit. Atomic replacements
        // of analysis.json during Python startup must not change the worker's input.
        let input = dir.appendingPathComponent(runID+"-input.json")
        let live = dir.appendingPathComponent("analysis.json")
        do { try FileManager.default.linkItem(at: live, to: input) }
        catch { try FileManager.default.copyItem(at: live, to: input) }
        defer { try? FileManager.default.removeItem(at: input) }
        let out = dir.appendingPathComponent(runID+".json")
        let log = dir.appendingPathComponent(job.rawValue+".log")
        let python: String
        switch job {
        case .emotion: python = ".venv-emotion/bin/python"
        case .alignment: python = ".venv-align/bin/python"
        case .melody: python = ".venv-music/bin/python"
        default: python = ".venv/bin/python"
        }
        let p = try Runtime.process("analysis_worker", args: [job.rawValue, input.path,
            out.path, Runtime.root.path, String(bounds.lowerBound), String(bounds.upperBound)], python: python)
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        p.standardOutput = output
        p.standardError = output
        p.currentDirectoryURL = dir
        worker = p
        defer { worker = nil; try? output.close(); try? FileManager.default.removeItem(at: out) }
        return try await withCheckedThrowingContinuation { continuation in
            p.terminationHandler = { proc in
                // The Process callback runs off the main actor. Decode before resuming.
                continuation.resume(with: Result {
                    if proc.terminationStatus != 0 {
                        let lines = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n")
                        throw StudioError.message(String(lines?.last?.suffix(240) ?? "进程退出"))
                    }
                    return try JSONDecoder().decode(JobResult.self, from: Data(contentsOf: out))
                })
            }
            do { try p.run() }
            catch { continuation.resume(throwing: error) }
        }
    }

    func startCloud(connectionID: String, task: CloudTaskKind, range: AnalysisRange, force: Bool = false,
                    options supplied: CloudTaskOptions? = nil) {
        guard !cloudRunning, let snapshot = song,
              let connection = externalModels.configuration.connections.first(where: { $0.id == connectionID }) else { return }
        let options = supplied ?? CloudTaskOptions(audioSources: task == .audio ? [.original] : [])
        do {
            try options.validate(task: task, range: range, duration: snapshot.duration)
            if !options.audioSources.isEmpty && !connection.audioAvailable {
                throw CloudError.configuration("此模型的音频能力未知，请先在外部模型设置中运行音频能力测试。")
            }
            let key = try externalModels.key(for: connection)
            cloudProgress = "准备分析输入…"
            cloudTask = Task {
                defer { cloudTask = nil; cloudProgress = nil }
                do { _ = try await performCloud(snapshot: snapshot, connection: connection, key: key, task: task,
                                                range: range, options: options, force: force) }
                catch { if !Task.isCancelled { notice = error.localizedDescription } }
            }
        } catch { notice = error.localizedDescription }
    }

    func startCloudBatch(connectionID: String, summaryConnectionID: String, plan: CloudBatchPlan, force: Bool = false) {
        guard !cloudRunning, let snapshot = song,
              let connection = externalModels.configuration.connections.first(where: { $0.id == connectionID }),
              let summaryConnection = externalModels.configuration.connections.first(where: { $0.id == summaryConnectionID }) else { return }
        do {
            try connection.validate(); try summaryConnection.validate()
            guard !plan.ranges.isEmpty, plan.requestCount <= plan.maximumRequests, (2...50).contains(plan.maximumRequests),
                  plan.ranges.first?.start == 0, plan.ranges.last?.end == snapshot.duration,
                  zip(plan.ranges, plan.ranges.dropFirst()).allSatisfy({ pair in pair.0.end == pair.1.start }) else {
                throw CloudError.configuration("整曲计划不完整或超过请求上限，请重新预览。")
            }
            for range in plan.ranges {
                try CloudTaskOptions(audioSources: plan.audioSources).validate(task: plan.audioSources.isEmpty ? .interpretation : .audio,
                                                                             range: range, duration: snapshot.duration)
            }
            if !plan.audioSources.isEmpty && !connection.audioAvailable { throw CloudError.configuration("分段模型的音频能力尚未验证。") }
            // Capture both credentials with the reviewed connection snapshots.
            // Editing a connection during a batch must not retarget later calls.
            let key = try externalModels.key(for: connection)
            let summaryKey = try externalModels.key(for: summaryConnection)
            let batch = CloudBatch(ranges: plan.ranges, audioSources: plan.audioSources, maximumRequests: plan.maximumRequests)
            cloudProgress = "准备整曲分析…"
            cloudTask = Task {
                defer { cloudTask = nil; cloudProgress = nil }
                do {
                    try await appendBatch(batch)
                    var completedRuns: [String] = []
                    for (index, range) in plan.ranges.enumerated() {
                        try Task.checkCancellation()
                        let options = CloudTaskOptions(audioSources: plan.audioSources)
                        guard let current = song,
                              try await current.backgroundFingerprint(in: range, options: options) == snapshot.backgroundFingerprint(in: range, options: options) else {
                            throw CloudError.configuration("待分析片段的输入已变化，已停止批次。已完成结果保留，请重新预览后运行。")
                        }
                        let id = try await performCloud(snapshot: snapshot, connection: connection, key: key,
                                                        task: plan.audioSources.isEmpty ? .interpretation : .audio,
                                                        range: range, options: options, force: force, batchID: batch.id,
                                                        progressPrefix: "片段 \(index + 1)/\(plan.ranges.count) · ")
                        completedRuns.append(id)
                        guard song?.hasCurrentCloudRuns(completedRuns) == true else {
                            throw CloudError.configuration("分析期间输入发生变化，已保留候选并停止后续请求。")
                        }
                    }
                    guard let current = song else { throw CloudError.configuration("歌曲已关闭。") }
                    let range = AnalysisRange(start: 0, end: current.duration)
                    let completed = Set(completedRuns)
                    let ids = current.marks.filter { row in
                        guard let origin = row.fields["label"]?.origin else { return false }
                        return completed.contains(origin.runID) && origin.stale == false
                    }.map(\.id).sorted()
                    let options = CloudTaskOptions(inputInsightIDs: ids, compactContext: true,
                                                   missingRanges: current.unanalyzedRanges(in: range, runIDs: completed))
                    let id = try await performCloud(snapshot: current, connection: summaryConnection, key: summaryKey,
                                                    task: .overview, range: range, options: options, force: force,
                                                    batchID: batch.id, progressPrefix: "整曲汇总 · ")
                    try await updateRecord { record in
                        if let index = record.cloudBatches?.firstIndex(where: { $0.id == batch.id }) {
                            record.cloudBatches?[index].summaryRunID = id
                            record.cloudBatches?[index].status = record.cloudRuns?.first(where: { $0.id == id })?.status == "待更新" ? "待更新" : "完成"
                        }
                    }
                } catch {
                    do { try await finishInterruptedBatch(batch.id, error: error) }
                    catch { notice = "批次状态保存失败：" + error.localizedDescription; return }
                    if !Task.isCancelled { notice = error.localizedDescription }
                }
            }
        } catch { notice = error.localizedDescription }
    }

    func startWholeSong(connectionID: String, summaryConnectionID: String?, plan: WholeSongPlan, force: Bool = false) {
        guard !cloudRunning, let snapshot = song,
              let connection = externalModels.configuration.connections.first(where: { $0.id == connectionID }) else { return }
        do {
            let currentPlan = try WholeSongPlan.make(song: snapshot, connection: connection,
                                                     allowedStems: plan.allowedStems, maximumRequests: plan.maximumRequests)
            guard currentPlan.trackID == plan.trackID, currentPlan.sourceStamp == plan.sourceStamp else {
                throw WholeSongPlan.sourceChanged
            }
            guard currentPlan == plan, connection.audioAvailable else {
                throw CloudError.configuration("请重新预览整曲音频范围，并检查所选连接的音频输入能力。")
            }
            // A path can now contain a different recording. The saved timeline and
            // even the current player can still describe the previously opened file.
            let actualDuration = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: snapshot.path)).duration
            guard abs(actualDuration - snapshot.duration) <= 0.05 else {
                throw CloudError.configuration(String(format: "原曲文件时长 %.2f 秒与已存记录 %.2f 秒不符。请恢复原录音后重试，或将新版音频以新文件名打开以建立独立记录。", actualDuration, snapshot.duration))
            }
            let key = try externalModels.key(for: connection)
            // Bind the two reviewed destinations before starting. A short song never
            // needs a summary credential, even when the configured text service is offline.
            var summary: (ModelConnection, String)?
            if plan.requiresSummary {
                guard let text = externalModels.configuration.connections.first(where: { $0.id == (summaryConnectionID ?? connectionID) }) else {
                    throw CloudError.configuration("请选择长歌汇总连接。")
                }
                try text.validate()
                summary = (text, try externalModels.key(for: text))
            }
            var batch = CloudBatch(ranges: plan.windows.map(\.target), audioSources: [.original], maximumRequests: plan.requestCount)
            batch.mode = "wholeSong"
            batch.allowedStems = plan.allowedStems
            cloudProgress = "准备听整首原曲…"
            cloudTask = Task {
                defer { cloudTask = nil; cloudProgress = nil }
                do {
                    try await appendBatch(batch)
                    try await performWholeSong(snapshot: snapshot, connection: connection, key: key,
                                               summary: summary, plan: plan, batchID: batch.id, force: force)
                } catch {
                    do { try await finishInterruptedBatch(batch.id, error: error) }
                    catch { notice = "批次状态保存失败：" + error.localizedDescription; return }
                    if !Task.isCancelled { notice = error.localizedDescription }
                }
            }
        } catch { notice = error.localizedDescription }
    }

    private func appendBatch(_ batch: CloudBatch) async throws {
        try await updateRecord { record in
            if record.cloudBatches == nil { record.cloudBatches = [] }
            record.cloudBatches?.append(batch)
        }
    }

    private func performWholeSong(snapshot: SongRecord, connection: ModelConnection, key: String,
                                  summary: (ModelConnection, String)?, plan: WholeSongPlan, batchID: String, force: Bool) async throws {
        var runs: [String] = []
        for (index, window) in plan.windows.enumerated() {
            try Task.checkCancellation()
            let options = CloudTaskOptions(audioSources: [.original], listeningStage: .original, targetRange: window.target)
            let id = try await performCloud(snapshot: snapshot, connection: connection, key: key, task: .audio,
                                            range: window.audio, options: options, force: force, batchID: batchID, expectedSourceStamp: plan.sourceStamp,
                                            progressPrefix: "原曲 \(index + 1)/\(plan.windows.count) · ")
            runs.append(id)
        }
        guard let current = song, current.hasCurrentCloudRuns(runs) else {
            throw CloudError.configuration("原曲输入已变化，请重新预览。已保存此前的分析。")
        }
        // The preview authorizes one stem request for the entire song. The model
        // may suggest other questions; their original runs keep them for review.
        let allowed = Set(plan.allowedStems).intersection(current.availableListeningStems)
        let parents = Set(runs)
        let questions = (current.cloudRuns ?? []).filter { parents.contains($0.id) }.flatMap { run in
            (run.listeningQuestions ?? []).filter { allowed.contains($0.source) }
                .map { (runID: run.id, question: $0) }
        }
        if let choice = questions.min(by: { left, right in
            if left.question.conflicting != right.question.conflicting { return left.question.conflicting }
            return left.question.range.start < right.question.range.start
        }) {
            let question = choice.question
            // The context builder clips the originating findings to the question
            // interval, including later occurrences of a cross-section relation.
            let ids = current.listeningFindingIDs(from: [choice.runID])
            let options = CloudTaskOptions(question: question.question, audioSources: [question.source], inputInsightIDs: ids,
                                           compactContext: true, listeningStage: .verification, targetRange: question.range,
                                           inputRunIDs: [choice.runID])
            let id = try await performCloud(snapshot: current, connection: connection, key: key, task: .question,
                                            range: question.range, options: options, force: force, batchID: batchID, expectedSourceStamp: plan.sourceStamp,
                                            progressPrefix: "补听\(question.source.title) · ")
            runs.append(id)
        }
        try Task.checkCancellation()
        guard let final = song, final.hasCurrentCloudRuns(runs), var summaryID = runs.first else {
            throw CloudError.configuration("听析依据已变化，已保留前序结果，请重新预览。")
        }
        if let (text, textKey) = summary {
            let ids = final.listeningFindingIDs(from: Set(runs))
            let options = CloudTaskOptions(inputInsightIDs: ids, compactContext: true, listeningStage: .synthesis, inputRunIDs: runs)
            summaryID = try await performCloud(snapshot: final, connection: text, key: textKey, task: .overview,
                                               range: AnalysisRange(start: 0, end: final.duration), options: options, force: force,
                                               batchID: batchID, expectedSourceStamp: plan.sourceStamp, progressPrefix: "整曲汇总 · ")
        }
        try Task.checkCancellation()
        try await updateRecord { record in
            guard let index = record.cloudBatches?.firstIndex(where: { $0.id == batchID }) else { return }
            let status = record.hasCurrentCloudRuns(runs + [summaryID]) ? "完成" : "待更新"
            record.cloudBatches?[index].summaryRunID = summaryID
            record.cloudBatches?[index].status = status
        }
    }

    private func finishInterruptedBatch(_ batchID: String, error: Error) async throws {
        try await updateRecord { record in
            guard let index = record.cloudBatches?.firstIndex(where: { $0.id == batchID }) else { return }
            let ids = Set(record.cloudBatches?[index].runIDs ?? [])
            let hasResults = record.cloudRuns?.contains { ids.contains($0.id) && $0.hasCurrentResult } == true
            let status = hasResults ? "部分完成" : "失败"
            record.cloudBatches?[index].status = Task.isCancelled ? "已取消" : status
            record.cloudBatches?[index].message = "已停止后续请求，保留已完成片段；重新运行可复用有效缓存。" + error.localizedDescription
        }
    }

    func compareModels(connectionIDs: [String], task: CloudTaskKind, range: AnalysisRange, options: CloudTaskOptions, force: Bool = false) {
        guard !cloudRunning, let snapshot = song else { return }
        do {
            try options.validate(task: task, range: range, duration: snapshot.duration)
            let connections = connectionIDs.compactMap { id in externalModels.configuration.connections.first { $0.id == id } }
            guard connections.count == 2, connections[0].validationSignature != connections[1].validationSignature else {
                throw CloudError.configuration("请选择两个不同模型或渠道的连接。")
            }
            for connection in connections {
                try connection.validate()
                if !options.audioSources.isEmpty && !connection.audioAvailable { throw CloudError.configuration("两个连接都需要支持所选音频输入。") }
                if range.duration * Double(options.audioSources.count) > connection.maxAudioSeconds { throw CloudError.configuration("音频合计时长超过其中一个连接的限制。") }
            }
            let keys = try connections.map { try externalModels.key(for: $0) }
            var batch = CloudBatch(ranges: [range, range], audioSources: options.audioSources, maximumRequests: 2)
            batch.mode = "models"
            cloudProgress = "准备同一输入的双模型对照…"
            cloudTask = Task {
                defer { cloudTask = nil; cloudProgress = nil }
                let fingerprint: String
                do {
                    fingerprint = try await snapshot.backgroundFingerprint(in: range, options: options)
                    try await appendBatch(batch)
                } catch { notice = error.localizedDescription; return }
                var successes = 0
                var failures: [String] = []
                for index in connections.indices {
                    if Task.isCancelled { break }
                    do {
                        guard let current = song, try await current.backgroundFingerprint(in: range, options: options) == fingerprint else {
                            throw CloudError.configuration("输入已变化，当前对照需要重新运行。")
                        }
                        _ = try await performCloud(snapshot: snapshot, connection: connections[index], key: keys[index], task: task,
                                                   range: range, options: options, force: force, batchID: batch.id,
                                                   progressPrefix: "模型 \(index+1)/2 · ")
                        successes += 1
                    } catch { failures.append(connections[index].name + "：" + error.localizedDescription) }
                }
                do {
                    try await updateRecord { record in
                        if let index = record.cloudBatches?.firstIndex(where: { $0.id == batch.id }) {
                            let ids = Set(record.cloudBatches?[index].runIDs ?? [])
                            let stale = record.cloudRuns?.contains { ids.contains($0.id) && $0.status == "待更新" } == true
                            record.cloudBatches?[index].status = Task.isCancelled ? "已取消" : stale ? "待更新" : successes == 2 ? "完成" : successes == 1 ? "部分完成" : "失败"
                            record.cloudBatches?[index].message = failures.isEmpty ? "同一输入独立分析；未调用第三个模型裁判，也不将多数意见视为事实。" : failures.joined(separator: "\n")
                        }
                    }
                    completedComparisonID = batch.id
                } catch { notice = error.localizedDescription }
            }
        } catch { notice = error.localizedDescription }
    }

    private func performCloud(snapshot: SongRecord, connection: ModelConnection, key: String, task: CloudTaskKind,
                              range: AnalysisRange, options: CloudTaskOptions, force: Bool,
                              batchID: String? = nil, expectedSourceStamp: SourceFileStamp? = nil, progressPrefix: String = "") async throws -> String {
        var runID: String?
        var submitted = false
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MIT-cloud-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try Task.checkCancellation()
            let (context, fingerprint) = try await snapshot.cloudRequestInput(in: range, options: options)
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var run = CloudRun(task: task, provider: connection.provider.rawValue, model: connection.model,
                               range: range, inputRevision: snapshot.revision, inputFingerprint: fingerprint)
            run.context = context; run.options = options; run.batchID = batchID
            run.promptVersion = options.listeningStage == nil ? "music-insights-v3" : "whole-song-listening-v1"
            run.endpointHost = try connection.endpoint(connection.apiStyle.path).host
            runID = run.id
            try await updateRecord { record in
                if record.cloudRuns == nil { record.cloudRuns = [] }
                record.cloudRuns?.append(run)
                if let batchID, let index = record.cloudBatches?.firstIndex(where: { $0.id == batchID }) {
                    record.cloudBatches?[index].runIDs.append(run.id)
                }
            }
            guard range.duration * Double(options.audioSources.count) <= connection.maxAudioSeconds else {
                throw CloudError.configuration("所选音轨合计时长超过此连接上限，请缩小选区或减少音轨。")
            }
            var attachments: [CloudAudioAttachment] = []
            for reference in context.audioReferences ?? [] {
                cloudProgress = progressPrefix + "裁切" + reference.source.title + "…"
                let path: String
                if reference.source == .original { path = snapshot.path }
                else if let stem = snapshot.stems[reference.source.rawValue] { path = stem }
                else { throw CloudError.configuration("缺少\(reference.source.title)，请先运行分轨分析。") }
                let audio = try await CloudAudio.prepare(source: URL(fileURLWithPath: path), range: reference.range, directory: directory)
                attachments.append(CloudAudioAttachment(reference: reference, data: audio))
            }
            if !attachments.isEmpty {
                run.audioFingerprint = await CloudClient.audioFingerprint(attachments)
            }
            try Task.checkCancellation()
            // Hashing, encoding and waiting for the writer can all suspend. Check
            // against the revision being committed, for both cache hits and new calls.
            func validateInputs(_ record: SongRecord) async throws {
                try Task.checkCancellation()
                if let batchID, let batch = record.cloudBatches?.first(where: { $0.id == batchID }) {
                    let priorRuns = batch.runIDs.filter { $0 != run.id }
                    guard batch.mode == "models" || record.hasCurrentCloudRuns(priorRuns),
                          try await record.backgroundFingerprint(in: range, options: options) == fingerprint else {
                        throw CloudError.configuration("批次输入已变化，已停止后续请求。")
                    }
                }
                if let expectedSourceStamp, try record.sourceFileStamp() != expectedSourceStamp {
                    throw WholeSongPlan.sourceChanged
                }
                try Task.checkCancellation()
            }
            let cacheKey = [connection.validationSignature, String(connection.maxOutputTokens), task.rawValue,
                            fingerprint, run.audioFingerprint ?? "", run.promptVersion].joined(separator: "|")
            run.requestFingerprint = SongRecord.digest(Data(cacheKey.utf8))
            if !force, let cached = song?.cloudRuns?.last(where: {
                $0.id != run.id && $0.requestFingerprint == run.requestFingerprint && $0.hasCurrentResult
            }) {
                try await updateRecord { record in
                    try await validateInputs(record)
                    guard record.hasCurrentCloudRuns([cached.id]) else {
                        throw CloudError.configuration("缓存依据已变化，请重新预览。")
                    }
                    record.cloudRuns?.removeAll { $0.id == run.id }
                    if let batchID, let index = record.cloudBatches?.firstIndex(where: { $0.id == batchID }) {
                        record.cloudBatches?[index].runIDs.removeAll { $0 == run.id }
                        record.cloudBatches?[index].runIDs.append(cached.id)
                    }
                }
                selected = song?.marks.first { $0.fields["label"]?.origin?.runID == cached.id }?.id
                if batchID == nil { notice = "已复用相同输入的有效分析；未再次发送请求。需要新的结果时启用“重新调用模型”。" }
                return cached.id
            }
            cloudProgress = progressPrefix + (attachments.isEmpty ? "正在解读分析结果…" : "正在上传并分析音频…")
            let client = CloudClient()
            let request = try await client.prepareRequest(connection: connection, key: key, context: context, task: task, attachments: attachments)
            try Task.checkCancellation()
            run.status = "分析中"
            try await updateRecord { record in
                try await validateInputs(record)
                if let batchID, let index = record.cloudBatches?.firstIndex(where: { $0.id == batchID }), var batch = record.cloudBatches?[index] {
                    guard batch.submittedRequests < batch.maximumRequests else {
                        throw CloudError.configuration("本批次已达到请求上限。")
                    }
                    batch.submittedRequests += 1
                    record.cloudBatches?[index] = batch
                }
                if let index = record.cloudRuns?.firstIndex(where: { $0.id == run.id }) { record.cloudRuns?[index] = run }
            }
            try Task.checkCancellation()
            if let expectedSourceStamp, try snapshot.sourceFileStamp() != expectedSourceStamp {
                throw WholeSongPlan.sourceChanged
            }
            submitted = true
            let response = try await client.complete(request, style: connection.apiStyle, context: context, task: task)
            try Task.checkCancellation()
            cloudProgress = progressPrefix + "校验并保存建议…"
            try await updateRecord { record in
                if let index = record.cloudRuns?.firstIndex(where: { $0.id == run.id }) {
                    record.cloudRuns?[index].actualModel = response.model
                    record.cloudRuns?[index].upstreamProvider = response.provider
                    record.cloudRuns?[index].usage = response.usage
                }
                try Task.checkCancellation()
                try await record.mergeCloudAnswer(response.answer, runID: run.id)
            }
            selected = song?.marks.first { $0.fields["label"]?.origin?.runID == run.id }?.id ?? selected
            visibleKinds.insert("insight")
            return run.id
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            let message = cancelled ? "已取消。已经提交的远端请求可能仍产生费用。" : error.localizedDescription
            if let runID {
                try await updateRecord { record in
                    if !submitted, let batchID, let index = record.cloudBatches?.firstIndex(where: { $0.id == batchID }),
                       record.cloudRuns?.first(where: { $0.id == runID })?.status == "分析中" {
                        // A cancellation or replaced source after the reservation did not use a request.
                        record.cloudBatches?[index].submittedRequests -= 1
                    }
                    if let index = record.cloudRuns?.firstIndex(where: { $0.id == runID }) {
                        let uncertain = submitted && (error as? CloudError)?.requestMayStillBeRunning == true
                        record.cloudRuns?[index].status = cancelled ? "已取消" : uncertain ? "结果未确认" : "失败"
                        record.cloudRuns?[index].message = message
                        record.cloudRuns?[index].finishedAt = Date()
                        if let failure = error as? CloudError,
                           case .rejectedResponse(_, let model, let provider, let usage) = failure {
                            record.cloudRuns?[index].actualModel = model
                            record.cloudRuns?[index].upstreamProvider = provider
                            record.cloudRuns?[index].usage = usage
                        }
                    }
                }
            }
            throw error
        }
    }

    func cancelCloud() {
        cloudTask?.cancel()
        if cloudTask != nil { cloudProgress = "正在取消…" }
    }
    func cancel() {
        analysisTask?.cancel()
        if let worker, worker.isRunning { worker.terminate() }
    }

    func startMCP() {
        guard service == nil, !modelEnvironment.cleaning else { return }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let p = try Runtime.process("music_mcp", args: [root.path])
            let port = mcpPort
            p.environment?["MIT_MCP_PORT"] = String(port)
            p.environment?["MIT_MCP_OWNER_PID"] = String(ProcessInfo.processInfo.processIdentifier)
            let requests = Pipe(), replies = Pipe()
            p.standardOutput = requests
            p.standardInput = replies
            let log = mcpLog
            try Data().write(to: log)
            let errors = try FileHandle(forWritingTo: log)
            p.standardError = errors
            serviceInput = replies.fileHandleForWriting
            let reader = requests.fileHandleForReading
            serviceReader = reader
            p.terminationHandler = { [weak self] process in
                try? errors.close()
                Task { @MainActor [weak self] in
                    guard let self, self.service === process else { return }
                    self.service = nil
                    let lines = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
                    // uvicorn logs the bind failure first, then a generic shutdown line.
                    self.serviceStatus = lines.contains { $0.contains("address already in use") }
                        ? "端口 \(port) 已被其他程序占用，请在设置中更换端口。"
                        : "服务已停止 · " + (lines.last { $0.contains("ERROR") } ?? lines.last ?? "")
                }
            }
            try p.run()
            service = p
            serviceStatus = mcpEndpoint
            Task.detached { [weak self] in
                do {
                    for try await line in reader.bytes.lines { await self?.receive(line) }
                } catch { /* Closing the service pipe ends the request stream. */ }
            }
        } catch { serviceStatus = error.localizedDescription }
    }

    private func receive(_ line: String) async {
        await waitForPendingWrites()
        let response: [String: String]
        do {
            guard !modelEnvironment.isModifyingFiles else { throw StudioError.message("模型正在下载或清理，请稍后再发起分析。") }
            let request = try JSONDecoder().decode([String: String].self, from: Data(line.utf8))
            guard let path = request["path"] else { throw StudioError.message("缺少音频路径") }
            try open(URL(fileURLWithPath: path))
            guard let doc = song else { throw StudioError.message("歌曲未打开") }
            run(Self.defaultJobs, skipCompleted: true)
            response = ["track_id": doc.trackID, "status": activeJob == nil ? "ready" : "running"]
        } catch { response = ["error": error.localizedDescription] }
        if let data = try? JSONEncoder().encode(response) {
            try? serviceInput?.write(contentsOf: data + Data([10]))
        }
    }
    static let defaultJobs: [AnalysisJob] = [.acoustics, .structure, .rhythm, .harmony, .repetition, .events, .melody, .lyrics, .emotion]

    func cleanEnvironment(_ scope: ModelCleanup) {
        guard activeJob == nil else { return }
        modelEnvironment.clean(scope) {
            if let previous = self.service, previous.isRunning {
                // Keep the process tracked until it exits so a retry still waits for it.
                previous.terminate()
                for _ in 0..<60 where previous.isRunning { try await Task.sleep(for: .milliseconds(50)) }
                guard !previous.isRunning else { throw StudioError.message("MCP 服务仍在退出，请稍后重试。") }
            }
            self.stopService()
            self.serviceStatus = "未启动"
        }
    }

    func chooseRuntime(checking features: [ModelFeature] = ModelFeature.allCases) {
        guard !modelEnvironment.isBusy, activeJob == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: "runtime")
        modelEnvironment.checkIfNeeded(in: Runtime.root, features: features)
        restartMCP()
    }
    var mcpRunning: Bool { service != nil }
    func setMCPPort(_ port: Int) {
        guard !modelEnvironment.cleaning, Self.portOverride == nil, port != mcpPort else { return }
        UserDefaults.standard.set(port, forKey: "mcpPort")
        mcpPort = port
        restartMCP()
    }
    var mcpLog: URL { root.appendingPathComponent("mcp.log") }
    func restartMCP() {
        guard !modelEnvironment.cleaning else { return }
        let previous = service
        stopService()
        Task {
            // The old server must release the port before the new one can bind it.
            for _ in 0..<60 where previous?.isRunning == true { try? await Task.sleep(for: .milliseconds(50)) }
            startMCP()
        }
    }
    private func stopService() {
        let p = service
        service = nil
        try? serviceInput?.close()
        if p?.isRunning == true { p?.terminate() }
    }
    func waitForPendingWrites() async {
        guard isSaving else { return }
        await beginWrite()
        endWrite()
    }

    func stop() { cancel(); cancelCloud(); peakTask?.cancel(); stopService(); modelEnvironment.cancel(); metronome.reset(); player?.stop() }
}
