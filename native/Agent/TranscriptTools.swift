// 文字稿的三个工具（值类型和接口在 Transcripts.swift）。都算应用内助手同意范围里的「文字稿」
// （Assistant/Consent.swift 按名字认；delete_words 的结果带删掉的文字）。
// - transcribe：按需转写。点名的素材（不给就是时间线上在用、有声音的全部素材）交给应用排队，一次只转一条；
//   wait 最多 120 秒，转完或到时就回各素材此刻的状态。对错不靠等：到时只是回状态，转写照常进行。
//   文字稿不是工程的改动，不进日志（第 4 条管的是工程）。
// - read_transcript：按时间线时间读露出来的词。片段 [in, out) 里的词映射到时间线，每个词标出片段、轨道，ref 是
//   `片段 id#词的下标`；按片段、句子分组，句子带整句文字。词时点不可靠的词照样给文字，ref 是 null，不能按词删；
//   一个词时点都没有的句子只给整句文字和大概的起止。可靠的词标出前面能不能下刀（`WordCuts.gap(before:)`，和
//   delete_words 算刀口是同一个函数），每个词二分查一次静音，花费跟这一页的词数走。
//   带 basis（读的是哪份文档、到哪一步），之后按读到的位置改时原样交回来核对。
//   分页（第 1 条）：每轨从 from 起二分找片段，每个片段在文字稿里二分找词；每轨最多收 limit + 1 项、看
//   `clipsPerTrack` 个片段就停，各轨停下的位置取最小的作这一页的边界，再按位置合起来取前 limit 项，next 是下一页
//   的 from。所以一页的花费跟 limit 和轨道数走，不跟工程长短、素材长短走。
// - delete_words：按 ref 删词（STATE 第 26 条）。basis 对不上就拒绝；刀由 WordCuts.swift 算，刀数加草稿已有的步数超过
//   上限、或有一处删不了，都整体拒绝；再把各刀的 ripple_delete 从后往前（前面的位置不变）一次交给内核
//   （`performInDraft(_:actor:basis:)`）：内核放之前再核对一次 basis，全放进去或者草稿不变（能重做的步也不变），
//   同一个执行者从别的连接同时改草稿也插不进来。一刀一步，撤销一次退一刀。内核不加命令。
import Foundation
import Kernel

enum TranscriptTools {
    /// 算「文字稿」同意范围的工具。
    static let names: Set<String> = ["transcribe", "read_transcript", "delete_words"]
    /// 一页里每轨最多看几个片段（没转写的片段也算）。
    static let clipsPerTrack = 200

