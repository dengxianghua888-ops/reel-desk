#!/usr/bin/env python3
"""JSONL entry point for one asset. Recognition stays in the copied worker."""
import argparse
from bisect import bisect_right
from contextlib import redirect_stdout
import json
import math
import os
from pathlib import Path
import resource
import site
import subprocess
import sys
import wave

if __name__ == "__main__":
    from offline import install
    install(jsonl=True)

import worker

RATE = worker.LOCK["parameters"]["sampleRate"]
# Mirror the old product's 60-second core and one second of context on each side.
CORE_BYTES = 60 * RATE * 2
PAD_BYTES = RATE * 2
# The analyzer's coverage check pads each word by this much (worker.coverage_for).
COVER_PAD = 0.12
UNCOVERED_SHORTEST = 0.2
# Silences for cut placement: 10 ms frames at least SILENCE_BELOW_SPEECH dB under this window's speech
# level (95th percentile of frame energy), or under SILENCE_FLOOR dBFS whatever the level, for at least
# SILENCE_SHORTEST seconds. Whisper's word edges run up to ~0.45 s early, so cuts snap to these.
SILENCE_FRAME = RATE // 100
SILENCE_SHORTEST = 0.12
SILENCE_BELOW_SPEECH = 25.0
SILENCE_FLOOR = -60.0


def emit(kind, **fields):
    print(json.dumps(dict(kind=kind, **fields), ensure_ascii=False, allow_nan=False), flush=True)


