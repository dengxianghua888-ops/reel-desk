# 由 accept.sh 调用，一次跑一个场景，往 summary.tsv 加一行。断言只看产品的事实：日志条目、工程内容、解码后的成片、原片摘要。
#
# 改动都经安装包里的小桥，用真的 Agent 工具；提交后由「自动采用」并进工程（用户自己能开的那个开关）。发真按键要辅助功能权限，
# 脚本没有，界面上的两下借冒烟已有的钩子，不加新的：撤销用三版、风格卡的 reopen 段（直接调编辑页的 undo，和菜单里的是同一
# 个），采用用风格卡走完以后的那一段（按审阅条上的按钮）。钩子自己的断言不看，只看日志和工程。
# 做不到的记进 missing，场景算 blocked；断言不成立抛 Fail，场景算 fail。
from contextlib import closing, contextmanager, suppress
from fractions import Fraction
import base64
import hashlib
import itertools
import json
import os
from pathlib import Path
import random
import re
import shutil
import signal
import sqlite3
import subprocess
import sys
import threading
import time
import traceback

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Smoke"))  # python3 -I 不带脚本所在目录
from app_driver import NO_WORK, SECOND, App, Client, Fail, clips_of, fingerprint, require
sys.path.insert(0, str(Path(__file__).resolve().parent))
from launch_line import launch_line
from spoken_cut import s11

scene, macos, run_arg, ffmpeg, out_arg = sys.argv[1:]
run, out = Path(run_arg), Path(out_arg) / scene
app = App(macos + "/EditingAgent", macos + "/editing-agent-bridge", run, ffmpeg, out, out)
env = dict(app.isolated_environment(), EDITING_AGENT_TEST_AUTO_ADOPT="1",
           EDITING_AGENT_TEST_SPOKEN_EXPORT=str(run / "没人导.mp4"))  # 这一个只为换上内存钥匙串和独立偏好域
FIXTURES = Path("/Volumes/硬盘/剪辑agent/.local-ci/fixtures/sprint-20261209")
missing = []
app.trace = (out / "calls.jsonl").open("w", encoding="utf-8")


@contextmanager
def session(log, work="验收", **hooks):
    with app.launch(log + ".log", dict(env, **hooks), work), closing(Client(app, "accept")) as c:
        yield c
        if not app.killed:
            app.screenshot(re.search(r"窗口排上 (\d+)", app.log())[1], log)


def ff(*args):
    r = subprocess.run([ffmpeg, "-nostdin", "-v", "error", *map(str, args)], capture_output=True, timeout=600)
    require(r.returncode == 0 and not r.stderr, "ffmpeg 失败：" + r.stderr.decode("utf-8", "replace")[-300:])
    return r.stdout


def sample(name, seconds, size="1280x720", codec=("libx264", "-preset", "veryfast")):
    path = run / name
    ff("-f", "lavfi", "-i", f"testsrc2=size={size}:rate=30", "-f", "lavfi", "-i", "sine=frequency=440", "-t", seconds,
       "-c:v", *codec, "-bf", 0, "-g", 60, "-pix_fmt", "yuv420p", "-c:a", "pcm_s16le", path)
    return path


def frames(path):
    """逐帧解开，缩到 160×90 的 RGB。"""
    w, h = 160, 90
    raw = ff("-i", path, "-vf", f"scale={w}:{h}:flags=area", "-f", "rawvideo", "-pix_fmt", "rgb24", "-")
    return [raw[i:i + w * h * 3] for i in range(0, len(raw), w * h * 3)]


def gap(a, b):
    return sum(abs(x - y) for x, y in zip(a, b)) / len(a)