    static let transcribe = BuiltinTool(
        name: "transcribe", title: "转写",
        description: "把素材的声音转成逐词文字稿（在本机转，不联网），给 read_transcript 用。assets 填素材 id；不填就是"
            + "时间线上（默认你的草稿，source 填 project 看工程）在用的、有声音的全部素材。转好的、在排队或在转的不重复排，"
            + "失败过的重排；一次只转一条，十分钟口播约一分半。wait 填秒数（最多 120）就等到这些都转完或到时再回，不填立刻回；"
            + "到时还是 running 不是失败，再调一次接着等。回各素材此刻的状态：done（转好了）、queued、running（progress 0…1；"
            + "stage 是 checking 校验模型、preparing 准备、recognizing 识别、saving 保存，第一次转前两步要两三分钟，progress 还是 0）、"
            + "failed（error 是原因，比如没装转写环境）、changed（原片找不到或变了，先 relink_asset）、no_audio（没有声音）。"
            + "文字稿不算改工程，不进草稿和日志。",
        schema: BuiltinTool.schema([
            "source": BuiltinTool.sourceProperty,
            "assets": ["type": "array", "items": ["type": "string", "minLength": 1], "minItems": 1, "maxItems": 200],
            "wait": ["type": "integer", "minimum": 0, "maximum": 120, "default": 0]]),
        readOnly: false
    ) { tools, args, actor in
        guard let provider = tools.media.transcripts else { return BuiltinTool.notAttached("转写", "TranscriptProvider") }
        let wait = try args.int("wait", default: 0, in: 0...120)
        let transcribe = provider.transcription()  // 同 read_transcript：先认作品再读文档
        let view = try await BuiltinTool.source(tools, args, actor: actor)
        let doc = view.document
        var assets: [Asset] = []
        if let raw = args.raw["assets"], raw != .null {
            guard let list = raw.arrayValue, !list.isEmpty, list.count <= 200 else {
                throw ToolArgumentError(message: "assets 要是 1 到 200 个素材 id")
            }
            for v in list {
                guard let id = v.stringValue else { throw ToolArgumentError(message: "assets 里要是素材 id（字符串）") }
                guard let a = doc.assets[id] else { throw ToolArgumentError(message: "没有素材 \(id)") }
                if !assets.contains(where: { $0.id == id }) { assets.append(a) }
            }
        } else {
            assets = doc.assetIDs(limit: doc.assets.count).compactMap { doc.isUsed($0) ? doc.assets[$0] : nil }
        }
        let audible = assets.filter(\.media.hasAudio)
        let states = await transcribe(audible, .seconds(wait))
        var list = zip(audible, states).map { statusJSON($0.id, $1) }
        list += assets.filter { !$0.media.hasAudio }.map { ["asset": .string($0.id), "status": "no_audio"] }
        let result: [String: JSONValue] = ["assets": .array(list), "seq": .int(view.seq)]
        return .ok(.object(result.merging(view.extra) { a, _ in a }.filter { $0.value != .null }))
    }

    static let readTranscript = BuiltinTool(
        name: "read_transcript", title: "读文字稿",
        description: "按时间线时间读口播的逐词文字稿（先用 transcribe 转写）。只给时间线上露出来的词：片段 [in, out) 里的词"
            + "换算成时间线时间，按片段（clip、track、asset、start、end）和句子分组；句子带整句文字，方便看出重复和说错重说。"
            + "每个词是 [ref, 文字, 时间线起点, 时间线终点, 置信度 0…1, 前面能下刀]，ref 是「片段 id#词的序号」，指认一个词用它。"
            + "ref 为 null 的词时点不可靠，只能看，不能按词删；没有 words 的句子没有词时点，只给整句文字和大概的起止。"
            + "第 6 项为 true 表示这一词前有可落刀的停顿或片段边，ref 为 null 时这一项也为 null。要删的词从 true 的词开始，"
            + "到下一个 true 的词之前结束，也可以删到片段尾。这样 delete_words 就不会因为刀口附近没有停顿拒绝。"
            + "句子按标点、停顿和长度分，只为好读，不影响能不能删。默认读你的草稿，source 填 project"
            + " 读工程本身。basis 说明读的是哪份文档、到了哪一步；之后草稿或工程变了，读到的时间就不作数，要重读。"
            + "一页最多 limit 项（一个词或一整句算一项，不给是 300）；more 为真时 from 填 next 接着读。只看一段给 from、to，"
            + "只看一轨给 track。还没转好的素材列在 missing 里，带状态（同 transcribe）。",
        schema: BuiltinTool.schema([
            "source": BuiltinTool.sourceProperty, "track": ["type": "string", "minLength": 1],
            "from": ["type": "integer", "minimum": 0, "default": 0], "to": ["type": "integer", "minimum": 1],
            "limit": ["type": "integer", "minimum": 1, "maximum": 1000, "default": 300]]),
        readOnly: true
    ) { tools, args, actor in
        guard let provider = tools.media.transcripts else { return BuiltinTool.notAttached("读文字稿", "TranscriptProvider") }
        let from = try args.int("from", default: 0, in: 0...Int64.max)
        let to = try args.int("to", default: Int64.max, in: 1...Int64.max)
        guard from < to else { throw ToolArgumentError(message: "to 要大于 from") }
        let limit = Int(try args.int("limit", default: 300, in: 1...1000))
        let track = try args.optionalString("track")
        let read = provider.reader()  // 先认作品再读文档：中间换了作品，也不会拿这份文档配新作品的文字稿
        let view = try await BuiltinTool.source(tools, args, actor: actor)
        let doc = view.document
        if let track, doc.track(track) == nil { throw ToolArgumentError(message: "没有轨道 \(track)") }
        var page = Page(doc: doc, from: from, to: to, limit: limit, read: read)
        for (i, t) in doc.tracks.enumerated() where track == nil || t.id == track {
            await page.scan(t, index: i)
        }
        let (hits, next) = page.finish()
        let frame = Self.frame(doc)
        let missing = page.states.sorted { $0.key < $1.key }.compactMap { id, s -> JSONValue? in
            if case .ready = s { return nil }
            return statusJSON(id, s)
        }
        var result: [String: JSONValue] = [
            "seq": .int(view.seq), "basis": .string(view.basis), "from": .int(from), "clips": .array(group(hits, frame: frame, looked: &page.looked)), "items": .int(Int64(hits.count)),
            "missing": .array(missing), "more": .bool(next != nil), "next": next.map { .int($0) } ?? .null]
        if to != .max { result["to"] = .int(to) }
        return .ok(.object(result.merging(view.extra) { a, _ in a }.filter { $0.value != .null }))
    }

