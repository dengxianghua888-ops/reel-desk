#!/usr/bin/env -S /usr/bin/python3 -I -B
"""Item 11 batch. From the approved producer checkout, supply --batch-id, --commit and --tree.

Writes a fresh .local-ci/reports/item11-<batch-id>/ with the direct child's raw
streams and wait status, original manifest and ZIP bytes, receipt and meter output.
"""
import argparse
import hashlib
import json
import os
import re
import runpy
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

DRIVER = Path(__file__).resolve().with_name("measure-package-size.py")
meter = SimpleNamespace(**runpy.run_path(str(DRIVER)))


def save_json(path, value):
    raw = (json.dumps(value, ensure_ascii=False) + "\n").encode()
    with path.open("xb") as stream:
        stream.write(raw)
    return meter.sha(raw)


def capture(argv, cwd, evidence, name):
    with (evidence / (name + ".stdout")).open("xb") as out, (evidence / (name + ".stderr")).open("xb") as err:
        with subprocess.Popen(argv, cwd=cwd, stdin=subprocess.DEVNULL, stdout=out, stderr=err) as child:
            rc = child.wait()
    save_json(evidence / (name + ".json"), dict(argv=list(map(str, argv)), pid=child.pid, returncode=rc))
    return rc


def bind_package(evidence, batch, commit, tree, rc):
    stdout = meter.read_bytes(evidence / "producer.stdout", 4096)
    manifest = Path(os.fsdecode(stdout.removesuffix(b"\n")))
    root = meter.manifest_root(manifest)
    meter.require(stdout == os.fsencode(manifest) + b"\n", "需要生产进程的唯一原始清单路径")
    raw = meter.read_bytes(manifest, 256 * 1024)
    m = json.loads(raw, object_pairs_hook=meter.unique, parse_int=meter.receipt_integer)
    z = m["zip"]
    meter.require(z["source_commit"] == commit and m["tree"] == tree, "封装结果与批次固定提交不符")
    archive = Path(z["path"])
    meter.require(archive.parent == root / "package" and archive.name == z["filename"]
                  and archive.suffix == ".zip", "ZIP 与本次封装目录不符")
    with (evidence / "manifest.json").open("xb") as copy:
        copy.write(raw)
    h = hashlib.sha256()
    partial = evidence / "release.zip.partial"
    with meter.opened(archive) as src, partial.open("xb") as dst:
        size = os.fstat(src.fileno()).st_size
        meter.require(type(z["bytes"]) is int and 0 < size == z["bytes"] <= meter.MAX_ARCHIVE, "归档 ZIP 长度不符")
        left = size
        while left:
            chunk = src.read(min(meter.MIB, left))
            meter.require(chunk, "归档 ZIP 提前结束")
            h.update(chunk)
            dst.write(chunk)
            left -= len(chunk)
        meter.require(not src.read(1) and h.hexdigest() == z["sha256"], "归档 ZIP 摘要不符")
    partial.rename(evidence / "release.zip")
    receipt = evidence / "receipt.json"
    receipt_sha = save_json(receipt, dict(batch_id=batch, producer_exit=rc, producer_stdout=stdout.decode(),
                                          commit=commit, tree=tree, zip_sha256=h.hexdigest(), manifest_sha256=meter.sha(raw)))
    return dict(batch_id=batch, commit=commit, tree=tree, manifest=str(manifest), receipt=str(receipt),
                receipt_sha256=receipt_sha, zip_sha256=h.hexdigest())


def failed_result(batch, error):
    return (json.dumps(dict(batch_id=batch, item11=None, status="failed", error=str(error)),
                       ensure_ascii=False) + "\n").encode()


