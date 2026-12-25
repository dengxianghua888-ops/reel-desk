// 工程变更流：主线文档每提交一条日志（普通命令、撤销、重做、采用建议，包括排队后的自动采用）就发一个
// `EngineChange`。界面用它刷新，渲染缓存（M-5）只重排变了的那一段，Agent 用它知道工程动了。草稿里的改动
// 不进日志，不发。
//
// - `Engine.changes()` 每调一次多一个订阅者，各拿各的流。流退出（循环结束、任务取消、流被释放）时自动注销；
//   关工程时所有流结束。
// - 内存不随积压涨（不变量第 1 条）：每个订阅者只缓冲一条（bufferingNewest(1)）。订阅者慢、新的一条挤掉没取
//   走的旧的时，把旧的并进新的：序号从旧的 `first` 起，时间段取并集。所以拿到的总是最新的 seq，中间漏掉
//   的那几条的时间段也都在里面，不用回头翻日志。
// - 时间段只在这里算（`Document.changeRange(after:)`），界面用它，渲染缓存用它的两段窗口（见下一条），都不另算
//   （不变量第 8 条）。先按这条日志的
//   差异算（拿走、放上的片段，平移从平移点到结尾）。换素材文件（relink_asset）波及用到这个素材的所有片段，从差异里
//   看不出在哪，给 nil（整条重排；这种操作少见）。改画布给 [0, Ticks.max)：整条都要重画。改效果就是拿走、放上那个
//   片段，是它的 [start, end)。再并上转场窗口（Transitions.swift）：碰到的片段自己的、同轨下一片的（下一片用它出点后
//   的画面，它改了、挪开、删掉，下一片开头那一截跟着变）、平移点上第一片的，改前、改后两份文档各算一次。改前的
//   文档不复制，就地反着套回去算完再套上：多两次套用，和这一步本身同阶，不随工程变大另涨（第 1 条）。
// - 这两段窗口（`TransitionReach`）每次提交只算一次，跟着变更交出去（`EngineChange.windows`）：渲染缓存的分段按差异
//   标脏、平移只挪不重算，再并上它们（改前那段跟着平移换算），不自己再反套一遍。并过的变更没有窗口（中间平移过，改前
//   那段换算不出来），收的人按 `range` 失效。
// - 草稿的事件（开了、提交成建议、采用、丢弃、过期、rebase）走另一条流 `Engine.draftChanges()`，订阅者名单是
//   同一个 `Feed`。草稿状态写盘以后才发（不变量第 5 条），和主线提交一样都在引擎的队列上按发生顺序发；每条带着
//   那一刻主线日志的序号，和 `EngineChange.seq` 一比就知道先后（采用时主线那条 adopt_draft 先发）。慢了按草稿
//   并：同一个草稿只留最新的那条；最多留 `DraftChanges.limit` 条，再多就丢掉更早的、标上 `missed`，订阅者
//   重读 `liveDrafts()`。所以订阅者停着不取时，内存和每次发的开销都有上限，不随做过的草稿涨（第 1 条）。
import Foundation

/// 主线上的一次（或几次并成的）提交。
public struct EngineChange: Equatable, Sendable {
    /// 覆盖的日志序号 `first...seq`。订阅者跟得上时两者相同；慢了，中间几条并成这一条。
    public let first: Int64
    public let seq: Int64
    /// 最后那条日志的命令名（撤销、重做是 undo、redo，采用建议是 adopt_draft）和执行者。
    public let command: String
    public let actor: String
    /// 改动波及的时间段，左闭右开，单位 flick。`upperBound == Ticks.max` 表示一直到结尾（平移过）；空区间表示
    /// 时间线没变（只登记、去掉了素材，开关设置）；nil 表示算不出，当整条都变了（换了素材文件）。
    public let range: Range<Ticks>?
    /// 这一次提交牵动的转场窗口（改前、改后各一段，`range` 就是差异本身并上它们）。几条并成一条时为 nil。
    public let windows: TransitionReach?

    public init(first: Int64, seq: Int64, command: String, actor: String, range: Range<Ticks>?,
                windows: TransitionReach? = nil) {
        self.first = first
        self.seq = seq
        self.command = command
        self.actor = actor
        self.range = range
        self.windows = windows
    }

    /// 把后来的一条并进来：序号接上，命令名、执行者取后来的，时间段取并集；窗口没有了（改前那段换算不过去）。
    func merged(with later: EngineChange) -> EngineChange {
        EngineChange(first: first, seq: later.seq, command: later.command, actor: later.actor,
                     range: Self.union(range, later.range))
    }

