// 按词删的翻译器（S11，STATE 第 26 条）：read_transcript 给的 ref（`片段 id#词序号`）换成时间线上要波纹删除的
// 几段。纯函数，不碰工程和草稿；delete_words（TranscriptTools.swift）拿它的结果从后往前一次交给内核。
//
// 能不能删（逐词判，句子不管）：同一片段里挨着的要删的词（中间没有留下的项）并成一段，一段满足下面四条才删，
// 有一段不满足就整批拒绝，说清是哪一段、为什么（Agent 可以去掉这段再发）：
// - 段里每个词都可靠（`SourceTranscript.Word.trusted`）；
// - 两边紧挨着留下的项、和算刀口用到的那一项（前面最晚结束的、后面最早开始的）都可靠，或者那边是片段的边；
// - 两个刀口都找得到静音（`SourceTranscript.silences`，按原片音量量的停顿）落脚；
// - 从前面留下的词到后面那刀之间没有没被词盖住的说话（`SourceTranscript.uncovered`），不然刀会切进没转出来的话。
//
// 刀口怎么定：Whisper 的词首尾相接、边界整体偏早，词前的停顿算在这个词的时间段开头（乙片 72 段静音 55 段如此，
// 没有算在前一个词末尾的）。刀口落在词边界上会切掉前面留下的词的尾巴、留下要删的词的尾巴，所以落在静音里：
// 开头那刀落在第一个要删的词开口之前的停顿，结尾那刀落在后面留下的第一个词开口之前的停顿（`gap(before:)`，
// read_transcript 标「前面能下刀」用的是同一个）；片段里前面、后面没有词就是片段的边。停顿的中点就近对到画布帧格
// （时间线上帧长的整数倍，后面的内容挪的就是整帧）。找不到就拒绝：落在词边界上在真口播上一定切进字。
// - 不同片段、不同轨道算出来的段，相接或交叠的并成一刀。
// 只护着要删的词所在片段里留下的词：刀作用到的别的轨道（配乐、B-roll、另一位说话人）照切，这是已知限制。
// 花费跟 ref 个数走：每个词经 `SourceTranscript.itemOfWord` 直接找到它在文字稿里的位置，前后的界查
// `latestEnd`、`earliestStart`（建文字稿时算好一次），静音和没被词盖住的说话二分找，不扫文字稿（第 1 条）。
import Foundation
import Kernel

enum WordCuts {
    /// read_transcript 给的一个词：片段 id 和词在文字稿里的序号。
    struct Ref: Hashable, Sendable {
        let clip: String
        let word: Int
        var text: String { "\(clip)#\(word)" }
    }

    /// 一刀：时间线 [start, end)（删之前的位置），和删掉的文字（各段按时间线先后接起来）。
    struct Cut: Equatable, Sendable {
        var start: Ticks
        var end: Ticks
        var text: String
    }

    /// 不能删的原因，一条一个 ref（或一段）。
    struct Rejected: Error {
        let problems: [String]
    }

    /// 解析 ref；片段 id 里可以有「#」，按最后一个分。格式不对的一起报。
    static func parse(_ raw: [String]) throws -> [Ref] {
        var refs: [Ref] = [], problems: [String] = []
        for s in raw {
            guard let sharp = s.lastIndex(of: "#"), sharp != s.startIndex, let w = Int(s[s.index(after: sharp)...]), w >= 0 else {
                problems.append("\(s)：不是「片段 id#词序号」")
                continue
            }
            refs.append(Ref(clip: String(s[..<sharp]), word: w))
        }
        guard problems.isEmpty else { throw Rejected(problems: problems) }
        return refs
    }