    static let deleteWords = BuiltinTool.composite(
        name: "delete_words", title: "按词删",
        description: "按 read_transcript 给的 ref 删词：把这些词从时间线上剪掉，后面的内容前移补上（往你的草稿里发"
            + " ripple_delete，一处一步）。refs 填要删的词的 ref，最多 1000 个；同一片段里挨着的词并成一处。basis 原样填"
            + "读文字稿时拿到的：那之后你的草稿或工程变了就拒绝，要重读拿新的 ref。刀口落在原片的停顿里、对齐画布帧格，"
            + "不切进字：开头那刀在第一个要删的词开口之前，结尾那刀在后面留下的第一个词开口之前。找不到停顿就拒绝这一处"
            + "（「开头/结尾的刀口附近没有停顿」）：照 read_transcript 每个词的「前面能下刀」把这一处往两边扩到 true 的词再删，"
            + "或者不删。tracks 不填是全部轨道（画面、别的声音跟着一起删，保持同步；配乐"
            + "会在刀口处被切断）。要么全做、要么不做：有一处删不了（片段不在、词被裁掉了、词时点不可靠、要删的词前后紧挨着的"
            + "词时点不可靠、刀口附近没有停顿、前后留下的词之间有没转出文字的说话、太短删不出东西），或这次的刀数加草稿已有的步数超过 "
            + "\(StoreOptions.draftMaxSteps)，就什么都不删，报错说明是哪几个词、为什么。结果里 cuts 是每处删之前的时间线起止"
            + "和删掉的文字，title 是建议标题（删了几处、删的是什么）：删完调 propose 交建议时用它。",
        schema: BuiltinTool.schema([
            "refs": ["type": "array", "items": ["type": "string", "minLength": 3], "minItems": 1, "maxItems": 1000],
            "basis": ["type": "string", "minLength": 1],
            "tracks": ["type": "array", "items": ["type": "string", "minLength": 1], "maxItems": 200, "uniqueItems": true]],
            required: ["refs", "basis"])
    ) { tools, args, actor, request in
        var request = request
        guard let provider = tools.media.transcripts else { return BuiltinTool.notAttached("按词删", "TranscriptProvider") }
        let refs = try WordCuts.parse(try strings(args, "refs", 1...1000))
        let basis = try args.string("basis")
        var tracks: [String] = []
        if let raw = args.raw["tracks"], raw != .null { tracks = try strings(args, "tracks", 0...200) }
        guard Set(tracks).count == tracks.count else { throw ToolArgumentError(message: "tracks 里有重复的轨道") }
        let read = provider.reader()  // 同 read_transcript：先认作品
        let view = try await BuiltinTool.source(tools, ToolArguments([:]), actor: actor)
        let nothing = "这次什么都没删"
        guard view.basis == basis else {
            return .failure("basis 对不上：读文字稿以后你的草稿或工程变了（现在是 \(view.basis)），\(nothing)。先 read_transcript "
                            + "重读，用新的 ref 和 basis 再调")
        }
        let doc = view.document
        for id in tracks where doc.track(id) == nil { throw ToolArgumentError(message: "没有轨道 \(id)") }
        // 文字稿：每个素材问一次。没转好、原片变了的先报。
        var transcripts: [String: SourceTranscript] = [:]
        var asked = Set<String>(), problems: [String] = []
        for r in refs {
            guard let asset = doc.clip(r.clip).flatMap({ doc.assets[$0.clip.asset] }), asked.insert(asset.id).inserted else { continue }
            let state = await read(asset)
            if case .ready(let t) = state { transcripts[asset.id] = t; continue }
            problems.append("素材 \(asset.id) 的文字稿现在用不了：\(statusJSON(asset.id, state).text)")
        }
        let cuts: [WordCuts.Cut]
        do {
            guard problems.isEmpty else { throw WordCuts.Rejected(problems: problems) }
            cuts = try WordCuts.plan(refs, in: doc, transcripts: transcripts, frame: Self.frame(doc), tracks: tracks)
        } catch let e as WordCuts.Rejected {
            let shown = e.problems.prefix(10).joined(separator: "；")
            return .failure("有 \(e.problems.count) 处删不了，\(nothing)：\(shown)" + (e.problems.count > 10 ? "……" : ""))
        }
        let existing = Int(view.extra["steps"]?.intValue ?? 0), limit = StoreOptions.draftMaxSteps
        guard existing + cuts.count <= limit else {
            return .failure("这次要删 \(cuts.count) 处（一处一步），你的草稿已经 \(existing) 步，一份草稿最多 \(limit) 步，\(nothing)。"
                            + "分批删：这次只删前面不超过 \(limit - existing) 处，propose 交上；等用户采用后重读文字稿，再删下一批")
        }
        // 从后往前放：前面的刀口位置不受后面那几刀影响。一次交给内核：放之前核对 basis，全放进去或者草稿不变。
        let commands = try cuts.reversed().map { c in
            (name: RippleDelete.name, params: try CanonicalJSON.encode(
                RippleDelete(start: c.start, end: c.end, tracks: tracks, newID: UUID().uuidString.lowercased())))
        }
        request.extra = JSONValue.object(["title": .string(WordCuts.title(cuts)),
            "removed": .int(cuts.reduce(0) { $0 + $1.end - $1.start }),
            "cuts": .array(cuts.map { ["start": .int($0.start), "end": .int($0.end), "text": .string($0.text)] })]).text
        do {
            guard let r = try await tools.endpoint.performInDraft(commands, actor: actor, basis: basis, request: request) else {
                return .failure("你的草稿或工程刚变了，\(nothing)。先 read_transcript 重读，用新的 ref 和 basis 再调")
            }
            return try AgentTools.compositeReceipt(r)
        } catch {
            var hint = ""
            if case KernelError.draftFull? = error as? KernelError { hint = "。" + DraftTools.whenFull }
            return .failure("\(nothing)，草稿不变：\(AgentTools.describe(error))" + hint)
        }
    }

