# Fake JSONL worker. Uses only the system Python standard library.
import json
import os
from pathlib import Path
import resource
import signal
import subprocess
import sys

mode, marker = sys.argv[1:]
request = json.loads(sys.stdin.readline())
with open(request["media"], "rb") as media:
    assert media.read(1)
marker = Path(marker)
with marker.open("a") as log:
    log.write(f"{os.getpid()}\n")

def send(kind, **fields):
    print(json.dumps(dict(kind=kind, **fields)), flush=True)

if mode == "crash":
    print("fixture decoder crashed", file=sys.stderr, flush=True)
    os._exit(71)
if mode == "bad-frame":
    print("not JSON", flush=True)
    signal.pause()
if mode == "hang":
    # SIGTERM alone must not be able to strand the worker.
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    child = subprocess.Popen([sys.executable, "-c", "import signal; signal.pause()"])
    marker.with_suffix(".child").write_text(str(child.pid))
    send("progress", seconds=0)
    signal.pause()
if mode == "mutate":
    Path(request["media"]).write_bytes(b"externally replaced")
if mode == "environment":
    proxies = sorted(key for key in os.environ if key.lower().endswith("_proxy"))
    offline = {key: os.getenv(key) for key in
               ("HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "HF_HUB_DISABLE_TELEMETRY",
                "ORT_DISABLE_TELEMETRY", "PIP_DISABLE_PIP_VERSION_CHECK")}
    if proxies or any(value != "1" for value in offline.values()):
        send("error", message=f"proxies={proxies}, offline={offline}")
        sys.exit(1)
if mode == "native-network":
    import ctypes
    import socket
    with socket.socket() as sock:
        sockaddr = bytes([16, socket.AF_INET, 0, 0, 127, 0, 0, 1]) + bytes(8)
        # Simulate an extension calling Darwin directly, outside Python's socket audit hook.
        ctypes.CDLL(None).connect(sock.fileno(), sockaddr, len(sockaddr))
send("progress", seconds=0)
if mode == "stages":
    for stage in ("checking", "preparing", "以后加的", "recognizing", "recognizing"):
        send("progress", seconds=0, stage=stage)
if mode == "untimed":
    send("chunk", items=[dict(text="只识别到文字。")])
if mode == "partial":
    # 乙、丙没有词时点：紧挨着的甲、丁不可靠。
    send("chunk", items=[
        dict(text="甲", start=0.05, end=0.08, confidence=0.91, trusted=True),
        dict(text="乙。丙"),
        dict(text="丁。", start=0.1, end=0.2, confidence=0.91, trusted=True),
    ])
if mode == "untrusted":
    # 整块判为不可靠只当诊断；能不能删看逐词的 trusted。只有标点、没有时点的文字不碍事。
    send("chunk", timingTrusted=False, items=[dict(text="甲", start=0.05, end=0.1, confidence=0.91, trusted=True),
                                              dict(text="，"),
                                              dict(text="乙。", start=0.1, end=0.2, confidence=0.91, trusted=False)])
if mode == "pauses":
    # 没有标点的口播：第 10 个词后停 0.35 秒；一共 55 个词。没被词盖住的说话、静音跨两块，在交界相接。
    words = [dict(text="字", start=0.1 * k + (0.35 if k >= 10 else 0), end=0.1 * k + 0.1 + (0.35 if k >= 10 else 0),
                  confidence=0.9, trusted=True) for k in range(55)]
    send("chunk", items=words[:20], uncovered=[dict(start=0.2, end=0.3), dict(start=0.25, end=0.5)],
         silences=[dict(start=1.0, end=1.7), dict(start=2.6, end=3.0)])
    send("chunk", items=words[20:], uncovered=[dict(start=0.5, end=0.6), dict(start=5.0, end=5.5)],
         silences=[dict(start=3.0, end=3.2), dict(start=6.0, end=6.3)])
    send("progress", seconds=1)
    send("done", peakRSSBytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)
    sys.exit(0)
send("chunk", items=[
    dict(text="你好。", start=0.25, end=0.5, confidence=0.91, trusted=True),
    dict(text="再见！", start=0.75, end=1.0, confidence=0.82, trusted=True),
])
if mode == "untrusted":
    # 丁比丙的终点早了 0.1 秒开始：重叠超过 1/20 秒。
    send("chunk", items=[dict(text="丙", start=1.1, end=1.3, confidence=0.9, trusted=True),
                         dict(text="丁。", start=1.2, end=1.4, confidence=0.9, trusted=True)])
send("progress", seconds=1)
send("done", peakRSSBytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)
