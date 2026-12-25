import Foundation

func verify(_ file: String) throws -> Bool {
    let xml = try XMLDocument(contentsOf: URL(fileURLWithPath: file), options: [.nodeLoadExternalEntitiesNever])
    let clipOrder = try xml.nodes(forXPath: "/fcpxml/project/sequence/spine/*").map(\.name)
    let gap = try xml.nodes(forXPath: "/fcpxml/project/sequence/spine/gap[@offset='1s' and @duration='1s']")
    let rate = try xml.nodes(forXPath: "/fcpxml/resources/format[@id=/fcpxml/project/sequence/@format]/@frameDuration")
    print("片段和间隙顺序 \(clipOrder.compactMap { $0 })，1 秒处的 1 秒间隙 \(gap.count) 个，帧长 \(rate.compactMap(\.stringValue))")
    return clipOrder == ["asset-clip", "gap", "asset-clip"] && gap.count == 1 && rate.map(\.stringValue) == ["1/30s"]
}

exit(try verify(CommandLine.arguments[1]) ? 0 : 1)
