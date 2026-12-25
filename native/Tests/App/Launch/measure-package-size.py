#!/usr/bin/env -S /usr/bin/python3 -I -B
"""Scoreboard item 11. Read one successful night-package handoff and emit JSON to stdout.

The batch supplies its expected batch ID, full commit/tree, release ZIP SHA-256 and
the digest of the completion receipt captured by the caller when the producer exits.
Its independent completion receipt contains batch_id, producer_exit, producer_stdout
(the sole manifest path plus newline) and manifest_sha256. The caller owns archival.
There is no output path, extraction, subprocess, application launch or item 9 entry.
"""
import argparse
import contextlib
import datetime
import hashlib
import io
import json
import os
import plistlib
import re
import stat
import struct
import sys
import zipfile
import zlib
from pathlib import Path

SITE = Path("/Volumes/硬盘/剪辑agent/.local-ci")
BUNDLE = "剪辑Agent.app"
FILES = {"Contents/" + name for name in (
    "Info.plist", "MacOS/EditingAgent", "MacOS/editing-agent-bridge", "_CodeSignature/CodeResources",
    "Resources/Skill/SKILL.md", "Resources/zh-Hans.lproj/InfoPlist.strings")}
DIRS = {str(p) for name in FILES for p in Path(name).parents} - {"."}
TARGETS = {BUNDLE} | {BUNDLE + "/" + p for p in FILES | DIRS}
METADIRS = {"__MACOSX", "__MACOSX/" + BUNDLE} | {"__MACOSX/" + BUNDLE + "/" + d for d in DIRS}
MIB = 1 << 20
# These are reader budgets, independent of both scoreboard limits.
MAX_ARCHIVE = MAX_EXPANDED = 128 * MIB
MAX_MEMBER = 64 * MIB
MAX_DIRECTORY = CHUNK = 64 * 1024
MAX_ENTRIES = 64
END = struct.Struct("<4s4H2IH")
LOCAL = struct.Struct("<4s5H3I2H")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def identity(fd):
    s = os.fstat(fd)
    return s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns


@contextlib.contextmanager
def opened(path):
    require(path.is_absolute() and SITE in path.parents and ".." not in path.parts, "输入不在外盘现场")
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_DIRECTORY
    with contextlib.ExitStack() as stack:
        def hold(fd):
            stack.callback(os.close, fd)
            return fd
        d = hold(os.open("/", flags))
        device = None
        for i, part in enumerate(path.parts[1:-1], 1):
            parent = os.fstat(d)
            d = hold(os.open(part, flags, dir_fd=d))
            s = os.fstat(d)
            if i == 2:
                require(s.st_dev != parent.st_dev, "指定卷没有挂载")
                device = s.st_dev
            if i >= 3:
                require(s.st_dev == device and s.st_uid == os.getuid(), "输入目录的设备或所有者不符")
            if Path(*path.parts[:i]) == SITE/"tmp" and part.startswith("editing-agent."):
                require(s.st_mode & 0o077 == 0, "封装运行根不是独占目录")
        fd = hold(os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=d))
        s = os.fstat(fd)
        require(stat.S_ISREG(s.st_mode) and s.st_dev == device and s.st_uid == os.getuid(), "输入不是本卷的普通文件")
        stamp = identity(fd)
        with os.fdopen(fd, "rb", closefd=False) as f:
            yield f
        linked = os.stat(path.name, dir_fd=d, follow_symlinks=False)
        require(stamp == identity(fd) and (linked.st_dev, linked.st_ino) == stamp[:2], "读取期间输入发生变化")


def read_bytes(path, limit):
    with opened(path) as f:
        b = f.read(limit + 1)
        require(len(b) <= limit, "清单、回执或文字记录超出格式大小")
        return b


def unique(pairs):
    d = dict(pairs)
    require(len(d) == len(pairs), "JSON 字段重复")
    return d