    /// 要删的几刀，按时间线升序、互不相接。`transcripts` 按素材 id；`frame` 是帧长（flick，大于 0）；`tracks` 是刀
    /// 作用的轨道（空是全部），要删的词所在的轨道得在里面。有一个 ref 不能删就抛 `Rejected`，列出全部原因。
    static func plan(_ refs: [Ref], in doc: Document, transcripts: [String: SourceTranscript], frame: Ticks,
                     tracks: [String] = []) throws -> [Cut] {
        var problems: [String] = []
        var order: [String] = []
        var byClip: [String: Set<Int>] = [:]
        for r in refs {
            if byClip[r.clip] == nil { order.append(r.clip) }
            byClip[r.clip, default: []].insert(r.word)
        }
        var cuts: [Cut] = []
        for id in order {
            guard let (track, clip) = doc.clip(id) else {
                problems.append("没有片段 \(id)")
                continue
            }
            guard tracks.isEmpty || tracks.contains(track) else {
                problems.append("片段 \(id) 在轨道 \(track) 上，tracks 里没有它")
                continue
            }
            guard let t = transcripts[clip.asset] else {
                problems.append("片段 \(id) 的素材 \(clip.asset) 没有文字稿")
                continue
            }
            var positions: [Int] = []
            for w in byClip[id]!.sorted() {
                let ref = Ref(clip: id, word: w).text
                guard t.words.indices.contains(w) else {
                    problems.append("\(ref)：文字稿里没有这个词")
                    continue
                }
                let p = t.itemOfWord[w]
                guard p >= 0, t.items[p].trusted else {
                    problems.append("\(ref)：词时点不可靠，不能按词删")
                    continue
                }
                guard t.items[p].at >= clip.sourceIn, t.items[p].at < clip.sourceOut else {
                    problems.append("\(ref)：不在片段露出来的部分")
                    continue
                }
                positions.append(p)
            }
            positions.sort()
            var i = 0
            while i < positions.count {
                var j = i
                while j + 1 < positions.count, positions[j + 1] == positions[j] + 1 { j += 1 }
                let run = positions[i]...positions[j]
                let refs = run.compactMap { t.items[$0].word }.map { Ref(clip: id, word: $0).text }.joined(separator: "、")
                switch cut(run, t, clip, frame: frame) {
                case .success(let c): cuts.append(c)
                case .failure(let e): problems.append(refs + "：" + e.why)
                }
                i = j + 1
            }
        }
        guard problems.isEmpty else { throw Rejected(problems: problems) }
        // 相接或交叠的并成一刀。
        var merged: [Cut] = []
        for c in cuts.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            if let last = merged.last, c.start <= last.end {
                merged[merged.count - 1].end = max(last.end, c.end)
                merged[merged.count - 1].text += c.text
            } else {
                merged.append(c)
            }
        }
        return merged
    }

    /// 一段不能删的原因。
    struct Refused: Error {
        let why: String
    }

    /// 片段 `clip` 里文字稿 `t` 的一段（`items` 的下标，都是可靠的要删的词）对应的一刀，或者不能删的原因。
    static func cut(_ run: ClosedRange<Int>, _ t: SourceTranscript, _ clip: Clip, frame f: Ticks) -> Result<Cut, Refused> {
        let g = Grid(clip: clip, frame: f)
        // 两刀的位置；那边是片段的边时，没被词盖住的说话从片段的边查起。
        let items = t.items[run]
        let first = (start: items.map(\.start).min()!, end: items.map(\.end).min()!)
        let last = items.map(\.end).max()!
        var at: [Ticks] = [], edge: [Bool] = [], after: Ticks?
        for (k, side) in [(run.lowerBound, "开头"), (run.upperBound + 1, "结尾")] {
            let opening = k == run.lowerBound
            switch gap(before: k, t, clip, frame: f, opening: opening ? first : nil, closing: opening ? nil : (last, after)) {
            case .edge(let x): (at, edge) = (at + [x], edge + [true])
            case .cut(let x, let end): (at, edge, after) = (at + [x], edge + [false], end)
            case .previousUntrusted: return .failure(Refused(why: "前面紧挨着的词时点不可靠，刀口没法算（把它一起删也不行），请用户手动剪"))
            case .nextUntrusted: return .failure(Refused(why: "后面紧挨着的词时点不可靠，刀口没法算（把它一起删也不行），请用户手动剪"))
            case .noPause: return .failure(Refused(why: "\(side)的刀口附近没有停顿，切了会切进说话"))
            }
        }
        // 两刀都落在静音里时一定是两段不同的静音、开头在前（见 `gap`）；开头那刀碰上片段结尾时可能重合。
        guard at[0] < at[1] else { return .failure(Refused(why: "露在片段里的部分太短，删不出东西")) }
        // 从前面留下的词（或片段开头）到结尾那刀、后面留下的词（或片段结尾）。
        let from = edge[0] ? clip.sourceIn : t.latestEnd[run.lowerBound - 1]
        let to = edge[1] ? clip.sourceOut : max(t.earliestStart[run.upperBound + 1], g.source(at[1]))
        if let s = t.uncovered(in: from, to) {
            return .failure(Refused(why: "前后留下的词之间有没转出文字的说话（时间线 \(g.seconds(s.lowerBound))–"
                                    + "\(g.seconds(s.upperBound)) 秒），刀会切进去；不删这里，或者请用户手动剪"))
        }
        let text = t.items[run].compactMap { $0.word.map { t.words[$0].text } }.joined()
        return .success(Cut(start: at[0], end: at[1], text: text.trimmingCharacters(in: .whitespaces)))
    }

    /// 第 k 项前面那道缝：片段的边、落在静音里的刀口（都是时间线时间），或者落不了的原因。
    enum Gap: Equatable {
        case edge(Ticks), cut(Ticks, silenceEnd: Ticks)
        case previousUntrusted, nextUntrusted, noPause

        /// 能落刀时的位置。
        var at: Ticks? {
            switch self {
            case .edge(let x), .cut(let x, _): x
            default: nil
            }
        }
    }

    /// 片段 `clip` 里文字稿 `t` 第 k 项前面那道缝（k 可以是 `items.count`，最后一项后面）能不能落刀。开头那刀
    /// （k 是第一个要删的）、结尾那刀（k 是后面留下的第一项）和 read_transcript 每个词的「前面能下刀」都用它。
    /// - 前面没有碰到片段里的项：片段开头；后面没有：片段结尾。
    /// - 两边算刀口用到的项（紧挨的和前面最晚结束的、后面最早开始的）碰到片段里的都要可靠。
    /// - 两刀用各自删词范围的界，静音截到界内；结尾排除开头用过的静音。标记用两个方向都能用的静音，
    ///   静音跨词时只标它开始的边界；以上界压到下一项的中点，确保从此处起连删也能落刀。
    static func gap(before k: Int, _ t: SourceTranscript, _ clip: Clip, frame: Ticks,
                    opening: (start: Ticks, end: Ticks)? = nil, closing: (last: Ticks, after: Ticks?)? = nil) -> Gap {
        if closing == nil, k == 0 || t.latestEnd[k - 1] <= clip.sourceIn { return .edge(clip.start) }
        if opening == nil, k == t.items.count || t.earliestStart[k] >= clip.sourceOut { return .edge(clip.end) }
        let before = k > 0 ? [k - 1, t.latestEndItem[k - 1]] : [], after = k < t.items.count ? [k, t.earliestStartItem[k]] : []
        if closing == nil, before.contains(where: { t.items[$0].end > clip.sourceIn && !t.items[$0].trusted }) { return .previousUntrusted }
        if opening == nil, after.contains(where: { t.items[$0].start < clip.sourceOut && !t.items[$0].trusted }) { return .nextUntrusted }
        let marking = opening == nil && closing == nil
        let lo = closing?.last ?? t.latestEnd[k - 1], start = opening?.start ?? t.earliestStart[k]
        let hi = opening?.end ?? after.map { t.items[$0].end }.min()!
        let nextAt = marking && k + 1 < t.items.count ? t.items[k + 1].at : hi
        let from = max(lo, clip.sourceIn), to = min(clip.sourceOut, hi, nextAt)
        let g = Grid(clip: clip, frame: frame), near = g.timeline(lo + (start - lo) / 2)
        var best: (at: Ticks, end: Ticks)?
        let afterStart = marking ? lo : closing?.after
        for s in t.silences(in: from, min(to, lo + spill + 1)) where s.lowerBound >= (afterStart ?? s.lowerBound) {
            // 落在片段里、这道缝里的那部分要有长度，取它的中点就近对到帧格（夹在这部分里，没有帧格就跳过），挑离
            // Whisper 词边界最近的。
            let x = g.timeline(max(s.lowerBound, from)), y = g.timeline(min(s.upperBound, to))
            guard x < y, g.ceil(x) <= g.floor(y) else { continue }
            let at = min(max(g.round(x + (y - x) / 2), g.ceil(x)), g.floor(y))
            if best.map({ abs(at - near) < abs($0.at - near) }) ?? true { best = (at, s.upperBound) }
        }
        return best.map { .cut($0.at, silenceEnd: $0.end) } ?? .noPause
    }

    /// 停顿最晚在前一个词的（Whisper）终点之后多久开始：Whisper 把前一个词的尾巴算进后一个词，甲、乙两片前面有词的
    /// 305 段静音最晚的在 250 毫秒处开始。再晚的停顿前面还有一截不属于前一个词的说话，多半是后一个词里面的停顿
    /// （先说了一个字），刀落在那里会删掉留下的词的头、或留下要删的词的头，所以不用。
    static let spill = TimeBase.perSecond / 4

    /// 片段的素材时间和时间线时间互换、帧格取整。素材时间先夹进片段：换出来不出片段、不是负数（取整只对非负数对）。
    private struct Grid {
        let clip: Clip
        let frame: Ticks

        func timeline(_ s: Ticks) -> Ticks { clip.start + (min(max(s, clip.sourceIn), clip.sourceOut) - clip.sourceIn) }
        func source(_ x: Ticks) -> Ticks { clip.sourceIn + (x - clip.start) }
        func floor(_ x: Ticks) -> Ticks { x - x % frame }
        func ceil(_ x: Ticks) -> Ticks { x % frame == 0 ? x : floor(x) + frame }
        func round(_ x: Ticks) -> Ticks { x % frame * 2 >= frame ? ceil(x) : floor(x) }
        func seconds(_ s: Ticks) -> String { String(format: "%.1f", Double(timeline(s)) / Double(TimeBase.perSecond)) }
    }

    /// 提交建议的标题：删了几处、前三处删的是什么（长的截到 12 个字），多于三处后面写「等」。
    static func title(_ cuts: [Cut]) -> String {
        let shown = cuts.prefix(3).map { $0.text.count > 12 ? String($0.text.prefix(12)) + "…" : $0.text }
        return "删词 \(cuts.count) 处：" + shown.joined(separator: "、") + (cuts.count > 3 ? "等" : "")
    }
}
