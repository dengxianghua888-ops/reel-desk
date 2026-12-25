// 计时和内存：应用和测量工具共用。
import Darwin
import Foundation

/// 墙上时钟（秒）。应用和测量工具在两个进程里各取一次，可以直接相减。
@inline(__always) func wallNow() -> Double {
    var ts = timespec()
    clock_gettime(CLOCK_REALTIME, &ts)
    return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
}

/// 进程创建时刻（内核记录的 p_starttime，墙上时钟秒）。
func processStartWall(_ pid: pid_t = getpid()) -> Double {
    var kp = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0 else { return 0 }
    let tv = kp.kp_proc.p_un.__p_starttime
    return Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
}

/// 本进程的 phys_footprint（MB），和活动监视器「内存」一栏同口径。
func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

func writeJSON(_ obj: Any, to path: String) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted]) else { return }
    try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
}

/// 追加一行 JSON（驻留测量用的事件流）。
func appendJSONLine(_ obj: Any, to path: String) {
    guard !path.isEmpty,
          var data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
    data.append(0x0A)
    if let fh = FileHandle(forWritingAtPath: path) {
        fh.seekToEndOfFile(); fh.write(data); try? fh.close()
    } else {
        try? data.write(to: URL(fileURLWithPath: path))
    }
}
