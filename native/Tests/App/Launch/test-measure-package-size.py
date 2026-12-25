"""Run with /usr/bin/python3 -I -B after sourcing the external volume's temp-env.sh."""
import hashlib
import json
import os
import plistlib
import random
import runpy
import shutil
import struct
import subprocess
import sys
import zipfile
from pathlib import Path

DRIVER = Path(__file__).with_name("measure-package-size.py")
TMP = Path("/Volumes/硬盘/剪辑agent/.local-ci/tmp")
BUNDLE = "剪辑Agent.app"
COMMIT = "a" * 40
TREE = "b" * 40
MIB = 1 << 20


def sha(data):
    return hashlib.sha256(data).hexdigest()


def fixture(root):
    pkg = root / "package"
    app = pkg / BUNDLE
    files = ("Info.plist", "MacOS/EditingAgent", "MacOS/editing-agent-bridge", "_CodeSignature/CodeResources",
             "Resources/Skill/SKILL.md", "Resources/zh-Hans.lproj/InfoPlist.strings")
    info = dict(EditingAgentCommit=COMMIT[:8], CFBundleExecutable="EditingAgent",
                CFBundleVersion="0.1.1", LSMinimumSystemVersion="26.0")
    for name in files:
        path = app / "Contents" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        data = b"synthetic\n"
        if name == "Info.plist":
            data = plistlib.dumps(info)
        elif name == "MacOS/EditingAgent":
            data = random.Random(278).randbytes(160 * 1024)
        path.write_bytes(data)

    archive = pkg / ("剪辑Agent-20261212-" + COMMIT[:8] + ".zip")
    subprocess.run(["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive], check=True)
    inventory, members = {}, {}
    for path in app.rglob("*"):
        inventory[path.relative_to(app).as_posix()] = (
            None if path.is_dir() else dict(bytes=path.stat().st_size, sha256=sha(path.read_bytes())))
    with zipfile.ZipFile(archive) as z:
        for item in z.infolist():
            name = item.orig_filename if item.flag_bits & 0x800 else item.orig_filename.encode("cp437").decode("utf8")
            data = z.read(item)
            row = dict(bytes=len(data), sha256=sha(data))
            if name.startswith("__MACOSX/"):
                row["kind"] = "metadata-directory" if name.endswith("/") else "AppleDouble"
                if row["kind"] == "AppleDouble":
                    count, = struct.unpack_from(">H", data, 24)
                    row["appledouble_entries"] = {str(k): n for k, _, n in
                                                  struct.iter_unpack(">III", data[26:26 + 12 * count])}
            else:
                row["kind"] = "directory" if name.endswith("/") else "file"
            members[name.removesuffix("/")] = row
    size = archive.stat().st_size
    expanded = sum(entry["bytes"] for entry in inventory.values() if entry is not None)
    return dict(zip=dict(path=str(archive), filename=archive.name, bytes=size, sha256=sha(archive.read_bytes()),
                         source_commit=COMMIT, version=info["CFBundleVersion"]),
                tree=TREE, configuration="release", argv=["native/scripts/package.sh", "--out", str(pkg)],
                minimum_system="26.0", unpacked_app=str(root/"unpacked"/BUNDLE), zip_members=members,
                app_members=inventory, unpacked_bytes=expanded,
                verified_sha256={p: inventory["Contents/"+p]["sha256"] for p in files},
                signature="codesign --verify --strict --deep", size_report=str(pkg/"size.txt"), log=str(root/"package.log"))


def snapshot(root):
    return [(p, p.stat().st_mtime_ns, None if p.is_dir() else sha(p.read_bytes())) for p in sorted(root.rglob("*"))]


def prepare(root):
    m = fixture(root)
    size, expanded = m["zip"]["bytes"], m["unpacked_bytes"]
    report_path, log_path = Path(m["size_report"]), Path(m["log"])
    report = (f"提交 {COMMIT[:8]} · release · 最低系统 26.0 · 2026-12-12 00:14 +08\n"
              f"压缩 {size/MIB:.2f} MB（{size} 字节，线 10 MB，过线）\n"
              f"解开 {expanded/MIB:.2f} MB（{expanded} 字节，线 25 MB，过线）\n")
    log = (f"commit={COMMIT} tree={TREE}；默认 release；native/scripts/package.sh --out {root/'package'}\n"
           f"{report}{root/'package'/BUNDLE}\n")
    report_path.write_text(report)
    log_path.write_text(log)
    return m, report, log


def exercise(root):
    m, report, log = prepare(root)
    size, expanded = m["zip"]["bytes"], m["unpacked_bytes"]
    path, receipt = root/"manifest.json", root/"receipt.json"
    report_path, log_path = Path(m["size_report"]), Path(m["log"])

    def call(label, rc, producer_exit=0, batch="fixture", extra=()):
        path.write_text(json.dumps(m))
        receipt.write_text(json.dumps(dict(batch_id="fixture", producer_exit=producer_exit,
                                           producer_stdout=str(path)+"\n", manifest_sha256=sha(path.read_bytes()))))
        args = [sys.executable, "-I", "-B", DRIVER, "--batch-id", batch, "--receipt", receipt, "--manifest", path,
                "--commit", COMMIT, "--tree", TREE, "--receipt-sha256", sha(receipt.read_bytes()),
                "--zip-sha256", m["zip"]["sha256"], *extra]
        before = snapshot(root)
        result = subprocess.run(args, capture_output=True)
        assert snapshot(root) == before, label
        assert result.returncode == rc, (label, result.stdout, result.stderr)
        if rc == 2:
            assert result.stderr and not result.stdout
        else:
            assert not result.stderr and len(result.stdout.splitlines()) == 1
            answer = json.loads(result.stdout)
            assert "item9" not in answer
            if rc == 1:
                assert answer["item11"] is None and answer["status"] == "failed"
            else:
                for name, n, limit in (("compressed", size, 10), ("unpacked", expanded, 25)):
                    assert answer["item11"][name] == dict(bytes=n, MiB=n/MIB, limit_bytes=limit*MIB, status="measured")

    call("ordinary ditto package", 0)
    call("different batch", 1, batch="other")
    call("unsuccessful producer", 1, producer_exit=143)
    call("unknown output option", 2, extra=("--out", root/"unused"))
    for label, table, field in (("app member", m["app_members"]["Contents/Info.plist"], "bytes"),
                                ("expanded total", m, "unpacked_bytes")):
        original = table[field]
        table[field] = float(original)
        call(label + " integer type", 1)
        table[field] = original
    for label, changed in (("displayed MiB", report.replace(f"压缩 {size/MIB:.2f} MB", "压缩 1.23 MB")),
                           ("extra report line", report + "解开 0 MB\n"),
                           ("minimum system", report.replace("最低系统 26.0", "最低系统 25.0"))):
        report_path.write_text(changed)
        log_path.write_text(log.replace(report, changed))
        call(label, 1)
    report_path.write_text(report)
    log_path.write_text(log.replace(report, report.replace("过线", "超线")))
    call("log disagrees with size.txt", 1)
    log_path.write_text(log)
    call("restored package", 0)
    driver = runpy.run_path(str(DRIVER))
    for limit in (10, 25):
        for delta in (-1, 0, 1):
            n = limit * MIB + delta
            assert driver["metric"](n, limit) == dict(bytes=n, MiB=n/MIB, limit_bytes=limit*MIB,
                                                      status="measured" if delta <= 0 else "over")


if __name__ == "__main__":
    if Path(os.environ["TMPDIR"]) != TMP or not sys.flags.isolated or not sys.dont_write_bytecode:
        sys.exit("需要外盘 temp-env.sh 和 python3 -I -B")
    root = Path(subprocess.check_output(["/usr/bin/mktemp", "-d", TMP/"editing-agent.XXXXXXXX"], text=True).strip())
    try:
        exercise(root)
    finally:
        shutil.rmtree(root)