    /// 字符串数组参数，个数在 `count` 里。
    private static func strings(_ args: ToolArguments, _ key: String, _ count: ClosedRange<Int>) throws -> [String] {
        guard let list = args.raw[key]?.arrayValue, count.contains(list.count) else {
            throw ToolArgumentError(message: "\(key) 要是 \(count.lowerBound) 到 \(count.upperBound) 个字符串")
        }
        return try list.map {
            guard let s = $0.stringValue, !s.isEmpty else { throw ToolArgumentError(message: "\(key) 里要是非空字符串") }
            return s
        }
    }

    /// 时间线上的一项：在哪一轨、哪个片段、文字稿里的哪一项，时间线位置。
    struct Hit {
        let at: Ticks
        let track: Int
        /// 收进来的先后：同一轨同一位置保持文字稿里的先后。
        let order: Int
        let trackID: String
        let clip: Clip
        let transcript: SourceTranscript
        let item: SourceTranscript.Item
    }

    /// 一页：逐轨收项（`scan`），再合起来切出这一页（`finish`）。
    struct Page {
        let doc: Document
        let from: Ticks
        let to: Ticks
        let limit: Int
        let read: @Sendable (Asset) async -> TranscriptState
        /// 这一页碰到的素材 → 状态；每个素材只问一次。
        var states: [String: TranscriptState] = [:]
        var hits: [Hit] = []
        /// 各轨都收全了的位置：比它早的项都在 `hits` 里。
        var frontier: Ticks
        /// 看过几样：二分的每一步、看过的片段、收下的项。只给测试核对一页的花费跟页大小走、不跟工程和素材长短走；
        /// 时间线 [from, to) 换成素材时间的那两个界（lo、hi）就是为这个。
        var looked = 0