def receipt_integer(text):
    require(len(text) <= 20, "回执整数超出范围")
    return int(text)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def digest(f, size):
    h, count = hashlib.sha256(), 0
    for piece in iter(lambda: f.read(min(MIB, size - count + 1)), b""):
        count += len(piece)
        require(count <= size, "实际 ZIP 超出预期长度")
        h.update(piece)
    require(count == size, "实际 ZIP 长度不符")
    return h.hexdigest(), count


def metric(value, limit):
    require(type(value) is int and value > 0, "体积字节无效")
    return dict(bytes=value, MiB=value/MIB, limit_bytes=limit*MIB, status="measured" if value <= limit*MIB else "over")


def directory(f, size):
    # Only the bounded central directory reaches ZipFile's eager metadata parser.
    require(size >= END.size, "ZIP 结束记录不完整")
    f.seek(size - END.size)
    signature, disk, start_disk, here, count, length, start, comment = END.unpack(f.read(END.size))
    require(signature == b"PK\x05\x06" and disk == start_disk == comment == 0 and
            0 < here == count <= MAX_ENTRIES and 0 < length <= MAX_DIRECTORY and
            start + length == size - END.size, "不支持的 ZIP 目录或目录超出预算")
    f.seek(start)
    data = f.read(length)
    require(len(data) == length and data[-20:-16] != b"PK\x06\x07", "不支持 ZIP64")
    end = END.pack(signature, 0, 0, count, count, length, 0, 0)
    with zipfile.ZipFile(io.BytesIO(data + end)) as central:
        entries = sorted(central.infolist(), key=lambda item: item.header_offset)
    require(len(entries) == count and entries[0].header_offset == 0, "ZIP 成员数量或起点不符")
    return entries, start


def payload_offset(f, item, end):
    # Check local headers and (for streamed ditto members) their trailing descriptor.
    f.seek(item.header_offset)
    sig, version, flags, method, _, _, crc, packed, size, names, extra = LOCAL.unpack(f.read(LOCAL.size))
    require(sig == b"PK\x03\x04" and version == item.extract_version <= 20 and item.volume == 0
            and flags == item.flag_bits and flags & ~0x80e == 0 and method == item.compress_type
            and method in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED), "ZIP 成员格式或算法不符")
    require(method != zipfile.ZIP_STORED or item.compress_size == item.file_size, "存储成员长度不符")
    raw_name = item.orig_filename.encode("utf8" if flags & 0x800 else "cp437")
    require(names == len(raw_name) and f.read(names) == raw_name, "ZIP 本地成员名称不符")
    offset = f.tell() + extra
    tail = offset + item.compress_size
    expected = (item.CRC, item.compress_size, item.file_size)
    if flags & 8:
        require((crc, packed, size) in ((0, 0, 0), expected) and end - tail in (12, 16), "ZIP 描述符位置不符")
        f.seek(tail)
        if end - tail == 16:
            require(f.read(4) == b"PK\x07\x08", "ZIP 描述符标记不符")
        require(struct.unpack("<3I", f.read(12)) == expected, "ZIP 描述符长度或校验码不符")
    else:
        require(tail == end and (crc, packed, size) == expected, "ZIP 本地成员边界不符")
    return offset


def member_kind(key, isdir):
    rel = key.removeprefix(BUNDLE + "/")
    if key == BUNDLE or key.startswith(BUNDLE + "/"):
        if isdir and (key == BUNDLE or rel in DIRS):
            return "directory"
        if not isdir and rel in FILES:
            return "file"
    prefix = "__MACOSX/"
    if isdir and key in METADIRS:
        return "metadata-directory"
    parent, slash, leaf = key.removeprefix(prefix).rpartition("/")
    if not isdir and key.startswith(prefix) and leaf.startswith("._"):
        if parent + slash + leaf[2:] in TARGETS:
            return "AppleDouble"
    raise ValueError("未知 ZIP 成员")


