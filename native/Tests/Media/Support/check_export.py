#!/usr/bin/env python3
"""导出成片的独立校验：只用 ffmpeg 解码，不用系统媒体框架。照搬验证五的 check.py（native/Spikes/V5-export），
只改了 ffmpeg 的位置（环境变量 EDITING_AGENT_FFMPEG）和源片扫描不缓存。媒体快测（ExportTests）调用。

用法：check_export.py <成片> <源片> --pieces a-b,c-d,... [--boundaries t,...] [--box]
  --pieces      成片由源片的哪几段按顺序接成（源片时间，秒）
  --boundaries  额外要检查的成片时间点（逗号分隔）；段与段的接缝自动检查
  --box         画面左上角有模拟效果的白框，比对画面时避开左上角
临时文件放在成片所在目录（源片只读不写）。

检查三件事：
1. 视频逐帧时间戳（不解码，-c copy 读包）：成片每一帧应当等于源片对应帧（VFR 原样保留），
   报缺帧、多帧、重复时间戳、时间误差。
2. 接缝前后各 0.4 秒解码成 480x270 灰度，逐帧和源片对应帧比：黑帧、重复帧、画面对不上。
3. 音频整条解成 48k 单声道 16 位，和「源片对应段按采样精确接起来」的理想信号逐采样比：
   总长差、接缝附近 10 毫秒窗的信噪比、1 毫秒以上的全零空洞、接缝处超出理想信号的尖峰。
   ffmpeg 解码不管包时间戳上的空洞（一包接一包连着出），所以比之前先按包时间戳把采样摆回时间线：
   相邻两包时间戳之差超过 1024 的部分补零。源片每分钟有一个 512 采样的空洞，不摆回去后面就整体错开。
"""
import json, os, re, subprocess, sys
import numpy as np

FF = os.environ.get("EDITING_AGENT_FFMPEG", "/Users/dengxianghua/.local/bin/ffmpeg")
W, H = 480, 270


def run(cmd):
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        sys.exit("ffmpeg 失败：" + " ".join(cmd) + "\n" + p.stderr.decode(errors="replace")[-2000:])
    return p.stdout, p.stderr.decode(errors="replace")


def scan(path, work, cache=False):
    """一次读完：视频包的 (显示时间秒, 时长) 按时间排序，加整条音频 48k 单声道 16 位。
    临时文件都放 work（成片所在目录，外盘）；源片只读。cache 为真时结果存进 work，下次直接用。"""
    import hashlib, os, pickle
    key = None
    if cache:
        st = os.stat(path)
        tag = hashlib.md5(("v2|%s|%d|%d" % (path, st.st_size, st.st_mtime)).encode()).hexdigest()[:16]
        key = os.path.join(work, "scan-%s.pkl" % tag)
        if os.path.exists(key):
            with open(key, "rb") as f:
                return pickle.load(f)
    import tempfile
    d = tempfile.mkdtemp(dir=work)
    vf, af, pf = os.path.join(d, "v.txt"), os.path.join(d, "a.raw"), os.path.join(d, "ap.txt")
    run([FF, "-hide_banner", "-loglevel", "error", "-i", path, "-map", "0:v:0", "-c", "copy", "-f", "framemd5", vf,
         "-map", "0:a:0", "-ac", "1", "-ar", "48000", "-f", "s16le", af,
         "-map", "0:a:0", "-c", "copy", "-f", "framemd5", pf])
    tb, rows = None, []
    for line in open(vf):
        m = re.match(r"#tb 0: (\d+)/(\d+)", line)
        if m:
            tb = int(m.group(1)) / int(m.group(2))
        if line.startswith("#") or not line.strip():
            continue
        f = [x.strip() for x in line.split(",")]
        rows.append((int(f[2]) * tb, int(f[3]) * tb))
    rows.sort()
    pk = sorted(int(x.split(",")[2]) for x in open(pf) if x.strip() and not x.startswith("#"))   # 音频包时间戳，1/48000
    audio, ngaps = on_timeline(np.fromfile(af, dtype=np.int16).astype(np.float64), pk)
    os.remove(vf); os.remove(af); os.remove(pf); os.rmdir(d)
    if key:
        with open(key, "wb") as f:
            pickle.dump((rows, audio, ngaps), f)
    return rows, audio, ngaps


def on_timeline(audio, pk):
    """按包时间戳把连着解出来的采样摆回时间线：相邻两包时间戳之差超过 1024 的部分补零。
    解码结果的第 0 个采样是时间线 0 点，时间戳 t 的采样在解码结果里的下标 = t − 之前累计的空洞。"""
    parts, last, cum, n = [], 0, 0, 0
    for p0, p1 in zip(pk, pk[1:]):
        g = p1 - p0 - 1024
        if g > 0:
            at = min(len(audio), max(0, p0 + 1024 - cum))
            parts += [audio[last:at], np.zeros(g)]
            last, cum, n = at, cum + g, n + 1
    parts.append(audio[last:])
    return np.concatenate(parts), n


