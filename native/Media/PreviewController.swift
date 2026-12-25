// 预览：包一层 AVPlayer。界面把 `player` 挂到自己的 AVPlayerLayer 上；这里管换合成、定位、拖动、取当前帧。
// 走合成器时播放项挂同一份视频合成：标题、摆放、不透明度都在画面里，界面不用再叠东西。
//
// 拖动只用「同一时刻一个精确定位、只追最新位置」（验证二，苹果 QA1820）：定位在飞的时候来了新位置只记最新的，
// 上一个完成再去最新的。不落关键帧（画面跳），也不自己解码顺解（倒拖慢）。
// 取当前帧（快测靠它核对预览出了画；界面存封面帧走 FrameGrabber）。
// 等待都不轮询：播放项就绪用键值观察 status，新画面看视频输出的「媒体数据要变了」通知。
import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import Kernel

@MainActor
public final class PreviewController {
    public let player = AVPlayer()
    private var output: AVPlayerItemVideoOutput?
    /// 现在这份合成里有画面的时间段。
    private var videoRanges: [CMTimeRange] = []
    private var lastFrame: CVReadOnlyPixelBuffer?
    /// 定位过以后、新画面还没取到。
    private var frameStale = true
    /// 走合成器时一帧的长度、时间线最后一刻。
    private var frameLength: CMTime?
    private var end = CMTime.zero
    /// 定位以后比这一刻早的画面不收：换播放项时合成器先渲了 0 秒那帧，定位完它还排在视频输出里（只在走合成器时有）。
    private var floor: CMTime?
    private var seeking = false
    private var pending: CMTime?
    private var settleWaiters: [CheckedContinuation<Void, Never>] = []
    private let frameSignal = FrameSignal()
    /// 第几次 load。新的 load 顶替旧的：叫醒旧的等待，旧的醒来看到不是自己就按取消结束，不等到超时。
    private var loads = 0
    private var readinessShot: OneShot<AVPlayerItem.Status>?
    /// 快测用：让旧的 load 确实要等起始帧，再换上下一份合成。
    var firstFrameAvailableForTest: (@MainActor () -> Bool)?
    private lazy var imageContext = CIContext(options: [.cacheIntermediates: false])

    /// 拖动统计：发出的精确定位次数、完成次数（被更新的位置顶掉的不算完成）。
    public private(set) var seeksStarted = 0
    public private(set) var seeksFinished = 0

    public init() {
        player.actionAtItemEnd = .pause
    }

    /// 当前播放位置，flick。
    public var currentTime: Ticks { MediaTime.ticks(player.currentTime()) ?? 0 }

