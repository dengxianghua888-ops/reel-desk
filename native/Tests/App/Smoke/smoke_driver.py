# 由 smoke-agent.sh 调用。应用生命周期、日志等待、小桥和截图在 app_driver.py（和 Accept/accept.py 共用）。
from contextlib import closing, contextmanager
from datetime import datetime, timedelta, timezone
from fractions import Fraction
from urllib.parse import unquote
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import sqlite3
import subprocess
import sys
import threading
import time

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))  # python3 -I 不带脚本所在目录
from app_driver import NO_WORK, SECOND, App, Client, Fail, clips_of, fingerprint, require

exe, bridge, run_arg, media, ffmpeg, evidence_arg, folder, mode, unattended = sys.argv[1:]
run = Path(run_arg)
evidence = Path(evidence_arg) if evidence_arg else None
shots = evidence or run / "shots"
app = App(exe, bridge, run, ffmpeg, evidence or run, shots, strict=bool(evidence))
library, sock = app.library, app.sock
app_log, until, screenshot = app.log, app.until, app.screenshot
out = str((evidence or run / "out") / "成片.mp4")
ui_out = str(run / "out/界面导出.mp4")
network_errors = app.errors
CUT = 3 * SECOND
TRIM = SECOND // 2
FCPXML_WORK = "S17 FCPXML 冒烟"
EDITS = ("import_asset", "insert_clip", "split_clip", "delete_clip", "trim_clip", "ripple_delete")
SPOKEN = "transcribe read_transcript delete_words propose".split()
METHOD = dict(formatVersion=1, id="smoke-spoken", name="口播方法包冒烟", summary="删除一处口误", whenToUse="口播初剪",
              skillMarkdown="# 口播方法包冒烟\n\n转写、定位并删除一处口误，然后提交建议。\n", tools=SPOKEN,
              scopes=["project_structure", "transcripts"], parameters=[], checklist=["建议待审"],
              source=dict(author="", license="", origin="", version="1.0"))


def import_when_open(c):
    """应用拉起后才打开作品：没打开时回「先打开一个作品」，等一会儿再试。"""
    deadline = time.monotonic() + 60
    while True:
        err, data, text = c.tool("import_media", {"path": media}, 120)
        if not err:
            return data
        if NO_WORK not in text or time.monotonic() > deadline:
            raise Fail("import_media 失败：" + text)
        time.sleep(0.5)


def adoption(entries):
    """日志里的采用：执行者是自动采用（auto:agent:…），author 是 Agent，各步就是这几条命令。"""
    adopts = [e for e in entries if e["command"] == "adopt_draft"]
    if len(adopts) != 1:
        raise Fail("日志里应有一条 adopt_draft：%s" % entries)
    a = adopts[0]
    author = a["params"].get("author", "")
    if not a["actor"].startswith("auto:agent:") or not author.startswith("agent:"):
        raise Fail("采用的执行者或 author 不对：%s" % a)
    steps = [x.get("name") for x in a["params"].get("steps", [])]
    if steps != list(EDITS):
        raise Fail("采用的各步不对：%s" % steps)
    direct = [e for e in entries if e["command"] in EDITS]
    if direct:
        raise Fail("Agent 的命令绕过草稿直接进了日志：%s" % direct)
    return a["actor"], author


def edit(c):
    clip = import_when_open(c)["clipIds"][0]
    clips = clips_of(c.must("read_project", {}))
    if [x["id"] for x in clips] != [clip]:
        raise Fail("导入后草稿的时间线不对：%s" % clips)
    first = clips[0]
    if first["end"] - first["start"] <= CUT:
        raise Fail("测试素材不到 3 秒")
    c.must("split_clip", {"clip": clip, "at": first["start"] + CUT,
                          "newID": "smoke-right"})
    c.must("delete_clip", {"clip": "smoke-right", "ripple": False})
    p = c.must("read_project", {})
    if p["clipCount"] != 1 or p["duration"] != first["start"] + CUT:
        raise Fail("切完草稿的时间线不对：%s" % clips_of(p))
    c.must("trim_clip", {"clip": clip, "edge": "in", "by": TRIM, "ripple": False})
    trimmed = clips_of(c.must("read_project", {}))
    if len(trimmed) != 1 or (trimmed[0]["id"], trimmed[0]["start"], trimmed[0]["in"], trimmed[0]["end"]) != (
            clip, TRIM, first["in"] + TRIM, CUT):
        raise Fail("裁切后片段前应留半秒空档：%s" % trimmed)
    c.must("ripple_delete", {"start": 0, "end": TRIM, "tracks": [], "newID": "smoke-gap"})
    draft = c.must("read_project", {})
    expected_clip = dict(trimmed[0], start=0, end=CUT - TRIM)
    if draft["clipCount"] != 1 or draft["duration"] != CUT - TRIM or clips_of(draft) != [expected_clip]:
        raise Fail("波纹删除空档后片段应回到 0 秒：%s" % clips_of(draft))
    before = c.must("read_project", {"source": "project"})
    if before["clipCount"] != 0:
        raise Fail("提交前工程就变了：%s" % clips_of(before))
    r = c.must("propose", {"title": "冒烟：分割、删除、裁切、波纹删除"})
    if r["status"] != "adopted":
        raise Fail("提交后没自动采用（自动采用没开？）：%s" % r)
    p = c.must("read_project", {"source": "project"})
    if p["clipCount"] != 1 or p["duration"] != CUT - TRIM or clips_of(p) != [expected_clip]:
        raise Fail("采用后工程的时间线不对：%s" % clips_of(p))
    t0 = time.monotonic()
    c.must("export_video", {"path": out}, 600)
    took = time.monotonic() - t0
    actor, author = adoption(c.must("read_journal", {"limit": 20})["entries"])
    return p["duration"] / SECOND, took, actor, author


