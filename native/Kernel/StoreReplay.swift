// 工程库的打开和重放（从 Store.swift 搬出来，代码没改，只是 Row、prepareLookup、row 从 private 改成内部可见，
// Store.swift 里的撤销、打开要用）：最近能用的快照加重放其后的日志，推进撤销重做栈，核对撤销链。
import Foundation

extension Store {
    static func load(_ db: Connection, dir: String, mode: ReplayMode, useSnapshot: Bool,
                     registry: CommandRegistry, through seq: Int64? = nil) throws -> (SnapshotState, LoadInfo) {
        let last = try seq ?? Int64(db.scalar("SELECT IFNULL(MAX(seq), 0) FROM journal") ?? "0") ?? 0
        let lookup = try prepareLookup(db)
        defer { lookup.finalize() }
        var state = SnapshotState(document: Document(), history: History())
        var from: Int64 = 0
        if useSnapshot, let (seq, snapshot) = newestSnapshot(dir, last: last, lookup: lookup) {
            from = seq
            state = snapshot
        }
        let q = try db.prepare("SELECT seq, name, params, diff, link FROM journal WHERE seq > ? AND seq <= ? ORDER BY seq")
        defer { q.finalize() }
        try q.bind(1, from)
        try q.bind(2, last)
        var expected = from + 1
        while try q.step() {
            let seq = q.int64(0)
            guard seq == expected else {
                throw KernelError.corrupt("日志序号不连续：应为 \(expected)，读到 \(seq)")
            }
            let stored = try decode(Diff.self, q.data(3), what: "第 \(seq) 条的差异")
            do {
                try replay(seq: seq, name: q.text(1) ?? "", params: q.data(2), diff: stored, link: q.int64(4),
                           into: &state, mode: mode, registry: registry, lookup: lookup)
            } catch {
                guard let (clip, asset) = unregisteredReference(stored, in: state.document) else { throw error }
                throw KernelError.corrupt("这是开发期的旧工程：第 \(seq) 条日志里片段 \(clip) 引用的素材 \(asset) "
                                          + "没登记（那时还不要求先登记素材），这一版打不开")
            }
            expected += 1
        }
        guard expected - 1 == last else {
            throw KernelError.corrupt("日志只重放到第 \(expected - 1) 条，最后一条是 \(last)")
        }
        return (state, LoadInfo(snapshotSeq: from, replayed: Int(last - from), lastSeq: last))
    }

    /// 差异里放的素材片段引用了文档里（和这条差异自己）都没登记的素材：开发期（必须登记之前）建的工程。
    private static func unregisteredReference(_ diff: Diff, in doc: Document) -> (clip: String, asset: String)? {
        let steps = diff.group.isEmpty ? [diff] : diff.group
        let registered = Set(doc.assets.keys).union(steps.flatMap(\.addedAssets).map(\.id))
        for p in steps.flatMap(\.added) where p.clip.title == nil && !registered.contains(p.clip.asset) {
            return (p.clip.id, p.clip.asset)
        }
        return nil
    }

    /// 重放一条：改文档，推进撤销重做栈，并核对日志里记的撤销链对得上。
    private static func replay(seq: Int64, name: String, params: Data, diff: Diff, link: Int64,
                               into state: inout SnapshotState, mode: ReplayMode, registry: CommandRegistry,
                               lookup: Statement) throws {
        let h = state.history
        if name == "undo" || name == "redo" {
            let undo = name == "undo"
            let of = try decode(ReverseParams.self, params, what: "第 \(seq) 条的参数").of
            guard of != 0, of == (undo ? h.undo : h.redo), link == (undo ? h.redo : h.undo) else {
                throw KernelError.corrupt("第 \(seq) 条\(name)和撤销栈对不上")
            }
            let popped = try row(lookup, of)
            if mode == .command, diff != popped.diff.inverted() {
                throw KernelError.corrupt("第 \(seq) 条\(name)的差异不是第 \(of) 条的反向")
            }
            try diff.apply(to: &state.document)
            state.history = undo ? History(undo: popped.link, redo: seq) : History(undo: seq, redo: popped.link)
            return
        }
        switch mode {
        case .diff:
            try diff.apply(to: &state.document)
        case .command:
            let command = try registry.decodeForReplay(name: name, params: params)
            let canvasBefore = state.document.canvas
            var produced: Diff
            do { produced = try command.apply(to: &state.document) } catch KernelError.invalid(let m) {
                throw KernelError.corrupt("第 \(seq) 条命令重放失败：\(m)")
            }
            // clip-v4 及以前的插入（直接的，或采用建议里的一步）不顺带定画布（Canvas.swift）：之前没有画布、日志这条
            // 也没动画布时，现在的命令顺带定的画布照日志的来，去掉再比。
            if canvasBefore == nil, !diff.touchesCanvas {
                state.document.canvas = nil
                produced.dropCanvas()
            }
            guard produced == diff else {
                throw KernelError.corrupt("第 \(seq) 条命令重放出的差异和日志里存的不一致")
            }
            guard type(of: command).undoable == (link != notUndoable) else {
                throw KernelError.corrupt("第 \(seq) 条能不能撤销和登记表不一致")
            }
        }
        if link != notUndoable {
            guard link == h.undo else { throw KernelError.corrupt("第 \(seq) 条的撤销链和撤销栈对不上") }
            state.history = History(undo: seq, redo: 0)
        }
        if name == SetUndoFloor.name { state.history.redo = 0 }  // 定底线清掉重做栈（UndoFloor.swift）
    }

    /// 最新一份能用的快照：序号不超过日志最后一条，文件完好，并且和日志那一条对得上号。
    private static func newestSnapshot(_ dir: String, last: Int64, lookup: Statement) -> (Int64, SnapshotState)? {
        for seq in SnapshotFile.list(dir) where seq <= last {
            guard let data = FileManager.default.contents(atPath: SnapshotFile.path(dir, seq)),
                  let (header, state) = try? SnapshotFile.decode(data), header.seq == seq,
                  let row = try? row(lookup, seq),
                  header.entry == SnapshotFile.entryFingerprint(name: row.name, params: row.params,
                                                                diff: row.diffText, at: row.at)
            else { continue }
            return (seq, state)
        }
        return nil
    }

    struct Row {
        var name: String
        var params: String
        var diffText: String
        var diff: Diff
        var at: Int64
        var link: Int64
    }

    static func prepareLookup(_ db: Connection) throws -> Statement {
        try db.prepare("SELECT name, params, diff, at, link FROM journal WHERE seq = ?")
    }

    static func row(_ lookup: Statement, _ seq: Int64) throws -> Row {
        lookup.reset()
        defer { lookup.reset() }
        try lookup.bind(1, seq)
        guard try lookup.step() else { throw KernelError.corrupt("日志里没有第 \(seq) 条") }
        return Row(name: lookup.text(0) ?? "", params: lookup.text(1) ?? "", diffText: lookup.text(2) ?? "",
                   diff: try decode(Diff.self, lookup.data(2), what: "第 \(seq) 条的差异"),
                   at: lookup.int64(3), link: lookup.int64(4))
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data, what: String) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch {
            throw KernelError.corrupt("\(what)读不出来：\(error)")
        }
    }
}

private extension Diff {
    /// 这条差异（连同成组的各步）改不改画布。
    var touchesCanvas: Bool { canvas != nil || group.contains { $0.touchesCanvas } }

    mutating func dropCanvas() {
        canvas = nil
        for k in group.indices { group[k].dropCanvas() }
    }
}
