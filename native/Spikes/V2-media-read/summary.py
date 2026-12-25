# V2 media-read: one-page summary of the JSON results written by run.sh.
# Usage: python3 -I summary.py <results dir>
# (ASCII-only source on purpose: the machine's python3.9 chokes on long CJK lines.)
import glob
import json
import os
import statistics
import sys

d = sys.argv[1]


def load(pattern):
    out = []
    for p in sorted(glob.glob(os.path.join(d, pattern))):
        with open(p) as f:
            j = json.load(f)
        j["_name"] = os.path.basename(p)
        out.append(j)
    return out


def med(xs):
    xs = [x for x in xs if isinstance(x, (int, float))]
    return round(statistics.median(xs), 1) if xs else None


def rng(xs):
    xs = [x for x in xs if isinstance(x, (int, float))]
    return "%s-%s" % (round(min(xs), 1), round(max(xs), 1)) if xs else "-"


print(open(os.path.join(d, "env.txt")).read().strip())
for r in load("decode-*.json"):
    print("[ctx] %s: sequential decode %s fps, first frame %s ms %s"
          % (r["_name"], r.get("decode_fps"), r.get("first_frame_ms"), r.get("error", "")))
print()

for label, pat in (("cold (page cache evicted)", "open-cold-*.json"), ("warm", "open-warm-*.json")):
    runs = load(pat)
    errs = [r["_name"] for r in runs if "error" in r]
    ff = [r.get("open_to_first_frame_ms") for r in runs]
    print("[1] open->first frame, %s: median %s ms, range %s ms, n=%d %s"
          % (label, med(ff), rng(ff), len(runs), ("ERRORS " + ",".join(errs)) if errs else ""))
for r in load("read-*.json") + load("open-*.json"):
    if "error" in r:
        print("[5] %s ERROR %s" % (r["_name"], r["error"]))
        continue
    print("[5] %s: read %.2f MB to first frame, %.2f MB incl. 2 s idle, of %.0f MB file (%.3f%%); "
          "file pages newly cached %.2f MB; counter calibration %s MB read -> %s MB counted"
          % (r["_name"], r["disk_read_mb_to_first_frame"], r["disk_read_mb_plus_2s_idle"], r["file_bytes"] / 1048576,
             r["read_share_of_file_pct"], r["cache_new_mb_plus_2s_idle"], r.get("calibration_read_mb"),
             r.get("calibration_counter_mb")))
print()

for r in load("play-*.json"):
    if "error" in r:
        print("[2] %s ERROR %s" % (r["_name"], r["error"]))
        continue
    cuts = "; ".join("cut@%.2fs exp %d got %d drop %d hiccup %.1fms" % (
        w["cut_at_s"], w["expected"], w["delivered"], w["dropped"], w["hiccup_ms_max"]) for w in r["cut_windows_1s"])
    print("[2] %s: expected %d delivered %d dropped %d unexpected %d late>1f %d | late p99 %.1f ms, max hiccup %.1f ms, wall %.2fs | %s"
          % (r["_name"], r["expected_frames"], r["delivered_frames"], r["dropped_frames"], r["unexpected_delivered"],
             r["late_over_1_frame"], r["late_ms_p99"], r["hiccup_ms_max"], r["wall_s_to_reach_end"], cuts))
print()

for r in load("scrub-*.json"):
    if "error" in r:
        print("[3] %s ERROR %s" % (r["_name"], r["error"]))
        continue
    for x in r["runs"]:
        print("[3] %s | %s | %s: new pictures/s %.1f (per second %s, min %d), exact-frame/s %.1f, seeks %d/%d done, settle %.0f ms"
              % (r["_name"], x["drag"], x["seek"], x["new_pictures_per_s"], x["new_pictures_per_s_each"],
                 x["new_pictures_per_s_min"], x["exact_frame_pictures_per_s"], x["seeks_completed"], x["seeks_started"],
                 x["settle_after_release_ms"]))
print()

for r in load("hdr-*.json"):
    if "error" in r:
        print("[4] %s ERROR %s" % (r["_name"], r["error"]))
        continue
    c = r["rgb_hlg2020_compare"]
    print("[4] %s: transfer=%s primaries=%s matrix=%s hdr_characteristic=%s | decoded buffer transfer=%s"
          % (r["_name"], r["fd_transfer_function"], r["fd_color_primaries"], r["fd_ycbcr_matrix"],
             r["track_contains_hdr_video"], r["decoded_buffer_color_attachments"].get("CVImageBufferTransferFunction", "-")))
    print("    Y'CbCr vs ffmpeg: psnr %s, identical %.2f%% (ffmpeg frame #%d)"
          % (r["yuv_psnr_db"], r["yuv_identical_pct"], r["ffmpeg_frame_index_matched"]))
    print("    preview R'G'B' (BT.2020/HLG) vs ffmpeg: dE_ITP mean %.2f p99 %.2f max %.1f, psnr %.1f dB, >1: %.2f%%"
          % (c["delta_e_itp_mean"], c["delta_e_itp_p99"], c["delta_e_itp_max"], c["psnr_db"] if isinstance(c["psnr_db"], float) else 999,
             c["pct_pixels_de_over_1"]))