def video_length(path, *, audio=False, source=False):
    """ffmpeg 逐帧解一遍（解得开才算能打开），按帧时间戳算视频时长和帧长。"""
    cmd = [ffmpeg, "-nostdin", "-v", "error"]
    cmd += (["-xerror"] if audio else []) + ["-i", path, "-map", "0:v:0"]
    if audio:
        cmd += ["-map", "0:a:0", "-fps_mode", "passthrough"]
    if source:
        cmd += ["-c:a", "copy"]
    cmd += ["-f", "framemd5", "-"]
    r = subprocess.run(cmd, capture_output=True, timeout=120 if audio else 300)
    err = r.stderr.decode("utf-8", "replace").strip()
    if r.returncode != 0 or err:
        raise Fail("ffmpeg 解不开成片：" + err[-500:])
    data = r.stdout.decode()
    if source:
        require(re.search(r"^#codec_id 1: pcm_", data, re.MULTILINE), "样片没有 PCM 音轨")
    base = re.search(r"^#tb 0: (\S+)", data, re.MULTILINE)
    frames = sorted((int(pts), int(length)) for _, _, pts, length, *_ in
                    (line.split(",") for line in data.splitlines() if line.startswith("0,")))
    require(base and frames, f"没有可计时的视频帧：{path}")
    tb = Fraction(base[1])
    if audio:
        require(frames[-1][1] > 0, f"末帧没有时长：{path}")
        step = frames[0][1]
    else:
        steps = sorted(b[0] - a[0] for a, b in zip(frames, frames[1:]))
        step = steps[len(steps) // 2] if steps else frames[0][1]
    end = frames[-1][0] + (frames[-1][1] or step)
    return (end - frames[0][0]) * tb, step * tb, len(frames)


SHOWN = re.compile(r"预览出画 (\d+) 窗口 (\d+) 区域 (\d+),(\d+),(\d+),(\d+)")


def wait_preview(count, timeout=30):
    """等应用报第 count 次「预览出画」，返回窗口号和预览区（像素）。"""
    def ready():
        hits = SHOWN.findall(app_log())
        return hits[-1] if len(hits) >= count else None
    n = list(map(int, until(ready, f"第 {count} 次预览出画", timeout)))
    time.sleep(0.8)  # 出画后图层还要一两帧才上屏
    return n[1], n[2:]


def shot(window, rect, name):
    """截图并裁出预览区，返回 RGB 字节。"""
    path = screenshot(window, name)
    x, y, w, h = rect
    cmd = [ffmpeg, "-nostdin", "-v", "error", "-i", path, "-vf",
           "crop=%d:%d:%d:%d" % (w, h, x, y), "-f", "rawvideo",
           "-pix_fmt", "rgb24", "-"]
    r = subprocess.run(cmd, capture_output=True, timeout=60)
    if r.returncode != 0 or len(r.stdout) != w * h * 3:
        raise Fail("裁不出预览区 %s：%s" % (rect, r.stderr[-300:]))
    return r.stdout


def changed(a, b, w, h, box=(0, 0, 0, 0)):
    """隔一行一列取样，数颜色差得多（某一通道差过 80）的像素，分框里（x0, y0, x1, y1）、框外两个数。"""
    inside = outside = 0
    for y in range(0, h, 2):
        row = y * w * 3
        for x in range(0, w, 2):
            i = row + x * 3
            if max(abs(a[i] - b[i]), abs(a[i + 1] - b[i + 1]),
                   abs(a[i + 2] - b[i + 2])) > 80:
                if box[0] <= x < box[2] and box[1] <= y < box[3]:
                    inside += 1
                else:
                    outside += 1
    return inside, outside


def title_on_preview(c):
    """预览上有字：加标题前后各截预览区。标题摆在画面正中（画面在预览区里等比居中），中间那块变了的像素
    够多、远多于不动时的噪声，别处几乎不变。"""
    window, rect = wait_preview(1)
    w, h = rect[2], rect[3]
    before = shot(window, rect, "无标题")
    again = shot(window, rect, "无标题-再截")
    noise = sum(changed(before, again, w, h))
    title = {"text": "冒烟标题", "x": 500, "y": 500, "size": 160}
    c.must("add_text", {"track": "t1", "id": "smoke-title", "start": 0,
                        "end": CUT, "title": title})
    r = c.must("propose", {"title": "冒烟：加一条标题"})
    if r["status"] != "adopted":
        raise Fail("标题没自动采用：%s" % r)
    window, rect = wait_preview(2)
    if rect[2:] != [w, h]:
        raise Fail("两次出画的预览区大小不一样：%s → %s" % ([w, h], rect[2:]))
    after = shot(window, rect, "有标题")
    box = (w // 4, h * 3 // 10, w * 3 // 4, h * 7 // 10)
    inside, outside = changed(before, after, w, h, box)
    if inside < 300 or inside < 10 * noise:
        raise Fail("预览中间看不出标题：变了 %d 个取样像素（噪声 %d）"
                   % (inside, noise))
    if outside > max(50, inside // 10):
        raise Fail("预览中间以外也变了 %d 个取样像素（中间 %d），不像只多了标题"
                   % (outside, inside))
    return inside, noise


UI_DONE = re.compile(r"界面剪拖(完成|失败) ?(.*)")
UI_TEXT = "界面改的字"


def ui_cut_and_drag(c):
    """SIGUSR2 让应用走界面，核对十一条 user 命令及工程结果。"""
    before = c.must("read_journal", {"limit": 1})["latestSeq"]
    app.send_signal(signal.SIGUSR2)
    kind, detail = until(lambda: UI_DONE.findall(app_log()), "界面剪拖完成")[-1]
    if kind == "失败":
        raise Fail("界面剪拖没做成：" + detail)
    cut, moved, title = detail.split()
    ids.update(title=title, moved=moved)
    changes = c.must("read_changes", {"after": before})["changes"]
    got = [(x["command"], x["actor"]) for x in changes]
    want = [("insert_clip", "user"), ("split_clip", "user"), ("move_clip", "user"), ("edit_text", "user"),
            ("set_transform", "user"), ("set_transform", "user"), ("set_mask", "user"), ("set_blur", "user"),
            ("set_keyframe", "user"), ("trim_clip", "user"), ("ripple_delete", "user")]
    if got != want:
        raise Fail("界面剪拖的日志顺序不对：实际 %s，应为 %s" % (got, want))
    insert, split, move, text, place, fade, mask, blur, key, trim, ripple = (x["params"] for x in changes)
    if insert["clip"]["id"] != cut:
        raise Fail("剪的不是刚接上的片段：接上 %s，剪 %s" % (insert["clip"]["id"], cut))
    if text != {"clip": title, "text": UI_TEXT}:
        raise Fail("改字的参数不对：%s" % text)
    if split["clip"] != cut or move["clip"] != moved or moved != split["newID"]:
        raise Fail("剪的、拖的片段对不上：应用报 %s %s，日志 %s %s" % (cut, moved, split, move))
    clips = {x["id"]: x for x in clips_of(c.must("read_project", {"source": "project"}))}
    if trim["clip"] != moved or trim["edge"] != "in" or trim["by"] <= 0 or trim["ripple"]:
        raise Fail("应拖右半段的入点把手剪短片段：%s" % trim)
    left_start = insert["clip"]["start"]
    if (ripple["start"], ripple["end"], ripple["tracks"]) != (left_start, split["at"], [insert["track"]]) or cut in clips:
        raise Fail("应在原轨波纹删除剪出的左半段：%s，工程 %s" % (ripple, list(clips)))
    half = clips.get(moved, {})
    deleted = split["at"] - left_start
    if half.get("start") != move["start"] + trim["by"] - deleted or move["start"] <= split["at"]:
        raise Fail("右半段拖开、裁切再前移后的位置不对：%s，日志 %s %s %s" % (half, move, trim, ripple))
    if half.get("in") != insert["clip"]["in"] + deleted + trim["by"] or half.get("out") != insert["clip"]["out"]:
        raise Fail("右半段裁完的入出点不对：%s，日志 %s" % (half, trim))
    if clips.get(title, {}).get("text") != UI_TEXT:
        raise Fail("改完字工程里的标题不对：%s" % clips.get(title))
    if place != {"clip": title, "x": 250}:
        raise Fail("属性栏填 X 25 应发 set_transform x=250：%s" % place)
    if fade != {"clip": moved, "opacity": 500}:
        raise Fail("拖不透明度滑块应对拖开的右半段发一条 set_transform opacity=500：%s" % fade)
    shape = {"shape": "ellipse", "x": 500, "y": 500, "w": 500, "h": 500}
    oval = dict(shape, clip=moved)
    if {k: mask.get(k) for k in oval} != oval or mask.get("inverted", False):
        raise Fail("蒙版选椭圆应对右半段发 set_mask：正中、半宽半高的椭圆：%s" % mask)
    if blur != {"clip": moved, "amount": 20}:
        raise Fail("模糊强度填 20 应对右半段发 set_blur amount=20、整个画面：%s" % blur)
    if ({k: key.get(k) for k in ("clip", "property", "v", "curve")}
            != {"clip": moved, "property": "opacity", "v": 500, "curve": "linear"}
            or not half.get("in", 0) <= key.get("t", -1) < half.get("out", 0)):
        raise Fail("点 ◆ 应对右半段的不透明度在它入出点之间打一个 50%、linear 的关键帧：%s，片段 %s" % (key, half))
    # 工程里的值（read_project 是内核的规范编码）
    placed, shown, kept = clips[title].get("transform", {}), half.get("transform", {}), half.get("mask") or {}
    if placed.get("x") != 250 or shown.get("opacity") != 500:
        raise Fail("工程里标题 X 应是 250、右半段不透明度 500：%s，%s" % (placed, shown))
    if {k: kept.get(k) for k in shape} != shape or kept.get("inverted") or half.get("blur") != {"amount": 20}:
        raise Fail("工程里右半段应有正中半宽半高的椭圆蒙版、整个画面强度 20 的模糊：%s，%s" % (kept, half.get("blur")))
    if half.get("keys") != {"opacity": [{"t": key["t"], "v": 500, "curve": "linear"}]}:
        raise Fail("工程里右半段应只有不透明度一个关键帧（%s）：%s" % (key["t"], half.get("keys")))
    return split["at"] / SECOND, (move["start"] - split["at"]) / SECOND


UI_EXPORT = re.compile(r"界面导出(完成|拒绝|失败) ?(.*)")
UI_REVIEW = re.compile(r"界面审阅(等建议|条出来|完成|失败) ?(.*)")
REVIEW_TEXT = "审阅采用的字"
# 界面剪拖报的片段 id（审阅那一步要用）
ids = {}


def wait_ui_export(n, timeout):
    """等应用报第 n 行「界面导出…」，返回 (结果, 说明)。"""
    def check():
        hits = UI_EXPORT.findall(app_log())
        if any(k == "失败" for k, _ in hits):
            raise Fail("界面导出没做成：" + [d for k, d in hits if k == "失败"][0])
        if len(hits) >= n:
            return hits[n - 1]
    return until(check, f"界面导出的第 {n} 步", timeout)


def ui_export(c):
    """测试钩子用编辑页的导出导到 ui_out（不弹面板）；再导到同一个文件，应当被导出拒绝、文件一点不动。
    返回工程现在的时长（秒），成片的时长留到最后用 ffmpeg 核对。"""
    t0 = time.monotonic()
    wait_ui_export(1, 600)
    took = time.monotonic() - t0
    if not os.path.isfile(ui_out):
        raise Fail("界面导出报完成，文件却不在：" + ui_out)
    st = os.stat(ui_out)
    kind, why = wait_ui_export(2, 60)
    if kind != "拒绝" or "已存在" not in why:
        raise Fail("再导到同一个文件应当被拒绝（已存在）：%s %s" % (kind, why))
    st2 = os.stat(ui_out)
    if (st2.st_size, st2.st_mtime_ns, st2.st_ino) != (st.st_size, st.st_mtime_ns, st.st_ino):
        raise Fail("被拒绝的那次导出动了原文件")
    return c.must("read_project", {"source": "project"})["duration"] / SECOND, took


def wait_ui_review(kind, timeout):
    """等应用报「界面审阅<kind>」，返回后面的说明；报了失败就停。"""
    def check():
        for k, d in UI_REVIEW.findall(app_log()):
            if k == "失败":
                raise Fail("界面审阅没做成：" + d)
            if k == kind:
                return (d,)
    return until(check, f"界面审阅{kind}", timeout)[0]


def ui_review(c):
    """应用关掉自动采用后提两份建议，应用在审阅条上采用第一份、丢掉第二份；核对日志、草稿和工程。"""
    wait_ui_review("等建议", 60)
    before = c.must("read_journal", {"limit": 1})["latestSeq"]
    c.must("edit_text", {"clip": ids["title"], "text": REVIEW_TEXT})
    keep = c.must("propose", {"title": "冒烟：审阅条上采用"})
    c.must("set_transform", {"clip": ids["moved"], "x": 300})
    drop = c.must("propose", {"title": "冒烟：审阅条上丢掉"})
    if keep["status"] != "pending" or drop["status"] != "pending":
        raise Fail("关了自动采用，提交后应当待审：%s %s" % (keep, drop))
    shown = wait_ui_review("条出来", 60).split()
    if shown != [str(keep["draft"]), "修改文字"]:
        raise Fail("审阅条上先出来的应是第一份、改了什么的第一行是「修改文字」：%s" % shown)
    done = wait_ui_review("完成", 60).split()
    if done != [str(keep["draft"]), str(drop["draft"]), "user"]:
        raise Fail("审阅条应当采用 %s、丢掉 %s（user）：%s" % (keep["draft"], drop["draft"], done))
    changes = c.must("read_changes", {"after": before})["changes"]
    got = [(x["command"], x["actor"]) for x in changes]
    if got != [("adopt_draft", "user"), ("set_auto_adopt", "user")]:
        raise Fail("审阅后日志应只多 user 的 adopt_draft、再开回自动采用各一条：%s" % got)
    kept = c.must("read_draft", {"draft": keep["draft"]})
    dropped = c.must("read_draft", {"draft": drop["draft"]})
    if kept["status"] != "adopted" or kept.get("adoptedSeq") != changes[0]["seq"] or dropped["status"] != "discarded":
        raise Fail("采用的、丢掉的草稿状态不对：%s，%s" % (kept, dropped))
    clips = {x["id"]: x for x in clips_of(c.must("read_project", {"source": "project"}))}
    title, moved = clips.get(ids["title"], {}), clips.get(ids["moved"], {})
    if title.get("text") != REVIEW_TEXT or moved.get("transform", {}).get("x") != 500:
        raise Fail("工程里标题应换成「%s」、右半段 X 不动：%s，%s" % (REVIEW_TEXT, title, moved.get("transform")))


def external_edit():
    c = Client(app)
    try:
        expected, took, actor, author = edit(c)
        diff, noise = title_on_preview(c)
        at, moved = ui_cut_and_drag(c)
        ui_expected, ui_took = ui_export(c)
        ui_review(c)
    finally:
        c.close()
    got, frame, count = video_length(out)
    if abs(got - expected) > frame + 1e-6:
        raise Fail("成片 %.3f 秒，应为 %.3f 秒（±1 帧 %.3f）"
                   % (got, expected, frame))
    ui_got, ui_frame, _ = video_length(ui_out)
    if abs(ui_got - ui_expected) > ui_frame + 1e-6:
        raise Fail("界面导出的成片 %.3f 秒，工程是 %.3f 秒（±1 帧 %.3f）" % (ui_got, ui_expected, ui_frame))
    return ("成片 %.3f 秒（应为 %.3f，±1 帧 %.3f），%d 帧；导出 %.1f 秒；"
          "采用 %s（author %s）；预览中间标题处变了 %d 个取样像素（噪声 %d）；"
          "界面接上素材、在 %.3f 秒处剪一刀、右半段往后拖了 %.3f 秒、属性栏改了标题的字和 X、拖了右半段的不透明度、加了蒙版和模糊、打了关键帧、拖入点裁了右半段、按 Shift–Delete 波纹删除了左半段，日志各多一条 user 的命令；"
          "界面导出 %.3f 秒（工程 %.3f 秒），用时 %.1f 秒，再导到同一个文件被拒绝、文件没动；"
          "审阅条上采用一份、丢掉一份，都是 user"
          % (got, expected, frame, count, took, actor, author, diff, noise, at, moved, ui_got, ui_expected, ui_took))


def network_watch(pid, ready, stop, workers, log_path):
    # 保留同组进程和已发现的子进程，应用退出后仍检查一次。
    seen, samples = {pid}, 0
    clock = timezone(timedelta(hours=8))
    started = datetime.now(clock).isoformat(timespec="milliseconds")
    try:
        last_sample = False
        while not last_sample:
            last_sample = stop.is_set()
            probe = subprocess.run(["/bin/ps", "-wwaxo", "pid=,ppid=,pgid=,command="],
                                   capture_output=True, text=True, check=True, timeout=10)
            require(not probe.stderr, probe.stderr)
            processes = [row.split(None, 3) for row in probe.stdout.splitlines()]
            live = seen | {int(child) for child, _, group, _ in processes if int(group) == pid}
            while descendants := {int(child) for child, parent, _, _ in processes if int(parent) in live} - live:
                live.update(descendants)
            seen.update(live)
            workers.update(int(child) for child, _, _, cmd in processes if int(child) in live and "/worker/run.py" in cmd)
            probe = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-i", "-p", ",".join(map(str, sorted(live)))],
                                   capture_output=True, text=True, timeout=10)
            samples += 1
            require(probe.returncode in (0, 1) and not probe.stderr, f"lsof 检查失败\n{probe.stderr}")
            require(not probe.stdout, f"应用或工作进程打开了 IP 套接字\n{probe.stdout}")
            ready.set()
            stop.wait(0.3)
    except (Fail, OSError, ValueError, subprocess.SubprocessError) as error:
        network_errors.append(str(error))
    finally:
        ended = datetime.now(clock).isoformat(timespec="milliseconds")
        try:
            log_path.write_text(f"{started} 至 {ended}\n"
                f"lsof -nP -a -i -p：{samples} 次，应用 PID {pid}，转写 worker PID {sorted(workers)}，全部进程 {sorted(seen)}\n"
                + ("\n".join(network_errors) if network_errors else "未观测到 IP 套接字\n"), encoding="utf-8")
        except OSError as error:
            network_errors.append(str(error))
        ready.set()


class NetworkWatch:
    def __init__(self, log_path):
        self.log_path = log_path
        self.ready, self.ended, self.workers = threading.Event(), threading.Event(), set()

    def start(self, pid):
        self.thread = threading.Thread(target=network_watch, args=(pid, self.ready, self.ended, self.workers, self.log_path))
        self.thread.start()
        require(self.ready.wait(15) and not network_errors, "lsof 未开始采样：" + "\n".join(network_errors))

    def stop(self):
        self.ended.set()
        self.thread.join()
        for transcript in library.glob("projects/*/transcripts/*.json"):
            shutil.copyfile(transcript, evidence / ("transcript-" + transcript.name))


@contextmanager
def launch(log_name, env):
    work = "S21三版冒烟" if mode == "--three-versions" else "S18风格卡冒烟" if mode == "--style-card" else "S13口播冒烟" if evidence else "冒烟"
    if mode == "--fcpxml":
        work = FCPXML_WORK
    watch = NetworkWatch(evidence / log_name.replace("app", "network", 1)) if evidence else None
    with app.launch(log_name, env, work, watch) as project:
        yield project
    if evidence:
        require(not network_errors, "\n".join(network_errors))
        if mode in ("--assistant", "--method"):
            require(watch.workers, "lsof 监视期间未观测到转写 worker")
    else:
        require(not os.path.exists(sock), f"应用退出后套接字还在：{sock}")


def external():
    require(len(os.fsencode(sock)) <= 103, f"套接字路径超过 103 字节：{sock}")
    shots.mkdir()
    env = dict(os.environ, EDITING_AGENT_TEST_AUTO_ADOPT="1", EDITING_AGENT_TEST_EXPORT=ui_out)
    for log_name in ("app.log", "app2.log"):
        with launch(log_name, env):
            require(Path(sock).is_socket(), "Agent 套接字未就绪")
            if log_name == "app2.log":
                until(lambda: "预览出画" in app_log(), "预览出画")
                continue
            signal.alarm(900)
            result = external_edit()
            signal.alarm(0)
            app.send_signal(signal.SIGUSR1)
            until(lambda: "首页已贴封面" in app_log(), "首页贴封面", 15)
            cover = next(library.rglob("cover.jpg"), None)
            require(cover, "作品目录里没有 cover.jpg")
            before = check_cover(cover)
    require(check_cover(cover) > before, "从编辑页直接退出没写新的封面帧")
    print(f"{result}；回首页和从编辑页直接退出都存了封面，首页已贴上")


def check_cover(cover):
    with cover.open("rb") as f:
        require(f.read(2) == b"\xff\xd8", f"封面不是 JPEG：{cover}")
    return cover.stat().st_mtime_ns


def act(*steps):
    """没人在场时一步步替人走，每步是（动作，参数），做法在 TestHooks+Unattended.swift；上一步走完才走下一步。"""
    for action, argument in steps:
        (run / "口播步骤").write_text(f"{action}\n{argument}", encoding="utf-8")
        done = app_log().count("口播步骤完成")
        app.send_signal(signal.SIGUSR2)
        until(lambda: "口播失败" in app_log() or app_log().count("口播步骤完成") > done, f"口播步骤 {action} {argument}", 240)
        failed = re.search(r"口播失败.*", app_log())
        require(not failed, failed and failed[0])


def confirm(instruction, *steps):
    """请人照做，等他按 Return；没人在场就走 steps 里的几步。"""
    if unattended:
        act(*steps)
        time.sleep(1)  # 界面跟上再截图
        return
    print(instruction, flush=True)
    until(lambda: select.select([sys.stdin], [], [], 0)[0], "窗口操作确认", 300)
    require(sys.stdin.readline(), "窗口操作被取消")


def import_method(match):
    package = run / "口播方法包.json"
    package.write_text(json.dumps(dict(method=METHOD, contentSHA256=hashlib.sha256(
        METHOD["skillMarkdown"].encode()).hexdigest()), ensure_ascii=False), encoding="utf-8")
    store = library / "methods.json"
    require(not store.exists(), "新作品库已有方法文件")
    confirm(f"打开方法库，导入 {package}。滚到「口播方法包冒烟」，看到「未验证」后按 Return 截图。",
            ("按", "方法库…"), ("导入方法", package))
    window = until(lambda: match(r"方法库窗口 (\d+)"), "方法库窗口")[1]
    require(json.loads(store.read_bytes())["methods"] == [dict(definition=METHOD, enabled=False, verified=False)],
            "导入的方法应未验证、未启用")
    screenshot(window, "方法库未验证")
    confirm("打开「口播方法包冒烟」正文，勾选启用并确认，然后关闭方法库，按 Return。",
            ("启用方法", METHOD["id"]), ("按", "确认启用"))
    until(lambda: json.loads(store.read_bytes())["methods"] == [dict(definition=METHOD, enabled=True, verified=False)],
          "方法启用（应仍未验证）")


def assistant_edit(project):
    started = time.monotonic()
    duration, frame, _ = video_length(media, audio=True, source=True)
    require(20 <= duration <= 30, f"样片应为 20–30 秒，实测 {float(duration)} 秒")
    before = fingerprint(Path(media))

    def match(pattern):
        log = app_log()
        require("模型请求失败" not in log and not re.search(r"工具 \w+：出错", log), log)
        return re.search(pattern, log)

    def spoken_tools():
        return ["transcribe"] * (timing["calls"] - 1) + SPOKEN

    window = until(lambda: match(r"窗口排上 (\d+)"), "主窗口", 35)[1]
    settings = library / "transcription.json"
    config = {key: str(Path(folder) / part) for key, part in
              (("python", "venv/bin/python"), ("models", "models"), ("worker", "worker"), ("ffmpeg", "ffmpeg"))}
    confirm(f"在应用菜单打开设置，选择转写环境文件夹\n  {folder}\n"
            "看到「已保存转写环境」后关设置，回这里按 Return。若界面走不通，记录现象后按 Return 启用配置回退。")
    setup = "settings" if settings.exists() else "transcription.json fallback"
    if not settings.exists():
        settings.write_text(json.dumps(config, ensure_ascii=False), encoding="utf-8")
    require(json.loads(settings.read_bytes()) == config, "转写配置未指向本次目录")
    shutil.copyfile(settings, evidence / settings.name)
    (evidence / "setup.txt").write_text(setup + "\n", encoding="utf-8")
    if unattended:
        act(("按", "助手"))
    if mode == "--method":
        import_method(match)
    confirm(f"用界面导入 {media}，双击素材接到时间线，打开「助手」。先不要发送请求，准备好后按 Return。", ("导入素材", media))
    with closing(sqlite3.connect(project.as_uri() + "?mode=ro", uri=True)) as db:
        last = db.execute("SELECT seq, name, actor FROM journal ORDER BY seq DESC LIMIT 1").fetchone()
        require(last and last[1:] == ("insert_clip", "user"), f"素材没有经界面接上时间线：{last}")
        if unattended:
            act(*[("用方法", METHOD["id"])] * (mode == "--method"), ("写", said()), ("按", "发送"),
                ("同意", "工程结构"), ("同意", "文字稿"))  # 这两样各弹一张表单，一张没弹就是没问就发
        elif mode == "--method":
            print("选择「口播方法包冒烟」，点击「用这个方法」，发送「删掉口误并提交建议」，遇权限弹窗点本轮「同意」。", flush=True)
        else:
            print("在助手栏输入「把口误删掉然后导出」，遇到权限弹窗点本轮「同意」。截图前不要点击「采用」。", flush=True)
        # wait 到期回 running 不算失败：脚本模型接着等，从首次调用算起最多 600 秒（超了它自己报错）。
        first = until(lambda: match(r"转写首次响应 (\S+) 秒 (\w+)"), "转写首次响应", 300)
        done = until(lambda: match(r"转写完成 (\S+) 秒 共调 (\d+) 次"), "转写完成", 630)
        timing = dict(firstResponseSeconds=float(first[1]), firstStatus=first[2],
                      completionSeconds=float(done[1]), calls=int(done[2]))
        (evidence / "transcription-timing.json").write_text(json.dumps(timing) + "\n", encoding="utf-8")
        until(lambda: match(r"工具 propose：成功"), "助手提交建议", 180)
        drafts = db.execute("SELECT id, title, actor FROM draft WHERE status = 'pending'").fetchall()
        require(len(drafts) == 1 and "嗯" in drafts[0][1], f"预期一份含「嗯」的待审建议：{drafts}")
        require(not Path(out).exists(), "采用之前成片已经出现")
        if mode == "--method":
            confirm("助手栏显示「方法建议已提交」后按 Return 截图，不要采用。", ("说完", "方法建议已提交"))
            screenshot(window, "助手栏提交后")
            _, title, actor = drafts[0]
            suffix = f"〔方法 {METHOD['id']}@{METHOD['source']['version']}〕"
            tools = re.findall(r"工具 (\w+)：成功", app_log())
            require(title.endswith(suffix) and actor == "agent:assistant" and tools == spoken_tools()
                    and match(r"模型回复：end_turn"), f"方法建议不符：{title}, {actor}, {tools}")
            require(db.execute("SELECT id FROM draft WHERE status = 'pending'").fetchall() == [(drafts[0][0],)],
                    "截图后方法建议应仍待审")
            return dict(title=title, actor=actor, tools=tools, setup=setup, status="pending", transcription=timing)
        confirm("审阅条出现后按 Return 截图，此时仍不要采用。")
        screenshot(window, "审阅条")
        if unattended:
            act(("按", "采用"), ("同意", "素材路径"))
        else:
            print("审阅条已截图，请点击「采用」，同意剩余的本轮权限请求。", flush=True)
        until(lambda: match(r"工具 export_video：成功"), "助手导出成功", 180)
        confirm("助手回复「口播已导出」后，在助手栏核对各步均显示成功，再按 Return 截图。")
        screenshot(window, "助手栏")
        if unattended:
            act(("说完", "口播已导出"))
        entries = db.execute("SELECT name, actor, params FROM journal WHERE seq > ?", (last[0],)).fetchall()
    tools = re.findall(r"工具 (\w+)：成功", app_log())
    require(tools == spoken_tools() + ["await_review", "export_video"],
            f"助手工具顺序不符：{tools}")
    require(len(entries) == 1 and entries[0][:2] == ("adopt_draft", "user"), f"采用后日志不符：{entries}")
    adopted = json.loads(entries[0][2])
    require(adopted["draft"] == drafts[0][0] and adopted["author"] == "agent:assistant", f"采用的建议不符：{adopted}")
    steps = adopted["steps"]
    require(len(steps) == 1 and steps[0]["name"] == "ripple_delete", f"预期只剪一刀：{steps}")
    cut = Fraction(steps[0]["params"]["end"] - steps[0]["params"]["start"], SECOND)
    actual, _, _ = video_length(out, audio=True)
    expected = duration - cut
    require(0 < cut < duration and abs(actual - expected) <= frame,
            f"成片 {float(actual):.6f} 秒，预期 {float(expected):.6f} 秒，容许一帧 {float(frame):.6f} 秒")
    require(before == fingerprint(Path(media)), "原片 SHA-256 或修改时间已变")
    return {"seconds": round(time.monotonic() - started, 2), "setup": setup, "tools": tools, "transcription": timing,
            "sourceSeconds": float(duration), "cutSeconds": float(cut), "expectedSeconds": float(expected),
            "actualSeconds": float(actual), "frameSeconds": float(frame), "sourceSHA256": before[0],
            "sourceMtimeNs": before[1], "adoption": adopted, "actor": entries[0][1], "decodeErrors": 0}


def fcpxml():
    started = time.monotonic()
    env = dict(app.isolated_environment(), EDITING_AGENT_TEST_FCPXML=media)
    target = run / "out" / (FCPXML_WORK + ".fcpxml")

    def event(pattern):
        log = app_log()
        require("FCPXML 冒烟失败" not in log, log)
        return re.search(pattern, log, re.MULTILINE)

    def capture_loss(window):
        path = screenshot(window, "FCPXML 损失清单")
        pixels = subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-i", str(path), "-vf", "scale=32:32",
                                 "-pix_fmt", "rgba", "-f", "rawvideo", "-"], capture_output=True, check=True, timeout=20).stdout
        return any(pixels[3::4]) and len(set(pixels[::4])) > 1

    with launch("app.log", env) as project:
        require(project.is_file(), "就绪信号未指向这轮的工程")
        app.send_signal(signal.SIGUSR2)
        displayed = until(lambda: event(r"^剪辑Agent：FCPXML 标题损失已显示 窗口 (\d+)$"), "标题损失显示", 65)
        until(lambda: capture_loss(int(displayed[1])), "损失清单实际出画")
        verified = subprocess.run([str(run / "verify-fcpxml"), str(target)], capture_output=True, text=True, timeout=20)
        require(verified.returncode == 0, "Foundation XMLDocument 核对失败\n" + verified.stdout + verified.stderr)
        xml = unquote(target.read_text(encoding="utf-8"))
        for private in (str(run), env["HOME"]):
            require(private not in xml, "FCPXML 含本机路径")
        shutil.copyfile(target, evidence / target.name)
        app.send_signal(signal.SIGUSR2)
        until(lambda: event(r"^剪辑Agent：FCPXML 清单已关闭$"), "损失清单关闭")
    return dict(seconds=round(time.monotonic() - started, 2), project=project.parent.name, destination="TestHooks",
                xml=verified.stdout.strip(), privatePathHits=0, titleLossShown=True)


