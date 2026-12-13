import SwiftUI

struct MusicalDetailCard: View {
    let studio: Studio
    let song: SongRecord
    let row: Mark
    let onSelect: (Mark) -> Void

    var body: some View {
        switch row.kind {
        case "lyric":
            Menu("对齐语言 · " + (["zh":"中文","en":"英文"][row.fields["language"]?.confirmed ?? ""] ?? "自动")) {
                Button("自动判断") { setLanguage(nil) }
                Button("中文") { setLanguage("zh") }
                Button("英文") { setLanguage("en") }
            }
            Menu("歌词情感 · " + (row.fields["lyric_polarity"]?.confirmed ?? "待标")) {
                ForEach(["偏明朗","偏低沉","中性","不确定"], id: \.self) { polarity in
                    Button(polarity) {
                        Task {
                            await studio.edit { doc in
                                if let i = doc.marks.firstIndex(where: { $0.id == row.id }) {
                                    doc.marks[i].fields["lyric_polarity"] = ReviewedText(confirmed: polarity)
                                }
                            }
                        }
                    }
                }
            }
            linked("本句字词", kind: "word_music")
        case "word", "word_music":
            WordMusicDetail(studio: studio, song: song, row: row, onSelect: onSelect)
        case "chord":
            if let key = row.fields["degree_key"]?.value, let start = row.metrics["reference_start_s"], let end = row.metrics["reference_end_s"] {
                Text("整体参照调 · \(key) · \(timeRangeText(start...end))").font(.caption)
            }
            linked("局部级数", kind: "local_degree")
            HarmonyDetail(song: song, chord: row, onAudition: { studio.audition($0) })
        case "local_degree":
            Text("局部参照调 · " + (row.fields["degree_key"]?.value ?? "待核对"))
            ForEach(song.marks.filter { row.relatedIDs?.contains($0.id) == true }) { ref in
                Button("试听 \(ref.label) · \(timeRangeText(ref.timeRange))") { studio.audition(ref.timeRange) }
            }
        case "groove_summary", "groove_hit":
            GroovePattern(studio: studio, song: song, focus: row, onSelect: onSelect)
        case "melody_phrase", "melody_note", "melody_motif", "repetition":
            Button("找相似乐句") { Task { await studio.findMotif(in: studio.selection ?? row.timeRange) } }
        case "motif_hit":
            Button("把这个片段标为记忆点") { Task { await studio.add("note", in: row.timeRange, label: "记忆点") } }
        case "section":
            DisclosureGroup("听转折") {
                let turns = song.marks.filter { $0.kind == "emotion_turn" && $0.overlaps(row.start..<row.end) }
                if turns.isEmpty { Text("此段暂无相邻情绪窗口的变化候选。").font(.caption) }
                ForEach(turns) { turn in
                    Button("\(clockText(turn.start)) · \(turn.label)") { onSelect(turn); studio.audition(turn.timeRange) }
                }
                Button("在播放头标记听到的转折") {
                    let t = studio.position
                    Task { await studio.add("note", in: t...t, label: "听感转折") }
                }
            }
        case "emotion_turn":
            if let lo = row.metrics["before_start_s"], let hi = row.metrics["before_end_s"] {
                HStack {
                    Button("听变化前") { studio.chooseStem("原曲"); studio.audition(lo...hi) }
                    Button("听变化后") { studio.chooseStem("原曲"); studio.audition(row.timeRange) }
                }
            }
            ForEach(song.marks.filter { $0.kind == "lyric" && row.relatedIDs?.contains($0.id) == true }) { lyric in
                Button("同期歌词 · " + lyric.label) { onSelect(lyric) }
            }
        default: EmptyView()
        }
    }

    @ViewBuilder private func linked(_ title: String, kind: String) -> some View {
        let matches = song.marks.filter { $0.kind == kind && $0.relatedIDs?.contains(row.id) == true }
        if !matches.isEmpty {
            DisclosureGroup("\(title) · \(matches.count)") {
                ForEach(matches) { item in
                    Button("\(item.label) · \(timeRangeText(item.timeRange))") { onSelect(item); studio.audition(item.timeRange) }
                }
            }
        }
    }

    private func setLanguage(_ code: String?) {
        Task {
            await studio.edit { doc in
                guard let i = doc.marks.firstIndex(where: { $0.id == row.id }), doc.marks[i].fields["language"]?.confirmed != code else { return }
                doc.marks[i].fields["language"] = code.map { ReviewedText(confirmed: $0) }
                doc.invalidateWords(from: row.start, to: row.end)
            }
        }
    }
}

private struct WordMusicDetail: View {
    let studio: Studio
    let song: SongRecord
    let row: Mark
    let onSelect: (Mark) -> Void

