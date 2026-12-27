# accept.py 的 S11：去口误、加字幕，经小桥走，没有助手。样片由 scripts/spoken-sample.sh 合成：中间一句口误，前后各停 900 毫秒。
# 对答案用的是合成时念的词、样片音轨里那两段停顿、解码后的画面，和把成片当新素材再转写一遍的结果。
import json
from math import ceil
import re
import time

from app_driver import SECOND, fingerprint, require, transcription_setup

FRAME = SECOND // 30
BAND = slice(72 * 160 * 3, 86 * 160 * 3)  # 缩到 160×90 的一帧里字幕占的几行：中心在画高的 88%，字号 64
SAME = 1  # 每通道平均差（0–255）不超过它算没变：有字幕层的帧走合成器，色块边上的插值略有不同，别处实测 0.73
SEEN = 4  # 字幕那几行差过它才算看得到字：有字实测 6.25 以上；有字幕层、字没画出来，光合成器那点差就到 1.2–1.8
NEAR = 0.2  # 秒：文字稿的词和真念到的时候


def letters(text):
    return re.sub(r"\W", "", text)


def spoken(c):
    """转写到完，读整份文字稿：basis；逐字（字、所在词的 ref、词的起、止）；逐句（文字、起、止）。都是时间线上的 flick。"""
    deadline = time.monotonic() + 600  # wait 到期回 running 是正常的中间态；冷盘第一次读模型要两三分钟
    while (states := [x["status"] for x in c.must("transcribe", {"wait": 120}, 150)["assets"]]) in (["queued"], ["running"]):
        require(time.monotonic() < deadline, f"600 秒还没转写完：{states}")
    require(states == ["done"], f"转写没成：{states}")
    page = c.must("read_transcript", {})
    require(not page["more"] and not page["missing"], f"文字稿没读全：{page}")
    lines = [s["words"] for clip in page["clips"] for s in clip["sentences"] if "words" in s]
    chars = [(x, w[0], w[2], w[3]) for words in lines for w in words for x in letters(w[1])]
    return page["basis"], chars, [(letters("".join(w[1] for w in words)), words[0][2], words[-1][3]) for words in lines]


def text(chars):
    return "".join(x[0] for x in chars)


def length(a, path):
    start, end, *_ = a.decoded(path)[0]
    return end - start