def layout(f, size, manifest):
    inventory, members = manifest["app_members"], manifest["zip_members"]
    require(set(inventory) == FILES | DIRS and all(inventory[d] is None for d in DIRS), "展开 App 成员表不完整")
    verified = {p.removeprefix("Contents/"): inventory[p]["sha256"] for p in FILES}
    require(verified == manifest["verified_sha256"], "生产者展开文件摘要不符")
    entries, start = directory(f, size)
    seen, inside, plan = set(), set(), []
    expanded = declared = 0
    for i, item in enumerate(entries):
        name = item.orig_filename if item.flag_bits & 0x800 else item.orig_filename.encode("cp437").decode("utf8")
        key, isdir = name.removesuffix("/"), name.endswith("/")
        require(key not in seen and all(p not in ("", ".", "..") for p in key.split("/")), "ZIP 路径不唯一")
        seen.add(key)
        mode = stat.S_IFMT(item.external_attr >> 16)
        require(mode in (0, stat.S_IFDIR if isdir else stat.S_IFREG), "ZIP 成员类型不符")
        kind = member_kind(key, isdir)
        row = members[key]
        n = item.file_size
        require(kind == row["kind"] and type(row["bytes"]) is int and n == row["bytes"] and
                re.fullmatch("[0-9a-f]{64}", row["sha256"]), "ZIP 成员记录不符")
        declared += n
        require(n <= MAX_MEMBER and declared <= MAX_EXPANDED and (not isdir or n == 0), "ZIP 展开预算或目录大小不符")
        if kind == "file":
            rel = key[len(BUNDLE)+1:]
            require(type(inventory[rel]["bytes"]) is int and inventory[rel] == {"bytes": n, "sha256": row["sha256"]},
                    "展开载荷不符")
            inside.add(rel)
            expanded += n
        if key == BUNDLE + "/Contents/Info.plist":
            require(n <= MIB, "Info.plist 体积异常")
        end = entries[i+1].header_offset if i+1 < len(entries) else start
        require(item.header_offset + LOCAL.size <= end <= start, "ZIP 本地记录越界")
        plan.append((item, payload_offset(f, item, end), key, row))
    require(seen == members.keys() and inside == FILES and type(manifest["unpacked_bytes"]) is int
            and expanded == manifest["unpacked_bytes"], "ZIP 或展开总量不符")
    return plan


def chunks(f, item, offset, budget):
    # Limit decoder output itself, including the final block. Consume the full stream.
    f.seek(offset)
    decoder = zlib.decompressobj(-15) if item.compress_type == zipfile.ZIP_DEFLATED else None
    left = item.compress_size
    while left:
        part = f.read(min(CHUNK, left))
        require(part, "ZIP 压缩载荷不完整")
        left -= len(part)
        while part:
            if decoder is None:
                piece, part = part, b""
            else:
                piece = decoder.decompress(part, min(CHUNK, budget + 1))
                require(not decoder.unused_data, "ZIP 压缩流末尾不符")
                part = decoder.unconsumed_tail
            budget -= len(piece)
            require(budget >= 0, "ZIP 实际展开字节超出预算")
            yield piece
    require(decoder is None or decoder.eof, "ZIP 压缩流不完整")


def check_appledouble(header, size, entries):
    require(header[:8] == bytes.fromhex("0005160700020000"), "AppleDouble 标记不符")
    count, = struct.unpack_from(">H", header, 24)
    cursor = 26 + 12 * count
    require(0 < count <= 2 and cursor <= size, "AppleDouble 目录不符")
    lengths = {}
    for index in range(count):
        key, offset, length = struct.unpack_from(">III", header, 26 + 12 * index)
        require(key in (2, 9) and str(key) not in lengths and offset == cursor, "AppleDouble 条目不符")
        lengths[str(key)] = length
        cursor += length
    require(cursor == size and lengths == entries and all(type(n) is int for n in entries.values()),
            "AppleDouble 回执不符")