def pcm_windows(stream):
    before = b""
    window = stream.read(CORE_BYTES + PAD_BYTES)
    samples_done = 0
    while window:
        core, after = window[:CORE_BYTES], window[CORE_BYTES:]
        if len(core) % 2:
            raise worker.AnalysisError("ANALYSIS_PCM_INVALID", "解码返回了不完整的 PCM16 样本。")
        next_sample = samples_done + len(core) // 2
        yield (samples_done - len(before) // 2, samples_done, next_sample, before + window)
        samples_done = next_sample
        before = core[-PAD_BYTES:]
        window = after + stream.read(CORE_BYTES + PAD_BYTES - len(after))


def recognized_items(segment, offset, speech_starts):
    """Return recognized items with the midpoint used to assign each to a window."""
    words = []
    for word in segment["words"]:
        lo, hi = offset + word["start"], offset + word["end"]
        if math.isfinite(lo) and math.isfinite(hi) and lo < hi and word["word"].strip():
            # Keep window ownership on the original midpoint so padding cannot duplicate a word.
            midpoint = (lo + hi) / 2
            onset_index = bisect_right(speech_starts, lo)
            if onset_index < len(speech_starts) and speech_starts[onset_index] < hi:
                lo = speech_starts[onset_index]
            item = dict(text=word["word"], start=lo, end=hi, confidence=word["probability"],
                        trusted=word.get("trusted") is True)
            words.append((item, midpoint))
    text = segment["text"]
    if not text.strip() or text.strip() == "".join(word["text"] for word, _ in words).strip():
        return words
    if not words:
        midpoint = offset + (segment["start"] + segment["end"]) / 2
        return [(dict(text=text), midpoint if math.isfinite(midpoint) else None)]

    items, cursor = [], 0
    for word, midpoint in words:
        token = word["text"].strip()
        position = text.find(token, cursor)
        if position < 0:
            # Keep the word metadata and raw text together in a single window
            # when the recognized strings cannot be matched in order.
            anchor = words[0][1]
            fallback = [(dict(token, displayText=""), anchor) for token, _ in words[:-1]]
            fallback.append((dict(words[-1][0], displayText=text), anchor))
            return fallback
        # An internal gap travels with the next word, preserving the order
        # even when the segment itself straddles a window boundary.
        if position > cursor:
            items.append((dict(text=text[cursor:position]), midpoint))
        item = word if word["text"] == token else dict(word, displayText=token)
        items.append((item, midpoint))
        cursor = position + len(token)
    if cursor < len(text):
        items.append((dict(text=text[cursor:]), words[-1][1]))
    return items


def owned_items(result, offset, start, end):
    items = []
    # The analyzer returns ordered, already padded speech intervals in window time.
    speech_starts = [offset + interval["start"] for interval in result.get("speechIntervals", [])]
    for segment in result["segments"]:
        for item, midpoint in recognized_items(segment, offset, speech_starts):
            if midpoint is None or start <= midpoint < end:
                items.append(item)
    if not result["segments"] and result["text"].strip():
        items.append(dict(text=result["text"]))
    return items


def uncovered_speech(result, offset, start, end):
    """Speech the VAD heard that no recognized word covers, in source seconds, clipped to [start, end).

    Words get the analyzer's own coverage padding on each side; only pieces of at least
    UNCOVERED_SHORTEST seconds count, shorter ones are breaths and padding slack."""
    words = sorted((w["start"] - COVER_PAD, w["end"] + COVER_PAD) for s in result["segments"] for w in s["words"]
                   if math.isfinite(w["start"]) and math.isfinite(w["end"]))
    spans, first = [], 0
    for interval in result.get("speechIntervals", []):
        cursor, stop = interval["start"], interval["end"]
        while first < len(words) and words[first][1] <= cursor:
            first += 1
        k = first
        while k < len(words) and words[k][0] < stop:
            lo, hi = words[k]
            if lo > cursor:
                spans.append((cursor, lo))
            cursor = max(cursor, hi)
            k += 1
        if cursor < stop:
            spans.append((cursor, stop))
    clipped = [(max(start, offset + lo), min(end, offset + hi)) for lo, hi in spans if hi - lo >= UNCOVERED_SHORTEST]
    return [dict(start=lo, end=hi) for lo, hi in clipped if lo < hi]


def frame_levels(pcm):
    """Energy of each SILENCE_FRAME of PCM16 mono, in dBFS."""
    import numpy as np
    x = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0
    n = len(x) // SILENCE_FRAME
    frames = x[:n * SILENCE_FRAME].reshape(n, SILENCE_FRAME)
    return (10 * np.log10((frames ** 2).mean(axis=1) + 1e-12)).tolist()


def silences(levels, offset, start, end):
    """Silent stretches of the window (frame levels from frame_levels), in source seconds, clipped to [start, end).

    A stretch is measured on the whole window first, so one that straddles the core edge keeps its length."""
    if not levels:
        return []
    ordered = sorted(levels)
    speech = ordered[min(len(ordered) - 1, int(0.95 * len(ordered)))]
    threshold = max(speech - SILENCE_BELOW_SPEECH, SILENCE_FLOOR)
    frame, shortest = SILENCE_FRAME / RATE, round(SILENCE_SHORTEST * RATE / SILENCE_FRAME)
    spans, first = [], None
    for i, level in enumerate(levels + [0.0]):
        if level < threshold:
            first = i if first is None else first
            continue
        if first is not None and i - first >= shortest:
            spans.append((max(start, offset + first * frame), min(end, offset + i * frame)))
        first = None
    return [dict(start=lo, end=hi) for lo, hi in spans if lo < hi]


def transcribe(request, models, ffmpeg):
    scratch = Path(request["scratch"])
    # The registered models directory supplies the weights. Keep transient
    # dependency caches in scratch, including when HOME or cache overrides differ.
    for name in ("HF_HOME", "HF_HUB_CACHE", "HUGGINGFACE_HUB_CACHE", "HF_ASSETS_CACHE", "HF_XET_CACHE",
                 "TIKTOKEN_CACHE_DIR", "XDG_CACHE_HOME", "TMPDIR"):
        os.environ[name] = str(scratch)
    # Swift starts Python with -S so .pth files run only after the guard is installed.
    if sys.flags.no_site:
        site.main()
    # The stage rides on progress lines: a host that predates it ignores the field.
    emit("progress", seconds=0, stage="checking")
    with redirect_stdout(sys.stderr):
        health = worker.diagnose(models, verify=True)
    if not health["ready"]:
        details = health.get("error", {}).get("message") or json.dumps(
            {key: health.get(key) for key in ("state", "missingPackages", "modelIssues")}, ensure_ascii=False)
        raise worker.AnalysisError("ANALYSIS_DEPENDENCY_MISSING", details)
    emit("progress", seconds=0, stage="preparing")
    output = sys.stdout

    def recognizing():
        # The analyzer calls this once its slow imports are done, with stdout redirected.
        with redirect_stdout(output):
            emit("progress", seconds=start / RATE, stage="recognizing")

    # First audio stream, on the input media's clock, including leading gaps. FFmpeg
    # only reads local input and streams bounded PCM blocks through this process group.
    command = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-xerror",
               "-protocol_whitelist", "file,pipe", "-copyts", "-start_at_zero",
               "-i", request["media"], "-map", "0:a:0", "-af", "aresample=async=1:first_pts=0",
               "-ac", "1", "-ar", str(RATE), "-c:a", "pcm_s16le", "-f", "s16le", "pipe:1"]
    wav = scratch / "chunk.wav"
    with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE) as decoder:
        completed = 0
        try:
            for offset, start, completed, pcm in pcm_windows(decoder.stdout):
                with wave.open(str(wav), "wb") as handle:
                    handle.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
                    handle.writeframes(pcm)
                with redirect_stdout(sys.stderr):
                    result = worker.analyze(wav, models, recognizing)
                window = (offset / RATE, start / RATE, completed / RATE)
                # timingTrusted is the analyzer's whole-window verdict, kept for diagnosis only:
                # deletability is per word (trusted) plus the uncovered speech spans.
                emit("chunk", items=owned_items(result, *window), uncovered=uncovered_speech(result, *window),
                     silences=silences(frame_levels(pcm), *window),
                     timingTrusted=result["timingTrust"] == "word_aligned" or not result["speechIntervals"])
                emit("progress", seconds=completed / RATE)
        except BaseException:
            decoder.kill()
            raise
        code = decoder.wait()
        if code != 0:
            raise worker.AnalysisError("ANALYSIS_DECODE_FAILED", f"原片音频解码失败（FFmpeg 退出码 {code}）。")
        if not completed:
            raise worker.AnalysisError("ANALYSIS_PCM_INVALID", "原片没有可转写的音频样本。")
    emit("done", peakRSSBytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--models", required=True, type=Path)
    parser.add_argument("--ffmpeg", required=True)
    args = parser.parse_args()
    try:
        transcribe(json.loads(sys.stdin.readline()), args.models.resolve(), args.ffmpeg)
        return 0
    except Exception as error:
        emit("error", code=getattr(error, "code", "ANALYSIS_WORKER_FAILED"), message=str(error))
        return 1


if __name__ == "__main__":
    sys.exit(main())
