# accept.py 的 S1 判线：读 measure.sh 的 summary.md 和 env.txt。纯函数，单独放一个文件。
from app_driver import require

LAUNCH = (("1-direct", "冷启动到可操作", 300, 10), ("2-open", "冷启动到可操作", 300, 10),  # 毫秒、MB，中位；次数是 measure.sh 的默认
          ("1-direct", "空闲 3 秒后内存", 100, 10), ("3-resident", "驻留：应用内", 100, 5),
          ("2-open", "`open` 命令 → 可操作", None, 10), ("3-resident", "驻留：`open`", None, 5))  # 没设线，量到了照写


def launch_line(summary, env):
    """计分板第 1、3、9 项的线。口径照 Spikes/V1-launch/RESULT.md「结论」表：冷启动从进程创建算，驻留从应用收到「重新打开」事件算；
    从 `open` 命令算的，那张表没设线，计分板的 0.279 秒也不是它。所以不判，但每次都要量到、写进一句话，和判的分开说。
    回一句话，和没量到的几句（有就是 blocked）：窗口被挡住的那一组不拿剩下几次凑中位，另外几组超线、没量够照样 fail；切第一刀超线只写明，不算 fail。"""
    table = {(r[1], r[2]): r for r in ([x.strip() for x in line.split("|")] for line in summary.splitlines()) if len(r) == 8}
    row = lambda series, name: next((r for (s, n), r in table.items() if s == series and n.startswith(name)), None)
    front = dict(x[6:].split("=", 1) for x in env.splitlines() if x.startswith("front_"))
    hidden = {s: f"窗口被 {front.get(s, '别的应用')} 挡住：{s} 有 {r[6]} 次" for (s, n), r in table.items() if n.startswith("窗口被挡住")}
    also = "".join("；" + x for x in hidden.values())
    for series, name, limit, count in (x for x in LAUNCH if x[0] not in hidden):
        got = row(series, name)
        require(got and got[6] == str(count), f"{series} 的「{name}」没量够 {count} 次：{got}{also}")
        require(limit is None or float(got[4]) <= limit, f"{series} 的「{name}」中位 {got[4]}，超过 {limit}{also}")
    if hidden:
        return "没量全", [*hidden.values()]
    direct, opened, memory, resident, from_open, back = (row(*x[:2])[4] for x in LAUNCH)
    said = (f"中位：冷启动到可操作 {direct} 毫秒，经 open 拉起 {opened} 毫秒，都从进程创建算；驻留时叫回窗口 {resident} 毫秒，从收到事件算；"
            f"空闲内存 {memory} MB。没拿来判的：从 open 命令算，双击到可操作 {from_open} 毫秒，叫回窗口 {back} 毫秒")
    cut, lost = (row("4-reopen-cut", name) for name in ("冷启动到切完第一刀", "没切成"))
    if lost or not cut or cut[6] != "10":
        return said, [f"切完第一刀没量到：{lost[3] if lost else f'只有 {cut[6] if cut else 0} 次'}"]
    median, worst = float(cut[4]), float(cut[5])
    verdict = "超线" if median > 500 else "中位没超线，最大超线" if worst > 500 else "没超线"
    return f"{said}；冷启动到切完第一刀中位 {median} 毫秒、最大 {worst}，线是 0.5 秒，{verdict}", []
