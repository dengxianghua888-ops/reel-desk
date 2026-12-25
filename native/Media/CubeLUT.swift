// LUT（.cube，3D）：登记时整份读进来解析一遍，读不了、格式不对、太大就报错，不登记，不等到渲染时才发现。渲染时按
// 素材找回文件、解析好的按文件身份缓存在 SourceCatalog 里（换了文件重读）。内核只存格子边长（MediaInfo.lut）。
//
// - 格式（Adobe Cube LUT 1.0，Resolve 写的也认）：# 开头是注释；关键字 TITLE、LUT_3D_SIZE N、DOMAIN_MIN、DOMAIN_MAX、
//   LUT_3D_INPUT_RANGE 在数据前面；数据 N³ 行，每行三个数，红变化最快、其次绿、最后蓝，和 Core Image 的颜色立方体
//   同一个顺序。1D LUT、定义域不是 0…1 的还不支持。
// - 边长 2…128（Core Image 颜色立方体的上限），文件至多 100 MB：LUT 不是原片，大小有上限，整份读不违反第 1 条。
// - 套在哪、怎么混见 Compositor.swift（dress 最前面、缩好之前，按 grade.amount 和原样的混）。
import Foundation
import Kernel
import UniformTypeIdentifiers

public struct CubeLUT: Sendable, Equatable {
    public static let sizes = 2...128
    static let maxBytes = 100 << 20

    /// 格子边长。
    public let size: Int
    /// 颜色立方体要的 RGBA Float32，size³ 个，红变化最快。
    let data: Data

    /// 读一个 .cube 文件并解析。
    public static func load(_ url: URL) throws -> CubeLUT {
        let name = url.lastPathComponent
        let bytes: Int
        do {
            bytes = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        } catch {
            throw MediaError.unreadable(url.path)
        }
        guard bytes <= maxBytes else { throw MediaError.unsupported("\(name)：LUT 文件超过 100 MB") }
        let text: Data
        do { text = try Data(contentsOf: url) } catch { throw MediaError.unreadable("\(name)：\(error.localizedDescription)") }
        return try parse(text, name: name)
    }

    /// 解析 .cube 的内容。`name` 只用来写报错。
    public static func parse(_ text: Data, name: String) throws -> CubeLUT {
        var bytes = [UInt8](text)
        bytes.append(0)   // strtof 要以 0 结尾
        var size: Int?
        var rows = 0
        var values: [Float] = []
        func bad(_ why: String) -> MediaError { .invalid("\(name)：\(why)") }
        try bytes.withUnsafeBufferPointer { buf in
            let base = UnsafeRawPointer(buf.baseAddress!).assumingMemoryBound(to: CChar.self)
            let end = buf.count - 1
            var i = 0, line = 0
            while i < end {
                line += 1
                var j = i
                while j < end, buf[j] != 10, buf[j] != 13 { j += 1 }
                defer { i = j + 1 }
                var k = i
                while k < j, buf[k] == 32 || buf[k] == 9 { k += 1 }
                guard k < j, buf[k] != 35 else { continue }   // 空行、注释
                let isKeyword = (65...90).contains(buf[k]) || (97...122).contains(buf[k])
                // 一行里的数：从 k 起读 `count` 个，读完只剩空白或注释。
                func numbers(_ count: Int) throws -> [Float] {
                    var out: [Float] = []
                    var p = UnsafeMutablePointer(mutating: base + k)
                    for _ in 0..<count {
                        var next: UnsafeMutablePointer<CChar>?
                        let v = strtof(p, &next)
                        guard let next, next != p, next - UnsafeMutablePointer(mutating: base) <= j, v.isFinite else {
                            throw bad("第 \(line) 行要 \(count) 个数")
                        }
                        out.append(v)
                        p = next
                    }
                    var q = p - UnsafeMutablePointer(mutating: base)
                    while q < j, buf[q] == 32 || buf[q] == 9 { q += 1 }
                    guard q == j || buf[q] == 35 else { throw bad("第 \(line) 行多出东西") }
                    return out
                }
                if isKeyword {
                    var e = k
                    while e < j, buf[e] != 32, buf[e] != 9 { e += 1 }
                    let word = String(decoding: buf[k..<e], as: UTF8.self)
                    k = e
                    guard rows == 0 else { throw bad("关键字 \(word) 写在数据后面") }
                    switch word {
                    case "LUT_3D_SIZE":
                        let v = try numbers(1)[0]   // 先查范围再转整数：1e30 这样的转不了，会直接崩
                        guard v == v.rounded() else { throw bad("格子边长 \(v) 不是整数") }
                        guard v >= Float(Self.sizes.lowerBound), v <= Float(Self.sizes.upperBound) else {
                            throw MediaError.unsupported("\(name)：格子边长 \(v)，只支持 2…128")
                        }
                        let n = Int(v)
                        size = n
                        values.reserveCapacity(n * n * n * 4)
                    case "LUT_1D_SIZE": throw MediaError.unsupported("\(name)：只支持 3D LUT")
                    case "DOMAIN_MIN", "DOMAIN_MAX", "LUT_3D_INPUT_RANGE":
                        let v = try numbers(word == "LUT_3D_INPUT_RANGE" ? 2 : 3)
                        let want: Float = word == "DOMAIN_MAX" ? 1 : 0
                        guard word == "LUT_3D_INPUT_RANGE" ? v == [0, 1] : v.allSatisfy({ $0 == want }) else {
                            throw MediaError.unsupported("\(name)：定义域不是 0…1")
                        }
                    default: break   // TITLE 和不认识的关键字
                    }
                    continue
                }
                guard let size else { throw bad("数据前面没有 LUT_3D_SIZE") }
                guard rows < size * size * size else { throw bad("数据多于 \(size)³ 行") }
                values += try numbers(3)
                values.append(1)
                rows += 1
            }
        }
        guard let size else { throw bad("没有 LUT_3D_SIZE") }
        guard rows == size * size * size else { throw bad("应有 \(size * size * size) 行数据，只有 \(rows) 行") }
        return CubeLUT(size: size, data: values.withUnsafeBufferPointer { Data(buffer: $0) })
    }
}

extension MediaInfo {
    /// LUT 素材的媒体属性：只有格子边长，没有画面、声音、时长。
    init(lut: CubeLUT) {
        self.init(duration: 0, width: 0, height: 0, frameDuration: 0, variableFrameRate: false, codec: "cube", bitDepth: 0,
                  transfer: "", primaries: "", matrix: "", rotation: 0, hasAudio: false, lut: lut.size)
    }
}

extension MediaProbe {
    /// 登记用的媒体属性：.cube 是 LUT，整份读进来解析（读不了、格式不对就报错，不登记）；图片读文件头（StillImage.swift）；
    /// 别的按音视频探测。
    public static func info(_ url: URL) async throws -> MediaInfo {
        if UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true {
            return try await Task.detached(priority: .userInitiated) { try MediaInfo(still: url) }.value
        }
        guard url.pathExtension.lowercased() == "cube" else { return MediaInfo(try await probe(url)) }
        return MediaInfo(lut: try await Task.detached(priority: .userInitiated) { try CubeLUT.load(url) }.value)
    }
}