def advance(label, step):
    app.send_signal(signal.SIGUSR2)

    def complete():
        log = app_log()
        require(f"{label}失败" not in log and "界面剪拖失败" not in log, log)
        return f"{label}步骤完成 {step}" in log

    until(complete, f"{label}步骤 {step}", 65)


def reopen(env, hook, label, shot, before):
    env[hook] = "reopen"
    with launch("app-reopen.log", env):
        window, _ = wait_preview(1)
        screenshot(window, shot)
        advance(label, 1)
    require(before == fingerprint(Path(media)), "原片 SHA-256 或修改时间已变")


def style_card():
    started = time.monotonic()
    env = app.isolated_environment()
    env.update(EDITING_AGENT_TEST_STYLE_CARD=media, EDITING_AGENT_TEST_AUTO_ADOPT="1")
    before = fingerprint(Path(media))

    with launch("app.log", env) as project:
        with closing(sqlite3.connect(project.as_uri() + "?mode=ro", uri=True)) as db:
            advance("风格卡", 1)
            baseline, name, actor = db.execute("SELECT seq, name, actor FROM journal ORDER BY seq DESC LIMIT 1").fetchone()
            require((name, actor) == ("insert_clip", "user"), "试做之前的主线应停在用户插入素材")
            draft, author, title = db.execute("SELECT id, actor, title FROM draft WHERE status = 'pending'").fetchone() or (0, "", "")
            require(author.startswith("user:style-trial:") and "全作品画布改为 1080×1920" in title, "待审建议或画布说明不符")
            require(db.execute("SELECT state FROM review_round").fetchall() == [("pending",)], "风格卡未进入人工审阅")
            advance("风格卡", 2)
            window, _ = wait_preview(4)
            screenshot(window, "审阅条上的建议")
            advance("风格卡", 3)
            rows = db.execute("SELECT name, actor, params FROM journal WHERE seq > ?", (baseline,)).fetchall()
            require(len(rows) == 1 and rows[0][:2] == ("adopt_draft", "user"), f"采用后日志不符：{rows}")
            adoption = json.loads(rows[0][2])
            require(adoption["draft"] == draft and adoption["author"] == author, "采用的草稿不符")
            require([step["name"] for step in adoption["steps"]] == ["set_canvas", "add_text", "set_volume"], "建议未包含三步")
    reopen(env, "EDITING_AGENT_TEST_STYLE_CARD", "风格卡", "重开后的竖版标题", before)
    return dict(seconds=round(time.monotonic() - started, 2), adoption=adoption, canvas=[1080, 1920],
                reopened=True, undoRestored=True, sourceSHA256=before[0], sourceMtimeNs=before[1])


