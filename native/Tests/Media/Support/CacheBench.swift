// 渲染缓存计时（bench.sh cache）：10 分钟 4K 整条重编码到 1080p。
// 空缓存导出（应和不带缓存一样整条渲）→ 后台按段渲满 → 全命中导出 → 中间分割一刀后马上导出（只当场渲切点两边）。
import Foundation
import Kernel
import Media

extension MediaBench {
    static func renderCache(_ source: String, dir: String) async throws {
        let root = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let src = URL(fileURLWithPath: source)
        let total = try await MediaProbe.probe(src).duration
        let engine = try Engine.open(root.appendingPathComponent("project.db").path,
                                     options: StoreOptions(foreground: ForegroundActivity()))
        _ = try await engine.perform(try await MediaProbe.importAsset(id: "src", path: src.path), actor: "bench")
        let clip = Clip(id: "c0", asset: "src", sourceIn: 0, sourceOut: total, start: 0)
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip), actor: "bench")
        let cache = try RenderCache(projectDirectory: root)
        let options = ExportOptions(mode: .transcode)
        func exportOnce(_ name: String) async throws {
            let out = root.appendingPathComponent("\(name).mov")
            let r = try await Exporter().export(await engine.document(), to: out, options: options, cache: cache)
            try? FileManager.default.removeItem(at: out)
            emit(["item": "cache-export", "case": name, "elapsed_s": r3(r.seconds), "output_s": r3(MediaTime.seconds(r.duration)),
                  "frames": r.videoFrames, "reencoded_frames": r.reencodedFrames])
        }
        try await exportOnce("empty")
        try await diskProbe(dir, wait: true)
        let renderer = SegmentRenderer(engine: engine, cache: cache, options: options)
        let started = now()
        await renderer.start()
        while true {
            let s = await renderer.current()
            if s.segments > 0, s.cached == s.segments { break }
            if let why = s.stopped { throw SampleError(description: why) }
            try await Task.sleep(for: .milliseconds(200))
        }
        let fill = now() - started
        await renderer.stop()
        let entries = cache.entries()
        emit(["item": "cache-fill", "segments": entries.count, "elapsed_s": r3(fill),
              "x_realtime": r3(MediaTime.seconds(total) / fill),
              "cache_mb": r3(Double(entries.reduce(0) { $0 + $1.bytes }) / 1_048_576)])
        try await diskProbe(dir, wait: true)
        try await exportOnce("hit")
        _ = try await engine.perform(SplitClip(clip: "c0", at: total / 2 + TimeBase.perSecond / 2, newID: "c1"), actor: "bench")
        try await diskProbe(dir, wait: true)
        try await exportOnce("one-cut")
        await engine.close()
    }
}