def expected_frames(src, pieces):
    """成片应有的帧：每段 [a,b) 里显示区间和它相交的源片帧，成片时间 = 段起点 + max(pts,a) - a；
    每段第一帧从段起点开始（a 早于源片第一帧时也一样）。"""
    exp, off = [], 0.0
    for a, b in pieces:
        first = True
        for pts, dur in src:
            if pts < b - 1e-6 and (pts + dur > a + 1e-6 or (first and pts >= a)):
                exp.append((off if first else off + max(pts, a) - a, pts))
                first = False
        off += b - a
    return exp


def decode_gray(path, t0, dur):
    """解码一小段，返回 [(pts秒, 灰度帧)]。保留原时间戳，不补帧不丢帧。"""
    t0 = max(0.0, t0)
    cmd = [FF, "-hide_banner", "-hwaccel", "videotoolbox", "-copyts", "-ss", f"{t0:.4f}", "-t", f"{dur:.4f}", "-i", path,
           "-map", "0:v:0", "-vf", f"scale={W}:{H},format=gray,showinfo", "-fps_mode", "passthrough", "-f", "rawvideo", "-"]
    out, err = run(cmd)
    ts = [float(x) for x in re.findall(r"pts_time:\s*([-\d.]+)", err)]
    n = len(out) // (W * H)
    frames = np.frombuffer(out[: n * W * H], dtype=np.uint8).reshape(n, H, W).astype(np.float32)
    return list(zip(ts[:n], frames))


def nearest(items, t, tol=0.002):
    best = min(items, key=lambda x: abs(x[0] - t)) if items else None
    return best if best and abs(best[0] - t) <= tol else None


def check_video_window(out_path, src_path, exp, center, box):
    win = [e for e in exp if center - 0.4 <= e[0] < center + 0.4]
    if not win:
        return {"at": round(center, 3), "frames": 0}
    o = decode_gray(out_path, win[0][0] - 0.001, win[-1][0] - win[0][0] + 0.05)
    # 源片按连续段解码
    groups, cur = [], [win[0]]
    for e in win[1:]:
        if e[1] - cur[-1][1] > 0.2:
            groups.append(cur); cur = [e]
        else:
            cur.append(e)
    groups.append(cur)
    s = []
    for g in groups:
        s += decode_gray(src_path, g[0][1] - 0.001, g[-1][1] - g[0][1] + 0.05)
    y0 = 48 if box else 0   # 白框占 360/2160 高，480x270 下是 45 行
    res = {"at": round(center, 3), "frames": len(win), "decoded": len(o), "missing": 0, "black": 0, "dup": 0,
           "mismatch": 0, "max_mad": 0.0}
    prev = None
    for out_t, src_t in win:
        of = nearest(o, out_t)
        sf = nearest(s, src_t)
        if of is None or sf is None:
            res["missing"] += 1; prev = None; continue
        a, b = of[1], sf[1]
        mad = float(np.abs(a[y0:] - b[y0:]).mean())
        res["max_mad"] = max(res["max_mad"], round(mad, 3))
        if a[y0:].mean() < 16 and b[y0:].mean() > 40:
            res["black"] += 1
        if mad > 4.0:
            res["mismatch"] += 1
        if prev is not None and float(np.abs(a - prev[0]).mean()) < 0.01 and float(np.abs(b - prev[1]).mean()) > 0.5:
            res["dup"] += 1
        prev = (a, b)
    return res


