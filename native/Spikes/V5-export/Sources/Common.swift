// 公共小件：内存峰值采样、计时、结果输出、文件大小、落盘。
import AVFoundation
import Darwin

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : -1
}

/// 每 100 毫秒采一次本进程 phys_footprint，记最大值。
final class PeakSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peakValue = 0.0
    private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    init() {
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            let v = footprintMB()
            self?.lock.lock(); if v > self!.peakValue { self!.peakValue = v }; self?.lock.unlock()
        }
        timer.resume()
    }
    func reset() { lock.lock(); peakValue = footprintMB(); lock.unlock() }
    var peak: Double { lock.lock(); defer { lock.unlock() }; return max(peakValue, footprintMB()) }
}

let sampler = PeakSampler()

func now() -> Double { CFAbsoluteTimeGetCurrent() }

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(2)
}

struct Report {
    var fields: [String: Any] = [:]
    subscript(key: String) -> Any? {
        get { fields[key] }
        set { fields[key] = newValue }
    }
    func print() {
        var f = fields
        f["peak_footprint_mb"] = (sampler.peak * 10).rounded() / 10
        let data = try! JSONSerialization.data(withJSONObject: f, options: [.sortedKeys])
        Swift.print(String(data: data, encoding: .utf8)!)
    }
}

func r3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }

func fileSize(_ url: URL) -> Int64 {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
}

/// 把文件真正写到盘上（F_FULLFSYNC），返回用时秒数。
func fullFsync(_ url: URL) -> Double {
    let t = now()
    let fd = open(url.path, O_RDONLY)
    if fd >= 0 { _ = fcntl(fd, F_FULLFSYNC); close(fd) }
    return now() - t
}

func cmt(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 90000) }

/// 命令行参数：--key value 形式。
struct Args {
    let positional: [String]
    let options: [String: String]
    init(_ argv: [String]) {
        var pos: [String] = []
        var opt: [String: String] = [:]
        var i = 0
        while i < argv.count {
            let a = argv[i]
            if a.hasPrefix("--") {
                let k = String(a.dropFirst(2))
                if i + 1 < argv.count, !argv[i + 1].hasPrefix("--") { opt[k] = argv[i + 1]; i += 2 } else { opt[k] = "1"; i += 1 }
            } else { pos.append(a); i += 1 }
        }
        positional = pos
        options = opt
    }
    func str(_ k: String, _ d: String) -> String { options[k] ?? d }
    func num(_ k: String, _ d: Double) -> Double { options[k].flatMap(Double.init) ?? d }
    func int(_ k: String, _ d: Int) -> Int { options[k].flatMap(Int.init) ?? d }
    func flag(_ k: String) -> Bool { options[k] != nil }
}

/// 给一个压缩样本换时间戳（不拷数据）。
func retimed(_ sb: CMSampleBuffer, pts: CMTime, duration: CMTime? = nil) -> CMSampleBuffer {
    var timing = CMSampleTimingInfo(duration: duration ?? CMSampleBufferGetDuration(sb),
                                    presentationTimeStamp: pts, decodeTimeStamp: pts)
    var out: CMSampleBuffer?
    let st = CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: 1,
                                                   sampleTimingArray: &timing, sampleBufferOut: &out)
    if st != noErr || out == nil { fail("换时间戳失败 \(st)") }
    return out!
}

func isSync(_ sb: CMSampleBuffer) -> Bool {
    guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
          let first = arr.first else { return true }
    return !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
}

func sampleBytes(_ sb: CMSampleBuffer) -> Int { CMSampleBufferGetTotalSampleSize(sb) }
