// 文字稿（S11）。转写在应用里做：应用的 TranscriptionService 用 Workers 的 Transcriber 实现 `TranscriptProvider`，
// 经 `MediaHooks.transcripts` 接上。Agent 只认这里的值类型：Agent 只依赖内核（不变量第 7 条），引用不了 Workers
// 的 Transcript。时间都是素材时间（flick）。词按文字稿里的先后排，下标就是 read_transcript 给的 ref
// （`片段 id#下标`）里的那个数。工具在 TranscriptTools.swift。
import Foundation
import Kernel

/// 一份文字稿。建好以后不变；建的时候把要列的各项按位置排好一次，之后按范围找是二分，花费跟找到的多少走，
/// 不跟素材长短走（第 1 条）。
///
/// 能不能按词删逐词看（`Word.trusted`），句子只管展示和分组。删词（WordCuts.swift）还要看刀口两边挨着的词可不可靠、
/// 前后留下的词之间有没有没被词盖住的说话（`uncovered`），刀口落在静音（`silences`）里。
public final class SourceTranscript: Sendable {
    public struct Word: Sendable, Equatable {
        public let text: String
        public let start: Ticks
        public let end: Ticks
        public let confidence: Double
        /// 词时点可靠：只有这样的词给 ref、能按词删。不可靠的照样给文字。
        public let trusted: Bool

        public init(text: String, start: Ticks, end: Ticks, confidence: Double, trusted: Bool) {
            self.text = text
            self.start = start
            self.end = end
            self.confidence = confidence
            self.trusted = trusted
        }
    }

    public struct Sentence: Sendable, Equatable {
        /// 整句文字（有没有词时点的文字时也是全的）。
        public let text: String
        /// 这句的词在 `words` 里的下标；一个词时点都没有的句子为空。
        public let words: Range<Int>

        public init(text: String, words: Range<Int>) {
            self.text = text
            self.words = words
        }
    }

    /// read_transcript 列的一项：一个词，或一个词时点都没有的句子整句。`at` 是它的位置（起止的中点），
    /// 落在片段的 [in, out) 里就算露出来。
    struct Item: Sendable {
        let sentence: Int
        let word: Int?
        let start: Ticks
        let end: Ticks
        /// 可靠的词；没有词时点的句子不可靠。
        let trusted: Bool
        var at: Ticks { start + (end - start) / 2 }
    }

    public let words: [Word]
    public let sentences: [Sentence]
    /// 没被词盖住的说话（素材时间）：按起点升序、互不相接。
    public let uncovered: [Range<Ticks>]
    /// 静音（素材时间，按原片音量量的停顿）：按起点升序、互不相接。删词的刀口只落在这里面。
    public let silences: [Range<Ticks>]
    /// 按 `at` 升序；位置相同的保持文字稿里的先后。
    let items: [Item]
    /// 词 → 它在 `items` 里的下标；不在任何句子里的词是 -1。删词（WordCuts.swift）按它直接找到要删的词，不扫文字稿。
    let itemOfWord: [Int]
    /// `items` 第 k 项和它前面各项里最晚的终点（`latestEndItem` 是哪一项）、第 k 项和它后面各项里最早的起点
    /// （`earliestStartItem` 是哪一项）。词时点可以交叠（Workers 认前后交叠 50 毫秒以内的），按 `at` 排的紧挨一项不一定
    /// 最晚结束、最早开始；删词按这两样护着前后所有留下的项，并核对算刀口用到的那一项可靠。
    let latestEnd: [Ticks]
    let latestEndItem: [Int]
    let earliestStart: [Ticks]
    let earliestStartItem: [Int]