    static func union(_ a: Range<Ticks>?, _ b: Range<Ticks>?) -> Range<Ticks>? {
        guard let a, let b else { return nil }
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return min(a.lowerBound, b.lowerBound)..<max(a.upperBound, b.upperBound)
    }
}

extension Diff {
    /// 只看差异本身波及的时间段，不含转场窗口（全的见 `timeRange(with:)`）；换了素材文件为 nil。
    var timeRange: Range<Ticks>? {
        guard relinked.isEmpty else { return nil }
        var r: Range<Ticks>? = 0..<0
        for d in group { r = EngineChange.union(r, d.timeRange) }
        // 改画布：整条时间线都要重画。
        if canvas != nil { r = EngineChange.union(r, 0..<Ticks.max) }
        for p in removed + added { r = EngineChange.union(r, p.clip.start..<p.clip.end) }
        // 平移前占着 [from, 结尾)，平移后占着 [from + by, 结尾)。
        for s in shifts { r = EngineChange.union(r, min(s.from, s.from + s.by)..<Ticks.max) }
        return r
    }
}

/// 一次提交牵动的转场窗口：差异碰到的片段在改前、改后两份文档里牵动的窗口，各并成一段（没有是空区间）。改前那段是改前
/// 文档的时间，改后那段是改后文档的时间。
public struct TransitionReach: Equatable, Sendable {
    public var before: Range<Ticks>
    public var after: Range<Ticks>

    public init(before: Range<Ticks>, after: Range<Ticks>) {
        self.before = before
        self.after = after
    }

    public static let empty = TransitionReach(before: 0..<0, after: 0..<0)
}

extension Diff {
    /// 拿走、放上或平移了片段（成组的看各步）。
    var movesClips: Bool { !removed.isEmpty || !added.isEmpty || !shifts.isEmpty || group.contains(where: \.movesClips) }

    /// 差异本身波及的时间段并上它牵动的转场窗口：`EngineChange.range`。换了素材文件为 nil。
    func timeRange(with windows: TransitionReach) -> Range<Ticks>? {
        EngineChange.union(EngineChange.union(timeRange, windows.before), windows.after)
    }
}

extension Document {
    /// `diff` 刚套在这份文档上：它牵动的转场窗口（`transitionReach(of:)`），改前、改后各算一次。改前的文档就地反着套回去
    /// 看，算完再套上，不复制文档。差异没拿走、放上、平移片段时不用看。抛错只在反着套不上时（不该发生），这时文档停在
    /// 改前，调用方要当文档不可信。
    public mutating func transitionReach(after diff: Diff) throws -> TransitionReach {
        guard diff.movesClips else { return .empty }
        try diff.inverted().apply(to: &self)
        let before = transitionReach(of: diff)
        try diff.apply(to: &self)
        return TransitionReach(before: before, after: transitionReach(of: diff))
    }

    /// `diff` 刚套在这份文档上：它波及的时间段（`EngineChange.range`）。同上，抛错时文档停在改前。
    mutating func changeRange(after diff: Diff) throws -> Range<Ticks>? {
        diff.timeRange(with: try transitionReach(after: diff))
    }

    /// 差异碰到的片段在这份文档里牵动的转场窗口，并在一起（没有是空区间）。拿走、放上的每个片段：在这份文档里的话，
    /// 并上它自己的和同轨下一片的；再在它记下的轨道上找起点不早于它记下起点的第一片，并上那片的（它不在这份文档里时，
    /// 那片就是接替它位置的）。平移起点、平移后起点上的第一片也并上（平移后紧挨的前片变了）。成组的差异按各步碰到的
    /// 片段找。窗口都用 `window(track:index:)`，和 `transitionWindow` 同一处算。
    func transitionReach(of diff: Diff) -> Range<Ticks> {
        var r: Range<Ticks> = 0..<0
        func union(_ w: Range<Ticks>) {
            if !w.isEmpty { r = r.isEmpty ? w : min(r.lowerBound, w.lowerBound)..<max(r.upperBound, w.upperBound) }
        }
        func add(_ t: Int, _ i: Int) {
            if i < tracks[t].clips.count, let w = window(track: t, index: i) { union(w.range) }
        }
        func first(on track: String, from x: Ticks) {
            if let t = trackIndex(track) { add(t, tracks[t].insertionIndex(for: x)) }
        }
        for d in diff.group { union(transitionReach(of: d)) }
        for p in diff.removed + diff.added {
            if let (t, i) = position(of: p.clip.id) {
                add(t, i)
                add(t, i + 1)
            }
            first(on: p.track, from: p.clip.start)
        }
        for s in diff.shifts {
            first(on: s.track, from: s.from)
            first(on: s.track, from: s.from + s.by)
        }
        return r
    }
}

