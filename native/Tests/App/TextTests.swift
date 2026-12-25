// 界面文字的格式：文件名中间省略、修改时间、文件大小、时长；作品起名；导出的默认文件名和进度。
import Foundation
import Testing

@Suite struct TextTests {
    /// 导出的默认文件名（界面的存储面板和 Agent 的默认位置共用）和进度的写法。
    @Test func exportFileNameAndProgress() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current // 文件名按本机时间
        let now = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 9, minute: 5, second: 7)))
        #expect(UIText.exportFileName("第12期/口播:终版", at: now) == "第12期-口播-终版-20261210-090507.mp4")
        #expect(UIText.exportRunning(0.379) == "导出中 37%")
        #expect(UIText.exportRunning(1.2) == "导出中 100%")
        #expect(UIText.exportRunning(-1) == "导出中 0%")
    }

    @Test func longFileNamesKeepTheStartAndTheExtension() {
        let s = UIFormat.middleTruncate("第12期-补拍素材-第二版-调色后-最终版.mov", limit: 16)
        #expect(s.count == 16)
        #expect(s.hasPrefix("第12期"))
        #expect(s.hasSuffix(".mov"))
        #expect(s.contains("…"))
        #expect(UIFormat.middleTruncate("短.mov", limit: 16) == "短.mov")
        let noExt = UIFormat.middleTruncate(String(repeating: "长", count: 30), limit: 11)
        #expect(noExt.count == 11)
    }

    @Test func modifiedTimesReadLikeSpeech() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let now = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 15)))
        func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) throws -> Double {
            try #require(cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min)))
                .timeIntervalSince1970
        }
        #expect(UIFormat.modified(try at(2026, 12, 10, 14, 32), now: now, calendar: cal) == "今天 14:32")
        #expect(UIFormat.modified(try at(2026, 12, 9, 9, 5), now: now, calendar: cal) == "昨天 09:05")
        #expect(UIFormat.modified(try at(2026, 12, 3, 9, 5), now: now, calendar: cal) == "12月3日")
        #expect(UIFormat.modified(try at(2025, 1, 2, 9, 5), now: now, calendar: cal) == "2025年1月2日")
    }

    @Test func sizesUseFinderUnits() {
        #expect(UIFormat.bytes(0) == "0 字节")
        #expect(UIFormat.bytes(820_000) == "820 KB")
        #expect(UIFormat.bytes(1_810_000_000) == "1.8 GB")
        #expect(UIFormat.bytes(25_600_000) == "25.6 MB")
    }

    @Test func workSubtitleSaysWhenItWasLastOpened() {
        let w = WorkRow(id: "1", name: "甲", openedAt: Int64(Date().timeIntervalSince1970 * 1000))
        #expect(UIFormat.workSubtitle(w).hasPrefix("最近打开：今天 "))
    }

    @Test func durationsReadLikeAClock() {
        #expect(UIFormat.duration(8.9) == "0:08")
        #expect(UIFormat.duration(725) == "12:05")
        #expect(UIFormat.duration(3723) == "1:02:03")
    }

    @Test func workNamesAreTrimmedCappedAndCountUp() {
        #expect(WorkNames.clean("  第 12 期  ", fallback: "x") == "第 12 期")
        #expect(WorkNames.clean(" ", fallback: "未命名作品 3") == "未命名作品 3")
        #expect(WorkNames.clean(String(repeating: "剪", count: 80), fallback: "x").count == 60)
        #expect(WorkNames.defaultName(existing: []) == "未命名作品 1")
        #expect(WorkNames.defaultName(existing: ["未命名作品 1", "未命名作品 3"]) == "未命名作品 2")
    }
}