def contents(f, size, manifest, commit):
    total, remaining, info = 0, MAX_EXPANDED, None
    for item, offset, key, row in layout(f, size, manifest):
        is_info = key == BUNDLE + "/Contents/Info.plist"
        capture = item.file_size if is_info else 0
        if row["kind"] == "AppleDouble":
            capture = 50  # 26-byte header and at most two 12-byte entries.
        prefix = bytearray()
        h, crc, n = hashlib.sha256(), 0, 0
        for piece in chunks(f, item, offset, min(item.file_size, remaining)):
            n += len(piece)
            remaining -= len(piece)
            crc = zlib.crc32(piece, crc)
            h.update(piece)
            prefix.extend(piece[:capture-len(prefix)])
        require(n == item.file_size and crc == item.CRC and h.hexdigest() == row["sha256"], "ZIP 成员字节不符")
        if row["kind"] == "file":
            total += n
        if is_info:
            info = plistlib.loads(prefix, fmt=plistlib.FMT_XML)
        elif row["kind"] == "AppleDouble":
            check_appledouble(prefix, n, row["appledouble_entries"])
    short = info["EditingAgentCommit"]
    require(re.fullmatch("[0-9a-f]{8,40}", short) and commit.startswith(short) and info["CFBundleExecutable"] == "EditingAgent"
            and isinstance(info["CFBundleVersion"], str) and info["CFBundleVersion"] == manifest["zip"]["version"]
            and re.fullmatch(r"[0-9]+(?:\.[0-9]+)*", info["LSMinimumSystemVersion"])
            and info["LSMinimumSystemVersion"] == manifest["minimum_system"], "Info.plist 与生产者或提交不符")
    return total, short


def check_records(manifest, short, size, expanded, report_path, log_path):
    pkg = Path(manifest["zip"]["path"]).parent
    report = read_bytes(report_path, 65536).decode()
    header = "提交 " + short + " · release · 最低系统 " + manifest["minimum_system"] + " · "
    match = re.fullmatch(re.escape(header) + r"([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}) \+08", report.partition("\n")[0])
    require(match, "生产者体积报告头不符")
    datetime.datetime.strptime(match[1], "%Y-%m-%d %H:%M")
    rows = [match[0]]
    for name, value, limit in (("压缩", size, 10), ("解开", expanded, 25)):
        verdict = "过线" if value <= limit * MIB else "超线"
        rows.append(f"{name} {value/MIB:.2f} MB（{value} 字节，线 {limit} MB，{verdict}）")
    require(report == "\n".join(rows) + "\n", "生产者原始体积或原阈值不符")

    # Match the header and the exact tee output in the log from this invocation.
    command = "native/scripts/package.sh"
    if "package_function" in manifest:
        require(manifest["package_function"] == "package_contents", "未知封装函数")
        command += " 的 package_contents"
    origin = f'commit={manifest["zip"]["source_commit"]} tree={manifest["tree"]}；默认 release；{command} --out {pkg}'
    expected = [origin, *rows, str(pkg / BUNDLE)]
    labels = tuple(s.encode() for s in ("commit=", "提交 ", "压缩 ", "解开 "))
    matched = 0
    with opened(log_path) as log:
        left = 4 * MIB
        while True:
            line = log.readline(min(65537, left + 1))
            if not line:
                break
            require(len(line) <= min(65536, left), "构建日志超出预算")
            left -= len(line)
            if line.startswith(labels) or 2 <= matched < len(expected) or line.rstrip(b"\n") == expected[-1].encode():
                require(matched < len(expected) and line == expected[matched].encode() + b"\n", "构建日志与生产者记录不符")
                matched += 1
    require(matched == len(expected), "没有本次 release 构建记录")


def manifest_root(manifest):
    root = manifest.parent
    require(root.parent == SITE/"tmp" and re.fullmatch(r"editing-agent\.[A-Za-z0-9_]{8}", root.name)
            and manifest.name == "manifest.json", "需要本次封装的唯一清单")
    return root