        init(doc: Document, from: Ticks, to: Ticks, limit: Int, read: @escaping @Sendable (Asset) async -> TranscriptState) {
            self.doc = doc
            self.from = from
            self.to = to
            self.limit = limit
            self.read = read
            frontier = to
        }

        mutating func scan(_ t: Track, index: Int) async {
            // 一轨里的片段按 start 升序、互不重叠：二分找第一条结束在 from 之后的。
            var i = 0, hi = t.clips.count
            while i < hi {
                looked += 1
                let mid = (i + hi) / 2
                if t.clips[mid].end <= from { i = mid + 1 } else { hi = mid }
            }
            var taken = 0, seen = 0, lastAt: Ticks?
            while i < t.clips.count, t.clips[i].start < to {
                let clip = t.clips[i]
                if seen == TranscriptTools.clipsPerTrack {
                    frontier = min(frontier, clip.start)
                    return
                }
                i += 1
                seen += 1
                looked += 1
                guard let asset = doc.assets[clip.asset], asset.media.hasAudio else { continue }
                let state: TranscriptState
                if let known = states[asset.id] { state = known } else { state = await read(asset) }
                states[asset.id] = state
                guard case .ready(let transcript) = state else { continue }
                // 时间线 [from, to) 和片段的交叠，换成素材时间。
                let lo = from <= clip.start ? clip.sourceIn : clip.sourceIn + (from - clip.start)
                let hi = to >= clip.end ? clip.sourceOut : clip.sourceIn + (to - clip.start)
                guard lo < hi else { continue }
                for k in transcript.range(from: lo, to: hi, probes: &looked) {
                    let item = transcript.items[k]
                    let at = clip.start + (item.at - clip.sourceIn)
                    // 收够 limit + 1 项后，到这一轨下一个更晚的位置就停（同一位置的一起收，免得分页卡住）。
                    if taken > limit, let lastAt, at > lastAt {
                        frontier = min(frontier, at)
                        return
                    }
                    hits.append(Hit(at: at, track: index, order: hits.count, trackID: t.id, clip: clip,
                                    transcript: transcript, item: item))
                    taken += 1
                    lastAt = at
                    looked += 1
                }
            }
        }