def collect(evidence, batch, commit, tree, argv, cwd):
    save_json(evidence / "batch.json", dict(batch_id=batch, commit=commit, tree=tree))
    rc = capture(argv, cwd, evidence, "producer")
    if rc:
        raise ValueError(f"封装进程退出 {rc}")
    expected = bind_package(evidence, batch, commit, tree, rc)
    command = [sys.executable, "-I", "-B", DRIVER]
    for key, value in expected.items():
        command.extend(["--" + key.replace("_", "-"), value])
    rc = capture(command, cwd, evidence, "meter")
    if rc:
        return failed_result(batch, f"计量器退出 {rc}"), rc
    raw = meter.read_bytes(evidence / "meter.stdout", 65536)
    meter.require(raw.endswith(b"\n") and len(raw.splitlines()) == 1, "计量器未交出单行结果")
    answer = json.loads(raw, object_pairs_hook=meter.unique, parse_int=meter.receipt_integer)
    for key, value in expected.items():
        field = "producer_receipt" if key == "receipt" else key
        meter.require(answer[field] == value, "计量结果与本批回执不符")
    meter.require(answer.get("status") != "failed", "计量器报告失败")
    for name, limit in (("compressed", 10), ("unpacked", 25)):
        metric = answer["item11"][name]
        meter.require(metric == meter.metric(metric["bytes"], limit), "计量结果中的体积记录无效")
    return raw, rc


def run_batch(evidence, batch, commit, tree, argv, cwd):
    try:
        raw, rc = collect(evidence, batch, commit, tree, argv, cwd)
    except Exception as exc:
        raw = failed_result(batch, exc)
        rc = 1
    with (evidence / "result.json").open("xb") as result:
        result.write(raw)
    return raw, rc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("batch-id", "commit", "tree"):
        parser.add_argument("--" + name, required=True)
    a = parser.parse_args()
    try:
        meter.require(sys.flags.isolated and sys.dont_write_bytecode and
                      Path(os.environ["TMPDIR"]) == meter.SITE / "tmp", "需要外盘 temp-env.sh 和 python3 -I -B")
        meter.require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,95}", a.batch_id), "批次 ID 无效")
        git_env = dict(PATH="/usr/bin:/bin", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
                       GIT_NO_REPLACE_OBJECTS="1", GIT_OPTIONAL_LOCKS="0")
        repo = Path.cwd()
        meter.require(meter.SITE.parent in repo.parents, "需要外盘项目下的封装检出")
        refs = subprocess.check_output(["/usr/bin/git", "rev-parse", "--show-toplevel", "HEAD", "HEAD^{tree}"],
                                       cwd=repo, env=git_env)
        meter.require(refs.decode().splitlines() == [str(repo), a.commit, a.tree], "当前检出与指定 commit/tree 不符")
        producer = repo / "native/scripts/night-package.sh"
        meter.require(producer.is_file() and not producer.is_symlink(), "本检出缺正式夜包入口")
        git = ["/usr/bin/git", "-c", "core.fsmonitor=false"]
        subprocess.run([*git, "ls-files", "--error-unmatch", "--", producer.relative_to(repo)],
                       cwd=repo, env=git_env, stdout=subprocess.DEVNULL, check=True)
        dirty = subprocess.check_output([*git, "status", "--porcelain", "--", "native/scripts"], cwd=repo, env=git_env)
        meter.require(not dirty, "夜包入口或其脚本尚有未提交改动")
        parent = meter.SITE / "reports"
        meter.require(parent.resolve(strict=True) == parent and parent.stat().st_dev == (meter.SITE/"tmp").stat().st_dev,
                      "批次归档根不在指定外盘")
        evidence = parent / ("item11-" + a.batch_id)
        evidence.mkdir(mode=0o700)
        raw, rc = run_batch(evidence, a.batch_id, a.commit, a.tree, [producer], repo)
        sys.stdout.buffer.write(raw)
        return rc
    except Exception as exc:
        print(json.dumps(dict(batch_id=a.batch_id, item11=None, status="failed", error=str(exc)), ensure_ascii=False))
        return 1


if __name__ == "__main__":
    sys.exit(main())