def result(a):
    require(re.fullmatch("[0-9a-f]{40}", a.commit) and re.fullmatch("[0-9a-f]{40}", a.tree)
            and all(re.fullmatch("[0-9a-f]{64}", h) for h in (a.zip_sha256, a.receipt_sha256)) and a.batch_id.strip(), "批次身份不完整")
    manifest, receipt = Path(a.manifest), Path(a.receipt)
    root = manifest_root(manifest)
    require(SITE/"reports" in receipt.parents or SITE/"tmp" in receipt.parents, "回执位置不符")
    receipt_bytes = read_bytes(receipt, 1<<20)
    require(sha(receipt_bytes) == a.receipt_sha256, "成功调用回执摘要不符")
    rec = json.loads(receipt_bytes, object_pairs_hook=unique, parse_int=receipt_integer)
    require(rec["batch_id"] == a.batch_id and type(rec["producer_exit"]) is int and rec["producer_exit"] == 0
            and rec["producer_stdout"] == str(manifest)+"\n", "不是指定批次成功调用的回执")
    raw = read_bytes(manifest, 256 * 1024)
    require(sha(raw) == rec["manifest_sha256"], "成功回执与所读清单不一致")
    m = json.loads(raw, object_pairs_hook=unique, parse_int=receipt_integer)
    z, pkg = m["zip"], root/"package"
    archive = Path(z["path"])
    require(z["source_commit"] == a.commit and m["tree"] == a.tree and z["sha256"] == a.zip_sha256 and m["configuration"] == "release"
            and m["argv"] == ["native/scripts/package.sh", "--out", str(pkg)] and m["signature"] == "codesign --verify --strict --deep",
            "不是调度者指定的 release 来源")
    require(archive.parent == pkg and archive.name == z["filename"] and archive.suffix == ".zip" and
            m["unpacked_app"] == str(root/"unpacked"/BUNDLE) and m["size_report"] == str(pkg/"size.txt") and m["log"] == str(root/"package.log"),
            "封装产物位置不符")
    with opened(archive) as f:
        size = os.fstat(f.fileno()).st_size
        require(type(z["bytes"]) is int and z["bytes"] == size and 0 < size <= MAX_ARCHIVE, "实际 ZIP 长度或预算不符")
        h, _ = digest(f, size)
        require(h == a.zip_sha256, "实际 ZIP 与批次不符")
        expanded, short = contents(f, size, m, a.commit)
        filename = re.fullmatch(r"剪辑Agent-([0-9]{8})-" + short + r"\.zip", archive.name)
        require(filename, "ZIP 文件名与构建提交不符")
        datetime.datetime.strptime(filename[1], "%Y%m%d")
        f.seek(0)
        require(digest(f, size) == (h, size), "复核期间 ZIP 变化")
    check_records(m, short, size, expanded, pkg/"size.txt", root/"package.log")
    return dict(driver="measure-package-size/v1", batch_id=a.batch_id, commit=a.commit, tree=a.tree,
                zip_sha256=h, manifest_sha256=sha(raw), receipt_sha256=a.receipt_sha256,
                producer_receipt=str(receipt), manifest=str(manifest), archive=str(archive), size_report=m["size_report"], log=m["log"],
                item11=dict(compressed=metric(size,10), unpacked=metric(expanded,25)))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("batch-id","receipt","receipt-sha256","manifest","commit","tree","zip-sha256"):
        p.add_argument("--"+name, required=True)
    a = p.parse_args()
    try:
        require(sys.flags.isolated and sys.dont_write_bytecode, "需要 python3 -I -B")
        answer = result(a)
    except Exception as e:
        print(json.dumps(dict(batch_id=a.batch_id, item11=None, status="failed", error=str(e)), ensure_ascii=False))
        return 1
    print(json.dumps(answer,ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
