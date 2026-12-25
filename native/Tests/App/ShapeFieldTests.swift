// 属性栏的蒙版和模糊：一项改动套在当前的形状上（选形状时没有就摆在正中、半宽半高，有就只换形状；数值夹到
// 范围里；没有形状时改数值不发）；落成 set_mask、remove_mask、set_blur（强度和范围各改各的，0 是去掉模糊）；
// 纯音频的片段切片里记着没有画面。
import Foundation
import Kernel
import Testing

/// 视频 v0、文字 txt、纯音频 s0。
private func doc() throws -> Document {
    var d = Document()
    let f = try sample("形状素材.mov", bytes: 128), g = try sample("形状声音.m4a", bytes: 64)
    var sound = eightSeconds
    (sound.width, sound.height, sound.frameDuration) = (0, 0, 0)
    _ = try ImportAsset(id: "a", identity: try FileIdentity.read(f.path), media: eightSeconds).apply(to: &d)
    _ = try ImportAsset(id: "s", identity: try FileIdentity.read(g.path), media: sound).apply(to: &d)
    _ = try InsertClip(track: "v1", clip: Clip(id: "v0", asset: "a", sourceIn: 0, sourceOut: 100, start: 0)).apply(to: &d)
    _ = try InsertClip(track: "a1", clip: Clip(id: "s0", asset: "s", sourceIn: 0, sourceOut: 100, start: 0)).apply(to: &d)
    _ = try AddText(track: "t1", id: "txt", start: 0, end: 100, title: Title(text: "字", size: 80), x: 500, y: 500)
        .apply(to: &d)
    return d
}

/// 定位并执行；返回执行的命令，丢掉的返回丢掉的原因。
private func run(_ i: TimelineIntent, _ d: inout Document) throws -> Any {
    switch i.resolve(in: d) {
    case .run(let c):
        _ = try c.apply(to: &d)
        return c
    case .drop(let why): return why
    }
}

@Suite struct ShapeFieldTests {
    @Test func editsApplyToTheCurrentShape() {
        let fresh = ShapeField.fresh(.ellipse)
        #expect(ShapeField.apply(.shape(.ellipse), to: nil) == fresh && fresh.x == 500 && fresh.w == 500)
        var tilted = fresh
        tilted.rotation = 300
        #expect(ShapeField.apply(.shape(.rect), to: tilted)?.shape == .rect)
        #expect(ShapeField.apply(.shape(.rect), to: tilted)?.rotation == 300)
        #expect(ShapeField.apply(.shape(nil), to: tilted) == nil && ShapeField.apply(.number(.x, 1), to: nil) == nil)
        // 夹到内核的范围里
        let m = [(Mask.Field.x, 5000), (.w, 0), (.feather, -5)]
            .reduce(fresh as Mask?) { ShapeField.apply(.number($1.0, $1.1), to: $0) }
        #expect(m?.x == 2000 && m?.w == 1 && m?.feather == 0)
        #expect(ShapeField.apply(.inverted(true), to: fresh)?.inverted == true)
        #expect(EffectField.parse("12.6", range: ShapeField.blurRange, tenths: false) == 13)
        #expect(EffectField.parse("150", range: ShapeField.blurRange, tenths: false) == 100)
    }

    @Test func maskEditsBecomeSetMaskOrRemoveMask() throws {
        var d = try doc()
        let first = try #require(try run(.editMask(clip: "v0", edit: .shape(.ellipse)), &d) as? SetMask)
        #expect(first.mask == ShapeField.fresh(.ellipse) && d.clip("v0")?.clip.mask == first.mask)
        let moved = try #require(try run(.editMask(clip: "v0", edit: .number(.x, 250)), &d) as? SetMask)
        #expect(moved.mask.x == 250 && moved.mask.shape == .ellipse && moved.mask.w == 500)
        #expect(try run(.editMask(clip: "v0", edit: .number(.x, 250)), &d) as? String == UIText.noChange)
        #expect(try run(.editMask(clip: "v0", edit: .shape(nil)), &d) is RemoveMask && d.clip("v0")?.clip.mask == nil)
        #expect(try run(.editMask(clip: "v0", edit: .number(.y, 1)), &d) as? String == UIText.noChange)
        #expect(try run(.editMask(clip: "txt", edit: .shape(.rect)), &d) is SetMask) // 文字也能加
        #expect(try run(.editMask(clip: "gone", edit: .shape(.rect)), &d) as? String == UIText.clipGone)
    }

    @Test func blurAmountAndRegionChangeSeparately() throws {
        var d = try doc()
        #expect(try run(.editBlurRegion(clip: "v0", edit: .shape(.rect)), &d) as? String == UIText.blurGone)
        let on = try #require(try run(.setBlur(clip: "v0", amount: 20), &d) as? SetBlur)
        #expect(on.amount == 20 && on.region == nil)
        let region = try #require(try run(.editBlurRegion(clip: "v0", edit: .shape(.rect)), &d) as? SetBlur)
        #expect(region.amount == 20 && region.region == ShapeField.fresh(.rect))
        let stronger = try #require(try run(.setBlur(clip: "v0", amount: 999), &d) as? SetBlur)
        #expect(stronger.amount == 100 && stronger.region == ShapeField.fresh(.rect))
        #expect(try run(.setBlur(clip: "v0", amount: 100), &d) as? String == UIText.noChange)
        _ = try run(.setBlur(clip: "v0", amount: 0), &d)
        #expect(d.clip("v0")?.clip.blur == nil)
    }

    @Test func sliceKnowsWhichClipsHavePicture() throws {
        let d = try doc()
        #expect(TimelineSlice.placed(d, "v0")?.item.hasPicture == true)
        #expect(TimelineSlice.placed(d, "txt")?.item.hasPicture == true)
        #expect(TimelineSlice.placed(d, "s0")?.item.hasPicture == false)
    }
}
