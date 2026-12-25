"""Create Mandarin fixtures and score the real offline Workers path."""
from array import array
from difflib import SequenceMatcher
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from time import monotonic
import unicodedata
import wave

RATE = 16_000
WORDS = "苹果 火车 天空 河流 足球 相机 冰箱 蜜蜂 星星 海豚 公园 图书 森林 雨伞 铅笔 书包".split()
PASSAGES = [
    "早上我比闹钟早醒了一会儿。窗外还没有亮，楼下的面包店已经开始烤第一炉面包。我先去厨房烧水，再把昨天没看完的书放进背包。出门的时候，路口正好有一辆公交车停下来。我没有赶过去，因为下一班车只要等几分钟。那几分钟里，我发现对面的梧桐树已经变黄了。",
    "我们这周试着用一张纸记录每次会议的决定。负责主持的人先说今天有哪些事情必须定下来。等大家都说完，记录的人读一遍结论，请大家指出有歧义的地方。以前会后一周才发现的分歧，有两次在散会之前就解决了。还有一件事超过了时间，我们给它约了一个更短的后续会议。",
    "旧相机里找到了小时候拍的照片。里面的人大半背对镜头，唯一正脸看着我的人是外婆。她一手拿着塑料篮，一手提着刚摘下来的番茄。那天其实没有什么特别的事情，我现在却能清楚记起菜叶沾着水的时候是什么味道。后来我把这张照片洗出来，夹在家里的菜谱后面。",
    "第一遍试做的时候，面团放得离炉口太近，表面很快就硬了，里面却还没有烤熟。第二遍我把烤盘往后挪了一格，又把温度调低一些。厨房的计时器响了以后，我在台面上等了片刻才切开。切面很好看，气孔也比前一遍均匀。我在配方旁边写下温度和位置，下次可以照着做。",
    "我绕着湖慢慢走了一圈，沿路遇到几个刚收起画架的人。他们说下午光线有点强，画上的远处反而显得太浅。我们一起在长椅上坐了一会儿，等太阳落到树后。水面那条亮线慢慢向岸边移动。远处的船也收起了帆。离开之前，我拍了一段短视频，留住最后那几分钟的声音。",
    "这次整理书架时，我先把读了一半的书摆在一起。平时常翻的工具书留在桌边，其他书按题材放回去。一本地图册撑开后占了半张桌子，里面有张纸条写着多年前旅行的路线。原先想坐船去的那个码头没有开放，我们临时改为沿河步行。走到了傍晚，才在桥边遇到返程的车。",
    "社区花园有一扇矮门，钥匙平时挂在门背后。周末来的新朋友带了一小袋花种，想找块空地撒下去。负责浇水的阿姨指了指墙根，说那里下午晒不到太阳，适合先试一试。我们挖出几小排浅沟，铺上松土，再插上一张写了日期的木牌。过几天会下雨，大家约好雨后再来看看。",
    "准备搬家时，我把最常用的东西最后封箱。每个箱子只写房间名字容易弄混，于是我又补了一行清单。趁等电梯的时候，邻居送来两杯热茶，顺便告诉我小推车还在储物间。天黑以前，我们把书和衣服都搬上了车。最后关门时，我回头看了一眼窗台，新来的住户可能也会在那里种花。",
]


def synthesize(run, voice, text, index):
    aiff = run / f"say-{index}.aiff"
    wav = run / f"say-{index}.wav"
    subprocess.run(["/usr/bin/say", "-v", voice, "-r", "188", "-o", str(aiff), text], check=True)
    subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(aiff), str(wav)], check=True)
    with wave.open(str(wav), "rb") as reader:
        assert (reader.getframerate(), reader.getnchannels(), reader.getsampwidth()) == (RATE, 1, 2)
        frames = reader.readframes(reader.getnframes())
    aiff.unlink()
    wav.unlink()
    return frames


def write_wav(path, pcm):
    with wave.open(str(path), "wb") as handle:
        handle.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        handle.writeframes(pcm)


