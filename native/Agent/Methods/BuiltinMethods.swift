public enum BuiltinMethods {
    private static let wordCuts = ["read_transcript", "delete_words"]
    private static let source = MethodDefinition.Source(
        author: "剪辑 Agent", license: "剪辑 Agent 项目自有许可", origin: "剪辑 Agent", version: "1")

    public static let spoken: [MethodDefinition] = [
        skeleton("speech-flubs", "去口误和重复", "保留说对的版本，剪掉能安全落刀的口误和重说。",
                 when: "已有文字稿，要清理口播的口误、重说或多余的重复时。",
                 tools: wordCuts, checklist: ["正确版本完整，留用的话没有断字", "重听刀口并检查画面、配乐是否同步"]) {
            """
            1. 先用 `read_transcript` 按口播范围读草稿，沿 `next` 翻页，记下 `basis`。找出说错后重说、意思重复的部分，保留表意完整的一遍。
            2. 从 `cut_before=true` 的词起删，到下一个能落刀的词之前，或到片段尾。用可靠的 `ref` 和原样的 `basis` 调 `delete_words`。扩刀若会剪到该保留的话，就留着；如果草稿或工程变了，重读再选。
            3. 告诉用户哪些口误还在及原因。缺文字稿时请先转写；无安全刀口、词时点不可靠或邻近有未识别说话时，不猜时间。默认各轨一起前移，配乐也可能在刀口被剪开。
            """
        },
        skeleton("speech-highlights", "压成精华版", "按目标时长保留结论、关键例子和必要过渡。",
                 when: "已有口播文字稿，用户希望取短版并指定重点或时长时。",
                 tools: wordCuts, checklist: ["结论和必要上下文都还在", "听一遍衔接，核对时长并列出未能剪掉的段落"]) {
            """
            1. 先用 `read_transcript` 分页读指定口播，拿到词的 `ref` 与当前 `basis`。请用户明确必留内容和目标时长；优先去掉离题支线、重复例子和赘述。
            2. 候选段从 `cut_before=true` 的词开始，止于下一个可落刀的词之前或片段尾。排除不可靠的词和会破坏上下文的段，用可靠 `ref` 和原 `basis` 调 `delete_words`。需要分批时，草稿每次变动后重读，再重新估算时长。
            3. 根据工具回报的切除区间估算缩短了多少。缺稿请先转写；安全删法达不到目标就说明差多少、哪里保留了。默认各轨一起切，配乐和衔接由用户试听确认。
            """
        },
        skeleton("speech-captions", "加字幕并纠错", "把核对过的口播文字放到对应的时间段。",
                 when: "有文字稿及口播时间，要给成片补上可读的屏上文字时。",
                 tools: ["read_transcript", "add_text"], checklist: ["专名、数字和口播含义准确", "文字出入点贴合语音且不挡画面"]) {
            """
            1. 用 `read_transcript` 读所需片段，以短句分行。对照用户提供的专名或数字修正显示文字；听不准的词、起止不可靠的句子先请用户确认。
            2. 用 `add_text` 把每句加到文字轨，给每条唯一 id，用已确认的时间和尽量一致的位置、字号。避开已有文字与重叠区间，先交一小段检查可读性。
            3. 当前只有普通文字叠加。没有字幕样式、独立字幕文件和自动对齐，也不能改原文字稿或声音。已有字幕替换与缺稿的部分请用户先处理。
            """
        },
        skeleton("speech-pauses", "去长停顿", "缩短夹有可舍弃口头语的长停顿，给句子留呼吸。",
                 when: "口播停顿拖长，尤其是在嗯、啊之后又停住时。",
                 tools: wordCuts, checklist: ["留下自然的换气和句间节奏", "停顿两侧的留用语音未断，伴奏仍顺"]) {
            """
            1. 先用 `read_transcript` 读口播范围，按相邻词时间差找候选，请用户确认过长的阈值。词间空隙只用于找候选，里面可能有转写没识别的声音。
            2. 若停顿前后夹着可舍弃的口头语，选从 `cut_before=true` 开始、到下一可落刀词之前或片段尾的连续词，用可靠的 `ref` 和原 `basis` 调 `delete_words`。确认保留语意，重读变动后的草稿再判断余下的停顿。
            3. 纯停顿没有词的 `ref`，这里无法单独剪或在静音中指定精确落点。缺稿、无安全刀口或工具拒绝的段都要说明；配乐也可能随各轨一起剪短。
            """
        },
        skeleton("speech-hook", "开头三秒钩子", "把口播里最明确的看点做成开头短标题。",
                 when: "开头需要在前三秒让观众知道这条口播能回答什么时。",
                 tools: ["read_project", "add_text"], checklist: ["开头三秒内看得完整，能在正文找到对应内容", "标题没有遮挡关键画面"]) {
            """
            1. 按用户给的结论或亮点，写一句具体、如实的钩子。没有可用依据时，先请用户给一句重点。
            2. 用 `read_project` 看开头画面片段和现有文字时段，取与片头相符的起止，最晚在第三秒结束，也别超过成片时长。
            3. 用 `add_text` 叠一条短标题，时长不足以读完就缩短文字。这里只加开场文字，原声和镜头顺序照旧；位置和遮挡请用户预览确认。
            """
        },
        skeleton("speech-section-titles", "分段加小标题", "给话题转换处加易于扫读的短标题。",
                 when: "口播有几个清楚的话题，观众需要知道进到哪一节时。",
                 tools: ["read_transcript", "read_project", "add_text"],
                 checklist: ["每个标题贴合随后一段", "标题停留够读，且没有互相重叠"]) {
            """
            1. 用 `read_transcript` 找话题切换处，或按用户提供的章节和时间定位。每节写一条概括本节内容的短标题。缺稿且没有章节时间就先问用户。
            2. 用 `read_project` 核对有关片段和现有文字位置，在段落开头用 `add_text` 加字，给标题留出读完的时间，但别跨入下一节。
            3. 小标题是画面上的文字。当前无法生成播放器章节、交互目录或专门的字幕样式，标题位置需实际预览。
            """
        },
        skeleton("speech-volume", "统一音量", "按试听反馈调整需要处理的口播片段增益。",
                 when: "已试听并知道哪些口播片段偏响或偏轻时。",
                 tools: ["read_project", "set_volume"], checklist: ["重听相邻两段，切换处没有明显音量跳变", "没有削波，配乐和非目标片段未改"]) {
            """
            1. 用 `read_project` 查用户点名的片段和现有音量。按试听反馈或明确给出的增益调整方向，先选少量片段。没有反馈就先问用户哪些段要改。
            2. 用 `set_volume` 调整这些片段的静态音量，1000 是原样。请用户试听后再决定是否微调。没有声音、已有音量关键帧的片段跳过并说明。
            3. 这里只能给片段设增益，无法测 LUFS 或峰值，无法自动匹配响度、做压缩限幅或配乐闪避。相同增益也可能听起来不同。
            """
        },
        skeleton("speech-vertical", "横版改竖版", "设置竖版画布，再按用户指定的构图调整片段。",
                 when: "要把横版口播转成竖屏，且用户已说明画幅或主体位置时。",
                 tools: ["read_project", "set_canvas", "set_transform"], checklist: ["画布比例正确", "预览检查头部、手势和标题是否仍在画内"]) {
            """
            1. 用 `read_project` 看已有画布、片段和关键帧。确认目标尺寸、主体位置和是否保留边缘内容。
            2. 用 `set_canvas` 改画布，例如 1080 × 1920，默认沿用帧长。需要位移或缩放时，在用户点名的片段上用 `set_transform` 调整对应静态项。
            3. 让用户在预览中检查裁切和留白。这套做法没有自动识别主体、跟随人物或补画面；相应项已有关键帧的片段需手工检查调整。
            """
        },
        skeleton("speech-head-tail", "加片头片尾", "用短文字卡补上片名、署名或结尾提示。",
                 when: "正片已经排好，需要在开头或结尾放简短信息时。",
                 tools: ["read_project", "add_text"], checklist: ["片名、署名和提示文案正确", "文字停留够读，未盖住需要保留的信息"]) {
            """
            1. 确认用户要的片头片尾文字、出现位置和停留时长，用 `read_project` 查段落边界、现有文字和画布。
            2. 用 `add_text` 在正片开头、结尾的确认区间叠字。若要求独立文字卡，只用用户已在时间线上预留的区间；没有留位时，请用户先留出空档。
            3. 这里支持文字卡。动画、音乐、现成片头片尾媒体的导入和插接需要另做，正片时间线也不会为片头自动后移。
            """
        },
        skeleton("speech-outline", "按提纲重排", "按确认过的章节顺序移动现有整段口播。",
                 when: "口播已分成片段，且用户有明确的章节提纲和对应关系时。",
                 tools: ["read_project", "move_clip"], checklist: ["成片次序与提纲一致且每段只出现一遍", "段落无意外空隙，字幕、画面和声音对应"]) {
            """
            1. 用 `read_project` 分页读涉及的轨道与片段。按用户提供的段落对应关系对照提纲，把要一起移动的画面、声音和文字列在一起，先确认目标顺序。
            2. 计算每段的目标起点，保留同段片段之间的时间差。用 `move_clip` 移动到已有轨道的空区间；占着目标时，先把挡住的待移片段暂放到该轨末尾空处，再依次归位。
            3. 重读草稿检查每个片段都已归位再提交。如果剪切边界不成整段，或会撞到其它内容，先说明问题。这套做法不会自动拆句、成组移动或移走未点名的片段。
            """
        },
    ]

    private static func skeleton(_ id: String, _ name: String, _ summary: String, when: String,
                                 tools: [String], checklist: [String], steps: () -> String) -> MethodDefinition {
        let summary = "骨架 · " + summary
        let checks = checklist.map { "- [ ] " + $0 }.joined(separator: "\n")
        let body = """
            ---
            name: \(id)
            description: \(summary)
            ---
            这是一份剪辑骨架，可以作为起点，用户可以改。

            ## 什么时候用

            \(when)

            ## 步骤和限制

            \(steps())

            有完成的改动才用 `propose` 提交；删词时沿用 `delete_words` 回传的标题。用 `await_review` 等审阅结果，按实际状态报告。未采用就告诉用户为什么停在这里。

            ## 验收清单

            \(checks)
            """
        let scopes: [DataScope] = tools.contains("read_transcript") ? [.projectStructure, .transcripts] : [.projectStructure]
        return MethodDefinition(id: id, name: name, summary: summary, whenToUse: when, skillMarkdown: body,
            tools: tools + ["propose", "await_review"], scopes: scopes, checklist: checklist, source: source)
    }
}