    public init(words: [Word], sentences: [Sentence], uncovered: [Range<Ticks>] = [], silences: [Range<Ticks>] = []) {
        self.words = words
        self.sentences = sentences
        self.uncovered = Self.merged(uncovered)
        self.silences = Self.merged(silences)
        var items: [Item] = []
        var last: Ticks = 0  // 一个词时点都没有的句子挂在前一项后面
        for (i, s) in sentences.enumerated() {
            let ws = s.words.clamped(to: words.indices)
            for w in ws {
                items.append(Item(sentence: i, word: w, start: words[w].start, end: max(words[w].start, words[w].end),
                                  trusted: words[w].trusted))
            }
            if ws.isEmpty { items.append(Item(sentence: i, word: nil, start: last, end: last, trusted: false)) }
            last = max(last, items.last?.end ?? last)
        }
        self.items = items.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element)
        var itemOfWord = [Int](repeating: -1, count: words.count)
        for (k, item) in self.items.enumerated() {
            if let w = item.word { itemOfWord[w] = k }
        }
        self.itemOfWord = itemOfWord
        var latest = self.items.map(\.end), earliest = self.items.map(\.start)
        var latestItem = Array(self.items.indices), earliestItem = Array(self.items.indices)
        for k in latest.indices.dropFirst() where latest[k - 1] > latest[k] {
            (latest[k], latestItem[k]) = (latest[k - 1], latestItem[k - 1])
        }
        for k in earliest.indices.reversed().dropFirst() where earliest[k + 1] < earliest[k] {
            (earliest[k], earliestItem[k]) = (earliest[k + 1], earliestItem[k + 1])
        }
        latestEnd = latest
        latestEndItem = latestItem
        earliestStart = earliest
        earliestStartItem = earliestItem
    }

    /// 和素材时间 [lo, hi) 交叠的第一段没被词盖住的说话；没有为 nil。
    func uncovered(in lo: Ticks, _ hi: Ticks) -> Range<Ticks>? { Self.overlapping(uncovered, lo, hi).first }

    /// 和素材时间 [lo, hi) 交叠的静音。
    func silences(in lo: Ticks, _ hi: Ticks) -> ArraySlice<Range<Ticks>> { Self.overlapping(silences, lo, hi) }

    /// 按起点排好、互不相接的 `spans` 里和 [lo, hi) 交叠的那几段：二分找头，花费跟找到的段数走，不跟素材长短走。
    private static func overlapping(_ spans: [Range<Ticks>], _ lo: Ticks, _ hi: Ticks) -> ArraySlice<Range<Ticks>> {
        var a = 0, b = spans.count
        while a < b {
            let mid = (a + b) / 2
            if spans[mid].upperBound <= lo { a = mid + 1 } else { b = mid }
        }
        var end = a
        while end < spans.count, spans[end].lowerBound < hi { end += 1 }
        return spans[a..<end]
    }

    /// 排序，相接、交叠的并起来，去掉空的。
    private static func merged(_ spans: [Range<Ticks>]) -> [Range<Ticks>] {
        var out: [Range<Ticks>] = []
        for r in spans.filter({ !$0.isEmpty }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = out.last, r.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// `at` 落在 [lo, hi) 里的项的下标。`probes` 加上二分走了几步（测试核对花费用）。
    func range(from lo: Ticks, to hi: Ticks, probes: inout Int) -> Range<Int> {
        let a = firstItem(atOrAfter: lo, probes: &probes)
        return a..<max(a, firstItem(atOrAfter: hi, probes: &probes))
    }

    private func firstItem(atOrAfter t: Ticks, probes: inout Int) -> Int {
        var lo = 0, hi = items.count
        while lo < hi {
            probes += 1
            let mid = (lo + hi) / 2
            if items[mid].at < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

/// 一个素材的文字稿此刻怎样。
public enum TranscriptState: Sendable {
    case ready(SourceTranscript)
    /// 没转写过。
    case none
    case queued
    /// 在转，progress 0…1（转到的素材时间除以素材时长）；stage 是 checking、preparing、recognizing、saving，
    /// 转写脚本没报就是 nil。
    case running(progress: Double, stage: String? = nil)
    /// 上次转写失败，带原因（比如没装转写环境）；transcribe 会重排。原因会原样发给模型：只给写死的句子，不拼报错原文。
    case failed(String)
    /// 原片找不到或变了，带原因：先 relink_asset。
    case unavailable(String)
}

/// 应用实现：转写的队和文字稿。读之前核对原片还是登记的那个；转写一次一条，换作品时取消。
public protocol TranscriptProvider: Sendable {
    /// 一次工具调用里看各素材都用同一个：认取它时打开的作品，之后换了作品，没看的都回「作品换了」。
    func reader() -> @Sendable (Asset) async -> TranscriptState
    /// 素材此刻的状态，转好了带文字稿。只看，不排队。
    func state(of asset: Asset) async -> TranscriptState
    /// 转写一批，也认取它时打开的作品：之后换了作品就不排，都回「作品换了」。
    /// 没转好的排进队（在排、在转、转好的不重复排，失败过的重排），最多等 `wait`，等到这些都不在排、
    /// 不在转为止；回各自此刻的状态，顺序同 `assets`。到时只是不再等，转写照常进行。
    func transcription() -> @Sendable (_ assets: [Asset], _ wait: Duration) async -> [TranscriptState]
}

extension TranscriptProvider {
    public func reader() -> @Sendable (Asset) async -> TranscriptState { { await state(of: $0) } }
}
