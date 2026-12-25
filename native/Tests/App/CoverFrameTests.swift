// 预览只在时间线真的变了才重组（登记素材、开关自动采用不重组）；封面帧按文档取，预览正在重组、还没有画面时
// 照样取得到；取帧卡住时到点就不等，旧封面留着不动。真的引擎，真的素材（冲刺夹具里 8 秒的 4K 片，只读）。
import Foundation
import ImageIO
import Kernel
import Media
import Synchronization
import Testing

private let second = TimeBase.perSecond

private var fixture: URL {
    let dir = ProcessInfo.processInfo.environment["EDITING_AGENT_FIXTURES"].flatMap { $0.isEmpty ? nil : $0 }
        ?? "/Volumes/硬盘/剪辑agent/.local-ci/fixtures/sprint-20261209"
    return URL(fileURLWithPath: dir).appendingPathComponent("sample-4k-8s.mov")
}

@Suite struct CoverFrameTests {
    @Test func previewRedrawsOnlyWhenTheTimelineChanged() async throws {
        let engine = try Engine.open(try scratchDir().appendingPathComponent("工程.db").path)
        let (updates, sink) = AsyncStream.makeStream(of: DocumentFollower.Update.self)
        let follow = DocumentFollower.start(engine) { sink.yield($0) }
        var next = updates.makeAsyncIterator()
        func redraws() async throws -> Bool { DocumentFollower.redraws(try #require(await next.next()).change) }

        let f = try sample("重组素材.mov", bytes: 64)
        _ = try await engine.perform(ImportAsset(id: "a", identity: try FileIdentity.read(f.path), media: eightSeconds),
                                     actor: "user")
        #expect(try await !redraws())                                   // 只登记素材
        _ = try await engine.setAutoAdopt(true, actor: "user")
        #expect(try await !redraws())                                   // 开关设置
        _ = try await engine.perform(InsertClip(track: "v1", clip: Clip(id: "c", asset: "a", sourceIn: 0,
                                                                         sourceOut: second, start: 0)), actor: "user")
        #expect(try await redraws())
        _ = try await engine.perform(SetCanvas(width: 640, height: 360), actor: "user")
        #expect(try await redraws())
        follow.cancel()
        await engine.close()
    }

    /// 预览刚开始重组（还没有画面）就退出：封面不看预览，按文档取那一帧，照样是 JPEG，长边不过 960。
    @MainActor @Test func coverComesFromTheDocumentWhilePreviewIsReloading() async throws {
        let engine = try Engine.open(try scratchDir().appendingPathComponent("工程.db").path)
        let grab = CoverFrame.grab(FrameGrabber())
        #expect(await CoverFrame.take(engine, at: 0, grab: grab) == nil)         // 空时间线没有封面

        let media = MediaInfo(try await MediaProbe.probe(fixture))
        _ = try await engine.perform(ImportAsset(id: "a", identity: try FileIdentity.read(fixture.path), media: media),
                                     actor: "user")
        _ = try await engine.perform(InsertClip(track: "v1", clip: Clip(id: "c", asset: "a", sourceIn: 0,
                                                                         sourceOut: 2 * second, start: 0)), actor: "user")
        let preview = PreviewController()
        let timeline = try await CompositionBuilder().build(await engine.document())
        let reload = Task { try await preview.load(timeline) }
        #expect(preview.currentFrame() == nil)                                   // 重组进行中，预览没有画面

        let jpeg = try #require(await CoverFrame.take(engine, at: second, grab: grab))
        let image = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(jpeg.prefix(2) == Data([0xFF, 0xD8]) && max(image.width, image.height) <= CoverFrame.maxDimension)
        _ = try? await reload.value
        await engine.close()
    }

    /// 到期交回 nil 并取消卡住的取帧，旧封面留着。
    @Test func aStuckGrabTimesOutAndKeepsTheOldCover() async throws {
        let deadline = CoverTestDeadline()
        let grabbing = CoverTestSignal(), deliver = CoverTestSignal(), cancelled = CoverTestSignal()
        try await expectOldCover { engine in
            let take = Task {
                await CoverFrame.take(engine, at: 0, timeout: deadline.budget, clock: deadline.clock) { _, _ in
                    await withTaskCancellationHandler {
                        grabbing.signal()
                        await deliver.wait()
                        return Data("取消后产出的封面".utf8)
                    } onCancel: { cancelled.signal() }
                }
            }
            await grabbing.wait()
            await deadline.armed.wait()
            deadline.expire(wakeTimer: true)
            let jpeg = await take.value
            await cancelled.wait()
            deliver.signal()
            return jpeg
        }
    }

    @Test func expiryPublishesNilBeforeCancellingTheGrab() async {
        let deadline = ContinuousClock.now
        let jpeg: Data? = await withCheckedContinuation { continuation in
            let result = CoverFrameResult(continuation, deadline: deadline, now: { deadline })
            result.expire {
                #expect(!result.submit(Data("取消后产出的封面".utf8)))
            }
        }
        #expect(jpeg == nil)
    }

    @Test(arguments: [Duration.zero, .nanoseconds(1)])
    func aFrameArrivingAtOrAfterTheDeadlineKeepsTheOldCover(pastDeadline: Duration) async throws {
        let deadline = CoverTestDeadline(), deliver = CoverTestSignal()
        try await expectOldCover { engine in
            let take = Task {
                await CoverFrame.take(engine, at: 0, timeout: deadline.budget, clock: deadline.clock) { _, _ in
                    await deliver.wait()
                    return Data("到期才产出的封面".utf8)
                }
            }
            await deadline.armed.wait()
            // 时钟已到期，计时任务还没获调度。让帧先竞争提交。
            deadline.expire(wakeTimer: false, by: pastDeadline)
            deliver.signal()
            return await take.value
        }
    }

    private func expectOldCover(after take: (Engine) async -> Data?) async throws {
        let lib = try Library.open(try scratchDir().path)
        let item = try lib.create(name: "封面")
        let engine = try lib.open(item.id)
        let old = Data("旧封面".utf8)
        #expect(try CoverFrame.write(old, id: item.id, in: lib))
        let path = lib.projectDirectory(item.id) + "/cover.jpg"
        let jpeg = await take(engine)
        #expect(jpeg == nil)
        #expect(try !CoverFrame.write(jpeg, id: item.id, in: lib))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == old)
        #expect(try lib.list().first { $0.id == item.id }?.cover == path)
        await engine.close()
    }

    /// 同一个作品连着存两次封面（回首页、又打开、又回首页）：先请求的那一帧晚取到，也盖不掉后请求的；退出时
    /// 等 `pending`，帧还没取到的那次也等得到、写得完。
    @MainActor @Test func coverSavesKeepRequestOrderAndQuitWaitsForThem() async throws {
        let lib = try Library.open(try scratchDir().path)
        let item = try lib.create(name: "封面")
        let engine = try lib.open(item.id)
        let saves = CoverSaves<Bool>()
        let write: @Sendable (Data) async -> Bool? = { try? CoverFrame.write($0, id: item.id, in: lib) }
        let slow = Task<Data?, Never> {
            try? await Task.sleep(for: .milliseconds(300))
            return Data("先请求的".utf8)
        }
        _ = saves.enqueue(item.id, jpeg: slow, write: write)
        _ = saves.enqueue(item.id, jpeg: Task { Data("后请求的".utf8) }, write: write)
        for t in saves.pending { await t.value } // 退出时就这么等
        let path = lib.projectDirectory(item.id) + "/cover.jpg"
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("后请求的".utf8))
        #expect(try lib.list().first { $0.id == item.id }?.cover == path)
        await engine.close()
    }
}

private struct CoverTestSignal: Sendable {
    private let stream = AsyncStream<Void>.makeStream()
    func signal() { stream.continuation.finish() }
    func wait() async {
        var next = stream.stream.makeAsyncIterator()
        _ = await next.next()
    }
}

private final class CoverTestDeadline: Sendable {
    let budget: Duration = .milliseconds(200)
    let armed = CoverTestSignal()
    private let timer = CoverTestSignal()
    private let start = ContinuousClock.now
    private let elapsed = Mutex<Duration>(.zero)

    var clock: CoverFrame.DeadlineClock {
        .init(now: { self.start.advanced(by: self.elapsed.withLock { $0 }) }, sleepUntil: { deadline in
            #expect(deadline == self.start.advanced(by: self.budget))
            self.armed.signal()
            await self.timer.wait()
            try Task.checkCancellation()
        })
    }

    func expire(wakeTimer: Bool, by overrun: Duration = .zero) {
        elapsed.withLock { $0 = budget + overrun }
        if wakeTimer { timer.signal() }
    }
}