        /// 这一页的项（按位置，再按轨道）和下一页的 from（读完为 nil）。
        func finish() -> ([Hit], Ticks?) {
            var page = hits.filter { $0.at < frontier }.sorted { ($0.at, $0.track, $0.order) < ($1.at, $1.track, $1.order) }
            var next: Ticks? = frontier < to ? frontier : nil
            if page.count > limit {
                var cut = page[limit].at
                if page[0].at == cut { cut += 1 }  // 同一位置的超过 limit 项：一起给完
                let kept = page.prefix { $0.at < cut }
                if kept.count < page.count { next = cut }
                page = Array(kept)
            }
            return (page, next)
        }
    }

    /// 按片段、句子分组（片段按第一次出现的先后）。
    /// 刀口对齐的帧长：画布的，没有画布按 30 帧。
    static func frame(_ doc: Document) -> Ticks {
        (doc.renderCanvas?.frameDuration ?? FrameDuration(value: 1, timescale: 30)).ticks
    }

    static func group(_ hits: [Hit], frame: Ticks, looked: inout Int) -> [JSONValue] {
        func cutBefore(_ word: Int, _ h: Hit) -> Bool {
            looked += 1
            return WordCuts.gap(before: h.transcript.itemOfWord[word], h.transcript, h.clip, frame: frame).at != nil
        }
        var order: [String] = []
        var clips: [String: (hit: Hit, sentences: [[String: JSONValue]], last: Int)] = [:]
        for h in hits {
            var entry = clips[h.clip.id] ?? (h, [], -1)
            if entry.sentences.isEmpty { order.append(h.clip.id) }
            let s = h.transcript.sentences[h.item.sentence]
            if let w = h.item.word {
                let word = h.transcript.words[w]
                let ref: JSONValue = word.trusted ? .string("\(h.clip.id)#\(w)") : .null
                let cuttable: JSONValue = word.trusted ? .bool(cutBefore(w, h)) : .null
                let json: JSONValue = [ref, .string(word.text), .int(place(word.start, h.clip)),
                                       .int(place(word.end, h.clip)), .double((word.confidence * 100).rounded() / 100),
                                       cuttable]
                if entry.last == h.item.sentence, var open = entry.sentences.popLast() {
                    open["words"] = .array((open["words"]?.arrayValue ?? []) + [json])
                    entry.sentences.append(open)
                } else {
                    entry.sentences.append(["text": .string(s.text), "words": [json]])
                }
            } else {
                entry.sentences.append(["text": .string(s.text), "start": .int(place(h.item.start, h.clip)),
                                        "end": .int(place(h.item.end, h.clip))])
            }
            entry.last = h.item.sentence
            clips[h.clip.id] = entry
        }
        return order.compactMap { id in
            clips[id].map {
                ["clip": .string(id), "track": .string($0.hit.trackID), "asset": .string($0.hit.clip.asset),
                 "start": .int($0.hit.clip.start), "end": .int($0.hit.clip.end), "sentences": .array($0.sentences.map { .object($0) })]
            }
        }
    }

    /// 素材时间换成时间线时间，夹在片段里。
    static func place(_ source: Ticks, _ clip: Clip) -> Ticks {
        clip.start + (min(max(source, clip.sourceIn), clip.sourceOut) - clip.sourceIn)
    }

    static func statusJSON(_ asset: String, _ state: TranscriptState) -> JSONValue {
        var o: [String: JSONValue] = ["asset": .string(asset)]
        switch state {
        case .ready(let t):
            o["status"] = "done"
            o["sentences"] = .int(Int64(t.sentences.count))
            o["words"] = .int(Int64(t.words.count))
        case .none: o["status"] = "none"
        case .queued: o["status"] = "queued"
        case .running(let p, let stage):
            o["status"] = "running"
            o["progress"] = .double((p * 100).rounded() / 100)
            if let stage { o["stage"] = .string(stage) }
        case .failed(let e):
            o["status"] = "failed"
            o["error"] = .string(e)
        case .unavailable(let e):
            o["status"] = "changed"
            o["error"] = .string(e)
        }
        return .object(o)
    }
}
