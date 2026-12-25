// 后台渲染器：机器空着的时候，把时间线按段（见 SegmentPlan.swift）渲进这个作品的渲染缓存，导出时命中的段直接拷。
//
// - 只读内核：订阅 Engine.changes()，每来一条就读日志里新的几步（Engine.entries），差异套到自己那份文档上，
//   再交给 SegmentPlan 增量更新，不重排整条。变更里的时间段（range）不直接用：平移给的是「到结尾」，按差异能把后面
//   的段整体挪、不重算；只用变更带的转场窗口（windows，内核每次提交算一次），没听到的不往后读。变更流里几条并成
//   一条时没有窗口，那几步按并过的 range 失效（慢但对）。不轮询、不靠定时器；调用方也可以 poke()。
// - 转场窗口里的段不进缓存（SegmentPlan.swift）：不渲、不算在段数里，导出时当场渲。
// - 自己那份文档只在开头（和跟丢了时）向内核要一次，马上复制成独占的，之后只套差异。不留内核给的快照：它和内核的
//   文档共用存储，留着的话内核下一次改就得把改到的轨道整份复制，剪辑耗时会跟着工程变大（不变量第 1 条）。
// - 一次只渲一段，后台优先级，离播放头近的先渲。
// - 让路：看内核的前台占用（engine.foreground，预览播放、拖动、导出时界面拿令牌）。不为 0 时不开新段；正在渲的段
//   每交一帧问一次，被占用就停下、删掉写了一半的文件，等占用回到 0 再接着来。
// - 每段开写前查空间（RenderCache.reserve）：超上限、空闲低于下限先回收，还不够就停，等下一次触发（改文档、poke）。
// - 按「上一次导出的设置」渲（use(_:)）：纯剪切不渲；自动时时间线能纯剪切也不渲。
import Foundation
import Kernel

