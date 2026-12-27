// 长片计时的各项，由 Support/bench.sh 在性能锁里调用（`media-bench --bench <项> …`），每项打一行 JSON。
//   diskprobe <目录> [wait]  静盘探针：200 次 4 KB write+fsync 的中位（毫秒）；wait 时不静就等（最多 60 秒）
//   probe <文件> [轮数]       探测用时，和这期间本进程实际从盘上读了多少字节
//   export <auto|passthrough|transcode> <源片> <成片> <段> [check] [dry] [title|title3] [sticker] [full]
//                            导出用时、内存峰值（每 100 毫秒采一次 phys_footprint）、写盘速度；段写成「起-止,起-止」（秒），
//                            v5 是验证五的三段（切点都不在关键帧上），all 是整条；check 计时后再用 ffmpeg 逐帧校验；
//                            dry 只走管线不写盘（ExportOptions.discardOutput）；10–20 秒加：title 一条标题、title3 三条、
//                            sticker 一张贴纸，full 让它们从头盖到尾；
//                            cold 开始前把源片清出页缓存，warm 开始前把源片整个读进页缓存；都报源片在缓存里的比例和实际读盘量
//   disk <源片> <目录> [块 KB]  盘的物理下限：顺序读、顺序写加 fsync、边读边写（见 DiskBench.swift）
import Darwin
import Foundation
import Kernel
import Media

enum MediaBench {
    static func run(_ args: [String]) async -> Int32 {
        do {
            switch args.first {
            case "diskprobe" where args.count >= 2: try await diskProbe(args[1], wait: args.count > 2 && args[2] == "wait")
            case "probe" where args.count >= 2: try await probe(args[1], rounds: args.count > 2 ? Int(args[2]) ?? 5 : 5)
            case "export" where args.count >= 5: try await export(Array(args.dropFirst()))
            case "disk" where args.count >= 3: try disk(args[1], dir: args[2], blockKB: args.count > 3 ? Int(args[3]) ?? 1024 : 1024)
            case "rendercache" where args.count >= 3: try await renderCache(args[1], dir: args[2])
            default:
                FileHandle.standardError.write(Data("用法：--bench diskprobe <目录> | probe <文件> [轮数] | export <方式> <源片> <成片> <段> [check] [dry] [title|title3] [sticker] [full] [cold|warm] | disk <源片> <目录> [块 KB] | rendercache <源片> <目录>\n".utf8))
                return 2
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("bench 失败：\(error)\n".utf8))
            return 1
        }
    }

