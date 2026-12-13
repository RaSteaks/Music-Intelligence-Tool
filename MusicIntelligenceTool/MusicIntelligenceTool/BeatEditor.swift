import SwiftUI

struct BeatEditor: View {
    @Bindable var studio: Studio
    @State private var beatsPerBar = 4
    @State private var tempo = ""
    @State private var showFill = false

    var body: some View {
        if let song = studio.song {
            let grid = studio.beatTimeline
            let locked = song.beatGridLocked == true
            let time = studio.cursor
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("校正拍网").font(.headline)
                    Text("\(grid.beats.count) 拍 · \(grid.downbeats.count) 小节")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Button(locked ? "解锁拍网" : "锁定拍网", systemImage: locked ? "lock.open" : "lock") {
                        apply(.lock(!locked))
                    }
                    .disabled(!locked && grid.beats.isEmpty)
                }
                Text(locked ? "全曲拍网已锁定。解锁会保留当前拍点，下一次结构分析可以替换它们。" :
                        "校拍后自动锁定全曲拍网，重新分析时保留人工调整和留白。可按 ⌘Z 撤销。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                HStack {
                    Text(String(format: "播放头  %.3f 秒", time)).monospacedDigit()
                    Spacer()
                    Button("在此插入拍点") { apply(.insert(time)) }
                        .disabled(time >= song.duration)
                }
                if let index = grid.nearestIndex(to: time) {
                    pointControls(grid, index: index, time: time)
                } else {
                    Text("可先运行结构或节奏分析，也可划出选区，按固定速度生成拍点。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                barControls(grid, time: time)
                if let selection, !selection.isEmpty {
                    DisclosureGroup("按固定速度重建选区拍网", isExpanded: $showFill) {
                        fillControls
                    }
                }
                Divider()
                HStack {
                    Toggle("显示拍点和小节线", isOn: Binding(get: {
                        studio.visibleKinds.isSuperset(of: ["beat", "downbeat"])
                    }, set: { enabled in
                        if enabled { studio.visibleKinds.formUnion(["beat", "downbeat"]) }
                        else { studio.visibleKinds.subtract(["beat", "downbeat"]) }
                    }))
                    Spacer()
                    Toggle("节拍器", isOn: $studio.metronomeEnabled)
                        .toggleStyle(.button).disabled(grid.beats.isEmpty)
                    Button(studio.playing ? "暂停" : "播放") { studio.togglePlayback() }
                }
                Text("显示拍点后，按住 ⇧ 拖动波形下沿的拍点可微调。小节第一拍随拍点一起移动。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .controlSize(.small)
            .padding(16)
            .frame(width: 354)
            .onAppear {
                tempo = song.bpm?.formatted(.number.precision(.fractionLength(0...2))) ?? "120"
            }
        }
    }

    private func pointControls(_ grid: BeatTimeline, index: Int, time: Double) -> some View {
        let beat = grid.beats[index]
        let first = grid.isDownbeat(beat)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("上一拍", systemImage: "chevron.left") { studio.seek(grid.beats[index - 1]) }
                    .labelStyle(.iconOnly).disabled(index == 0)
                Button(String(format: "最近拍  %.3f 秒", beat)) { studio.seek(beat) }
                    .monospacedDigit().help("定位到这拍")
                Button("下一拍", systemImage: "chevron.right") { studio.seek(grid.beats[index + 1]) }
                    .labelStyle(.iconOnly).disabled(index + 1 == grid.beats.count)
                Spacer()
                Text(grid.position(at: beat) ?? "第 \(index + 1) 拍").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("移到播放头") { apply(.move(from: beat, to: time)) }.disabled(beat == time)
                Button(first ? "取消第一拍" : "设为第一拍") { apply(.downbeat(beat, enabled: !first)) }
                Spacer()
                Button("删除这拍", role: .destructive) { apply(.remove(beat)) }
            }
            HStack {
                if index > 0, beat > grid.beats[index - 1] {
                    let gap = beat - grid.beats[index - 1]
                    Text(String(format: "距前拍 %.0f ms · %.1f BPM", gap * 1000, 60 / gap))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Button("−10 ms") { apply(.move(from: beat, to: beat - 0.01)) }
                    .accessibilityLabel("提前 10 毫秒")
                Button("+10 ms") { apply(.move(from: beat, to: beat + 0.01)) }
                    .accessibilityLabel("延后 10 毫秒")
            }
        }
    }

    @ViewBuilder private func barControls(_ grid: BeatTimeline, time: Double) -> some View {
        let range = selection
        let first = range.flatMap { scope in grid.beats.first(where: scope.contains) }
        let nearest = grid.nearestIndex(to: time).map { grid.beats[$0] }
        let start = range == nil ? nearest : first
        HStack {
            Stepper("每小节 \(beatsPerBar) 拍", value: $beatsPerBar, in: 2...12)
                .fixedSize()
            Spacer()
            Button(range == nil ? "从最近拍开始第 1 小节" : "重新划分选区小节") {
                if let start { apply(.regroup(first: start, count: beatsPerBar, selection: range)) }
            }
            .disabled(start == nil)
        }
        Group {
            if range == nil {
                Text("重排全曲小节线，之前的拍点保留为弱起。若只改局部，请先划出选区。")
            } else if first == nil {
                Text("选区内没有拍点。请先插入拍点，或划出有拍点的选区。")
            } else {
                Text("从选区内首个拍点重新划分小节，保留区间外的小节线。")
            }
        }
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var selection: Range<Double>? {
        // A zero-length selection must not silently switch regrouping to the whole track.
        guard let range = studio.selection else { return nil }
        return range.lowerBound..<range.upperBound
    }

    private var fillControls: some View {
        let bpm = try? Double(tempo, format: .number, lenient: false)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("速度", text: $tempo).frame(width: 72).monospacedDigit()
                Text("BPM · 20–400").foregroundStyle(.secondary)
                Spacer()
                Button("替换选区拍点") {
                    if let range = selection, let bpm {
                        apply(.fill(range: range, bpm: bpm, count: beatsPerBar))
                    }
                }
                .disabled(selection == nil || !(20...400).contains(bpm ?? 0))
            }
            Text("以入点作为第一拍，每小节 \(beatsPerBar) 拍，出点不包含在内。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.top, 6)
    }

    private func apply(_ edit: BeatEdit) {
        Task { await studio.editBeatGrid(edit) }
    }
}
