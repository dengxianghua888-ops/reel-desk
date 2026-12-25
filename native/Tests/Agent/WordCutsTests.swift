// 按词删：翻译器 WordCuts（纯函数）和工具 delete_words。核对：刀口落在静音里、对齐帧格（25 帧、60 帧），开头那刀
// 用第一个要删的词前面的停顿、结尾那刀用后面留下的词前面的停顿，中间的不用，找不到就拒绝；静音按片段换到时间线；
// 片段边缘、露了一半的词、跨片段跨轨道相接的并成一刀；有一个 ref 不对就整体拒绝并列出全部原因；工具从后往前发
// ripple_delete，basis 对不上、草稿过期、刀数超上限都不动草稿，中途失败或草稿在发的时候变了就撤回这次发的。
// 帧长按 25 帧（40 毫秒）。
@testable import Agent
import Foundation
import Kernel
import Testing

private let agent = "agent:测试 1.0"
private let voicePrint = "0000000000000000"  // Rig 登记的 a1

private func ms(_ x: Int) -> Ticks { Ticks(x) * second / 1000 }
private let frame = ms(40)

/// 词 k 叫「字k」，起止是 `spans[k]`（毫秒），每 4 个一句；`untrusted` 里的词时点不可靠；`uncovered` 是没被词盖住的说话、
/// `silences` 是静音（毫秒）。不给静音就是词间的空档都静（词时点准、停顿干净）。
private func speech(_ spans: [(Int, Int)], untrusted: Set<Int> = [], uncovered: [(Int, Int)] = [],
                    silences: [(Int, Int)]? = nil) -> SourceTranscript {
    let words = spans.enumerated().map { SourceTranscript.Word(text: "字\($0.offset)", start: ms($0.element.0),
                                                               end: ms($0.element.1), confidence: 0.9,
                                                               trusted: !untrusted.contains($0.offset)) }
    let gaps = zip(spans, spans.dropFirst()).map { ($0.1, $1.0) }.filter { $0.0 < $0.1 }
    return SourceTranscript(words: words, sentences: stride(from: 0, to: spans.count, by: 4).map {
        let r = $0..<min($0 + 4, spans.count)
        return SourceTranscript.Sentence(text: r.map { "字\($0)" }.joined(), words: r)
    }, uncovered: uncovered.map { ms($0.0)..<ms($0.1) }, silences: (silences ?? gaps).map { ms($0.0)..<ms($0.1) })
}

private func asset(_ id: String, print: String) -> Asset {
    let media = MediaInfo(duration: 3600 * second, width: 1920, height: 1080, frameDuration: second / 25, variableFrameRate: false,
                          codec: "avc1", bitDepth: 8, transfer: "BT.709", primaries: "BT.709", matrix: "BT.709", rotation: 0,
                          hasAudio: true)
    return Asset(id: id, path: "/片/\(id).mov", bookmark: Data(), size: 1, modified: 0, fingerprint: print, media: media)
}

/// 一份文档：素材 a、b，片段 (id, 轨道, 素材, 入点, 出点, 位置)，时间是毫秒。
private func document(_ clips: [(String, String, String, Int, Int, Int)]) throws -> Document {
    var d = Document()
    _ = try ImportAsset(asset: asset("a", print: "1111111111111111")).apply(to: &d)
    _ = try ImportAsset(asset: asset("b", print: "2222222222222222")).apply(to: &d)
    for (id, track, a, i, o, at) in clips {
        _ = try InsertClip(track: track, clip: Clip(id: id, asset: a, sourceIn: ms(i), sourceOut: ms(o), start: ms(at))).apply(to: &d)
    }
    return d
}

private func refs(_ list: String...) throws -> [WordCuts.Ref] { try WordCuts.parse(list) }

/// 毫秒的 (起, 止, 文字)。
private func spans(_ cuts: [WordCuts.Cut]) -> [String] { cuts.map { "\($0.start / ms(1))…\($0.end / ms(1)) \($0.text)" } }

private func problems(_ body: () throws -> Any) -> [String] {
    do { _ = try body() } catch let e as WordCuts.Rejected { return e.problems } catch { return ["\(error)"] }
    return []
}

private let previousUntrusted = "前面紧挨着的词时点不可靠，刀口没法算（把它一起删也不行），请用户手动剪"
private let nextUntrusted = "后面紧挨着的词时点不可靠，刀口没法算（把它一起删也不行），请用户手动剪"