def three_versions():
    started = time.monotonic()
    env = app.isolated_environment()
    env.update(EDITING_AGENT_TEST_THREE_VERSIONS=media, EDITING_AGENT_TEST_AUTO_ADOPT="1")
    before = fingerprint(Path(media))

    with launch("app.log", env) as project:
        with closing(sqlite3.connect(project.as_uri() + "?mode=ro", uri=True)) as db:
            advance("三版", 1)
            window, _ = wait_preview(1)
            screenshot(window, "三栏并排")
            round_id, baseline = db.execute("SELECT id, baseline FROM review_round WHERE state = 'pending'").fetchone()
            candidates = db.execute("SELECT draft_id FROM review_round_member WHERE round_id = ? ORDER BY position",
                                    (round_id,)).fetchall()
            require(len(candidates) == 3 and db.execute("SELECT max(seq) FROM journal").fetchone()[0] == baseline,
                    "三份草稿必须停在待选，主线不变")
            advance("三版", 2)
            advance("三版", 3)
            rows = db.execute("SELECT name, actor, params FROM journal WHERE seq > ?", (baseline,)).fetchall()
            require(len(rows) == 1 and rows[0][:2] == ("adopt_draft", "user"), f"采用日志不符：{rows}")
            adoption = json.loads(rows[0][2])
            require(adoption["draft"] == candidates[1][0], "采用的不是第二版")
            require([db.execute("SELECT status FROM draft WHERE id = ?", candidate).fetchone()[0] for candidate in candidates]
                    == ["discarded", "adopted", "discarded"], "兄弟版没有关闭")
    reopen(env, "EDITING_AGENT_TEST_THREE_VERSIONS", "三版", "重开后的第二版", before)
    return dict(seconds=round(time.monotonic() - started, 2), adoption=adoption, reopened=True,
                undoRestored=True, durations=[3.5, 3, 2.5], sourceSHA256=before[0], sourceMtimeNs=before[1])


