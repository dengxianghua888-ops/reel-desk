"""Offline adapter contract tests. The copied analyzer is never called."""
import io
import json
from pathlib import Path
import os
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from contextlib import redirect_stdout
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "Workers" / "Transcribe"))
import run as adapter


class AdapterTests(unittest.TestCase):
    def test_each_stage_is_reported_before_its_work(self):
        output, seen = io.StringIO(), []
        decoder = MagicMock(stdout=io.BytesIO(b"\0\0" * adapter.RATE * 61))
        decoder.wait.return_value = 0

        def last():
            return json.loads(output.getvalue().splitlines()[-1])

        def diagnose(*_, **__):
            seen.append(last()["stage"])
            return dict(ready=True)

        def analyze(_wav, _models, recognizing):
            seen.append(last().get("stage"))
            recognizing()
            seen.append((last()["stage"], last()["seconds"]))
            return dict(text="", segments=[], speechIntervals=[], timingTrust="untrusted")

        popen = MagicMock(return_value=MagicMock(__enter__=lambda _: decoder))
        with TemporaryDirectory() as directory, redirect_stdout(output), patch.dict(os.environ), \
                patch.object(adapter.worker, "diagnose", diagnose), patch.object(adapter.worker, "analyze", analyze), \
                patch.object(adapter, "frame_levels", return_value=[]), patch.object(adapter.subprocess, "Popen", popen):
            adapter.transcribe(dict(scratch=directory, media="a.mov"), Path(directory), "ffmpeg")
        self.assertEqual(seen, ["checking", "preparing", ("recognizing", 0), None, ("recognizing", 60)])

    def test_worker_refuses_network_during_dependency_import(self):
        calls = {
            "connect": 'socket.socket().connect(("127.0.0.1", 0))',
            "connect_ex": 'socket.socket().connect_ex(("127.0.0.1", 0))',
            "create_connection": 'socket.create_connection(("127.0.0.1", 0))',
            "getaddrinfo": 'socket.getaddrinfo("127.0.0.1", 0)',
            "sendto": 'socket.socket(type=socket.SOCK_DGRAM).sendto(b"", ("127.0.0.1", 0))',
        }
        with TemporaryDirectory() as directory:
            root = Path(directory)
            for source in Path(adapter.__file__).parent.glob("*.py"):
                (root / source.name).write_bytes(source.read_bytes())
            for api, call in calls.items():
                with self.subTest(call=call):
                    (root / "worker.py").write_text(
                        f"import socket\ntry:\n    {call}\nexcept BaseException:\n    pass\nraise SystemExit(0)\n")
                    result = subprocess.run(
                        [sys.executable, "-B", "-E", "-s", "-S", str(root / "run.py")],
                        capture_output=True, text=True, timeout=5)
                    self.assertNotEqual(result.returncode, 0, result)
                    error = json.loads(result.stdout)
                    self.assertEqual((error["kind"], error["code"]), ("error", "ANALYSIS_NETWORK_FORBIDDEN"))
                    self.assertIn("转写不能联网", error["message"])
                    self.assertIn(f"socket.{api}，", error["message"])
                    self.assertIn("127.0.0.1", error["message"])
                    self.assertIn(call, result.stderr)

    def test_window_context_does_not_extend_core_timeline(self):
        rate = adapter.RATE
        samples = adapter.CORE_BYTES // 2 + rate // 2
        chunks = list(adapter.pcm_windows(io.BytesIO(b"\0\0" * samples)))
        self.assertEqual([(offset, start, end, len(pcm) // 2) for offset, start, end, pcm in chunks],
                         [(0, 0, 60 * rate, samples), (59 * rate, 60 * rate, samples, rate + rate // 2)])

    def test_midpoint_owns_word_and_silent_words_are_not_emitted(self):
        edge = dict(word="边界", start=0.75, end=1.25, probability=0.83, trusted=True)
        blank = dict(word=" ", start=1.25, end=1.5, probability=1, trusted=True)
        raw = dict(text="边界", segments=[dict(words=[edge, blank], start=0.75, end=1.25, text="边界")])
        self.assertEqual(adapter.owned_items(raw, 59, 59, 60), [])
        self.assertEqual(adapter.owned_items(raw, 59, 60, 61),
                         [dict(text="边界", start=59.75, end=60.25, confidence=0.83, trusted=True)])

    def test_text_without_words_has_no_invented_times(self):
        raw = dict(text="无时点的句子。", segments=[dict(words=[], start=0.1, end=0.9, text="无时点的句子。")])
        self.assertEqual(adapter.owned_items(raw, 59, 59, 60), [dict(text="无时点的句子。")])

    def test_word_onset_uses_first_speech_start_strictly_inside_word(self):
        intervals = [dict(start=a, end=b) for a, b in [(0.5, 0.75), (1.25, 1.5), (2.0, 2.5)]]
        for case, start, end, expected, core_end in [
            ("previous speech tail", 0.625, 1.3125, 1.25, 60),
            ("silence", 0.875, 1.625, 1.25, 62),
            ("continuous speech", 1.375, 1.5, 1.375, 62),
            ("two onsets", 0.875, 2.625, 1.25, 62),
            ("onset at word start", 0.5, 1.625, 1.25, 62),
            ("onset at word end", 0.875, 1.25, 0.875, 62),
        ]:
            with self.subTest(case=case):
                word = dict(word="苹果", start=start, end=end, probability=0.8, trusted=True)
                segment = dict(text="苹果", words=[word], start=start, end=end)
                raw = dict(text="苹果", segments=[segment], speechIntervals=intervals)
                self.assertEqual(adapter.owned_items(raw, 59, 59, core_end), [
                    dict(text="苹果", start=59 + expected, end=59 + end, confidence=0.8, trusted=True),
                ])

    def test_segment_midpoint_does_not_duplicate_word_owned_by_previous_window(self):
        word = dict(word="边界", start=0.7, end=1.1, probability=0.83, trusted=True)
        raw = dict(text="边界", segments=[dict(words=[word], start=0.7, end=1.4, text="边界")])
        self.assertEqual(adapter.owned_items(raw, 59, 60, 61), [])

    def test_missing_word_text_stays_in_order_between_timed_words(self):
        words = [dict(word="甲", start=0.1, end=0.2, probability=0.7, trusted=True),
                 dict(word="丙。", start=0.4, end=0.5, probability=0.8, trusted=True)]
        raw = dict(text="甲乙丙。", segments=[dict(words=words, start=0.1, end=0.6, text="甲乙丙。")])
        items = adapter.owned_items(raw, 0, 0, 1)
        self.assertEqual([item["text"] for item in items], ["甲", "乙", "丙。"])
        self.assertNotIn("start", items[1])
        self.assertEqual([items[0]["start"], items[2]["start"]], [0.1, 0.4])

    def test_different_token_spelling_keeps_time_without_duplicate_display_text(self):
        word = dict(word="臺灣", start=0.1, end=0.4, probability=0.9, trusted=True)
        raw = dict(text="台湾。", segments=[dict(words=[word], start=0.1, end=0.5, text="台湾。")])
        self.assertEqual(adapter.owned_items(raw, 0, 0, 1), [
            dict(text="臺灣", displayText="台湾。", start=0.1, end=0.4, confidence=0.9, trusted=True),
        ])

    def test_untimed_prefix_stays_with_the_next_word_at_window_boundary(self):
        words = [dict(word="甲", start=0.8, end=0.9, probability=0.7, trusted=True),
                 dict(word="丙。", start=1.2, end=1.5, probability=0.8, trusted=True)]
        raw = dict(text="乙甲丙。", segments=[dict(words=words, start=0.7, end=1.6, text="乙甲丙。")])
        self.assertEqual([item["text"] for item in adapter.owned_items(raw, 59, 59, 60)], ["乙", "甲"])
        self.assertEqual([item["text"] for item in adapter.owned_items(raw, 59, 60, 61)], ["丙。"])

    def test_spelling_fallback_keeps_its_word_time_in_the_same_window(self):
        word = dict(word="臺灣", start=1.1, end=1.3, probability=0.9, trusted=True)
        raw = dict(text="台湾。", segments=[dict(words=[word], start=0.1, end=1.3, text="台湾。")])
        self.assertEqual(adapter.owned_items(raw, 59, 59, 60), [])
        self.assertEqual(adapter.owned_items(raw, 59, 60, 61), [
            dict(text="臺灣", displayText="台湾。", start=60.1, end=60.3, confidence=0.9, trusted=True),
        ])

    def test_word_trust_comes_from_the_analyzer_and_is_never_assumed(self):
        words = [dict(word="甲", start=0.1, end=0.2, probability=0.7, trusted=True),
                 dict(word="乙", start=0.2, end=0.3, probability=0.7, trusted=False),
                 dict(word="丙", start=0.3, end=0.4, probability=0.7)]
        raw = dict(text="甲乙丙", segments=[dict(words=words, start=0.1, end=0.4, text="甲乙丙")])
        self.assertEqual([item["trusted"] for item in adapter.owned_items(raw, 0, 0, 1)], [True, False, False])

    def test_uncovered_speech_is_what_no_padded_word_covers(self):
        pad = adapter.COVER_PAD
        words = [dict(word="甲", start=1.0, end=1.5, probability=0.9, trusted=True),
                 dict(word="乙", start=2.5, end=3.0, probability=0.9, trusted=True),
                 dict(word="丙", start=3.0 + 2 * pad + 0.1, end=3.6, probability=0.9, trusted=True)]
        raw = dict(text="", segments=[dict(words=words, start=1.0, end=3.6, text="")],
                   speechIntervals=[dict(start=0.5, end=4.0), dict(start=10.0, end=10.5)])
        spans = [(round(s["start"], 3), round(s["end"], 3)) for s in adapter.uncovered_speech(raw, 59, 59, 120)]
        # 甲前 0.38 秒、甲乙之间 0.76 秒、丙后 0.28 秒、整段没有词的那一段；乙丙之间只剩 0.1 秒，不到 UNCOVERED_SHORTEST。
        self.assertEqual(spans, [(59.5, 59.88), (60.62, 61.38), (62.72, 63.0), (69.0, 69.5)])
        # 只报这一块主窗口里的。
        clipped = [(round(s["start"], 3), round(s["end"], 3)) for s in adapter.uncovered_speech(raw, 59, 60, 62)]
        self.assertEqual(clipped, [(60.62, 61.38)])

    def test_silences_are_quiet_stretches_under_the_window_speech_level_or_the_floor(self):
        speech, quiet, noise = -20.0, -20.0 - adapter.SILENCE_BELOW_SPEECH - 1, -20.0 - adapter.SILENCE_BELOW_SPEECH + 1
        shortest = round(adapter.SILENCE_SHORTEST * 100)
        levels = ([speech] * 100 + [quiet] * shortest + [speech] * 100 + [quiet] * (shortest - 1) + [speech] * 50
                  + [noise] * 30 + [speech] * 20)
        spans = [(round(s["start"], 3), round(s["end"], 3)) for s in adapter.silences(levels, 59, 59, 120)]
        # 只有够长、又比这一块说话的音量低够多的那段；短的、只低 24 dB 的底噪不算。
        self.assertEqual(spans, [(60.0, 60.12)])
        # 先在整个窗口上量长短，再截到主窗口：跨在主窗口边上的照报它在里面的那部分。
        clipped = [(round(s["start"], 3), round(s["end"], 3)) for s in adapter.silences(levels, 59, 60.05, 62)]
        self.assertEqual(clipped, [(60.05, 60.12)])
        # 一块全是底噪（没人说话）：相对门限跟着掉下去，绝对下限兜住，整块都是静音。
        floor = [adapter.SILENCE_FLOOR - 5] * 30
        self.assertEqual([(s["start"], s["end"]) for s in adapter.silences(floor, 0, 0, 1)], [(0, 0.3)])
        self.assertEqual(adapter.silences([], 0, 0, 1), [])


def check_real_dependencies(models):
    from offline import install
    install(jsonl=True)
    import mlx_whisper
    import numpy as np
    assert callable(mlx_whisper.transcribe)
    assert adapter.worker.voice_intervals(np.zeros(512, dtype=np.float32), models / "silero_vad.onnx") == []
    assert not (Path.home() / "Library/Application Support/Microsoft/DeveloperTools/.onnxruntime").exists()
    print("MLX Whisper import and ONNX Silero inference passed with a fresh HOME")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--real-dependencies"]:
        check_real_dependencies(Path(sys.argv[2]))
    else:
        unittest.main()