@Suite struct WordCutsTests {
    /// 刀口取静音（这里是词间的空档）的中点，就近对到帧格（40 毫秒）；被留下的词隔开的是两刀。片段放在 1 秒处，
    /// 刀口跟着挪。
    @Test func cutsLandMidPauseOnTheFrameGrid() throws {
        let t = speech([(0, 310), (500, 800), (1000, 1300), (1530, 1790), (2000, 2300), (2510, 2800)])
        let doc = try document([("c", "v1", "a", 0, 3000, 1000)])
        let cuts = try WordCuts.plan(try refs("c#2", "c#1", "c#4", "c#1"), in: doc, transcripts: ["a": t], frame: frame)
        // 字1、字2：中点 1405、2415 → 1400、2400；字4：中点 2895、3405 → 2880、3400。
        #expect(spans(cuts) == ["1400…2400 字1字2", "2880…3400 字4"])
        #expect(cuts.allSatisfy { $0.start % frame == 0 && $0.end % frame == 0 })
    }

    /// 刀口跟着静音走，不跟 Whisper 的词边界：词首尾相接，停顿在后一个词的时间段开头（真口播就是这样）。开头那刀
    /// 只在「前面留下的词的终点…第一个要删的词的终点」里找，结尾那刀只在「最后一个要删的词的终点…后面留下的词的
    /// 终点」里、开头那刀的静音之后找；找不到就拒绝，不退回词边界。挨着的两个词并成一段。
    @Test func eachCutLandsInThePauseOnItsOwnSideOrIsRefused() throws {
        let doc = try document([("c", "v1", "a", 0, 3000, 0)])
        let contiguous = [(0, 400), (400, 800), (800, 1200), (1200, 1600), (1600, 2000)]
        func plan(_ silences: [(Int, Int)], _ list: String...) -> [String] {
            let t = speech(contiguous, silences: silences)
            do { return spans(try WordCuts.plan(try WordCuts.parse(list), in: doc, transcripts: ["a": t], frame: frame)) }
            catch let e as WordCuts.Rejected { return e.problems } catch { return ["\(error)"] }
        }
        let pauses = [(450, 600), (850, 1000), (1250, 1400), (1650, 1800)]
        // 中点 525、925 → 520、920（落在词边界上会是 400…800）。
        #expect(plan(pauses, "c#1") == ["520…920 字1"])
        #expect(plan(pauses, "c#2", "c#1") == ["520…1320 字1字2"])
        // 第一个要删的词前面没有停顿：后面的停顿再近也不用。最后一个后面没有：前面的也不用。
        #expect(plan([(850, 1000), (1250, 1400)], "c#1") == ["c#1：开头的刀口附近没有停顿，切了会切进说话"])
        #expect(plan([(450, 600), (1250, 1400)], "c#1") == ["c#1：结尾的刀口附近没有停顿，切了会切进说话"])
        // 只有一段静音跨在字1 的终点上：开头那刀用了它，结尾那刀不能再用（两刀落在同一段静音里删不掉字）。
        #expect(plan([(600, 900)], "c#1") == ["c#1：结尾的刀口附近没有停顿，切了会切进说话"])
    }

