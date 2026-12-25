#!/usr/bin/env python3
"""Offline analysis worker. Node supplies only registered, derived PCM audio.
The ONNX recurrent state layout follows Silero's MIT-licensed model interface.
No package or weight download is performed by this process.
"""
import argparse
import contextlib
import hashlib
import importlib.metadata
import json
import math
import platform
import sys
import wave
from pathlib import Path

if __name__ == '__main__':
    from offline import install
    install(jsonl=False)

HERE = Path(__file__).resolve().parent
LOCK = json.loads((HERE / 'models.lock.json').read_text())

class AnalysisError(Exception):
    def __init__(self, code, message):
        self.code = code
        super().__init__(message)

def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for block in iter(lambda: f.read(8 * 1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()

def model_issues(models, manifest, verify=False):
    """Report missing or invalid fixed model files without reading outside models."""
    if not isinstance(manifest, dict):
        return [{'path': 'installed.json', 'reason': 'manifest_missing_or_invalid'}]
    issues = []
    if manifest.get('schemaVersion') != 1:
        issues.append({'path': 'installed.json', 'reason': 'unsupported_schema'})
    for key, expected in {'whisperRevision': LOCK['whisper']['revision'], 'vadRevision': LOCK['vad']['revision']}.items():
        if manifest.get(key) != expected:
            issues.append({'path': 'installed.json', 'reason': 'revision_mismatch', 'field': key})
    entries = manifest.get('files')
    required = {'whisper/config.json', 'whisper/weights.npz', 'silero_vad.onnx'}
    if not isinstance(entries, list):
        return issues + [{'path': 'installed.json', 'reason': 'invalid_file_list'}]
    names = [entry.get('path') for entry in entries if isinstance(entry, dict)]
    if len(names) != len(entries) or len(names) != len(required) or set(str(name) for name in names) != required:
        issues.append({'path': 'installed.json', 'reason': 'fixed_file_set_mismatch'})
    for name in sorted(required):
        matches = [entry for entry in entries if isinstance(entry, dict) and entry.get('path') == name]
        if len(matches) != 1:
            issues.append({'path': name, 'reason': 'missing_or_duplicate_manifest_entry'})
            continue
        entry = matches[0]
        target = (models / name).resolve()
        if not target.is_relative_to(models.resolve()):
            issues.append({'path': name, 'reason': 'outside_model_directory'})
            continue
        try:
            if not target.is_file():
                issues.append({'path': name, 'reason': 'file_missing'})
            elif target.stat().st_size != entry.get('bytes'):
                issues.append({'path': name, 'reason': 'size_mismatch'})
            elif verify and digest(target) != entry.get('sha256'):
                issues.append({'path': name, 'reason': 'sha256_mismatch'})
        except OSError as error:
            issues.append({'path': name, 'reason': 'file_unreadable', 'error': str(error)})
    return issues

def diagnose(models, verify=False, compute=False):
    installed, missing = {}, []
    for package in ['mlx-whisper', 'onnxruntime', 'numpy', 'huggingface-hub']:
        try:
            installed[package] = importlib.metadata.version(package)
        except importlib.metadata.PackageNotFoundError:
            missing.append(package)
    for line in (HERE/'requirements.lock').read_text().splitlines():
        if '==' in line and not line.lstrip().startswith('#'):
            name, expected = line.strip().split('==', 1)
            if name in installed and installed[name] != expected:
                missing.append(name+'=='+expected+' (installed '+installed[name]+')')
    manifest_path = models / 'installed.json'
    try:
        manifest = json.loads(manifest_path.read_text())
    except (OSError, ValueError):
        manifest = None
    if platform.system() != 'Darwin' or platform.machine() != 'arm64':
        return {'ready': False, 'state': 'unsupported_platform', 'error': {'code': 'ANALYSIS_PLATFORM_UNSUPPORTED', 'message': '固定转写环境需要 Apple Silicon macOS。'}}
    issues = model_issues(models, manifest, verify)
    weights_valid = not issues
    state = 'ready' if not missing and weights_valid else 'dependency_missing' if missing else 'model_missing'
    compute_info = {'checked': False}
    if state == 'ready' and compute:
        try:
            import mlx.core as mx
            if not mx.metal.is_available():
                raise RuntimeError('Metal device unavailable')
            mx.eval(mx.array([1.0, 2.0]) + 1.0)
            info = mx.device_info()
            compute_info = {'checked': True, 'available': True, 'name': info.get('device_name', 'Apple Silicon Metal')}
        except Exception as error:
            state = 'compute_unavailable'
            compute_info = {'checked': True, 'available': False, 'reason': str(error)}
    return {'ready': state == 'ready', 'state': state, 'compute': compute_info, 'platform': platform.platform(), 'python': platform.python_version(), 'packages': installed, 'missingPackages': missing, 'modelsVerified': weights_valid, 'modelIssues': issues, 'integrity': 'sha256' if verify else 'installed-manifest-and-file-size', 'model': LOCK['whisper'], 'vad': LOCK['vad'], 'manifestHash': digest(manifest_path) if manifest_path.exists() else None, 'recovery': None if state == 'ready' else '从有 Metal 访问权限的本机终端启动服务，然后继续任务。' if state == 'compute_unavailable' else '运行 node scripts/setup-local-analysis.mjs --install，完成后继续任务。'}

def voice_intervals(samples, model_file):
    import numpy as np
    import onnxruntime as ort
    options = ort.SessionOptions()
    options.intra_op_num_threads = 1
    options.inter_op_num_threads = 1
    session = ort.InferenceSession(str(model_file), sess_options=options, providers=['CPUExecutionProvider'])
    recurrent = np.zeros((2, 1, 128), dtype=np.float32)
    context = np.zeros((1, 64), dtype=np.float32)
    probabilities = []
    for i in range(0, len(samples), 512):
        chunk = samples[i:i+512]
        if len(chunk) < 512:
            chunk = np.pad(chunk, (0, 512-len(chunk)))
        joined = np.concatenate([context, chunk.reshape(1, 512)], axis=1)
        probability, recurrent = session.run(None, {'input': joined, 'state': recurrent, 'sr': np.asarray(16000, dtype=np.int64)})
        context = joined[:, -64:]
        probabilities.append(float(probability.reshape(-1)[0]))
    intervals, start, silence = [], None, None
    for index, probability in enumerate(probabilities):
        time = index * 512 / 16000
        if probability >= 0.5:
            if start is None:
                start = time
            silence = None
        elif start is not None and probability < 0.35:
            if silence is None:
                silence = time
            if time - silence >= 0.3:
                if silence - start >= 0.25:
                    intervals.append({'start': max(0, start-0.03), 'end': min(len(samples)/16000, silence+0.03)})
                start, silence = None, None
    if start is not None:
        end = len(samples)/16000
        if end - start >= 0.25:
            intervals.append({'start': max(0, start-0.03), 'end': end})
    # Merge padded neighbours; never turn a gap into a deletion here.
    merged = []
    for item in intervals:
        if merged and item['start'] <= merged[-1]['end']:
            merged[-1]['end'] = max(merged[-1]['end'], item['end'])
        else:
            merged.append(item)
    return merged

def coverage_for(words, interval):
    pieces = sorted([(max(interval['start'], w['start']-.12), min(interval['end'], w['end']+.12)) for w in words if w['end']+.12 > interval['start'] and w['start']-.12 < interval['end']])
    cursor, total, gap = interval['start'], 0.0, 0.0
    for lo, hi in pieces:
        if hi <= cursor:
            continue
        gap = max(gap, lo-cursor)
        total += hi-max(cursor, lo)
        cursor = hi
    duration = interval['end']-interval['start']
    gap = max(gap, interval['end']-cursor)
    ratio = total/duration
    return {'start': interval['start'], 'end': interval['end'], 'ratio': ratio, 'maxUncoveredSeconds': gap, 'covered': duration < .5 or ratio >= .6 and gap <= 1.0}

def analyze(audio, models, recognizing=lambda: None):
    health = diagnose(models)
    if not health['ready']:
        raise AnalysisError('ANALYSIS_DEPENDENCY_MISSING', health.get('error', {}).get('message', health['recovery']))
    import numpy as np
    with wave.open(str(audio), 'rb') as f:
        if f.getnchannels() != 1 or f.getframerate() != 16000 or f.getsampwidth() != 2:
            raise AnalysisError('ANALYSIS_PCM_INVALID', '分析工作器仅接收 16kHz 单声道 PCM16 派生音频。')
        samples = np.frombuffer(f.readframes(f.getnframes()), dtype='<i2').astype(np.float32) / 32768.0
    duration = len(samples)/16000
    if len(samples) == 0 or len(samples) > 63 * 16000:
        raise AnalysisError('ANALYSIS_PCM_INVALID', '分析块为空或超过固定窗口。')
    intervals = voice_intervals(samples, models / 'silero_vad.onnx')
    waveform = [{'time': i/16000, 'peak': float(np.max(np.abs(samples[i:i+1600])))} for i in range(0, len(samples), 1600)]
    if not intervals:
        return {'text': '', 'segments': [], 'speechIntervals': [], 'waveform': waveform, 'vadVerified': True, 'timingTrust': 'untrusted', 'analyzerEvidence': {'modelManifestHash': health['manifestHash'], 'state': 'no_speech'}}
    import mlx_whisper
    recognizing()
    def transcribe(values):
        with contextlib.redirect_stdout(sys.stderr):
            return mlx_whisper.transcribe(values, path_or_hf_repo=str(models/'whisper'), language='zh', word_timestamps=True, temperature=0.0, condition_on_previous_text=False, verbose=False)
    # Share the existing coverage-repair budget; invalid timing gets no extra calls.
    repair_limit, repair_pad = 8, .2
    timing_audit, normalize_calls = [], 0
    def audit_number(value):
        # JSON cannot encode NaN/Infinity. Preserve their raw spelling for audit.
        if isinstance(value, (str, int)) or isinstance(value, float) and math.isfinite(value):
            return value
        return repr(value)
    def normalize(result, offset=0.0):
        nonlocal normalize_calls
        call = normalize_calls
        normalize_calls += 1
        segments = []
        for si, segment in enumerate(result.get('segments', [])):
            words, trusted, invalid_ids = [], True, []
            start, end = float(segment.get('start', 0))+offset, float(segment.get('end', 0))+offset
            for wi, word in enumerate(segment.get('words', [])):
                raw_start, raw_end = word.get('start', -1), word.get('end', -1)
                try:
                    lo, hi = float(raw_start)+offset, float(raw_end)+offset
                except (TypeError, ValueError, OverflowError):
                    lo, hi = float('nan'), float('nan')
                reasons = []
                if not math.isfinite(lo) or not math.isfinite(hi):
                    reasons.append('nonfinite')
                else:
                    if lo < 0 or hi > duration+.1:
                        reasons.append('out_of_bounds')
                    if hi <= lo:
                        reasons.append('nonpositive')
                if reasons:
                    # A usable point belongs to its VAD; otherwise retain the
                    # enclosing segment's possible VADs without inventing a time.
                    usable = math.isfinite(lo) and math.isfinite(hi) and 0 <= lo <= duration and 0 <= hi <= duration
                    left, right = (min(lo, hi), max(lo, hi)) if usable else (start, end)
                    vads = [i for i, v in enumerate(intervals) if math.isfinite(left) and math.isfinite(right) and left < v['end']+.15 and right >= v['start']-.15]
                    invalid_ids.append(len(timing_audit))
                    timing_audit.append({'callIndex': call, 'segmentIndex': si, 'wordIndex': wi,
                        'rawStart': audit_number(raw_start), 'rawEnd': audit_number(raw_end),
                        'start': audit_number(lo), 'end': audit_number(hi), 'offset': offset,
                        'text': str(word.get('word', '')), 'segment': {'text': str(segment.get('text', '')), 'start': audit_number(start), 'end': audit_number(end)},
                        'vadIntervals': [{'index': i, **intervals[i]} for i in vads],
                        'reasons': reasons, 'repaired': False})
                    trusted = False
                    continue
                if not any(lo < v['end']+.15 and hi > v['start']-.15 for v in intervals):
                    trusted = False
                probability = float(word.get('probability', 0))
                words.append({'word': str(word.get('word', '')), 'start': lo, 'end': min(duration, hi), 'probability': probability if math.isfinite(probability) else 0})
            if not words and segment.get('text', '').strip():
                trusted = False
            segments.append({'text': str(segment.get('text', '')), 'start': start, 'end': end,
                'words': words, '_trusted': trusted, '_invalidIds': invalid_ids,
                '_rawWords': ''.join(str(w.get('word', '')) for w in segment.get('words', [])) or str(segment.get('text', ''))})
        return segments
    segments = normalize(transcribe(samples))
    first_words = [w for segment in segments for w in segment['words']]
    missing = [v for v in intervals if not coverage_for(first_words, v)['covered']]
    invalid_vads = {v['index'] for item in timing_audit for v in item['vadIntervals']}
    targets = [v for i, v in enumerate(intervals) if v in missing or i in invalid_vads]
    repairs = []
    compact = lambda text: ''.join(text.split())
    def word_order_ok(words):
        ordered = sorted(words, key=lambda w: (w['start'], w['end']))
        return all(b['start'] >= a['end']-.05 for a, b in zip(ordered, ordered[1:]))
    for interval in targets:
        words = [w for segment in segments for w in segment['words']]
        affected_ids = {i for segment in segments for i in segment['_invalidIds']}
        invalid_here = [i for i in affected_ids if any(v['start'] == interval['start'] and v['end'] == interval['end'] for v in timing_audit[i]['vadIntervals'])]
        if not invalid_here and coverage_for(words, interval)['covered']:
            continue
        if len(repairs) >= repair_limit:
            break
        # Replace complete observed segments, not a text fragment. Expand to
        # include intersecting neighbours so padding cannot duplicate/drop them.
        lo, hi = max(0, interval['start']-repair_pad), min(duration, interval['end']+repair_pad)
        affected = []
        while True:
            selected = [s for s in segments if any(i in invalid_here for i in s['_invalidIds']) or
                math.isfinite(s['start']) and math.isfinite(s['end']) and s['start'] < hi and s['end'] > lo or
                any(w['start'] < hi and w['end'] > lo for w in s['words'])]
            bounds = [t for s in selected for t in [s['start'], s['end'], *[t for w in s['words'] for t in (w['start'], w['end'])]]]
            finite = [t for t in bounds if math.isfinite(t)]
            new_lo, new_hi = max(0, min([lo, *finite])), min(duration, max([hi, *finite]))
            affected = selected
            if (new_lo, new_hi) == (lo, hi):
                break
            lo, hi = new_lo, new_hi
        replacement = normalize(transcribe(samples[round(lo*16000):round(hi*16000)]), lo)
        keep = [s for s in segments if not any(s is a for a in affected)]
        candidate_words = [w for s in replacement for w in s['words']]
        all_words = [w for s in keep+replacement for w in s['words']]
        failures = []
        if not replacement or not candidate_words or not all(s['_trusted'] for s in replacement):
            failures.append('replacement_untrusted')
        if any(w['start'] < lo or w['end'] > hi for w in candidate_words):
            failures.append('outside_repair_window')
        if not word_order_ok(all_words):
            failures.append('word_overlap')
        if any(not coverage_for(all_words, v)['covered'] for v in intervals if v['start'] < hi and v['end'] > lo):
            failures.append('speech_coverage')
        original_text = compact(''.join(s['_rawWords'] for s in sorted(affected, key=lambda s: s['start'])))
        new_text = compact(''.join(w['word'] for w in sorted(candidate_words, key=lambda w: (w['start'], w['end']))))
        # Timing-only repair must preserve the complete original word sequence,
        # including repetitions. Coverage repair may add words but never erase
        # the sequence already observed (including invalid-timestamp words).
        if invalid_here:
            retained = original_text == new_text
        else:
            cursor = iter(new_text)
            retained = all(any(c == expected for c in cursor) for expected in original_text)
        if not retained:
            failures.append('original_text_not_preserved')
        accepted = not failures
        repairs.append({'sourceStart': lo, 'sourceEnd': hi,
            'reason': 'invalid_word_timing' if invalid_here else 'vad_speech_without_word_coverage',
            'accepted': accepted, 'rejectionReasons': failures,
            'invalidWordIds': invalid_here})
        if accepted:
            for s in affected:
                for i in s['_invalidIds']:
                    timing_audit[i]['repaired'] = True
            segments = keep+replacement
    segments.sort(key=lambda segment: segment['start'])
    words = [w for segment in segments for w in segment['words']]
    coverage = [coverage_for(words, v) for v in intervals]
    trusted = all(s['_trusted'] for s in segments) and all(c['covered'] for c in coverage)
    for segment in segments:
        # Native S11: keep the segment verdict on every word so one bad segment
        # does not make the rest of the window undeletable.
        for word in segment['words']:
            word['trusted'] = segment['_trusted']
        for key in ('_trusted', '_invalidIds', '_rawWords'):
            segment.pop(key, None)
    return {'text': ''.join(s['text'] for s in segments), 'segments': segments, 'speechIntervals': intervals, 'waveform': waveform, 'vadVerified': True, 'timingTrust': 'word_aligned' if trusted and words else 'untrusted', 'timingAudit': {'schemaVersion': 1, 'invalidWords': timing_audit, 'repairLimit': repair_limit}, 'analyzerEvidence': {'modelManifestHash': health['manifestHash'], 'packages': health['packages'], 'language': 'zh', 'precision': 'float16', 'temperature': 0, 'speechCoverage': coverage, 'localRepairCalls': repairs, 'repairLimitReached': len(missing)>8}}

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--models', type=Path, required=True)
    parser.add_argument('--audio', type=Path)
    parser.add_argument('--diagnose', action='store_true')
    parser.add_argument('--verify', action='store_true')
    parser.add_argument('--compute', action='store_true')
    args = parser.parse_args()
    try:
        value = diagnose(args.models.resolve(), args.verify, args.compute) if args.diagnose else analyze(args.audio.resolve(), args.models.resolve())
        print(json.dumps(value, ensure_ascii=False, allow_nan=False))
    except Exception as error:
        print(json.dumps({'error': {'code': getattr(error, 'code', 'ANALYSIS_WORKER_FAILED'), 'message': str(error)}}, ensure_ascii=False))
        return 1
    return 0

if __name__ == '__main__':
    sys.exit(main())
