import Foundation
import Kernel

/// 离线分析结果。所有时间都是原片的 flick，时间线尚未对它做剪切或平移。
public struct Transcript: Codable, Equatable, Sendable {
    public struct Word: Codable, Equatable, Sendable {
        public let text: String
        public let start: Ticks
        public let end: Ticks
        public let confidence: Double
        /// 词时点可靠，只有这样的词能按词删。不可靠的：所在的那段识别结果工作器判为不可靠（词时点无效又没修好、
        /// 词落在没有说话的地方）、和前一个词交叠、识别出的词和整段文字对不上，或者紧挨着一段没有词时点的话。
        public let trusted: Bool
    }

    /// 一句：只管展示和分组（按标点、停顿、长度断），不管能不能删。
    public struct Segment: Codable, Equatable, Sendable {
        public let words: [Word]
        /// 有部分或全部文字缺少词时点（或显示的文字和词对不上）时，保存完整的句子。
        public let untimedText: String?
        public var text: String { untimedText ?? words.map(\.text).joined() }
        public var start: Ticks? { words.map(\.start).min() }
        public var end: Ticks? { words.map(\.end).max() }

        init(words: [Word], untimedText: String? = nil) {
            self.words = words
            self.untimedText = untimedText
        }
    }

    /// 素材时间的一段 [start, end)。
    public struct Span: Codable, Equatable, Sendable {
        public let start: Ticks
        public let end: Ticks
    }

    public let version: Int
    public let fingerprint: String
    public let sourceModified: Int64
    /// 工作器各块整块的判断合起来（覆盖不全、词边界不可靠就为 false）。只当诊断：能不能删看 `Word.trusted` 和
    /// `uncovered`。
    public let timingTrusted: Bool
    public let segments: [Segment]
    /// 没被词盖住的说话：工作器的语音检测听到了、却没有转出词的地方，按起点升序、互不相接。删词时刀口所在的
    /// 空档碰到它就不删（刀会切进没转出来的话）。
    public let uncovered: [Span]
    /// 静音：按原片的音量量出来的停顿（比这一块说话的音量低 25 dB 以上、连续 120 毫秒以上），按起点升序、互不相接。
    /// Whisper 的词边界常常早出最多约 0.45 秒（停顿算进了后一个词），删词的刀口落在这里面。
    public let silences: [Span]
    public var text: String { segments.map(\.text).joined() }

    /// 3：词带 trusted，整份带 uncovered、silences，句子不再带可靠性。旧版本的文字稿当没有，重新转写。
    static let currentVersion = 3

    init(identity: FileIdentity, segments: [Segment], timingTrusted: Bool = true, uncovered: [Span] = [],
         silences: [Span] = []) {
        version = Self.currentVersion
        fingerprint = identity.fingerprint
        sourceModified = identity.modified
        self.timingTrusted = timingTrusted
        self.segments = segments
        self.uncovered = uncovered
        self.silences = silences
    }
}

/// 把工作器按先后给的词和没有词时点的文字接成句子，顺带补一条逐词的可靠性：一段没有词时点的话（不只是标点），
/// 它前后紧挨着的两个词不可靠（那段话的时间不知道，刀口不能靠它们算）。
/// 断句只管展示和分组，不管能不能删：句末标点断；口播常常没有标点，所以词间空档到 `pause` 也断；一句满 `maxWords`
/// 个词也断，免得一整条成一句。Whisper 一段里的词首尾相接（停顿算进后一个词），空档只出现在 VAD 按停顿分开的
/// 两段之间：甲、乙两片 0.3 秒以上的空档（39 处）都落在逗号、句号或说错重来的地方，0.6 秒会漏掉其中 18 处。
struct SentenceBuilder {
    static let pause = TimeBase.perSecond * 3 / 10
    static let maxWords = 40
    private static let trailing = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "”’」』）】\"'"))
    private static let endMarks = "。！？.!?…"
    /// 只有这些字符的文字不算说话。
    private static let silent = CharacterSet.punctuationCharacters.union(.symbols).union(.whitespacesAndNewlines)
    /// 到现在为止的全部词，按先后。
    private var words: [Transcript.Word] = []
    private var sentences: [(words: Range<Int>, untimedText: String?)] = []
    /// 还没断的这一句从第几个词起。
    private var first = 0
    private var text = ""
    private var hasUntimedText = false
    /// 上一个词之后有一段没有词时点的话：下一个词不可靠。
    private var afterUntimedSpeech = false

    mutating func append(_ word: Transcript.Word, displayText: String?) {
        if words.count > first, let last = words.last,
           word.start - last.end >= Self.pause || words.count - first >= Self.maxWords {
            finishSentence()
        }
        words.append(afterUntimedSpeech ? Self.untrusted(word) : word)
        afterUntimedSpeech = false
        hasUntimedText = hasUntimedText || displayText != nil
        appendText(displayText ?? word.text)
    }

    mutating func appendUntimed(_ text: String) {
        if text.unicodeScalars.contains(where: { !Self.silent.contains($0) }) {
            if let last = words.last { words[words.count - 1] = Self.untrusted(last) }
            afterUntimedSpeech = true
        }
        var start = text.startIndex
        var ended = false
        for index in text.indices {
            let character = text[index]
            if Self.endMarks.contains(character) {
                ended = true
            } else if ended && !String(character).trimmingCharacters(in: Self.trailing).isEmpty {
                hasUntimedText = true
                appendText(String(text[start..<index]))
                start = index
                ended = false
            }
        }
        hasUntimedText = true
        appendText(String(text[start...]))
    }

    mutating func finish() -> [Transcript.Segment] {
        finishSentence()
        return sentences.map { .init(words: Array(words[$0.words]), untimedText: $0.untimedText) }
    }

    private static func untrusted(_ w: Transcript.Word) -> Transcript.Word {
        .init(text: w.text, start: w.start, end: w.end, confidence: w.confidence, trusted: false)
    }

    private mutating func finishSentence() {
        guard words.count > first || !text.isEmpty else { return }
        sentences.append((first..<words.count, hasUntimedText ? text : nil))
        first = words.count
        text = ""
        hasUntimedText = false
    }

    private mutating func appendText(_ fragment: String) {
        text += fragment
        if let last = fragment.trimmingCharacters(in: Self.trailing).last, Self.endMarks.contains(last) {
            finishSentence()
        }
    }
}