    @Test func aSilenceCrossingAWordEndCanStartACutButCannotMarkTwoBoundaries() throws {
        let doc = try document([("c", "v1", "a", 0, 2000, 0)])
        let clip = try #require(doc.clip("c")?.clip)
        let t = speech([(0, 400), (400, 800), (800, 1200), (1200, 1600)], silences: [(600, 900), (1250, 1400)])
        #expect((1...3).map { WordCuts.gap(before: $0, t, clip, frame: frame).at != nil } == [true, false, true])
        #expect(spans(try WordCuts.plan(try refs("c#1", "c#2"), in: doc, transcripts: ["a": t], frame: frame))
                == ["720…1320 字1字2"])
    }

    /// 词里面的停顿（字2 说了一个字以后停一下）不当刀口：停顿要在前一个词的终点之后 0.25 秒以内开始。
    /// 结尾那刀落在字2 里面会删掉它的头；开头那刀落在那里会留下它的头。
    @Test func pausesInsideAWordAreNotCuts() throws {
        let doc = try document([("c", "v1", "a", 0, 3000, 0)])
        let words = [(0, 300), (500, 800), (1000, 1600), (1700, 2000)]
        func plan(_ silences: [(Int, Int)], _ ref: String) -> [String] {
            let t = speech(words, silences: silences)
            do { return spans(try WordCuts.plan(try refs(ref), in: doc, transcripts: ["a": t], frame: frame)) }
            catch let e as WordCuts.Rejected { return e.problems } catch { return ["\(error)"] }
        }
        // 字1、字2 之间没停，字2 里 1200 处停了：1200 比字1 的终点晚 0.4 秒，不用（用了是 400…1280）。
        #expect(plan([(300, 500), (1200, 1360)], "c#1") == ["c#1：结尾的刀口附近没有停顿，切了会切进说话"])
        #expect(plan([(300, 500), (850, 1000), (1200, 1360)], "c#1") == ["400…920 字1"])
        // 删字2：它前面没停，里面的停顿当不了开头那刀（用了是 1280…1640，留下 1000…1200）。
        #expect(plan([(300, 500), (1200, 1360), (1600, 1700)], "c#2") == ["c#2：开头的刀口附近没有停顿，切了会切进说话"])
    }

    /// 要删的词中间的停顿（在第 2…n 个要删的词的时间段里）不能当开头或结尾那刀：两头没有停顿就拒绝。
    @Test func pausesBetweenDeletedWordsAreNeverCuts() throws {
        let doc = try document([("c", "v1", "a", 0, 3000, 0)])
        let contiguous = [(0, 400), (400, 800), (800, 1200), (1200, 1600), (1600, 2000)]
        func plan(_ silences: [(Int, Int)]) -> [String] {
            let t = speech(contiguous, silences: silences)
            do { return spans(try WordCuts.plan(try refs("c#1", "c#2", "c#3"), in: doc, transcripts: ["a": t], frame: frame)) }
            catch let e as WordCuts.Rejected { return e.problems } catch { return ["\(error)"] }
        }
        let inner = [(850, 1000), (1250, 1400)]
        #expect(plan(inner) == ["c#1、c#2、c#3：开头的刀口附近没有停顿，切了会切进说话"])
        #expect(plan([(450, 600)] + inner) == ["c#1、c#2、c#3：结尾的刀口附近没有停顿，切了会切进说话"])
        #expect(plan([(450, 600)] + inner + [(1650, 1800)]) == ["520…1720 字1字2字3"])
    }

    /// 60 帧（帧长不是整毫秒）：刀口对齐帧格、落在静音里。120 毫秒的静音（worker 报的最短的）挪到哪儿都至少有
    /// 7 个帧格；比一帧还短、里面没有帧格的静音不落刀，拒绝。片段放在 1 秒处。
    @Test func cutsLandInsideTheSilenceOnTheGridAt60fps() throws {
        let frame60 = second / 60
        let doc = try document([("c", "v1", "a", 0, 3000, 1000)])
        let contiguous = [(0, 400), (400, 800), (800, 1200)]
        for shift in 0..<40 {
            let before = (431 + shift, 551 + shift), after = (853 + shift, 973 + shift)
            let t = speech(contiguous, silences: [before, after])
            let cut = try #require(try WordCuts.plan(try refs("c#1"), in: doc, transcripts: ["a": t], frame: frame60).first)
            #expect(cut.start % frame60 == 0 && cut.end % frame60 == 0)
            #expect(cut.start >= ms(1000 + before.0) && cut.start <= ms(1000 + before.1), "shift \(shift)")
            #expect(cut.end >= ms(1000 + after.0) && cut.end <= ms(1000 + after.1), "shift \(shift)")
        }
        // 中点 1491、1913 毫秒 → 第 89、115 帧。
        let t = speech(contiguous, silences: [(431, 551), (853, 973)])
        let cuts = try WordCuts.plan(try refs("c#1"), in: doc, transcripts: ["a": t], frame: frame60)
        #expect(cuts.map { [$0.start / frame60, $0.end / frame60] } == [[89, 115]])
        // 1405…1415 毫秒之间没有帧格（1400、1416.7）。
        let narrow = speech(contiguous, silences: [(405, 415), (853, 973)])
        #expect(problems { try WordCuts.plan(try refs("c#1"), in: doc, transcripts: ["a": narrow], frame: frame60) }
                == ["c#1：开头的刀口附近没有停顿，切了会切进说话"])
    }

    /// 静音和词一样记素材时间，按片段的入点、位置换到时间线：入点 10 秒、放在 3 秒处，素材 10.525、10.925 秒的
    /// 中点到时间线是 3.525、3.925 秒，对齐帧格 3.52、3.92。（内核的片段没有变速。）
    @Test func silencesAreInSourceTimeAndFollowTheClip() throws {
        let doc = try document([("c", "v1", "a", 10_000, 12_000, 3000)])
        let t = speech([(9600, 10_000), (10_000, 10_400), (10_400, 10_800), (10_800, 11_200), (11_200, 11_600)],
                       silences: [(10_050, 10_200), (10_450, 10_600), (10_850, 11_000)])
        #expect(spans(try WordCuts.plan(try refs("c#2"), in: doc, transcripts: ["a": t], frame: frame)) == ["3520…3920 字2"])
    }

    /// 词时点交叠时，紧挨的那一项不一定最晚结束、最早开始：开头那刀从前面所有留下的项最晚的终点找起，结尾那刀
    /// 找到后面最早开始的那一项的终点为止。
    @Test func overlappingKeptWordsFurtherAwayAreProtectedToo() throws {
        let doc = try document([("c", "v1", "a", 0, 2000, 0)])
        // 字0 止于 1030，比紧挨的字1（止于 1000）晚：静音 980…1100 只用 1030 以后那段，中点 1065 → 1080
        // （只看字1 会是 1040）。
        let behind = speech([(0, 1030), (990, 1000), (1010, 1400), (1500, 1800)], silences: [(980, 1100), (1400, 1500)])
        #expect(spans(try WordCuts.plan(try refs("c#2"), in: doc, transcripts: ["a": behind], frame: frame)) == ["1080…1440 字2"])
        // 字3 起于 820、止于 1000，比紧挨的字2（900…1300）早：结尾那刀不过 1000，1050 以后的静音不用（用了会把字3
        // 删掉）；有 800…900 的就落在 840。
        let words = [(0, 300), (400, 800), (900, 1300), (820, 1000)]
        let late = speech(words, silences: [(300, 400), (1050, 1200)])
        #expect(problems { try WordCuts.plan(try refs("c#1"), in: doc, transcripts: ["a": late], frame: frame) }
                == ["c#1：结尾的刀口附近没有停顿，切了会切进说话"])
        let ahead = speech(words, silences: [(300, 400), (800, 900), (1050, 1200)])
        #expect(spans(try WordCuts.plan(try refs("c#1"), in: doc, transcripts: ["a": ahead], frame: frame)) == ["360…840 字1"])
    }

    /// 片段里前后没有词就到片段边缘；露了一半的词（字0 中点在入点前、尾巴在片段里）照样护着。跨片段、跨轨道的刀
    /// 相接、交叠或包在里面的并成一刀。tracks 不含要删的词所在的轨道时拒绝。
    @Test func clipEdgesAndCutsAcrossClipsAndTracks() throws {
        let t = speech([(0, 300), (500, 800), (1020, 1300), (1500, 1800), (2000, 2300), (2500, 2800)])
        let doc = try document([
            ("c1", "v1", "a", 200, 1400, 0),       // 露出字1、字2；字0 露尾巴
            ("c2", "v1", "a", 1400, 2000, 2000),   // 只露字3
            ("c3", "v1", "a", 2000, 3000, 2600),   // 紧接着，露字4、字5
            ("c4", "v2", "a", 0, 400, 1600),       // 另一轨，只露字0，正好接在 c2 前面
            ("c5", "v3", "a", 1000, 1400, 2120)])  // 又一轨，只露字2，在 c2 里面
        let cuts = try WordCuts.plan(try refs("c1#1", "c3#4", "c2#3", "c4#0", "c5#2"), in: doc, transcripts: ["a": t],
                                     frame: frame)
        // c1：字0 止于 300（时间线 100）、字1 起于 300 → 中点 200；字1 止于 600、字2 起于 820 → 中点 710 → 720。
        // c4 整段 [1600, 2000)、c2 整段 [2000, 2600)、c5 整段 [2120, 2520)、c3 从开头到字4、字5 的中点 3000：并成一刀。
        #expect(spans(cuts) == ["200…720 字1", "1600…3000 字0字3字2字4"])
        let only = problems { try WordCuts.plan(try refs("c1#1", "c4#0"), in: doc, transcripts: ["a": t], frame: frame, tracks: ["v1"]) }
        #expect(only == ["片段 c4 在轨道 v2 上，tracks 里没有它"])
    }

    /// 有一个 ref 不对就整体拒绝，列出全部原因：格式、片段不在、没有这个词、词时点不可靠、被裁掉了、没有文字稿。
    @Test func anyBadRefRejectsTheWholeCallWithEveryReason() throws {
        #expect(problems { try refs("c#x", "#3", "c", "c#-1") }.count == 4)
        #expect(try refs("a#b#2") == [WordCuts.Ref(clip: "a#b", word: 2)])
        let t = speech([(0, 300), (500, 800), (1000, 1300), (1500, 1800)], untrusted: [2])
        let doc = try document([("c", "v1", "a", 400, 1600, 0), ("d", "v2", "b", 0, 1000, 0)])
        let found = problems {
            try WordCuts.plan(try refs("c#1", "z#1", "c#9", "c#2", "c#3", "c#0", "d#0"), in: doc, transcripts: ["a": t],
                              frame: frame)
        }
        #expect(found == ["c#0：不在片段露出来的部分", "c#2：词时点不可靠，不能按词删", "c#3：不在片段露出来的部分",
                          "c#9：文字稿里没有这个词", "c#1：" + nextUntrusted, "没有片段 z", "片段 d 的素材 b 没有文字稿"])
    }

    /// 可靠性逐词判：一段识别结果坏了（字4、字5 不可靠），只有它和紧挨着它的词删不了，别处照样删。算刀口用到的
    /// 那一项不是紧挨的那个（词时点交叠）也要可靠；挨着的不可靠的词在片段外面就不碍事。
    @Test func oneBadStretchOnlyBlocksItselfAndItsNeighbours() throws {
        let t = speech((0..<10).map { (500 * $0, 500 * $0 + 300) }, untrusted: [4, 5])
        let doc = try document([("c", "v1", "a", 0, 5000, 0)])
        func plan(_ transcript: SourceTranscript, _ list: String..., in d: Document? = nil) -> [String] {
            do { return spans(try WordCuts.plan(try WordCuts.parse(list), in: d ?? doc, transcripts: ["a": transcript], frame: frame)) }
            catch let e as WordCuts.Rejected { return e.problems } catch { return ["\(error)"] }
        }
        #expect(plan(t, "c#2", "c#7") == ["920…1400 字2", "3400…3920 字7"])
        #expect(plan(t, "c#3") == ["c#3：" + nextUntrusted])
        #expect(plan(t, "c#6") == ["c#6：" + previousUntrusted])
        #expect(plan(t, "c#4", "c#5") == ["c#4：词时点不可靠，不能按词删", "c#5：词时点不可靠，不能按词删"])

        // 不可靠的字0 说到 1100，盖过了紧挨的字1（止于 800）：删字2 的前刀口要按字0 算，不行。
        let behind = speech([(0, 1100), (500, 800), (1200, 1500), (2000, 2300)], untrusted: [0])
        #expect(plan(behind, "c#2") == ["c#2：" + previousUntrusted])
        // 不可靠的字3 起于 950，比紧挨的字2（起于 1000）早：删字1 的后刀口要按字3 算，不行。
        let ahead = speech([(0, 300), (500, 800), (1000, 1100), (950, 1500)], untrusted: [3])
        #expect(plan(ahead, "c#1") == ["c#1：" + nextUntrusted])
        // 片段从 1000 开始：不可靠的字0、字1 都在入点前结束，删字2 到片段开头。
        let edge = speech([(0, 300), (500, 800), (1200, 1500), (2000, 2300)], untrusted: [0, 1])
        #expect(plan(edge, "c#2", in: try document([("c", "v1", "a", 1000, 5000, 0)])) == ["0…760 字2"])
    }

    /// 前后留下的词之间（两个刀口所在的空档、段里、到片段边）有没被词盖住的说话就不删，说清在时间线哪儿；
    /// 在别处的不碍事。片段放在 1 秒处。
    @Test func speechNoWordCoversBlocksCutsThatWouldReachIt() throws {
        let words = [(0, 300), (500, 800), (1000, 1300), (1500, 1800), (2000, 2300)]
        let doc = try document([("c", "v1", "a", 0, 3000, 1000)])
        func plan(_ uncovered: [(Int, Int)], _ list: String...) -> [String] {
            let t = speech(words, uncovered: uncovered)
            do { return spans(try WordCuts.plan(try WordCuts.parse(list), in: doc, transcripts: ["a": t], frame: frame)) }
            catch let e as WordCuts.Rejected { return e.problems } catch { return ["\(error)"] }
        }
        func blocked(_ at: String) -> String { "前后留下的词之间有没转出文字的说话（时间线 \(at) 秒），刀会切进去；不删这里，或者请用户手动剪" }
        #expect(plan([(310, 490)], "c#1") == ["c#1：" + blocked("1.3–1.5")])                 // 前刀口的空档
        #expect(plan([(810, 990)], "c#1") == ["c#1：" + blocked("1.8–2.0")])                 // 后刀口的空档
        #expect(plan([(810, 990)], "c#1", "c#2") == ["c#1、c#2：" + blocked("1.8–2.0")])     // 段里
        #expect(plan([(2310, 2600)], "c#4") == ["c#4：" + blocked("3.3–3.6")])               // 一直到片段尾
        #expect(plan([(310, 490), (2310, 2600)], "c#3") == ["2400…2920 字3"])                // 别处的不碍事
    }

    /// 建议标题：删了几处，前三处删的是什么（太长的截到 12 个字），多于三处后面写「等」。
    @Test func titleSaysHowManyAndWhatWasCut() {
        func cut(_ text: String) -> WordCuts.Cut { WordCuts.Cut(start: 0, end: 1, text: text) }
        #expect(WordCuts.title([cut("嗯")]) == "删词 1 处：嗯")
        #expect(WordCuts.title([cut("嗯"), cut("那个"), cut("一二三四五六七八九十甲乙丙"), cut("我们")])
                == "删词 4 处：嗯、那个、一二三四五六七八九十甲乙…等")
    }
}