def check_audio(o, s, pieces, joins):
    ideal = np.concatenate([s[int(round(a * 48000)): int(round(b * 48000))] for a, b in pieces])
    # 编解码器起始延迟的认定可能差几个采样（ffmpeg 和系统框架对 AAC 前导的处理不同），
    # 在 ±1 毫秒里找整体最佳对齐，报这个偏移，后面都按对齐后比。
    m = min(len(o), len(ideal), 480000) - 96     # 用开头 10 秒找
    best = min(range(-48, 49), key=lambda L: float(np.mean((o[48 + L: 48 + L + m] - ideal[48: 48 + m]) ** 2)))
    o = o[best:] if best >= 0 else np.concatenate([np.zeros(-best), o])
    n = min(len(o), len(ideal))
    res = {"out_samples": int(len(o)), "ideal_samples": int(len(ideal)), "align_offset_samples": int(best),
           "length_diff_ms": round((len(o) - len(ideal)) / 48.0, 3)}
    err = o[:n] - ideal[:n]
    win = 480
    k = n // win
    sig = np.sqrt((ideal[: k * win].reshape(k, win) ** 2).mean(axis=1)) + 1e-9
    noise = np.sqrt((err[: k * win].reshape(k, win) ** 2).mean(axis=1)) + 1e-9
    snr = 20 * np.log10(sig / noise)
    res["snr_db_median"] = round(float(np.median(snr)), 1)
    # 头尾 50 毫秒是编解码器的起止，单独看
    body = snr[5:-5] if k > 10 else snr
    res["snr_db_min_body"] = round(float(body.min()), 1)
    # 只诊断、不改判据：最差那一窗在哪、原声多响、误差多大（dBFS，16 位满幅 32768）
    wi0 = (5 if k > 10 else 0) + int(np.argmin(body))
    dbfs = lambda x: round(float(20 * np.log10(x / 32768)), 1)
    res["snr_worst"] = {"at_s": round(wi0 * win / 48000, 3), "ideal_dbfs": dbfs(sig[wi0]), "err_dbfs": dbfs(noise[wi0])}
    res["windows_below_20db"] = int((body < 20).sum())
    # 也只是诊断：只看原声听得见的窗（≥ −60 dBFS）。源片空洞里是数字零、源片本身也有静音段，那里信噪比没意义
    loud = (sig[5:-5] if k > 10 else sig) >= 32768 * 10 ** (-60 / 20)
    res["snr_db_min_body_audible"] = round(float(body[loud].min()), 1) if loud.any() else None
    res["windows_quiet"] = int((~loud).sum())
    res["err_dbfs_max_body"] = dbfs(float(noise[5:-5].max() if k > 10 else noise.max()))
    zeros = (o[:n] == 0) & (np.abs(ideal[:n]) > 100)
    run_len, longest, end_at = 0, 0, 0
    for i, z in enumerate(zeros):
        run_len = run_len + 1 if z else 0
        if run_len > longest:
            longest, end_at = run_len, i
    res["longest_zero_run_ms"] = round(longest / 48.0, 3)
    res["zero_run_at_s"] = round((end_at - longest + 1) / 48000, 4) if longest else None
    jr = []
    for t in joins:
        c = int(round(t * 48000))
        lo, hi = max(0, c - 2400), min(n, c + 2400)
        wi = slice(max(0, c // win - 5), min(k, c // win + 5))
        jr.append({"at": round(t, 3), "snr_db_min": round(float(snr[wi].min()), 1) if k else None,
                   "max_abs_err": int(np.abs(err[lo:hi]).max()) if hi > lo else None,
                   "max_step_out": int(np.abs(np.diff(o[lo:hi])).max()) if hi - lo > 1 else None,
                   "max_step_ideal": int(np.abs(np.diff(ideal[lo:hi])).max()) if hi - lo > 1 else None})
    res["joins"] = jr
    return res


def main():
    args = sys.argv[1:]
    out_path, src_path = args[0], args[1]
    opt = {args[i][2:]: (args[i + 1] if i + 1 < len(args) and not args[i + 1].startswith("--") else "1")
           for i in range(2, len(args)) if args[i].startswith("--")}
    pieces = [tuple(float(x) for x in p.split("-")) for p in opt["pieces"].split(",")]
    box = "box" in opt
    joins, off = [], 0.0
    for a, b in pieces[:-1]:
        off += b - a
        joins.append(off)
    joins += [float(x) for x in opt.get("boundaries", "").split(",") if x]
    total = sum(b - a for a, b in pieces)

    import os
    work = os.path.dirname(os.path.abspath(out_path))
    src, src_pcm, src_gaps = scan(src_path, work)
    out_pk, out_pcm, out_gaps = scan(out_path, work)
    got = [p for p, _ in out_pk]
    exp = expected_frames(src, pieces)
    et = [e[0] for e in exp]
    rep = {"file": out_path.split("/")[-1], "expected_frames": len(exp), "frames": len(got)}
    gi, missing, extra, maxerr = 0, 0, 0, 0.0
    gs = sorted(got)
    j = 0
    for t in et:
        while j < len(gs) and gs[j] < t - 0.0015:
            extra += 1; j += 1
        if j < len(gs) and abs(gs[j] - t) <= 0.0015:
            maxerr = max(maxerr, abs(gs[j] - t)); j += 1
        else:
            missing += 1
    extra += len(gs) - j
    rep.update({"missing_frames": missing, "extra_frames": extra, "dup_timestamps": len(gs) - len(set(round(x, 5) for x in gs)),
                "max_pts_err_ms": round(maxerr * 1000, 3),
                "max_gap_ms_out": round(max(np.diff(gs)) * 1000, 3) if len(gs) > 1 else None,
                "max_gap_ms_src": round(max(np.diff([p for p, _ in src])) * 1000, 3)})
    centers = [0.0] + joins + [total]
    rep["windows"] = [check_video_window(out_path, src_path, exp, c, box) for c in centers]
    rep["audio"] = check_audio(out_pcm, src_pcm, pieces, joins)
    rep["audio"]["timestamp_gaps_src"], rep["audio"]["timestamp_gaps_out"] = src_gaps, out_gaps
    w = rep["windows"]
    a = rep["audio"]
    rep["pass_video"] = (missing == 0 and extra == 0 and rep["dup_timestamps"] == 0 and
                         all(x.get("black", 0) == 0 and x.get("dup", 0) == 0 and x.get("missing", 0) == 0 and x.get("mismatch", 0) == 0 for x in w))
    rep["pass_audio"] = (abs(a["length_diff_ms"]) <= 25 and a["longest_zero_run_ms"] < 1.0 and a["snr_db_min_body"] >= 20)
    print(json.dumps(rep, ensure_ascii=False))


if __name__ == "__main__":
    main()