    static func emit(_ fields: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) {
            print(String(decoding: d, as: UTF8.self))
        }
    }

    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    static func r3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }

    /// 本进程从盘上实际读入的字节（不含页缓存命中）。
    static func diskBytesRead() -> UInt64 {
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return ok == 0 ? info.ri_diskio_bytesread : 0
    }

    /// 本进程的 phys_footprint（MB）。
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    /// 静盘探针；`wait` 时中位超过 2 毫秒就每 10 秒再测，最多等 60 秒（刚写完大文件，盘还在回写），照实报。
    static func diskProbe(_ dir: String, wait: Bool) async throws {
        var tries = 0
        while true {
            let (median, p90) = try diskProbeOnce(dir)
            tries += 1
            if !wait || median <= 2 || tries > 6 {
                emit(["item": "diskprobe", "median_ms": r3(median), "p90_ms": r3(p90), "tries": tries, "quiet": median <= 2])
                return
            }
            try await Task.sleep(for: .seconds(10))
        }
    }

    static func diskProbeOnce(_ dir: String) throws -> (Double, Double) {
        let path = dir + "/diskprobe-\(getpid())"
        let fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        guard fd >= 0 else { throw SampleError(description: "建不了 \(path)") }
        defer { close(fd); unlink(path) }
        let block = [UInt8](repeating: 7, count: 4096)
        var ms: [Double] = []
        for i in 0..<200 {
            let t = now()
            _ = block.withUnsafeBytes { pwrite(fd, $0.baseAddress, 4096, off_t(i * 4096)) }
            fsync(fd)
            ms.append((now() - t) * 1000)
        }
        ms.sort()
        return (ms[100], ms[180])
    }

    static func probe(_ file: String, rounds: Int) async throws {
        var times: [Double] = []
        var bytes: [UInt64] = []
        var facts: MediaFacts?
        for _ in 0..<rounds {
            let b0 = diskBytesRead()
            let t = now()
            facts = try await MediaProbe.probe(URL(fileURLWithPath: file))
            times.append(r3((now() - t) * 1000))
            bytes.append(diskBytesRead() - b0)
        }
        let size = facts?.fileSize ?? 0
        // 第一轮含本进程第一次加载系统媒体框架；之后几轮是框架已热（应用里的常态），每轮仍从盘上重读文件头。
        let warm = times.dropFirst().sorted()
        emit(["item": "probe", "file": (file as NSString).lastPathComponent, "file_bytes": size, "ms": times,
              "first_ms": times.first ?? 0, "warm_median_ms": warm.isEmpty ? 0 : warm[warm.count / 2],
              "warm_max_ms": warm.last ?? 0, "disk_bytes_read": bytes,
              "duration_s": r3(MediaTime.seconds(facts?.duration ?? 0)),
              "variable_frame_rate": facts?.video?.variableFrameRate ?? false])
    }

    static func export(_ args: [String]) async throws {
        guard let mode = ExportOptions.Mode(rawValue: args[0]) else { throw SampleError(description: "方式只能是 auto、passthrough、transcode") }
        let src = URL(fileURLWithPath: args[1]), out = URL(fileURLWithPath: args[2])
        let total = MediaTime.seconds(try await MediaProbe.probe(src).duration)   // 和登记的素材时长一致，整条不会超出
        let pieces: [(Double, Double)] = switch args[3] {
        case "v5": [(0.37, total * 0.2), (total * 0.3 + 0.41, total * 0.667), (total * 0.75 + 0.23, total - 0.5)]
        case "all": [(0, total)]
        default: args[3].split(separator: ",").map { p in
            let x = p.split(separator: "-").compactMap { Double($0) }
            return (x[0], x[1])
        }
        }
        var clips: [(track: String, id: String, asset: String, in: Double, out: Double, at: Double)] = []
        var at = 0.0
        for (k, p) in pieces.enumerated() {
            clips.append(("v1", "c\(k)", "src", p.0, p.1, at))
            at += p.1 - p.0
        }
        let flags = Set(args.dropFirst(4))
        let titles = flags.contains("title3") ? 3 : flags.contains("title") ? 1 : 0
        let (from, length): (Double, Double) = flags.contains("full") ? (0, at) : (10, 10)
        var assets = ["src": src]
        var over = (0..<titles).map { k in
            (track: "v\(k + 2)", clip: Clip(id: "t\(k)", asset: "", sourceIn: 0, sourceOut: ticks(length), start: ticks(from),
                                            title: Title(text: "标题测试", size: 64), transform: Transform(x: 500, y: 850 - 250 * k)))
        }
        if flags.contains("sticker") {
            typealias Still = MediaTests.StillImageTests
            assets["png"] = try Still.draw(try Env.scratch("sticker").appendingPathComponent("s.png"), 1024, 1024, Still.red, Still.clear)
            over.append(("s", Still.clip("s", "png", length, at: from, scale: 300)))
        }
        let doc = try await document(clips, assets: assets, titles: over)
        var options = ExportOptions(mode: mode)
        options.discardOutput = flags.contains("dry")
        if flags.contains("cold") { evict(src.path) }
        if flags.contains("warm") { try warm(src.path) }
        let resident = residency(src.path), disk0 = diskBytesRead()
        let sampler = FootprintSampler()
        let r = try await Exporter().export(doc, to: out, options: options)
        let peak = sampler.stop()
        let diskRead = Double(diskBytesRead() - disk0) / 1_048_576
        emit(["item": "export", "mode": mode.rawValue, "dry": options.discardOutput, "titles": titles, "sticker": flags.contains("sticker"), "full": flags.contains("full"),
              "path": r.path.rawValue, "note": r.note ?? "",
              "file": src.lastPathComponent, "pieces": pieces.map { [r3($0.0), r3($0.1)] },
              "output_s": r3(MediaTime.seconds(r.duration)), "elapsed_s": r3(r.seconds),
              "x_realtime": r3(MediaTime.seconds(r.duration) / r.seconds), "frames": r.videoFrames,
              "reencoded_frames": r.reencodedFrames, "output_mb": r3(Double(r.bytes) / 1_048_576),
              "write_mb_per_s": r3(Double(r.bytes) / 1_048_576 / r.seconds), "peak_footprint_mb": r3(peak),
              "source_resident": r3(resident), "disk_read_mb": r3(diskRead)])
        guard flags.contains("check"), !options.discardOutput else { return }
        let t = now()
        let c = try await ffmpegCheck(out, source: src, pieces: pieces)
        let windows = c.windows.filter { $0.frames > 0 }
        emit(["item": "check", "file": out.lastPathComponent, "seconds": r3(now() - t),
              "expected_frames": c.expected_frames, "frames": c.frames, "missing": c.missing_frames, "extra": c.extra_frames,
              "dup_timestamps": c.dup_timestamps, "max_pts_err_ms": c.max_pts_err_ms,
              "black": windows.reduce(0) { $0 + ($1.black ?? 0) }, "dup": windows.reduce(0) { $0 + ($1.dup ?? 0) },
              "mismatch": windows.reduce(0) { $0 + ($1.mismatch ?? 0) }, "max_mad": windows.compactMap(\.max_mad).max() ?? 0,
              "audio_length_diff_ms": c.audio.length_diff_ms, "audio_snr_median_db": c.audio.snr_db_median,
              "audio_snr_min_audible_db": c.audio.snr_db_min_body_audible ?? 0,
              "audio_longest_zero_run_ms": c.audio.longest_zero_run_ms])
    }
}

extension MediaBench {
    /// 把文件整个读一遍（经页缓存），让它留在缓存里。读进同一块缓冲，不占本进程内存。
    static func warm(_ path: String) throws {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw SampleError(description: "打不开 \(path)") }
        defer { close(fd) }
        let block = 8 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: block, alignment: 16)
        defer { buf.deallocate() }
        while read(fd, buf, block) > 0 {}
    }
}

/// 每 100 毫秒采一次本进程的 phys_footprint，记最大值。
final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peak = MediaBench.footprintMB()
    private let timer = DispatchSource.makeTimerSource(queue: .global())

    init() {
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let v = MediaBench.footprintMB()
            self.lock.withLock { self.peak = max(self.peak, v) }
        }
        timer.resume()
    }

    func stop() -> Double {
        timer.cancel()
        return lock.withLock { max(peak, MediaBench.footprintMB()) }
    }
}
