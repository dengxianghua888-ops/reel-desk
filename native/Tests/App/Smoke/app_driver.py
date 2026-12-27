# 对着安装包跑的脚本共用：拉起应用、等就绪、连小桥、截图、解码核对。smoke_driver.py 和 Accept/accept.py 都用这一份。
from contextlib import closing, contextmanager, suppress
import hashlib
import json
import os
from pathlib import Path
import re
import select
import signal
import sqlite3
import subprocess
import sys
import time

SECOND = 705600000
NO_WORK = "先在剪辑 Agent 里打开一个作品"


class Fail(Exception):
    pass


def require(ok, message):
    if not ok:
        raise Fail(message)


def clips_of(project):
    return [x for t in project["tracks"] for x in t["clips"]]


def fingerprint(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as f:
        while block := f.read(1 << 22):
            digest.update(block)
    return digest.hexdigest(), Path(path).stat().st_mtime_ns


def transcription_setup(folder):
    """transcription.json 的内容：转写环境四样东西的绝对路径，和在设置里选这个文件夹写下的一样。"""
    return {key: str(Path(folder) / part) for key, part in
            (("python", "venv/bin/python"), ("models", "models"), ("worker", "worker"), ("ffmpeg", "ffmpeg"))}


class App:
    """一个临时目录、一个作品库，可以先后拉起多次。strict：截图时有告警也算失败，退出等 10 秒（证据场景）。"""

    def __init__(self, exe, bridge, run, ffmpeg, logs, shots, strict=False):
        self.exe, self.bridge, self.run, self.ffmpeg = exe, bridge, run, ffmpeg
        self.logs, self.shots, self.strict = logs, shots, strict
        self.library = run / "lib"
        self.sock = str(self.library / "agent.sock")
        self.errors = []  # 旁路监视（联网采样）发现的问题，等待时一并看
        self.process = self.applog = self.trace = None
        self.killed = False

    def isolated_environment(self):
        for name in ("home", "lib", "tmp"):
            (self.run / name).mkdir()
        home = str(self.run / "home")
        return {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home, "CFFIXED_USER_HOME": home,
                "TMPDIR": str(self.run / "tmp") + "/", "PYTHONDONTWRITEBYTECODE": "1",
                "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1"}

    def log(self):
        return self.applog.read_text(encoding="utf-8", errors="replace")

    def until(self, check, description, timeout=30):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            require(not self.errors, "\n".join(self.errors))
            require(self.process.poll() is None, f"应用已退出，日志：{self.applog}")
            if value := check():
                return value
            time.sleep(0.1)
        raise Fail(f"{timeout} 秒没等到{description}，日志：{self.applog}\n{self.log()[-1500:]}")

    def send_signal(self, number):
        self.process.send_signal(number)

    def kill(self):
        """强杀（SIGKILL），launch 收尾时不再要求正常退出。"""
        self.killed = True
        self.process.kill()
        self.process.wait()

    def opened_work(self):
        log = self.log()
        if failure := re.search(r"^剪辑Agent：作品就绪失败 (.+)$", log, re.M):
            raise Fail(f"当前作品无法就绪：{failure[1]}")
        if event := re.search(r"^剪辑Agent：作品就绪 ([0-9a-f-]+)$", log, re.M):
            require(f"剪辑Agent：作品已接线 {event[1]}\n" in log[:event.start()], "✘ 就绪事件早于当前作品接线")
            return event

    @contextmanager
    def launch(self, log_name, env, work=None, watch=None):
        """拉起应用，给了 work 就等它就绪，交出它的工程库路径；出来时 SIGTERM，要求正常退出。
        watch 有 start(pid)、stop()：应用先停在门口，等它开始采样再放行。"""
        self.applog, self.killed = self.logs / log_name, False
        argv = ["/bin/sh", "-c", 'read -r go && exec "$@" </dev/null', "smoke-launch", self.exe] if watch else [self.exe]
        env = dict(env, EDITING_AGENT_LIBRARY_DIR=str(self.library), **({"EDITING_AGENT_OPEN_WORK": work} if work else {}))
        with self.applog.open("wb") as log:
            p = self.process = subprocess.Popen(argv, stdin=subprocess.PIPE if watch else subprocess.DEVNULL,
                                                stdout=log, stderr=subprocess.STDOUT, env=env, start_new_session=True)
            try:
                if watch:
                    watch.start(p.pid)
                    p.stdin.write(b"go\n")
                    p.stdin.close()
                yield self.ready(work, env) if work else None
            except BaseException as error:  # 收尾再出错会盖住它，先说出来
                print(f"先前的失败：{error}", file=sys.stderr, flush=True)
                raise
            finally:
                signal.alarm(0)
                try:
                    p.terminate()
                    p.wait(timeout=10 if self.strict else 20)
                except subprocess.TimeoutExpired:
                    try:
                        subprocess.run(["/usr/bin/sample", str(p.pid), "1", "-file", str(self.applog.parent / "app-sample.txt")],
                                       stdout=log, stderr=subprocess.STDOUT, timeout=10)
                    finally:
                        p.kill()
                        p.wait()
                    raise Fail(f"SIGTERM 后应用未正常退出，日志：{self.applog}")
                finally:
                    with suppress(ProcessLookupError):
                        os.killpg(p.pid, signal.SIGKILL)
                    if watch:
                        watch.stop()
        require(self.killed or p.returncode == 0, f"应用退出码 {p.returncode}，日志：{self.applog}")

    def ready(self, work, env):
        work_id = self.until(self.opened_work, f"当前作品「{work}」就绪")[1]
        project = self.library / "projects" / work_id / "project.sqlite"
        if env.get("EDITING_AGENT_TEST_AUTO_ADOPT") == "1":
            with closing(sqlite3.connect(project.as_uri() + "?mode=ro", uri=True)) as db:
                require(db.execute("SELECT value FROM meta WHERE key = 'auto_adopt'").fetchone() == ("1",)
                        and db.execute("SELECT 1 FROM journal WHERE name = 'set_auto_adopt' AND actor = 'user'").fetchone(),
                        f"就绪作品 {work_id} 未以用户身份开启自动采用")
        return project

    def screenshot(self, window, name):
        path = self.shots / (name + ".png")
        r = subprocess.run(["/usr/sbin/screencapture", "-x", "-o", "-l", str(window), path],
                           capture_output=True, timeout=30)
        if r.returncode != 0 or not path.is_file() or (self.strict and r.stderr):
            raise Fail("截不了预览（录屏权限？）：" + r.stderr.decode("utf-8", "replace"))
        return path


class Client:
    """小桥的一条连接（stdio 上一行一条 JSON-RPC）。app.trace 给了文件就逐条记下调用和回执。"""

    def __init__(self, app, name="smoke-agent"):
        self.trace, self.buf, self.last = app.trace, b"", 0
        self.p = subprocess.Popen([app.bridge, "--socket", app.sock], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.request("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                    "clientInfo": {"name": name, "version": "1"}}, 30)
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    def close(self):
        with suppress(BrokenPipeError):  # 应用被强杀时小桥已经先走了
            self.p.stdin.close()
        try:
            self.p.wait(timeout=10)
        except subprocess.TimeoutExpired as late:  # 有调用一直没回来，小桥就不退；不盖住先前那条失败
            self.p.kill()
            if not late.__context__:
                raise

    def send(self, obj):
        line = json.dumps(obj, ensure_ascii=False) + "\n"
        self.p.stdin.write(line.encode("utf-8"))
        self.p.stdin.flush()

    def line(self, deadline):
        fd = self.p.stdout.fileno()
        while b"\n" not in self.buf:
            left = deadline - time.monotonic()
            if left <= 0:
                raise Fail(f"等 {self.asked} 回答超时")
            ready, _, _ = select.select([fd], [], [], left)
            if ready:
                chunk = os.read(fd, 65536)
                if not chunk:
                    raise Fail("小桥断开了（应用退出了？）")
                self.buf += chunk
        head, self.buf = self.buf.split(b"\n", 1)
        return json.loads(head)

    def request(self, method, params, timeout):
        self.last += 1
        self.asked = params.get("name", method)
        self.send({"jsonrpc": "2.0", "id": self.last,
                   "method": method, "params": params})
        deadline = time.monotonic() + timeout
        while True:
            msg = self.line(deadline)
            if msg.get("id") != self.last:
                continue
            if "error" in msg:
                raise Fail("%s 出错：%s" % (method, msg["error"]))
            return msg["result"]

    def call(self, name, args, timeout=30):
        result = self.request("tools/call", {"name": name, "arguments": args}, timeout)
        if self.trace:
            row = [name, args, result.get("isError", False), result.get("structuredContent")]
            self.trace.write(json.dumps(row, ensure_ascii=False) + "\n")
            self.trace.flush()
        return result

    def tool(self, name, args, timeout=30):
        r = self.call(name, args, timeout)
        content = r.get("content") or [{}]
        text = content[0].get("text", "")
        return r.get("isError", False), r.get("structuredContent"), text

    def must(self, name, args, timeout=30):
        err, data, text = self.tool(name, args, timeout)
        if err:
            raise Fail("%s 失败：%s" % (name, text))
        return data