def s11(a):
    before, slip, after = map(letters, (a.run / "口播词.txt").read_text(encoding="utf-8").split("[[slnc 900]]"))
    (a.app.library / "transcription.json").write_text(json.dumps(transcription_setup(a.run / "transcribe")), encoding="utf-8")
    media, step = a.run / "口播样片.mov", a.run / "口播步骤"
    found = a.ff("-i", media, "-af", "silencedetect=noise=-50dB:d=0.9,ametadata=mode=print:file=-", "-f", "null", "-").decode()
    first, second = zip(*([float(x) * SECOND for x in re.findall(rf"silence_{edge}=(\S+)", found)] for edge in ("start", "end")))
    original = fingerprint(media)

    with a.session("app", EDITING_AGENT_TEST_SPOKEN_STEP=str(step)) as c:
        a.import_clip(c, media)
        tracks, seq = [a.project(c)["tracks"]], a.last_seq(c)
        basis, chars, _ = spoken(c)
        at = text(chars).find(slip)
        require(at >= 0, f"文字稿里找不到口误「{slip}」：{text(chars)}")
        wrong, rest = chars[at:at + len(slip)], chars[at + len(slip):]
        off = max(abs(x[2] - gap[1]) / SECOND for x, gap in ((wrong[0], first), (rest[0], second)))
        require(off <= NEAR, f"口误和它后面那句的起点，跟合成时的位置最多差 {off:.2f} 秒，应当在 {NEAR} 秒内")
        a.commit(c, "删口误", ("delete_words", {"refs": list(dict.fromkeys(x[1] for x in wrong)), "basis": basis}))
        tracks.append(a.project(c)["tracks"])
        plain = a.export(c, "没有字幕")
        a.commit(c, "加字幕", *(("add_text", {"track": "t1", "id": f"字幕{n}", "start": start, "end": end, "x": 500, "y": 880,
                                            "title": {"text": line, "size": 64}}) for n, (line, start, end) in enumerate(spoken(c)[2])))
        film, lines = a.export(c, "成片"), spoken(c)[2]
        step.write_text("按\n撤销 ⌘Z", encoding="utf-8")  # 顶栏的撤销按钮，名字是它图标的说明
        for what in ("撤销字幕", "撤销删词"):
            a.poke(c, what)
            require(a.project(c)["tracks"] == tracks.pop(), f"{what}之后没有回到上一步")
        journal = c.must("read_changes", {"after": seq})["changes"]
    with a.session("复听", "复听") as c:  # 另一个作品，成片当新素材
        a.import_clip(c, film)
        heard = spoken(c)[1]

    steps = [[(s["name"], s["params"]) for s in e["params"].get("steps", [])] for e in journal]
    told = [(e["command"], e["actor"].split(":")[0], [name for name, _ in x]) for e, x in zip(journal, steps)]
    require(told == [("adopt_draft", "auto", ["ripple_delete"]), ("adopt_draft", "auto", ["add_text"] * len(lines)),
                     ("undo", "user", []), ("undo", "user", [])], f"日志应当是删词、加字幕、用户撤销两次：{told}")
    require([(p["title"]["text"], p["start"], p["end"]) for _, p in steps[1]] == lines, f"日志里的字幕和文字稿不一样：{steps[1]}，{lines}")
    cut = [steps[0][0][1][edge] for edge in ("start", "end")]
    require(first[0] <= cut[0] <= first[1] and second[0] <= cut[1] <= second[1], "刀没落在口误前后的停顿里，刀、停顿依次是 "
            + "，".join(f"{x / SECOND:.2f}–{y / SECOND:.2f} 秒" for x, y in (cut, first, second)))
    removed, short = (cut[1] - cut[0]) / SECOND, float(length(a, media) - length(a, film))
    require(abs(short - removed) <= 1 / 30 + 1e-6, f"删掉 {removed:.3f} 秒，成片却短了 {short:.3f} 秒，应当只差一帧以内")
    require(fingerprint(media) == original, "原片的 SHA-256 或修改时间变了")
    for what, got in (("成片再转写", text(heard)), ("字幕连起来", "".join(line for line, _, _ in lines))):
        require(got == before + after, f"{what}是「{got}」，去掉口误应当是「{before + after}」")

    # 逐帧和没有字幕的那一份比：字幕处变了的那几帧，应当正好是文字稿那几句，也正好是成片里念到那几句的时候，而且每一帧都看得到字
    bare, titled = a.frames(plain), a.frames(film)
    require(len(bare) == len(titled), f"有字幕的成片 {len(titled)} 帧，没有的 {len(bare)} 帧")
    inside = [a.gap(x[BAND], y[BAND]) for x, y in zip(bare, titled)]
    outside = max(a.gap(x[:BAND.start] + x[BAND.stop:], y[:BAND.start] + y[BAND.stop:]) for x, y in zip(bare, titled))
    lit = [False, *(x > SAME for x in inside), False]
    edges = [n for n in range(len(lit) - 1) if lit[n] != lit[n + 1]]
    seen, want = list(zip(edges[::2], edges[1::2])), [(ceil(start / FRAME), ceil(end / FRAME)) for _, start, end in lines]
    (a.out / "量到的.json").write_text(json.dumps({"停顿": [first, second], "刀": cut, "句子": lines, "字幕帧": seen, "文字稿帧": want,
                                                  "再转写": heard, "字幕处": inside, "别处最多": outside}, ensure_ascii=False), encoding="utf-8")
    require(len(seen) == len(want) and all(abs(x - y) <= 1 for s, w in zip(seen, want) for x, y in zip(s, w)),
            f"字幕在这几帧看得到：{seen}，照文字稿应当是 {want}")
    faint = min(x for start, end in seen for x in inside[start:end])
    require(faint > SEEN, f"字幕没画出来：字幕那几行跟没加字幕时最少只差 {faint:.1f}，看得到字应当超过 {SEEN}")
    says = [heard[(k := text(heard).find(line)):k + len(line)] for line, _, _ in lines]
    late = max(abs(x * FRAME - y) / SECOND for s, w in zip(seen, says) for x, y in zip(s, (w[0][2], w[-1][3])))
    require(late <= NEAR, f"字幕和成片里念到它的时候最多差 {late:.2f} 秒，应当在 {NEAR} 秒内")
    require(outside <= SAME, f"字幕以外的画面也变了，每通道平均最多差 {outside:.1f}")
    return (f"口误起点和合成时差 {off:.2f} 秒；删掉 {removed:.2f} 秒，成片正好短这么多；成片再转写没有口误、别的字一个不少；{len(lines)} 条字幕逐帧"
            f"对上文字稿，和念到的时候最多差 {late:.2f} 秒，别处画面没变；各撤销一次能回去，原片没变，日志对得上。样片是合成的 "
            f"{float(length(a, media)):.0f} 秒，不是真人口播；5–10 分钟的真实口播没测，要真素材")