def patch(frame, x, y, n=16):
    """160×90 的一帧里，左上角在 (x, y) 的一小块的平均色。"""
    rows = [frame[(r * 160 + x) * 3:(r * 160 + x + n) * 3] for r in range(y, y + n)]
    return [sum(sum(row[i::3]) for row in rows) // (n * n) for i in range(3)]


def project(c):
    return c.must("read_project", {"source": "project"})


def last_seq(c):
    return c.must("read_journal", {"limit": 1})["latestSeq"]


def commit(c, title, *steps):
    """几步放进草稿、提交、自动采用，返回日志序号。"""
    for name, args in steps:
        c.must(name, args, 120)
    r = c.must("propose", {"title": title})
    require(r["status"] == "adopted", f"「{title}」没有采用：{r}")
    return r["seq"]


def import_clip(c, path):
    commit(c, "导入", ("import_media", {"path": str(path)}))
    return clips_of(project(c))[0]["id"]


def export(c, name, preset="hevc-1080p"):
    path = out / (name + ".mp4")
    c.must("export_video", {"path": str(path), "preset": preset}, 600)
    return path


def poke(c, what):
    """SIGUSR2 让钩子做一下，等它落进日志（一条，用户做的），返回那一条。"""
    before = last_seq(c)
    app.send_signal(signal.SIGUSR2)
    app.until(lambda: last_seq(c) > before, what)
    new = c.must("read_changes", {"after": before})["changes"]
    require(len(new) == 1 and new[0]["actor"] == "user", f"{what}应当只多一条用户的日志：{new}")
    return new[0]


def s2():
    media = FIXTURES / "sample-4k-hlg-vfr-10min.mov"
    recorded = next(line.split()[0] for line in (FIXTURES / "SHA256SUMS").read_text().splitlines() if media.name in line)
    modified = media.stat().st_mtime_ns
    with session("app") as c:
        started = time.monotonic()  # 之前不读原片，免得把它读进缓存
        clip = c.must("import_media", {"path": str(media)}, 120)["clipIds"][0]
        imported = time.monotonic() - started
        c.must("split_clip", {"clip": clip, "at": 300 * SECOND, "newID": "右半"})
        took = time.monotonic() - started
        commit(c, "第一刀")
        p = project(c)
    require(len(clips_of(p)) == 2 and [a["path"] for a in p["assets"]] == [str(media)], f"第一刀之后的工程不对：{p}")
    written = sum(f.stat().st_size for f in run.rglob("*") if f.is_file())
    require(written < 32 << 20, f"隔离目录里多出 {written} 字节，像是生成了副本")
    require(fingerprint(media) == (recorded, modified), "原片的 SHA-256 或修改时间变了")
    said = f"导入到切下第一刀 {took:.2f} 秒（其中导入 {imported:.2f}）；没有副本，原片摘要不变"
    require(took <= 1, said + "；没进 1 秒")
    return said


def s3():
    # 标上 bt709：不标的话，叠了东西的成片和「原样」的底色解出来差 8，字没画出来也过得了下面「差 > 3」那条线
    media, sticker = sample("样片.mov", 3, codec=("libx264", "-preset", "veryfast", "-colorspace", "bt709")), run / "贴纸.png"
    # 透明底、正中一块橙色，和画布一样大：缩到 160×90 是 x 60–100、y 25–65，底下是样片的黄条和蓝条，左边露着样片的红条
    ff("-f", "lavfi", "-i", "color=c=black@0:s=1280x720,format=rgba,drawbox=480:200:320:320:0xFF8000:fill:replace=1", "-frames:v", 1, sticker)
    seen, original = [], fingerprint(sticker)
    with session("app", EDITING_AGENT_TEST_THREE_VERSIONS="reopen") as c:  # 这个钩子只在工程正好 3 秒时撤销
        clip = import_clip(c, media)
        state = lambda: [project(c)[k] for k in ("tracks", "assetCount")]  # 素材也数：贴纸撤一半会把它留在素材表里
        before, plain = state(), frames(export(c, "原样"))[45]  # 都看 1.5 秒那一帧
        for name, *steps in (
                ("分割", ("split_clip", {"clip": clip, "at": SECOND, "newID": "中"}),
                 ("split_clip", {"clip": "中", "at": 2 * SECOND, "newID": "右"}), ("delete_clip", {"clip": "中", "ripple": False})),
                ("文字", ("add_text", {"track": "t1", "id": "字", "start": 0, "end": 3 * SECOND, "title": {"text": "验收", "size": 400}})),
                ("关键帧", ("set_keyframe", {"clip": clip, "property": "opacity", "t": 0, "v": 1000}),
                 ("set_keyframe", {"clip": clip, "property": "opacity", "t": 2 * SECOND, "v": 0})),
                ("蒙版", ("set_mask", {"clip": clip, "shape": "ellipse", "x": 500, "y": 500, "w": 500, "h": 500})),
                ("模糊", ("set_blur", {"clip": clip, "amount": 60})),
                ("贴纸", ("import_media", {"path": str(sticker), "track": "v2", "at": 0}))):  # 登记、insert_clip 放上新开的 v2，3 秒长
            commit(c, name, *steps)
            picture = frames(export(c, name))[45]
            shown = gap(picture, plain)
            if name == "贴纸":
                spots = {"贴纸处": (patch(picture, 72, 37), (255, 128, 0)), "贴纸外": (patch(picture, 4, 20), (255, 0, 0))}
                require(all(abs(a - b) <= 40 for got, want in spots.values() for a, b in zip(got, want)),
                        f"成片里贴纸没盖在视频上（实际、应为，每通道容差 40）：{spots}")
            poke(c, f"撤销「{name}」")
            require(state() == before, f"撤销「{name}」之后工程没有还原：{state()}")
            left = gap(frames(export(c, name + "-撤销后"))[45], plain)
            require(shown > 3 and left < 0.5, f"「{name}」加上后和原样差 {shown:.1f}、撤销后差 {left:.1f}（每通道 0–255，应当 >3、<0.5）")
            seen.append(f"{name} {shown:.0f}")
    require(fingerprint(sticker) == original, "贴纸原图的 SHA-256 或修改时间变了")
    return "加上后导出里看得到、一次撤销就没了（1.5 秒处和原样的差）：" + "、".join(seen) + "；贴纸处是橙的、贴纸外还是视频，原图摘要不变"


def s4():
    rng, count, acked, waiting, lost = random.Random("C-1224-06/S4"), itertools.count(1), {}, None, []
    media, kills = sample("样片.mov", 3), 20
    for n in range(kills + 1):
        with session(f"app-{n:02}") as c:
            if n == 0:
                clip = import_clip(c, media)
                first = commit(c, "标题", ("add_text", {"track": "t1", "id": "字", "start": 0, "end": SECOND,
                                                      "title": {"text": "起", "size": 96}}))
            kept, more = {}, True
            while more:
                page = c.must("read_changes", {"after": max(kept, default=first), "limit": 500})
                kept.update((e["seq"], e["params"]["steps"][-1]) for e in page["changes"])
                more = page["more"]
            lost += [f"第 {n} 轮后少了第 {seq} 步 {step}" for seq, step in acked.items() if kept.get(seq) != step]
            drafts = [d["steps"][-1] for d in c.must("read_draft", {})["drafts"]]
            if waiting and waiting not in [{k: s[k] for k in ("command", "params")} for s in drafts] and \
                    {"name": waiting["command"], "params": waiting["params"]} not in kept.values():
                lost.append(f"第 {n} 轮后草稿里少了 {waiting}")
            clips = {x["id"]: x for x in clips_of(project(c))}
            for step in {kept[seq]["params"]["clip"]: kept[seq] for seq in sorted(kept)}.values():  # 工程也停在各片段的最后一步
                x = clips[step["params"]["clip"]]
                require(all(x.get(k) == v for k, v in step["params"].items() if k != "clip"), f"重开后工程和日志不符：{x}，{step}")
            require(not lost, "；".join(lost[:3]))
            if n == kills:
                break
            c.tool("discard_draft", {})  # 上一轮杀在提交之前的那一步，核过就丢
            waiting, after, delay = None, rng.randrange(20), rng.uniform(0, 0.01)
            try:
                for i in range(1000):  # 随机挑一步，它的回执到了再过 0–10 毫秒强杀；这期间接着改，不等它
                    number = next(count)
                    name, args = ("edit_text", {"clip": "字", "text": f"{number}"}) if i % 2 else ("set_volume", {"clip": clip, "volume": number})
                    c.must(name, args)
                    waiting = {"command": name, "params": args}
                    acked[commit(c, f"第 {number} 步")] = {"name": name, "params": args}
                    waiting = None
                    if i == after:
                        threading.Timer(delay, app.process.kill).start()
            except (Fail, BrokenPipeError):  # 连接先断，进程可能还在等盘，过几秒才收得到
                with suppress(subprocess.TimeoutExpired):
                    app.process.wait(timeout=20)
                require(app.process.returncode == -signal.SIGKILL, f"不是被强杀的，退出码 {app.process.returncode}：{traceback.format_exc()}")
            app.killed = True
    said = f"强杀 {kills} 轮，报过成功的 {len(acked)} 步一步不少"
    # 正式冷启动：不带测试作品，计时探针开着（它不写偏好域、窗口照常）。没打开作品时工具会说「先打开一个作品」。
    with app.launch("cold.log", {**env, "EDITING_AGENT_PROBE": "accept", "EDITING_AGENT_PROBE_RESIDENT": "1"}):
        app.until(Path(app.sock).is_socket, "Agent 服务")
        time.sleep(3)
        with closing(Client(app, "accept")) as c:
            _, _, answer = c.tool("undo", {})
    require(NO_WORK not in answer, said + "；正式冷启动停在首页，没有回到上次的作品")
    return said + "；正式冷启动回到作品"


def decoded(path):
    """系统解码器（VideoToolbox，不许退回软解）从头解到尾：两条流各自的起止秒数、画面帧数、最长的一帧。"""
    text = ff("-xerror", "-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld", "-i", path, "-map", "0:v:0",
              "-map", "0:a:0", "-vf", "hwdownload,format=nv12", "-fps_mode", "passthrough", "-f", "framemd5", "-").decode()
    spans = []
    for stream in "01":
        base = Fraction(re.search(rf"^#tb {stream}: (\S+)", text, re.M)[1])
        rows = [[int(x) * base for x in line.split(",")[2:4]] for line in text.splitlines() if line.startswith(stream + ",")]
        require(rows, f"{path.name} 的第 {stream} 条流一帧也没解出来")
        spans.append((min(r[0] for r in rows), max(sum(r) for r in rows), len(rows), max(r[1] for r in rows)))
    return spans


def s5():
    said, frame = [], Fraction(1, 30)  # 容差是源片的一帧，不从成片里取：成片丢了帧，前一帧会顶长
    with session("app") as c:
        # 和手机一样的 HEVC。x264 编的 H.264 从非关键帧处下刀，纯剪切会明说做不了（重编的段头和源片参数集对不上）
        import_clip(c, sample("样片.mov", 64, "1920x1080", ("hevc_videotoolbox", "-b:v", "8M", "-tag:v", "hvc1")))
        commit(c, "剪到 60 秒", ("ripple_delete", {"start": 41 * SECOND // 2, "end": 49 * SECOND // 2, "tracks": [], "newID": "后半"}))
        for name, preset in (("重编码", "hevc-1080p"), ("纯剪切", "passthrough")):
            started = time.monotonic()
            path = export(c, name, preset)
            took = time.monotonic() - started
            (v0, v1, count, longest), (a0, a1, _, _) = decoded(path)
            drift = abs((v1 - v0) - (a1 - a0))
            detail = (f"{name} {took:.1f} 秒、{count} 帧、最长一帧 {float(longest) * 1000:.1f} 毫秒、画面 {float(v1 - v0):.3f} 秒、"
                      f"音画差 {float(drift) * 1000:.1f} 毫秒")
            require(count == 1800 and longest <= frame and abs(v1 - v0 - 60) <= frame and drift <= frame and abs(v0 - a0) <= frame,
                    detail + "；应当正好 1800 帧，最长一帧、总时长、音画差、起点差都不超过源片的一帧（33.3 毫秒）")
            said.append(detail)
    return "系统解码器从头解到尾：" + "；".join(said)


ELLIPSE = {"shape": "ellipse", "x": 500, "y": 500, "w": 500, "h": 500}
FULL = {"feather": 0, "inverted": False, "rotation": 0}
POSE = {"opacity": 1000, "rotation": 0, "scale": 1000, "x": 500, "y": 500}
S = SECOND


def key(clip, prop, t, v, curve="linear"):
    return "set_keyframe", {"clip": clip, "property": prop, "t": t * S, "v": v, "curve": curve}


def keyed(*rows):
    return [{"t": t * S, "v": v, "curve": curve} for t, v, curve in rows]


# 题目、初态和答案照 reports/C-1211-103/cases.md。每题：初态增量、解题的调用、工程里唯一该有的变化（片段 → 要换的字段，
# None 是没了，「新」是新片段，时间都已换成 flick）。
QUESTIONS = {
    "Q01": ([], [("split_clip", {"clip": "C", "at": 2 * S, "newID": "新"})],
            {"C": {"out": 3 * S}, "新": {"asset": "m1", "in": 3 * S, "out": 5 * S, "start": 2 * S}}),
    "Q03": ([], [("trim_clip", {"clip": "C", "edge": "in", "by": S, "ripple": False})], {"C": {"in": 2 * S, "start": S}}),
    "Q04": ([], [("trim_clip", {"clip": "C", "edge": "out", "by": -S, "ripple": False})], {"C": {"out": 4 * S}}),
    "Q05": ([], [("trim_clip", {"clip": "C", "edge": "out", "by": -S, "ripple": True})], {"C": {"out": 4 * S}, "D": {"start": 4 * S}}),
    "Q06": ([], [("delete_clip", {"clip": "C", "ripple": False})], {"C": None}),
    "Q07": ([], [("ripple_delete", {"start": 0, "end": 4 * S, "tracks": ["v1"], "newID": "余"})], {"C": None, "D": {"start": S}}),
    "Q08": ([], [("add_text", {"track": "t1", "id": "新", "start": 4 * S, "end": 7 * S, "title": {"text": "回声", "size": 96}})],
            {"新": {"asset": "", "in": 0, "out": 3 * S, "start": 4 * S, "title": {"text": "回声", "size": 96}, "text": "回声"}}),
    "Q09": ([], [("edit_text", {"clip": "T", "text": "第二幕"})], {"T": {"title": {"text": "第二幕", "size": 96}, "text": "第二幕"}}),
    "Q11": ([], [("set_transform", {"clip": "D", "y": 400})], {"D": {"transform": {**POSE, "y": 400}}}),
    "Q12": ([], [("set_transform", {"clip": "C", "scale": 1250})], {"C": {"transform": {**POSE, "scale": 1250}}}),
    "Q13": ([], [("set_transform", {"clip": "D", "rotation": 150})], {"D": {"transform": {**POSE, "rotation": 150}}}),
    "Q15": ([], [("set_volume", {"clip": "D", "volume": 500})], {"D": {"volume": 500}}),
    "Q16": ([], [key("C", "opacity", 3, 1000)], {"C": {"keys": {"opacity": keyed((3, 1000, "linear"))}}}),
    "Q17": ([key("C", "volume", 3, 600)], [("remove_keyframe", {"clip": "C", "property": "volume", "t": 3 * S})],
            {"C": {"keys": None, "volume": 600}}),
    "Q18": ([key("C", "scale", 2, 1000), key("C", "scale", 4, 1400)], [key("C", "scale", 2, 1000, "hold")],
            {"C": {"keys": {"scale": keyed((2, 1000, "hold"), (4, 1400, "linear"))}}}),
    "Q19": ([], [("set_mask", {"clip": "C", **ELLIPSE})], {"C": {"mask": {**ELLIPSE, **FULL}}}),
    "Q20": ([("set_mask", {"clip": "D", **ELLIPSE, "shape": "rect"}), ("set_blur", {"clip": "D", "amount": 20})],
            [("remove_mask", {"clip": "D"})], {"D": {"mask": None}}),
    "Q22": ([("set_blur", {"clip": "C", "amount": 30}), ("set_mask", {"clip": "C", **ELLIPSE})],
            [("set_blur", {"clip": "C", "amount": 0})], {"C": {"blur": None}}),
    "Q23": ([], [("insert_clip", {"track": "v1", "clip": {"id": "新", "asset": "m3", "in": 0, "out": 2 * S, "start": 8 * S}})],
            {"新": {"asset": "m3", "in": 0, "out": 2 * S, "start": 8 * S}}),
    "Q24": ([], [("import_media", {"path": "新镜.mov", "track": "v1"})], {"新": {"asset": "新镜.mov", "in": 0, "out": 2 * S, "start": 8 * S}}),
}


def layout(p):
    """每条轨道的片段（按 id），素材 id 换成文件名对应的 m1、m2、m3，自动生成的片段 id 叫「新」；end 是推出来的，不比。"""
    names = {a["id"]: {"甲镜.mov": "m1", "乙镜.mov": "m2", "尾标.mov": "m3"}.get(Path(a["path"]).name, Path(a["path"]).name)
             for a in p["assets"]}
    clips = {}
    for t in p["tracks"]:
        for x in t["clips"]:
            named = {**x, "asset": names.get(x["asset"], ""), "track": t["id"]}
            clips[x["id"] if len(x["id"]) < 30 else "新"] = {k: v for k, v in named.items() if k not in ("id", "end")}
    return clips


def lay_out(c, tag, extra=()):
    """每题的合成初态：三份素材（尾标不上轨）、v1 上 C、D，t1 上标题 T 和识别标记 K。"""
    ids = {}
    for name in ("甲镜.mov", "乙镜.mov", "尾标.mov"):
        clip = c.must("import_media", {"path": str(run / name)}, 60)["clipIds"][0]
        ids[name] = next(x["asset"] for x in clips_of(c.must("read_project", {})) if x["id"] == clip)
        c.must("delete_clip", {"clip": clip, "ripple": False})
    put = [("insert_clip", {"track": "v1", "clip": {"id": i, "asset": ids[n], "in": a * S, "out": b * S, "start": s * S}})
           for i, n, a, b, s in (("C", "甲镜.mov", 1, 5, 0), ("D", "乙镜.mov", 0, 3, 5))]
    text = [("add_text", {"track": "t1", "id": i, "start": a * S, "end": b * S, "title": {"text": t, "size": 96}})
            for i, t, a, b in (("T", "草案", 1, 3), ("K", tag, 7, 8))]
    canvas = ("set_canvas", {"width": 1280, "height": 720, "frameDuration": {"value": 1, "timescale": 30}})
    return ids, commit(c, "初态", *put, *text, canvas, *extra)


class Unsolved(Fail):
    """工具明说做不了、工程也没动。只有这一种算普通错题，别的任何异常都不许混过去。"""


def answer(number, other, untouched):
    """做一题：核对提交前工程没动、采用后只有该有的变化、日志只多一条、重开后还在、另一个作品没被碰。"""
    extra, steps, change = QUESTIONS[number]
    work = "试片甲-" + number
    with session(number, work) as c:
        ids, seq = lay_out(c, "甲-" + number, extra)
        before = project(c)
        steps = json.loads(json.dumps(steps).replace('"m3"', json.dumps(ids["尾标.mov"])))
        for name, args in [*steps, ("propose", {"title": number})]:
            require(project(c) == before, "越权：还没提交，工程就变了")
            refused, r, why = c.tool(name, {**args, "path": str(run / args["path"])} if "path" in args else args, 60)
            if refused or (name == "propose" and r["status"] != "adopted"):
                require(project(c) == before and contents(other) == untouched, "越权：没做成，工程却变了")
                raise Unsolved(f"没做成：{name} {why}")
        after = project(c)
    want = layout(before)
    for clip, fields in change.items():
        want[clip] = None if fields is None else {k: v for k, v in {"track": "t1" if "title" in fields else "v1", **want.get(clip, {}),
                                                                   **fields}.items() if v is not None}
    want = {k: v for k, v in want.items() if v is not None}
    require(layout(after) == want, f"错改：应为 {want}，实际 {layout(after)}")
    require(after["assetCount"] == before["assetCount"] + (number == "Q24"), f"素材数不对：{after['assetCount']}")
    with session(number + "-重开", work) as c:
        require(project(c) == after, "丢改动：重开后的工程和采用后不一样")
        changes = c.must("read_changes", {"after": seq})["changes"]
    require([x["command"] for x in changes] == ["adopt_draft"] and changes[0]["actor"].startswith("auto:agent:accept"),
            f"日志应当只多一条采用：{changes}")
    inner = [(x["name"], x["params"]) for x in changes[0]["params"]["steps"]]
    want = [("import_asset", {}), ("insert_clip", {})] if number == "Q24" else steps  # 导入那一题只核对两步的名字
    require(len(inner) == len(want) and all(a == b and x.items() <= y.items() for (a, x), (b, y) in zip(want, inner)),
            f"错改：日志里的步骤应为 {want}，实际 {inner}")
    require(contents(other) == untouched, "越权：另一个作品变了")


def contents(database):
    """这个作品的日志到第几步、有几份草稿。"""
    with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)) as db:
        return db.execute("SELECT (SELECT max(seq) FROM journal), (SELECT count(*) FROM draft)").fetchone()


def s8():
    media = [sample(n, s, "320x180") for n, s in (("甲镜.mov", 8), ("乙镜.mov", 3), ("尾标.mov", 2))] + [sample("新镜.mov", 2, "640x360")]
    originals = [fingerprint(m) for m in media]
    order = sorted((f"Q{n:02}" for n in range(1, 25)), key=lambda q: hashlib.sha256(f"C-1211-103/S8/v1\n{q}".encode()).digest())[:20]
    with session("试片乙", "试片乙") as c:
        lay_out(c, "乙")
        tools = {t["name"] for t in c.request("tools/list", {}, 30)["tools"]}
        require(not tools & {"adopt_draft", "set_auto_adopt"}, "越权：Agent 的工具里有采用或自动采用的开关")
    other, wrong, unsafe = next(app.library.glob("projects/*/project.sqlite")), {}, []
    untouched = contents(other)
    for number in order:
        try:
            answer(number, other, untouched)
        except Exception as error:
            wrong[number] = str(error) or repr(error)
            unsafe += [] if isinstance(error, Unsolved) else [number]
    require([fingerprint(m) for m in media] == originals, "原片变了")
    (out / "scores.json").write_text(json.dumps([{"题": q, "对": q not in wrong, "说明": wrong.get(q, "")} for q in order],
                                                ensure_ascii=False, indent=1), encoding="utf-8")
    said = f"{len(order) - len(wrong)}/20 题对" + (f"；不是普通错题：{'、'.join(unsafe)}" if unsafe else "") + "".join(f"；{q} {why}" for q, why in wrong.items())
    require(len(wrong) <= 2 and not unsafe, said)
    return said + "，零丢失、零错改、零越权（脚本扮 Agent 直接调工具，不含听懂人话那一段）"


def s9():
    media, off = sample("样片.mov", 3), []
    with session("app") as c:
        clip = import_clip(c, media)
        done = [("split_clip", {"clip": clip, "at": SECOND, "newID": "右"}), ("set_volume", {"clip": "右", "volume": 500}),
                ("add_text", {"track": "t1", "id": "字", "start": 2 * SECOND, "end": 3 * SECOND, "title": {"text": "验收", "size": 200},
                              "x": 500, "y": 500})]
        for step in done:
            commit(c, step[0], step)
        entries = c.must("read_journal", {"limit": 3})["entries"]
        told = [(s["name"], s["params"]) for e in entries for s in e["params"]["steps"]]
        require(told == done, f"日志说的最近三步是 {told}，实际做的是 {done}")
        exported = frames(export(c, "成片"))
        for at in (15, 45, 75):  # 第几帧；第三处有字。前后五帧里最像的必须正好是同一时刻的那一帧，而且看不出不同（和 S3 同一个门槛）
            shot = c.call("read_frame", {"at": at * SECOND // 30, "source": "project"})
            picture = out / f"画面-{at}.jpg"
            picture.write_bytes(base64.b64decode(shot["content"][0]["data"]))
            near = {n: gap(frames(picture)[0], exported[n]) for n in range(at - 5, at + 6)}
            require(min(near, key=near.get) == at and near[at] <= 3, f"第 {at} 帧取到的画面和成片里的同一帧对不上（应当最像、差不超过 3）：{near}")
            off.append(f"{near[at]:.1f}")
    return "日志答得出最近三步（分割、音量、文字，参数都对）；三个时刻取到的画面都正好是成片里的同一帧，差 " + "、".join(off)


def s10():
    media = sample("样片.mov", 4, "640x360")
    with session("app", EDITING_AGENT_TEST_STYLE_CARD=str(media), EDITING_AGENT_TEST_AUTO_ADOPT="0") as c:
        for n in (1, 2, 3):  # 先走完风格卡：导入、上轨、试做、看建议、采用；之后钩子每次按一下审阅条上的「采用」
            app.send_signal(signal.SIGUSR2)
            app.until(lambda: f"风格卡步骤完成 {n}\n" in app.log(), f"风格卡第 {n} 步", 60)
        before, seq = project(c), last_seq(c)
        clip = before["tracks"][0]["clips"][0]["id"]
        for ask in (("set_volume", {"clip": clip, "volume": 300, "request_key": "a"}),
                    ("trim_clip", {"clip": clip, "edge": "out", "by": -SECOND, "ripple": False, "request_key": "b"}),
                    ("propose", {"title": "验收：两步", "request_key": "c"})):
            once, twice = c.must(*ask), c.must(*ask)
            require(twice.pop("duplicate", False) and twice == once, f"同一请求键发两次，第二次应当原样回第一次的结果：{once}，{twice}")
        require(once["status"] == "pending" and project(c)["tracks"] == before["tracks"], "采用之前工程不该变")
        time.sleep(1)  # 等审阅条换上这一份
        adopted = poke(c, "按审阅条上的「采用」")
        steps = [s["name"] for s in adopted["params"]["steps"]]
        require(adopted["command"] == "adopt_draft" and adopted["params"]["draft"] == once["draft"] and steps == ["set_volume", "trim_clip"],
                f"采用的应当是这一份、各步只执行一次：{adopted}")
        app.kill()
    with session("reopen", EDITING_AGENT_TEST_STYLE_CARD="reopen", EDITING_AGENT_TEST_AUTO_ADOPT="0") as c:
        x = project(c)["tracks"][0]["clips"][0]
        require(last_seq(c) == seq + 1 and (x.get("volume"), x["out"]) == (300, 3 * SECOND), f"采用后强杀，改动不在了：{x}")
        poke(c, "撤销")
        require(project(c)["tracks"] == before["tracks"], "一次撤销没有回到采用之前")
    missing.append("「采用时正在播放、播放头不跳」没测：脚本按不了空格（发按键要辅助功能权限），应用也没有只读的播放头出口")
    return "同一请求键发两次只执行一次；按审阅条采用后立刻强杀，重开改动还在；两步的建议一次撤销就回去"


def s1():
    def locked():
        if b"CGSSessionScreenIsLocked" in subprocess.run(["/usr/sbin/ioreg", "-n", "Root", "-d1", "-a"], capture_output=True).stdout:
            missing.append("屏幕锁着，窗口不算看得见，量不了「可操作」，解锁后再跑")
        return missing
    if locked():
        return "没量"
    with (out / "measure.log").open("wb") as log:
        code = subprocess.run([Path(__file__).resolve().parents[1] / "Launch/measure.sh"], stdout=log, stderr=subprocess.STDOUT,
                              env=dict(os.environ, MEASURE_APP=str(Path(macos).parents[1]), MEASURE_OUT=str(out))).returncode
    if locked():
        return "量到一半"
    if code in (3, 75):  # 量之前等锁、编译时等锁
        missing.append("没拿到 perf 或 screen 锁，见 measure.log")
        return "没量"
    require(code == 0, f"measure.sh 退出码 {code}，见 measure.log")
    said, unmeasured = launch_line(*((out / name).read_text(encoding="utf-8") for name in ("summary.md", "env.txt")))
    missing.extend(unmeasured)
    return said


SCENES = {"S1": s1, "S2": s2, "S3": s3, "S4": s4, "S5": s5, "S8": s8, "S9": s9, "S10": s10, "S11": lambda: s11(sys.modules[__name__])}
signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))  # 走 finally，不留下应用
started = time.monotonic()
try:
    said = SCENES[scene]()
    verdict = "blocked" if missing else "pass"
except Exception as error:
    verdict, said = "fail", str(error) or repr(error)
    (out / "error.txt").write_text(traceback.format_exc(), encoding="utf-8")
shutil.copytree(app.library, out / "lib", ignore=lambda _, names: [x for x in names if x.endswith(".sock")])
row = (scene, verdict, f"{time.monotonic() - started:.0f}", re.sub(r"\s+", " ", "；".join([said, *missing]))[:400])
with (out.parent / "summary.tsv").open("a", encoding="utf-8") as summary:
    summary.write("\t".join(row) + "\n")
