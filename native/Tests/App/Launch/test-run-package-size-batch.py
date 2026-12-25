"""Synthetic child handoff. Run with /usr/bin/python3 -I -B after sourcing temp-env.sh."""
import json
import os
import runpy
import shutil
import subprocess
import sys
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).parent
fixture = runpy.run_path(str(HERE / "test-measure-package-size.py"))
batch = runpy.run_path(str(HERE / "run-package-size-batch.py"))
TMP, COMMIT, TREE = (fixture[key] for key in ("TMP", "COMMIT", "TREE"))


def exercise(root, evidence):
    manifest, _, legacy = fixture["prepare"](root)
    modern = legacy.replace("package.sh --out", "package.sh 的 package_contents --out")
    path, log = root/"manifest.json", root/"package.log"
    stdout = os.fsencode(path) + b"\n"

    def check(label, raw, producer_rc, success):
        out = evidence / label
        out.mkdir(mode=0o700)
        path.write_text(json.dumps(manifest))
        before = fixture["snapshot"](root)
        # An inert process emits exactly these bytes, then exits with its own status.
        program = "import os,sys; os.write(1,bytes.fromhex(sys.argv[1])); os.write(2,b'fixture\\n'); sys.exit(int(sys.argv[2]))"
        cmd = [sys.executable, "-I", "-B", "-c", program, raw.hex(), str(producer_rc)]
        data, rc = batch["run_batch"](out, label, COMMIT, TREE, cmd, root)
        assert before == fixture["snapshot"](root)
        assert (out/"producer.stdout").read_bytes() == raw and (out/"producer.stderr").read_bytes() == b"fixture\n"
        execution = json.loads((out/"producer.json").read_bytes())
        assert execution["returncode"] == producer_rc and execution["pid"] > 0 and execution["argv"] == cmd
        assert (out/"result.json").read_bytes() == data and len(data.splitlines()) == 1
        result = json.loads(data)
        assert (rc == 0) == success and result["batch_id"] == label and "item9" not in result
        if success:
            assert json.loads((out/"meter.json").read_bytes())["returncode"] == 0
            assert data == (out/"meter.stdout").read_bytes()
            receipt = (out/"receipt.json").read_bytes()
            assert result["receipt_sha256"] == fixture["sha"](receipt)
            assert json.loads(receipt)["producer_stdout"].encode() == raw
            assert (out/"manifest.json").read_bytes() == path.read_bytes()
            zip_bytes = Path(manifest["zip"]["path"]).read_bytes()
            assert (out/"release.zip").read_bytes() == zip_bytes and fixture["sha"](zip_bytes) == result["zip_sha256"]
            assert result["item11"]["compressed"]["bytes"] == len(zip_bytes)
            assert result["item11"]["unpacked"]["bytes"] == manifest["unpacked_bytes"]
        else:
            assert result["item11"] is None and result["status"] == "failed"
            if producer_rc or raw != stdout:
                assert not (out/"receipt.json").exists() and not (out/"meter.json").exists()
        print(f"PASS {label} producer={producer_rc} batch={rc}")

    check("legacy", stdout, 0, True)
    log.write_text(modern)
    check("missing-function", stdout, 0, False)
    manifest["package_function"] = "package_contents"
    check("modern", stdout, 0, True)
    meter_script = evidence / "synthetic-meter.py"
    meter_script.write_text(
        "import runpy, sys\n"
        f"rc = runpy.run_path({str(batch['DRIVER'])!r})['main']()\n"
        "print('synthetic meter diagnostic', file=sys.stderr)\n"
        "sys.exit(rc or 23)\n")
    with patch.dict(batch["collect"].__globals__, DRIVER=meter_script):
        check("meter-exits-after-score", stdout, 0, False)
        out = evidence / "meter-exits-after-score"
        assert json.loads((out/"meter.stdout").read_bytes())["item11"]["compressed"]["bytes"] == manifest["zip"]["bytes"]
        assert (out/"meter.stderr").read_bytes() == b"synthetic meter diagnostic\n"
        assert json.loads((out/"meter.json").read_bytes())["returncode"] == 23
        for label, output in (("truncated", b'{"item11":'), ("wrong-batch", (out/"meter.stdout").read_bytes())):
            meter_script.write_text(f"import sys\nsys.stdout.buffer.write({output!r})\n")
            check(label, stdout, 0, False)
    log.write_text(legacy)
    check("wrong-log", stdout, 0, False)
    log.write_text(modern)
    check("failed-empty", b"", 143, False)
    check("failed-with-valid-path", stdout, 143, False)
    check("zip-only", os.fsencode(manifest["zip"]["path"]) + b"\n", 0, False)
    check("two-paths", stdout + stdout, 0, False)
    manifest["tree"] = "c" * 40
    check("other-tree", stdout, 0, False)


if __name__ == "__main__":
    if Path(os.environ["TMPDIR"]) != TMP or not sys.flags.isolated or not sys.dont_write_bytecode:
        sys.exit("需要外盘 temp-env.sh 和 python3 -I -B")
    root = Path(subprocess.check_output(["/usr/bin/mktemp", "-d", TMP/"editing-agent.XXXXXXXX"], text=True).strip())
    try:
        # Keep observer evidence outside the producer tree used for the read-only snapshot.
        evidence = Path(subprocess.check_output(["/usr/bin/mktemp", "-d", TMP/"editing-agent.XXXXXXXX"], text=True).strip())
        try:
            exercise(root, evidence)
        finally:
            shutil.rmtree(evidence)
    finally:
        shutil.rmtree(root)