public actor SegmentRenderer {
    public struct Status: Sendable, Equatable {
        /// 当前方案里要进缓存的段数。
        public var segments = 0
        /// 其中缓存里已经有的。
        public var cached = 0
        /// 转场窗口里、不进缓存（导出时当场渲）的段数。
        public var live = 0
        /// 这次启动以来渲完的段数。
        public var rendered = 0
        /// 被前台占用打断的段数。
        public var interrupted = 0
        /// 上一次改文档重算了几段。
        public var recomputed = 0
        /// 停着的原因（空间不够、导出设置不走重编码、出错）；在渲或在等活时为 nil。
        public var stopped: String?
    }

    private let engine: Engine
    private let cache: RenderCache
    private let builder: CompositionBuilder
    private var options: ExportOptions
    private var revision = 0   // use(_:) 每调一次加一
    private var doc: Document?   // 自己独占的一份，和内核的不共用存储
    private var seen: Int64 = 0
    /// 听到的变更：日志序号 → 这一步牵动的转场窗口怎么来。只往后读到听到的最后一步。
    private var heard: [Int64: SegmentPlan.Commit.Reach] = [:]
    private var heardUpTo: Int64 = 0
    /// 停着的时候没在听：重新开始后日志里有没听到的步，整条重来。
    private var deaf = true
    private var plan: SegmentPlan?
    private var format: SegmentFormat?
    private var clock: FrameClock?
    private var computed: [SegmentSlot]?   // 方案每一段的真起止和键；文档、方案、格式、时钟一变就作废
    private var memo = RecipeMemo()
    private var stale = true
    private var playhead: Ticks = 0
    private var status = Status()
    private var loop: Task<Void, Never>?
    private var listener: Task<Void, Never>?
    private var wake: AsyncStream<Void>.Continuation?

    public init(engine: Engine, cache: RenderCache, options: ExportOptions = .init(), catalog: SourceCatalog = SourceCatalog()) {
        self.engine = engine
        self.cache = cache
        self.options = options
        builder = CompositionBuilder(catalog: catalog)
    }

    public func start() {
        guard loop == nil else { return }
        deaf = true
        let (wakes, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        loop = Task(priority: .background) { await self.run(wakes) }
        let changes = engine.changes()
        listener = Task(priority: .background) {
            for await change in changes {
                self.hear(change)
                wake.yield()
            }
        }
    }

    /// 停下并等正在渲的那段收尾（写了一半的删掉）。
    public func stop() async {
        loop?.cancel()
        listener?.cancel()
        wake?.finish()
        await loop?.value
        loop = nil
        listener = nil
        wake = nil
    }

    /// 记下一条变更：单独一步带着它的窗口；几步并成的一条，range 挂在最后一步上，前面几步标成并进去了。
    private func hear(_ change: EngineChange) {
        heardUpTo = max(heardUpTo, change.seq)
        guard change.seq > seen else { return }
        if change.first == change.seq, let windows = change.windows {
            heard[change.seq] = .windows(windows)
            return
        }
        heard[change.seq] = .range(change.range)
        for seq in max(change.first, seen + 1)..<max(change.seq, seen + 1) { heard[seq] = .merged }
    }

    /// 叫醒它看一眼（文档变了、空间腾出来了）。空间不够停下后，靠它或下一次改文档重新开始。
    public func poke() { wake?.yield() }

    /// 播放头挪了：从这附近开始渲。
    public func seek(_ t: Ticks) {
        playhead = t
        wake?.yield()
    }

    /// 按这份导出设置渲（应用在每次导出后调用）。
    public func use(_ options: ExportOptions) {
        self.options = options
        revision += 1
        stale = true
        wake?.yield()
    }

    /// 段数只算要出帧的（真起止挪到一起、一帧不出的段不渲也不拼）。
    public func current() -> Status {
        var s = status
        let all = slots().filter { !$0.isEmpty }
        let kept = all.filter(\.cacheable)
        s.segments = kept.count
        s.cached = kept.filter { cache.contains($0.key) }.count
        s.live = all.count - kept.count
        return s
    }

    /// 当前方案的每一段和它在缓存里的文件（还没渲的、转场窗口里的为 nil）。界面画「哪些段渲好了」可以用。
    public func segmentFiles() -> [(segment: RenderSegment, file: URL?)] {
        slots().filter { !$0.isEmpty }.map { ($0.segment, $0.cacheable && cache.contains($0.key) ? cache.url(for: $0.key) : nil) }
    }

    /// 当前方案每一段的真起止和键，和 plan.segments 一一对应（一帧不出的段 isEmpty）。算一次留着，改动后重算。
    private func slots() -> [SegmentSlot] {
        if let computed { return computed }
        guard let plan, let format, let clock, let doc else { return [] }
        if memo.clips.count > 4 * plan.segments.count + 10_000 { memo = RecipeMemo() }   // 改来改去攒下的旧片段
        let all = format.slots(plan.segments, clock: clock, in: doc, memo: &memo)
        computed = all
        return all
    }

    private func run(_ wakes: AsyncStream<Void>) async {
        var it = wakes.makeAsyncIterator()
        let foreground = engine.foreground
        while !Task.isCancelled {
            do {
                try await sync()
                if foreground.count > 0 {
                    await foreground.idle()
                    continue
                }
                guard let (slot, doc, format) = next() else {
                    _ = await it.next()
                    continue
                }
                if let why = cache.reserve(keeping: currentKeys()).refused {
                    status.stopped = why
                    _ = await it.next()
                    continue
                }
                status.stopped = nil
                try await renderSegment(slot, of: doc, format: format, cache: cache, builder: builder) { foreground.count > 0 }
                status.rendered += 1
            } catch is CancellationError {
                if Task.isCancelled { return }
                status.interrupted += 1
            } catch {
                status.stopped = "\(error)"
                _ = await it.next()
            }
        }
    }

    /// 读日志里新的几步，套到自己那份文档上，增量更新分段；格式按需重算。
    private func sync() async throws {
        let last = await engine.lastSeq
        if doc == nil || plan == nil || (deaf && last > seen) {
            try await reload()
        } else if min(last, heardUpTo) > seen {
            try await catchUp()
        }
        deaf = false   // 在听了：之后的每一步都会听到
        status.recomputed = plan?.recomputed ?? 0
        guard stale, let now = doc else { return }
        // 下面要等（读素材），等的时候 use(_:) 可能换了设置：按开头这一份算，设置换过就不算数、下一轮重算。
        let rev = revision, options = self.options
        let locator = builder.locator
        let wanted: Bool
        switch options.mode {
        case .passthrough: wanted = false
        case .transcode: wanted = true
        case .auto:
            switch try await ExportPlanner.cutPlan(now, source: { try await locator.source($0, in: now) }) {
            case .ok: wanted = false
            case .no(_, let useCache): wanted = useCache
            }
        }
        let f = wanted ? try await SegmentFormat.derive(now, options: options, source: { try await locator.source($0, in: now) }) : nil
        // 出帧的位置跟着文档变（片段、素材的帧表），每次改动都重建（帧表按文件身份缓存在 SourceCatalog 里，不重读）。
        var c: FrameClock?
        if let f {
            c = try await FrameClock.make(now, layout: f.layout, hasVideo: { try await locator.source($0, in: now).video != nil },
                                          frameStarts: { try await locator.frameStarts($0, in: now) })
        }
        format = f
        clock = c
        computed = nil
        if rev == revision { stale = false }   // 上面抛错（素材找不回）时也留着，下次叫醒再算
        status.stopped = wanted ? nil : "导出设置（\(options.mode.rawValue)）这条时间线不用渲染缓存"
    }

    /// 向内核要一份文档，马上复制成独占的（Document.detached，快照随即放掉），整条重排。开头和跟丢了日志时才走这里。
    private func reload() async throws {
        let (own, seq) = await detachedSnapshot()
        doc = own
        plan = SegmentPlan(own, length: cache.segmentLength)
        computed = nil
        seen = seq
        heard = heard.filter { $0.key > seq }
        stale = true
    }

    /// 日志里新的几步（到听到的最后一步为止）按顺序套到自己那份文档上，连同各自的转场窗口增量更新分段。没记下窗口的
    /// 一步（不该有）按整条失效。太多、接不上、解不开、套不上就整条重来。
    private func catchUp() async throws {
        let latest = min(await engine.lastSeq, heardUpTo)
        guard latest - seen <= 1000 else { return try await reload() }
        let entries = try await engine.entries(after: seen, limit: Int(latest - seen))
        guard entries.count == Int(latest - seen) else { return try await reload() }
        var commits: [SegmentPlan.Commit] = []
        for (i, e) in entries.enumerated() {
            guard e.seq == seen + Int64(i) + 1, let d = try? JSONDecoder().decode(Diff.self, from: Data(e.diff.utf8)) else {
                return try await reload()
            }
            commits.append(.init(diff: d, reach: heard[e.seq] ?? .range(nil)))
        }
        guard !commits.isEmpty, var d = doc, var p = plan else { return }
        doc = nil   // 交出去再改：属性里还留一份的话，改的时候要整份复制
        plan = nil
        do {
            for c in commits { try c.diff.apply(to: &d) }
        } catch {
            return try await reload()
        }
        p.update(commits, in: d)
        doc = d
        plan = p
        computed = nil
        seen = entries.last!.seq
        heard = heard.filter { $0.key > seen }
        stale = true
    }

    /// 文档和它对应的日志序号（两次读之间有新的一步就重读）。
    private func detachedSnapshot() async -> (Document, Int64) {
        while true {
            let before = await engine.lastSeq
            let d = await engine.document()
            if await engine.lastSeq == before { return (d.detached(), before) }
        }
    }

    /// 当前方案每一段的键：腾空间时不回收它们（回收了马上又得渲回来，没完没了）。
    private func currentKeys() -> Set<String> { Set(slots().filter(\.cacheable).map(\.key)) }

    /// 离播放头最近、缓存里还没有的一段（转场窗口里的不渲）。缓存里有没有每次都看文件（导出会删坏段、回收会删旧段，记在内存里会过时）。
    private func next() -> (SegmentSlot, Document, SegmentFormat)? {
        guard let plan, let format, let doc, !plan.segments.isEmpty else { return nil }
        let segs = plan.segments
        let all = slots()
        guard all.count == segs.count else { return nil }
        var lo = 0, hi = segs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if segs[mid].end <= playhead { lo = mid + 1 } else { hi = mid }
        }
        let center = min(lo, segs.count - 1)
        for d in 0..<(2 * segs.count) {
            let i = d % 2 == 0 ? center + d / 2 : center - (d + 1) / 2
            guard segs.indices.contains(i) else { continue }
            if all[i].cacheable, !cache.contains(all[i].key) { return (all[i], doc, format) }
        }
        return nil
    }
}