// MARK: - delete_words

private let words = speech([(0, 310), (500, 800), (1000, 1300), (1530, 1790), (2000, 2300), (2510, 2800)])

/// c1：a1 的 [0, 3 秒) 放在 v1 的 0 秒；配乐 m1 放在 a2 轨 [0, 4 秒)（没有文字稿）。
private func makeRig(_ transcript: SourceTranscript = words, options: StoreOptions = .init(),
                 length: Ticks = 3 * second) async throws -> Rig {
    let rig = try await Rig(start: false, options: options)
    rig.media.transcripts = FakeTranscripts([voicePrint: .ready(transcript)])
    _ = try await rig.endpoint.perform(ImportAsset(asset: asset("bgm", print: "9999999999999999")), actor: "user")
    _ = try await rig.endpoint.perform(InsertClip(track: "v1", clip: Clip(id: "c1", asset: "a1", sourceIn: 0, sourceOut: length,
                                                                           start: 0)), actor: "user")
    _ = try await rig.endpoint.perform(InsertClip(track: "a2", clip: Clip(id: "m1", asset: "bgm", sourceIn: 0,
                                                                           sourceOut: length + second, start: 0)), actor: "user")
    return rig
}

private func call(_ rig: Rig, _ tool: String, _ args: [String: JSONValue] = [:], tools: AgentTools? = nil) async throws -> ToolResult {
    try #require(await (tools ?? rig.tools).call(tool, arguments: args, actor: agent))
}