def said():
    return "删掉口误并提交建议" if mode == "--method" else "把口误删掉然后导出"


def carry_method(env, package):
    """存成的方法带着这次的原话和用过的工具，不带本机路径；导出的包在另一个空作品库里导入能启用。"""
    text = package.read_text(encoding="utf-8")
    method = json.loads(text)["method"]
    require(said() in method["skillMarkdown"] and method["tools"] == sorted(SPOKEN) and str(run) not in text, f"存成的方法不符：{text}")
    require(dict(definition=method, enabled=False, verified=False) in json.loads((library / "methods.json").read_bytes())["methods"],
            "导出的包和方法库里存的不一样")
    app.library = run / "lib2"
    app.library.mkdir()
    with app.launch("app2.log", env, "S14另一个空作品库"):
        act(("按", "助手"), ("按", "方法库…"), ("导入方法", package), ("启用方法", method["id"]), ("按", "确认启用"),
            ("用方法", method["id"]))
    require(json.loads((app.library / "methods.json").read_bytes())["methods"] == [dict(definition=method, enabled=True, verified=False)],
            "另一个作品库里应只有这个方法，已启用、未验证")
    return method


def assistant():
    env = app.isolated_environment()
    env["EDITING_AGENT_TEST_SPOKEN_EXPORT"] = out
    if mode == "--method":
        env["EDITING_AGENT_TEST_METHOD_BODY"] = METHOD["skillMarkdown"]
    if unattended:
        env["EDITING_AGENT_TEST_SPOKEN_STEP"] = str(run / "口播步骤")
    saving = unattended and mode == "--method"
    with launch("app.log", env) as project:
        result = assistant_edit(project)
        if saving:
            act(("按", "存成方法"), ("按", "确认保存"))
            ids = lambda: [m["definition"]["id"] for m in json.loads((library / "methods.json").read_bytes())["methods"]]
            package = evidence / (until(lambda: [x for x in ids() if x != METHOD["id"]], "方法存进方法库")[0] + ".json")
            act(("导出方法", package))
    return dict(result, savedMethod=carry_method(env, package)) if saving else result


def interrupted(*_):
    raise Fail("冒烟被中断或超时")


try:
    signal.signal(signal.SIGALRM, interrupted)
    signal.signal(signal.SIGTERM, interrupted)
    (run / "out").mkdir()
    if evidence:
        result = {"--style-card": style_card, "--three-versions": three_versions, "--fcpxml": fcpxml}.get(mode, assistant)()
        (evidence / "result.json").write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    else:
        external()
except (Fail, OSError, ValueError, sqlite3.Error, subprocess.SubprocessError) as e:
    print("smoke-agent：" + str(e), file=sys.stderr)
    sys.exit(1)