/// 草稿的一次事件（`Engine.draftChanges()`）。不带文档：要看内容用 `Engine.draft(_:)`、`liveDrafts()`。
public struct DraftChange: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// 执行者第一次往草稿里发命令，开了一份新的（状态 open）。
        case opened
        /// 提交成待审的建议（pending）。
        case proposed
        /// 采用了（adopted）：主线那条 adopt_draft 的序号是 `seq`。
        case adopted
        /// 丢弃了（discarded）。
        case discarded
        /// 有冲突，标过期了（状态不变，采用不了，要先 rebase 或丢弃）。
        case stale
        /// rebase 到主线最新一条上，冲突清掉了。
        case rebased
    }

    public let draft: Int64
    public let kind: Kind
    /// 事件之后草稿的状态。
    public let status: DraftStatus
    /// 谁做的（起草的 Agent、用户、`auto:…`）。
    public let actor: String
    /// 这一刻主线日志最后一条的序号；采用时就是 adopt_draft 那一条。
    public let seq: Int64

    public init(draft: Int64, kind: Kind, status: DraftStatus, actor: String, seq: Int64) {
        self.draft = draft
        self.kind = kind
        self.status = status
        self.actor = actor
        self.seq = seq
    }

}

/// 草稿流的一次值。订阅者跟得上时 `events` 只有一条。
public struct DraftChanges: Equatable, Sendable {
    /// 订阅者慢了时最多留这么多条。
    public static let limit = 64

    /// 按发生顺序；同一个草稿只留最新的那条。
    public let events: [DraftChange]
    /// 积压超过 `limit` 条，更早的丢了：要知道现在的样子，用 `liveDrafts()`（关掉了的用 `draft(_:)`）重读。
    public let missed: Bool

    public init(events: [DraftChange], missed: Bool = false) {
        self.events = events
        self.missed = missed
    }

    /// 这批事件之后要重读的草稿，界面和 Agent 都按这一处判断：nil 是漏过了事件（missed），全部重读；空集是不用
    /// 重读（只有刚开的草稿，还在起草）；其余是提交、采用、丢弃、过期、rebase 涉及的草稿。
    public var touched: Set<Int64>? { missed ? nil : Set(events.filter { $0.kind != .opened }.map(\.draft)) }

    /// 订阅者慢了：后来的并进来，同一个草稿只留最新的那条，超过 `limit` 条丢掉最早的。
    func merged(with later: DraftChanges) -> DraftChanges {
        let latest = Set(later.events.map(\.draft))
        let all = events.filter { !latest.contains($0.draft) } + later.events
        return DraftChanges(events: Array(all.suffix(Self.limit)), missed: missed || later.missed || all.count > Self.limit)
    }
}

/// 主线的变更流。
typealias ChangeFeed = Feed<EngineChange>

extension Feed where Element == EngineChange {
    convenience init() { self.init { $0.merged(with: $1) } }
}

/// 订阅者名单。只在引擎的队列上发；订阅、注销可以在任何线程。每个订阅者只缓冲一条，挤掉的旧的用 `merge`
/// 并进新的（内存不随积压涨）。
final class Feed<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<Element>.Continuation] = [:]
    private var finished = false
    private let merge: @Sendable (Element, Element) -> Element

    init(merge: @escaping @Sendable (Element, Element) -> Element) { self.merge = merge }

    func subscribe() -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream.makeStream(of: Element.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.remove(id) }
        let closed = lock.withLock {
            if !finished { subscribers[id] = continuation }
            return finished
        }
        if closed { continuation.finish() }
        return stream
    }

    /// 有几个订阅者（测试核对注销用）。
    var count: Int { lock.withLock { subscribers.count } }

    func publish(_ change: Element) {
        let all = lock.withLock { Array(subscribers.values) }
        for c in all {
            // 缓冲里那条还没被取走就被挤掉了：并进新的再放回去。并的时候订阅者刚好取走了新的，就再多收一条
            // 并集，时间段只多不少。
            if case .dropped(let old) = c.yield(change) {
                c.yield(merge(old, change))
            }
        }
    }

    /// 关工程：所有流结束，之后订阅的立刻结束。
    func finish() {
        let all = lock.withLock {
            finished = true
            defer { subscribers = [:] }
            return Array(subscribers.values)
        }
        for c in all { c.finish() }
    }

    private func remove(_ id: UUID) {
        lock.withLock { _ = subscribers.removeValue(forKey: id) }
    }
}