private func text(_ r: ToolResult) -> String { r.content.first?["text"]?.stringValue ?? "" }

private func basis(_ rig: Rig) async throws -> String {
    try #require(try await call(rig, "read_transcript").structured?["basis"]?.stringValue)
}

private func delete(_ rig: Rig, _ refs: [String], basis: String, tools: AgentTools? = nil) async throws -> ToolResult {
    try await call(rig, "delete_words", ["refs": .array(refs.map { .string($0) }), "basis": .string(basis)], tools: tools)
}

private func steps(_ rig: Rig) async throws -> [DraftStep] {
    guard let id = await rig.endpoint.openDraft(of: agent) else { return [] }
    return try #require(try await rig.endpoint.draft(id)).steps
}

@Suite struct DeleteWordsToolTests {
    @Test func deleteRequestReplaysWhenAnotherCallCommitsBeforePlanning() async throws {
        let rig = try await makeRig()
        let args: [String: JSONValue] = ["refs": ["c1#1"], "basis": .string(try await basis(rig)), "request_key": "race"]
        let originals = Calls()
        let probe = ProbeEndpoint(engine: rig.endpoint, afterReplayMiss: {
            let first = try await call(rig, "delete_words", args)
            originals.add(try #require(first.structured).text)
        })
        let tools = AgentTools(endpoint: probe, media: rig.media)
        let replay = try await call(rig, "delete_words", args, tools: tools)
        expectReplay(try JSONValue.parse(try #require(originals.list.first)), try #require(replay.structured))
        #expect(try await steps(rig).count == 1)
    }

    @Test func deleteRequestCanRetryAndReplayWithoutReadingTheTranscript() async throws {
        let rig = try await makeRig()
        let args: [String: JSONValue] = ["refs": ["c1#1"], "basis": .string(try await basis(rig)), "request_key": "cut"]
        let ready = rig.media.transcripts
        rig.media.transcripts = FakeTranscripts([voicePrint: .running(progress: 0.5)])
        #expect(try await call(rig, "delete_words", args).isError)
        #expect(try rawInt(rig.dbPath, "SELECT count(*) FROM request") == 0)
        rig.media.transcripts = ready
        let first = try await raceTool(rig, "delete_words", args, actor: agent)
        #expect(first["steps"] == 1 && first["removed"] == .int(ms(520)) && first["cuts"]?.arrayValue?.count == 1)
        rig.media.transcripts = nil
        expectReplay(first, try #require(try await call(rig, "delete_words", args).structured))
        let changed = args.merging(["refs": ["c1#2"]]) { _, new in new }
        let conflict = try await call(rig, "delete_words", changed)
        #expect(conflict.isError && text(conflict).contains("请求键「cut」"))
        #expect(try await steps(rig).map(\.name) == ["ripple_delete"])
        await rig.endpoint.close()
        let reopened = try Engine.open(rig.dbPath)
        let replay = await AgentTools(endpoint: reopened).call("delete_words", arguments: args, actor: agent)
        expectReplay(first, try #require(replay?.structured))
        #expect(await reopened.liveDrafts().first?.steps.count == 1)
        #expect(await reopened.lastSeq == 4)
        await reopened.close()
    }

    /// 从后往前发 ripple_delete（全部轨道），结果给每处的起止、删掉的文字和建议标题，算「文字稿」；再读文字稿，删的词
    /// 没了、后面的前移；配乐轨跟着短了；工程不变，等提交。
    @Test func cutsGoIntoTheDraftFromBackToFront() async throws {
        let rig = try await makeRig()
        let provider = try #require(rig.media.transcripts as? FakeTranscripts)
        let b = try await basis(rig), asked = provider.lookups.count
        let r = try await delete(rig, ["c1#1", "c1#2", "c1#4"], basis: b)
        #expect(!r.isError, "\(text(r))")
        #expect(provider.lookups.count == asked + 1)  // 每个素材只问一次文字稿，不按 ref 个数问
        // 结果带删掉的文字：应用内助手把它算「文字稿」。
        #expect(Outbound.scopes(of: r, tool: "delete_words", knownPaths: []) == [.projectStructure, .transcripts])
        let out = try #require(r.structured)
        #expect(out["title"] == "删词 2 处：字1字2、字4" && out["steps"] == 2 && out["removed"] == .int(ms(1520)))
        #expect(out["cuts"] == [["start": .int(ms(400)), "end": .int(ms(1400)), "text": "字1字2"],
                                ["start": .int(ms(1880)), "end": .int(ms(2400)), "text": "字4"]])
        let starts = try await steps(rig).map { step -> Ticks? in
            #expect(step.name == "ripple_delete")
            let params = try JSONValue.parse(step.params)
            #expect(params["tracks"] == [])
            return params["start"]?.intValue
        }
        #expect(starts == [ms(1880), ms(400)])

        let after = try await call(rig, "read_transcript")
        let left = (after.structured?["clips"]?.arrayValue ?? []).flatMap { clip in
            (clip["sentences"]?.arrayValue ?? []).flatMap { $0["words"]?.arrayValue ?? [] }
        }
        #expect(left.map { "\($0.arrayValue?[1].stringValue ?? "")@\(($0.arrayValue?[2].intValue ?? -1) / ms(1))" }
                == ["字0@0", "字3@530", "字5@990"])
        let id = try #require(await rig.endpoint.openDraft(of: agent))
        let draft = try #require(try await rig.endpoint.draft(id))
        #expect(draft.document?.track("a2")?.end == ms(4000 - 1520))
        #expect(await rig.endpoint.document().track("v1")?.clips.count == 1)
    }

    /// basis 对不上（读完以后草稿变了、同一批再发一次）、草稿过期，都拒绝，草稿不动。
    @Test func aStaleBasisOrAStaleDraftChangesNothing() async throws {
        let rig = try await makeRig()
        let old = try await basis(rig)
        _ = try await call(rig, "insert_clip", insertArgs("x1", track: "v3", start: 10 * second))
        let stale = try await delete(rig, ["c1#1"], basis: old)
        #expect(stale.isError && text(stale).contains("basis 对不上") && text(stale).contains("这次什么都没删"), "\(text(stale))")
        #expect(try await steps(rig).count == 1)

        let fresh = try await basis(rig)
        #expect(try await !delete(rig, ["c1#1"], basis: fresh).isError)
        #expect(try await delete(rig, ["c1#1"], basis: fresh).isError)  // 重发同一批：草稿已经变了
        #expect(try await steps(rig).count == 2)

        // 用户在基线之后碰了草稿碰过的片段：提交时冲突，草稿过期。
        _ = try await rig.endpoint.perform(MoveClip(clip: "c1", track: "v1", start: 20 * second), actor: "user")
        #expect(try await call(rig, "propose", ["title": "删"]).structured?["status"] == "conflicts")
        let expired = try await delete(rig, ["c1#0"], basis: try await basis(rig))
        #expect(expired.isError && text(expired).contains("过期") && text(expired).contains("这次什么都没删"), "\(text(expired))")
    }

    /// tracks 只切给的轨道（配乐轨不动）；没有的轨道、要删的词不在给的轨道上都拒绝。文字稿还没转好的报出状态。
    @Test func tracksAndTranscriptStatesAreChecked() async throws {
        let rig = try await makeRig()
        func only(_ tracks: JSONValue) async throws -> ToolResult {
            try await call(rig, "delete_words", ["refs": ["c1#1"], "basis": .string(try await basis(rig)), "tracks": tracks])
        }
        let missing = try await only(["v9"]), elsewhere = try await only(["a2"])
        #expect(missing.isError && text(missing).contains("没有轨道 v9"), "\(text(missing))")
        #expect(elsewhere.isError && text(elsewhere).contains("片段 c1 在轨道 v1 上"), "\(text(elsewhere))")
        let r = try await only(["v1"])
        #expect(!r.isError && r.structured?["removed"] == .int(ms(520)), "\(text(r))")
        let id = try #require(await rig.endpoint.openDraft(of: agent))
        let draft = try #require(try await rig.endpoint.draft(id)?.document)
        #expect(draft.track("v1")?.end == ms(3000 - 520) && draft.track("a2")?.end == ms(4000))

        let pending = try await makeRig()
        pending.media.transcripts = FakeTranscripts([voicePrint: .running(progress: 0.5)])
        let early = try await delete(pending, ["c1#1"], basis: try await basis(pending))
        #expect(early.isError && text(early).contains("a1 的文字稿现在用不了") && text(early).contains("running"), "\(text(early))")
    }

    /// 刀数加草稿已有的步数超过 500 就整体拒绝，报上限和这次要几刀；不超就照做（正好 500 步）。
    @Test func tooManyCutsForOneDraftAreRejectedWhole() async throws {
        // 1002 个词，每 200 毫秒一个、长 100 毫秒；删偶数号的词，一个一刀。
        let many = speech((0..<1002).map { (200 * $0, 200 * $0 + 100) })
        let rig = try await makeRig(many, length: ms(200_400))
        let even = { (n: Int) in (0..<n).map { "c1#\(2 * $0)" } }
        let over = try await delete(rig, even(501), basis: try await basis(rig))
        #expect(over.isError && text(over).contains("这次要删 501 处") && text(over).contains("最多 500 步"), "\(text(over))")
        #expect(await rig.endpoint.openDraft(of: agent) == nil)

        _ = try await call(rig, "insert_clip", insertArgs("x1", track: "v3", start: 300 * second))
        let full = try await delete(rig, even(500), basis: try await basis(rig))
        #expect(full.isError && text(full).contains("已经 1 步") && text(full).contains("不超过 499 处"), "\(text(full))")
        #expect(try await steps(rig).count == 1)
        let fits = try await delete(rig, even(499), basis: try await basis(rig))
        #expect(!fits.isError && fits.structured?["steps"] == 500, "\(text(fits))")
    }

    /// 内核放不进去（这里是内核的草稿步数上限比工具知道的小）：一刀都不放，草稿和能重做的步都还是调用前的。
    @Test func aFailedCallLeavesTheDraftAndItsRedoAlone() async throws {
        let rig = try await makeRig(options: StoreOptions(draftMaxSteps: 2))
        _ = try await call(rig, "insert_clip", insertArgs("x1", track: "v3", start: 10 * second))
        _ = try await call(rig, "insert_clip", insertArgs("x2", track: "v3", start: 20 * second))
        _ = try await rig.endpoint.undoInDraft(actor: agent)
        let r = try await delete(rig, ["c1#1", "c1#3", "c1#5"], basis: try await basis(rig))
        #expect(r.isError && text(r).contains("这次什么都没删") && text(r).contains(DraftTools.whenFull), "\(text(r))")
        #expect(try await steps(rig).map(\.name) == ["insert_clip"])
        let redone = try #require(try await rig.endpoint.redoInDraft(actor: agent))
        #expect(redone.steps == 2 && redone.diff.contains("x2"), "\(redone.diff)")
    }

    /// 读完到交刀之间草稿或工程变了：用户改了工程；同一执行者从别的连接加了一步，或撤一步再做一步（步数没变）。
    /// 内核核对 basis 不放，拒绝；草稿是别人改成的样子。
    @Test func aDocumentThatMovesUnderTheCallIsNotCut() async throws {
        for interloper in ["user", "agent", "agent swaps"] {
            let rig = try await makeRig()
            let probe = ProbeEndpoint(engine: rig.endpoint)
            let tools = AgentTools(endpoint: probe, media: rig.media)
            let engine = rig.endpoint
            if interloper == "agent swaps" { _ = try await call(rig, "insert_clip", insertArgs("x1", track: "v3", start: 10 * second)) }
            probe.beforePerform { n in
                guard n == 1 else { return }
                let args = JSONValue.object(insertArgs("x2", track: "v3", start: 20 * second)).data
                switch interloper {
                case "user": _ = try? await engine.perform(name: "insert_clip", params: args, actor: "user")
                case "agent": _ = try? await engine.performInDraft(name: "insert_clip", params: args, actor: agent)
                default:
                    _ = try? await engine.undoInDraft(actor: agent)
                    _ = try? await engine.performInDraft(name: "insert_clip", params: args, actor: agent)
                }
            }
            let r = try await delete(rig, ["c1#1"], basis: try await basis(rig), tools: tools)
            #expect(r.isError && text(r).contains("刚变了"), "\(interloper)：\(text(r))")
            let left = try await steps(rig)
            #expect(left.map(\.name) == (interloper == "user" ? [] : ["insert_clip"]), "\(interloper)")
            #expect(interloper == "user" || left.last?.params.contains("x2") == true, "\(interloper)")
        }
    }
}