    /// 换上一份合成，精确定位到 `at`，等这一帧解出来才返回。超过 `timeout` 秒还没出画、播放项失败就报错；
    /// 等的时候被新的 load 顶掉或者调用方取消了，抛 CancellationError。
    public func load(_ timeline: ComposedTimeline, at: Ticks = 0, timeout: Double = 5) async throws {
        loads += 1
        let mine = loads
        readinessShot?.resume(.unknown)
        frameSignal.wake()
        let item = AVPlayerItem(asset: timeline.composition)
        item.audioMix = timeline.audioMix
        item.videoComposition = timeline.videoComposition
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: CVPixelBufferAttributes())
        out.setDelegate(frameSignal, queue: .main)
        item.add(out)
        output = out
        videoRanges = timeline.videoRanges
        frameLength = timeline.videoComposition?.frameDuration
        end = MediaTime.cmTime(max(timeline.duration - 1, 0))
        lastFrame = nil
        frameStale = true
        pending = nil
        player.replaceCurrentItem(with: item)
        let deadline = Date().addingTimeInterval(timeout)
        let check = { try self.stillCurrent(mine, item) }
        let status = await readiness(of: item, timeout: timeout)
        try check()
        switch status {
        case .readyToPlay: break
        case .failed: throw MediaError.unreadable("播放项没就绪：\(item.error?.localizedDescription ?? "")")
        default: throw MediaError.unreadable("播放项 \(timeout) 秒没就绪")
        }
        // 走合成器时先等起始帧出来再定位。定位抢在播放器发起始帧的合成请求之前的话，系统会把起始帧的源画面配给目标
        // 时刻的合成请求：出来的帧标的是目标时刻、画面却是旧的，floor 拦不住（机器忙时约十次一次，事后也不补正确的）。
        if frameLength != nil, !(try await waitForOutput(until: deadline, check: check)) {
            throw MediaError.unreadable("\(timeout) 秒没出第一帧")
        }
        let target = MediaTime.cmTime(min(max(at, 0), max(timeline.duration - 1, 0)))
        floor = frameLength.map { target - $0 }
        seeksStarted += 1
        let finished = await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        try check()
        if finished { seeksFinished += 1 }
        guard try await waitForFrame(until: deadline, check: check) else { throw MediaError.unreadable("\(timeout) 秒没出第一帧") }
    }

    /// 第 `mine` 次 load 还作数：没被新的顶掉、调用方没取消；播放项失败了直接报错，不等到超时。
    private func stillCurrent(_ mine: Int, _ item: AVPlayerItem) throws {
        guard mine == loads, !Task.isCancelled else { throw CancellationError() }
        if item.status == .failed { throw MediaError.unreadable("播放项失败：\(item.error?.localizedDescription ?? "")") }
    }

    /// 等播放项的 status 离开 unknown；超时返回 unknown。
    private func readiness(of item: AVPlayerItem, timeout: Double) async -> AVPlayerItem.Status {
        let done = OneShot<AVPlayerItem.Status>()
        readinessShot = done
        defer { if readinessShot === done { readinessShot = nil } }
        let observation = item.observe(\.status, options: [.initial, .new]) { item, _ in
            let status = item.status
            if status != .unknown { done.resume(status) }
        }
        defer { observation.invalidate() }
        return await done.wait(timeout: timeout, fallback: .unknown)
    }

    /// 等视频输出里有了画面（随便哪一帧，不取走）；超过 deadline 返回 false。等法和 waitForFrame 一样。
    private func waitForOutput(until deadline: Date, check: () throws -> Void) async throws -> Bool {
        while true {
            try check()
            guard let output else { return false }
            if firstFrameAvailableForTest?() ?? output.hasNewPixelBuffer(forItemTime: end) { return true }
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return false }
            let next = frameSignal.arm()
            output.requestNotificationOfMediaDataChange(withAdvanceInterval: 0)
            await next.wait(timeout: min(left, 0.25), fallback: ())
        }
    }

    /// 等视频输出给出当前位置的画面：有就取；没有就先登记等待、再请它在新画面到来时通知，直到 deadline。
    /// 先登记再请求，通知不会落空；每 0.25 秒再看一次只是保险。单轨直读停在空档里（那里没有画面，播放器不出帧）不等。
    /// 每一轮先过 `check`（load 被顶掉了就不再取新播放项的帧）。
    private func waitForFrame(until deadline: Date, check: () throws -> Void = {}) async throws -> Bool {
        while true {
            try check()
            if grabFrame(at: player.currentTime()) { return true }
            let now = player.currentTime()
            guard videoRanges.contains(where: { $0.containsTime(now) }) else {
                lastFrame = nil
                frameStale = false
                return true
            }
            let left = deadline.timeIntervalSinceNow
            guard left > 0, let output else { return false }
            let next = frameSignal.arm()
            output.requestNotificationOfMediaDataChange(withAdvanceInterval: 0)
            await next.wait(timeout: min(left, 0.25), fallback: ())
        }
    }

    public func play() { player.play() }
    public func pause() { player.pause() }

    /// 拖到 `ticks`。定位在飞时只记下最新位置，上一个完成后立刻去最新的。
    public func scrub(to ticks: Ticks) {
        let target = MediaTime.cmTime(max(ticks, 0))
        if seeking {
            pending = target
        } else {
            startSeek(target)
        }
    }

    /// 等拖动落定：没有在飞的定位、没有待去的位置，并且落定处的画面已经出来。
    public func settle() async {
        if seeking || pending != nil {
            await withCheckedContinuation { settleWaiters.append($0) }
        }
        if frameStale { _ = try? await waitForFrame(until: Date().addingTimeInterval(2)) }
    }

    private func startSeek(_ target: CMTime) {
        seeking = true
        frameStale = true
        floor = frameLength.map { CMTimeMinimum(target, end) - $0 }
        seeksStarted += 1
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in self?.seekDone(finished) }
        }
    }

    private func seekDone(_ finished: Bool) {
        if finished { seeksFinished += 1 }
        seeking = false
        if let next = pending {
            pending = nil
            startSeek(next)
            return
        }
        let waiters = settleWaiters
        settleWaiters.removeAll()
        for w in waiters { w.resume() }
    }

    /// 视频输出有这个时刻的新画面就取下来记住（定位后早于 `floor` 的不算）。
    @discardableResult
    private func grabFrame(at time: CMTime) -> Bool {
        guard let output, output.hasNewPixelBuffer(forItemTime: time) else { return false }
        let got = output.pixelBufferAndDisplayTime(forItemTime: time)
        guard let pb = got.pixelBuffer else { return false }
        if let floor, got.itemTimeForDisplay < floor { return false }
        lastFrame = pb
        frameStale = false
        floor = nil
        return true
    }

    /// 当前帧的图像（已按色彩标记转成 sRGB 8 位）。还没出过画面、或停在空档里时为 nil。
    public func currentFrame(maxDimension: Int? = nil) -> CGImage? {
        grabFrame(at: player.currentTime())
        guard let frame = lastFrame else { return nil }
        var image = frame.withUnsafeBuffer { CIImage(cvPixelBuffer: $0) }
        if let m = maxDimension, m > 0 {
            let longest = max(image.extent.width, image.extent.height)
            if longest > CGFloat(m) {
                let s = CGFloat(m) / longest
                image = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
            }
        }
        let rect = image.extent.integral
        return imageContext.createCGImage(image, from: rect, format: .RGBA8,
                                          colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }
}

/// 视频输出「新画面要到了」的通知，转成可以等的事件（带超时）。
private final class FrameSignal: NSObject, AVPlayerItemOutputPullDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: OneShot<Void>?

    /// 登记下一次通知的等待者（同步，在请求通知之前调）。
    func arm() -> OneShot<Void> {
        let shot = OneShot<Void>()
        lock.withLock { pending = shot }
        return shot
    }

    func outputMediaDataWillChange(_ sender: AVPlayerItemOutput) { wake() }

    /// 叫醒正在等的（新画面到了，或者换了新的 load）。
    func wake() {
        lock.withLock { pending }?.resume(())
    }
}

/// 只放行一次的等待：通知和超时谁先到算谁。通知可以从任何线程来。
final class OneShot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Value, Never>?
    private var value: Value?

    func resume(_ v: Value) {
        let w: CheckedContinuation<Value, Never>? = lock.withLock {
            guard value == nil else { return nil }
            value = v
            defer { waiter = nil }
            return waiter
        }
        w?.resume(returning: v)
    }

    func wait(timeout: Double, fallback: Value) async -> Value {
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(timeout))) != nil else { return }
            self?.resume(fallback)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { c in
            let ready: Value? = lock.withLock {
                if value == nil { waiter = c }
                return value
            }
            if let ready { c.resume(returning: ready) }
        }
    }
}