def word_fixture(run, voice):
    # Strip the voice's leading quiet samples so the reference counts actual sound onset.
    pcm = bytearray(b"\0\0" * (RATE // 2))
    expected = []
    for index, text in enumerate(WORDS):
        frames = synthesize(run, voice, text, index)
        samples = array("h")
        samples.frombytes(frames)
        voiced = [i for i, sample in enumerate(samples) if abs(sample) >= 100]
        if not voiced:
            raise RuntimeError(f"say produced no voiced samples for {text}")
        expected.append({"text": text, "start": len(pcm) / (2 * RATE)})
        pcm.extend(frames[2 * voiced[0]:2 * (voiced[-1] + 1)])
        pcm.extend(b"\0\0" * (RATE * 3 // 5))
    (run / "word-reference.json").write_text(json.dumps(expected, ensure_ascii=False, indent=2))
    write_wav(run / "words.wav", pcm)
    return expected


def long_fixture(run, voice):
    parts = [synthesize(run, voice, text, index) for index, text in enumerate(PASSAGES)]
    pcm, paragraphs = bytearray(), []
    while len(pcm) < 600 * 2 * RATE:
        index = len(paragraphs) % len(parts)
        chunk = parts[index] + b"\0\0" * (RATE // 2)
        if len(pcm) and abs(len(pcm) - 600 * 2 * RATE) < abs(len(pcm) + len(chunk) - 600 * 2 * RATE):
            break
        pcm.extend(chunk)
        paragraphs.append(PASSAGES[index])
    reference = "".join(paragraphs)
    (run / "ten-minute-reference.txt").write_text(reference, encoding="utf-8")
    write_wav(run / "ten-minute.wav", pcm)
    return reference, len(pcm) / 2 / RATE


def normalized(text):
    return "".join(c for c in text.casefold() if unicodedata.category(c)[0] in "LN")


def word_starts(reference, measurement):
    observed, starts = [], []
    for segment in measurement["transcript"]["segments"]:
        for word in segment["words"]:
            text = normalized(word["text"])
            observed.extend(text)
            starts.extend([word["start"] / measurement["ticksPerSecond"]] * len(text))
    target = "".join(normalized(item["text"]) for item in reference)
    matcher = SequenceMatcher(None, target, observed, autojunk=False)
    matching = {a + i: b + i for a, b, count in matcher.get_matching_blocks() for i in range(count)}
    position, scores = 0, []
    for expected in reference:
        length = len(normalized(expected["text"]))
        offset = matching.get(position)
        found = offset is not None and all(matching.get(position + i) == offset + i for i in range(length))
        measured = starts[offset] if found else None
        scores.append(dict(expected, observed=measured,
                           within_200ms=measured is not None and abs(measured - expected["start"]) <= 0.2))
        position += length
    return scores


def char_error_rate(reference, observed):
    reference, observed = normalized(reference), normalized(observed)
    previous = list(range(len(observed) + 1))
    for row, expected in enumerate(reference, 1):
        current = [row]
        for column, actual in enumerate(observed, 1):
            current.append(min(current[-1] + 1, previous[column] + 1,
                               previous[column - 1] + (expected != actual)))
        previous = current
    return previous[-1] / len(reference)


def sha256(file):
    digest = hashlib.sha256()
    with file.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def transcribe(run, config, name):
    media = run / f"{name}.wav"
    work = run / f"{name}-work"
    work.mkdir()
    before = sha256(media)
    with (run / f"{name}.json").open("w") as output, (run / f"{name}.stderr").open("w") as log:
        start = monotonic()
        process = subprocess.run([str(run / "transcribe"), *config, str(media), str(work)], stdout=output, stderr=log)
        seconds = monotonic() - start
    after = sha256(media)
    (run / f"{name}.sha256.json").write_text(json.dumps(dict(before=before, after=after)))
    process.check_returncode()
    return json.loads((run / f"{name}.json").read_text()), seconds, before == after


def main():
    run, python, models, worker, ffmpeg, voice = sys.argv[1:]
    run = Path(run)
    names = subprocess.check_output(["/usr/bin/say", "-v", "?"], text=True)
    if not re.search(rf"^{re.escape(voice)}\s+zh_(CN|TW)\s+", names, re.MULTILINE):
        raise RuntimeError(f"需要已安装的中文语音：{voice}")
    config = [python, models, worker, ffmpeg]
    expected = word_fixture(run, voice)
    reference, duration = long_fixture(run, voice)
    short, short_seconds, short_unchanged = transcribe(run, config, "words")
    long, long_seconds, long_unchanged = transcribe(run, config, "ten-minute")
    words = word_starts(expected, short)
    ratio = sum(word["within_200ms"] for word in words) / len(words)
    cer = char_error_rate(reference, long["text"])
    report = {
        "S-W1": {"pass": ratio >= 0.9, "seconds": short_seconds, "word_start_within_200ms_ratio": ratio, "words": words},
        "S-W2": {"completed": True, "audio_seconds": duration, "character_error_rate": cer,
                 "transcribe_10min_s": long_seconds, "transcribe_peak_rss_mb": long["workerPeakRSSBytes"] / (1024 ** 2)},
        "S-W3": {"pass": short_unchanged and long_unchanged, "words": short_unchanged, "ten_minute": long_unchanged},
    }
    payload = json.dumps(report, ensure_ascii=False, indent=2)
    (run / "acceptance.json").write_text(payload + "\n", encoding="utf-8")
    print(payload)
    return 0 if report["S-W1"]["pass"] and report["S-W3"]["pass"] and normalized(long["text"]) else 1


if __name__ == "__main__":
    sys.exit(main())