    var body: some View {
        let wordID = row.kind == "word" ? row.id : row.relatedIDs?.first ?? ""
        let link = row.kind == "word_music" ? row : song.marks.first { $0.id == "word-music/"+wordID }
        if let link {
            VStack(alignment: .leading, spacing: 6) {
                if row.kind == "word_music", let word = song.marks.first(where: { $0.id == wordID }) {
                    Button("校对原字词与起止时间") { onSelect(word) }
                }
                if let beat = link.metrics["bar_beat"] {
                    Text(String(format: "小节内第 %.2f 拍进入", beat))
                } else if let phase = link.metrics["beat_phase"] {
                    Text(String(format: "拍点后 %.2f 拍进入", phase))
                }
                if let beats = link.metrics["duration_beats"] { Text(String(format: "持续 %.2f 拍", beats)) }
                Text(link.metrics["note_count"].map { "对应 \(Int($0)) 个旋律音符" } ?? "尚无可归属的人声音符")
                if song.stems["vocals"] != nil {
                    Button("循环听这个字的人声") { studio.chooseStem("vocals"); studio.audition(row.timeRange) }
                }
                let nearby = song.marks.filter { note in
                    note.kind == "melody_note" && note.musicEvidence != nil &&
                    (link.relatedIDs?.contains(note.id) == true || note.overlaps(max(0,row.start-0.35)..<(row.end+0.35)))
                }.sorted { $0.start < $1.start }
                ForEach(nearby) { note in
                    HStack {
                        Button("\(note.label) · \(clockText(note.start))") { studio.audition(note.timeRange) }
                        Spacer()
                        if link.relatedIDs?.contains(note.id) == true {
                            Button("取消对应") { assign(note, to: "") }
                        } else { Button("归入此字") { assign(note, to: wordID) } }
                        if note.fields["word_owner"]?.confirmed != nil {
                            Button("恢复自动") { assign(note, to: nil) }
                        }
                    }
                }
            }.font(.callout)
        }
    }

    private func assign(_ note: Mark, to word: String?) {
        Task {
            await studio.edit { doc in
                if let i = doc.marks.firstIndex(where: { $0.id == note.id }) {
                    doc.marks[i].fields["word_owner"] = word.map { ReviewedText(confirmed: $0) }
                }
            }
        }
    }
}

private struct GroovePattern: View {
    let studio: Studio
    let song: SongRecord
    let focus: Mark
    let onSelect: (Mark) -> Void

    var body: some View {
        let start = focus.kind == "groove_hit" ? max(0,focus.start-0.65) : focus.start
        let end = min(song.duration, focus.kind == "groove_hit" ? focus.end+0.9 : focus.end)
        if start < end {
            let hits = song.marks.filter { $0.kind == "groove_hit" && $0.analysisStale != true && $0.start >= start && $0.start < end }
            let beats = studio.beatTimeline.beats.filter { $0 >= start && $0 < end }
            HStack {
                VStack(alignment: .leading) { Text("鼓"); Text("贝斯") }.font(.caption)
                GeometryReader { geometry in
                    Canvas { context, size in
                        func x(_ t: Double) -> CGFloat { (t-start)/(end-start)*size.width }
                        for beat in beats {
                            var line = Path()
                            line.move(to: CGPoint(x: x(beat), y: 0))
                            line.addLine(to: CGPoint(x: x(beat), y: size.height))
                            context.stroke(line, with: .color(.secondary.opacity(0.35)), lineWidth: 1)
                        }
                        for hit in hits {
                            for (key,y) in [("drum_s",size.height*0.25), ("bass_s",size.height*0.75)] {
                                if let t = hit.metrics[key] {
                                    context.fill(Path(ellipseIn: CGRect(x: x(t)-2, y: y-2, width: 4, height: 4)), with: .color(Tone.sound.color))
                                }
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { point in
                        let t = start + min(1, max(0, point.x/max(1,geometry.size.width)))*(end-start)
                        let source = point.y < geometry.size.height/2 ? "drum_s" : "bass_s"
                        let nearest = hits.filter { $0.metrics[source] != nil }.min {
                            abs(($0.metrics[source] ?? t)-t) < abs(($1.metrics[source] ?? t)-t)
                        }
                        if let hit = nearest {
                            onSelect(hit)
                            studio.chooseStem(source == "drum_s" ? "drums" : "bass")
                            studio.audition(max(0,hit.start-0.3)...min(song.duration,hit.end+0.6))
                        }
                    }
                }.frame(height: 40).accessibilityLabel("鼓与贝斯的逐次起音，共 \(hits.count) 个位置")
            }
            HStack {
                ForEach(["原曲","drums","bass"], id: \.self) { stem in
                    Button(["drums":"鼓","bass":"贝斯"][stem] ?? stem) { studio.chooseStem(stem); studio.audition(start...end) }
                        .disabled(stem != "原曲" && song.stems[stem] == nil)
                }
            }
        }
    }
}
