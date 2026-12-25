// 改文档的唯一入口：套用一份差异。命令先校验、算出差异，再交给这里；重放日志、撤销重做也走这里。
//
// 每一步先查后改；后面哪一步不合法，前面做过的步骤按原样就地撤回，文档和调用前一样。
// 不复制文档：耗时只和差异大小、被改轨道上插入点之后的片段数有关（数组挪位、平移），和文档总片段数无关。
import Foundation

extension Document {
    /// 按顺序套用：改画布 → 登记素材 → 换文件 → 新建轨道 → 拿走 → 平移 → 放上 → 删轨道 → 去掉素材。
    /// 不合法时抛 `.invalid`，文档不变。
    mutating func apply(_ diff: Diff) throws {
        if !diff.group.isEmpty { return try applyGroup(diff.group) }
        var done: [Step] = []
        do {
            if let change = diff.canvas {
                try changeCanvas(change)
                done.append(.canvas(change.old))
            }
            for asset in diff.addedAssets {
                try addAsset(asset)
                done.append(.addedAsset(asset.id))
            }
            for r in diff.relinked {
                try relinkAsset(r)
                done.append(.relinked(r.old))
            }
            if let id = diff.addedTrack {
                try addTrack(id)
                done.append(.addedTrack(id))
            }
            for (track, clips) in Self.byTrack(diff.removed) {
                try removeClips(clips, from: track)
                done.append(.removed(track, clips))
            }
            for s in diff.shifts {
                done.append(.shifted(s.track, try shift(s), s.by))
            }
            for (track, clips) in Self.byTrack(diff.added) {
                try insertClips(clips, into: track)
                done.append(.added(track, clips))
            }
            if let id = diff.removedTrack {
                done.append(.removedTrack(id, try removeTrack(id)))
            }
            for asset in diff.removedAssets {
                try removeAsset(asset)
                done.append(.removedAsset(asset))
            }
        } catch {
            for step in done.reversed() { revert(step) }
            throw error
        }
    }

    /// 成组的差异（采用一条建议）：逐个套；后面的不合法，就把套过的按反向倒着套回去，文档和调用前一样。
    private mutating func applyGroup(_ group: [Diff]) throws {
        var done = 0
        do {
            for d in group {
                try apply(d)
                done += 1
            }
        } catch {
            for d in group[..<done].reversed() { try? apply(d.inverted()) }
            throw error
        }
    }

    /// 做过的一步，撤回时用。
    private enum Step {
        case canvas(Canvas?)
        case addedAsset(String)
        case relinked(Asset)
        case addedTrack(String)
        case removed(String, [Clip])
        case shifted(String, Int, Ticks)
        case added(String, [Clip])
        case removedTrack(String, Int)
        case removedAsset(Asset)
    }

    /// 撤回一步。撤回的是刚做过的那一步，状态正好是做之前的反面，不会失败，所以不再检查。
    private mutating func revert(_ step: Step) {
        switch step {
        case .canvas(let old): canvas = old
        case .addedAsset(let id): unregister(id)
        case .relinked(let old): assets[old.id] = old
        case .addedTrack(let id): tracks.removeAll { $0.id == id }
        case .removed(let track, let clips): place(clips.sorted { $0.start < $1.start }, on: trackIndex(track)!)
        case .shifted(let track, let i, let by): move(trackIndex(track)!, from: i, by: -by)
        case .added(let track, let clips): take(clips, from: trackIndex(track)!)
        case .removedTrack(let id, let i): tracks.insert(Track(id: id), at: i)
        case .removedAsset(let asset): register(asset)
        }
    }

    /// 按轨道分组，保持轨道第一次出现的顺序（轨道就几条，线性找组）。
    private static func byTrack(_ placed: [Placed]) -> [(String, [Clip])] {
        var groups: [(String, [Clip])] = []
        for p in placed {
            if let g = groups.firstIndex(where: { $0.0 == p.track }) { groups[g].1.append(p.clip) } else {
                groups.append((p.track, [p.clip]))
            }
        }
        return groups
    }

    // MARK: 素材

    /// 登记素材。片段只能引用登记过的素材（见 `validateSource`），所以登记时不会已有片段引用这个 id。
    private mutating func addAsset(_ asset: Asset) throws {
        try asset.validate()
        guard assets[asset.id] == nil else { throw KernelError.invalid("素材 \(asset.id) 已登记") }
        register(asset)
    }

    /// 素材表和有序的 id 一起改。调用前已核对过：登记的不在表里，去掉的在。
    private mutating func register(_ asset: Asset) {
        assets[asset.id] = asset
        assetOrder.insert(asset.id, at: Self.upperBound(assetOrder, asset.id))
    }

    private mutating func unregister(_ id: String) {
        assets[id] = nil
        assetOrder.remove(at: Self.upperBound(assetOrder, id) - 1)
    }

    /// 换文件：只换身份，id 和媒体属性不变（用到它的片段照样合法）。
    private mutating func relinkAsset(_ r: Relink) throws {
        guard assets[r.old.id] == r.old else { throw KernelError.invalid("要换文件的素材 \(r.old.id) 和文档现状不一致") }
        guard r.new.id == r.old.id, r.new.media == r.old.media else {
            throw KernelError.invalid("换文件只能换身份，素材 \(r.old.id) 的 id 和媒体属性不能变")
        }
        try r.new.validate()
        assets[r.old.id] = r.new
    }

    private mutating func removeAsset(_ asset: Asset) throws {
        guard assets[asset.id] == asset else { throw KernelError.invalid("要去掉的素材 \(asset.id) 和文档现状不一致") }
        // 撤销栈后进先出，用到它的片段应当已经先撤掉；这里再核一遍，不留悬空引用。
        guard uses[asset.id, default: 0] == 0 else { throw KernelError.invalid("素材 \(asset.id) 还有片段在用") }
        unregister(asset.id)
    }

    // MARK: 轨道

    private mutating func addTrack(_ id: String) throws {
        guard !id.isEmpty else { throw KernelError.invalid("轨道 id 为空") }
        guard trackIndex(id) == nil else { throw KernelError.invalid("轨道 \(id) 已存在") }
        tracks.append(Track(id: id))
    }

    /// 删掉空轨道，返回它原来的下标。
    private mutating func removeTrack(_ id: String) throws -> Int {
        guard let t = trackIndex(id) else { throw KernelError.invalid("轨道 \(id) 不存在") }
        guard tracks[t].clips.isEmpty else { throw KernelError.invalid("轨道 \(id) 不是空的") }
        tracks.remove(at: t)
        return t
    }

    // MARK: 片段

    /// 从一条轨道上拿走若干片段：每个都要和文档现状完全一致；一趟挪位，不逐个删。
    private mutating func removeClips(_ clips: [Clip], from trackID: String) throws {
        guard let t = trackIndex(trackID) else { throw KernelError.invalid("轨道 \(trackID) 不存在") }
        var seen = Set<String>(minimumCapacity: clips.count > 1 ? clips.count : 0)
        for c in clips {
            guard clips.count == 1 || seen.insert(c.id).inserted, let (pt, i) = position(of: c.id), pt == t,
                  tracks[t].clips[i] == c else {
                throw KernelError.invalid("要拿走的片段 \(c.id) 和文档现状不一致")
            }
        }
        take(clips, from: t)
    }

    /// 把若干片段放到一条轨道上：形状、素材、id 不重复、不和已有片段或彼此重叠；一趟归并，不逐个插。
    private mutating func insertClips(_ clips: [Clip], into trackID: String) throws {
        guard let t = trackIndex(trackID) else { throw KernelError.invalid("轨道 \(trackID) 不存在") }
        let sorted = clips.count > 1 ? clips.sorted { $0.start < $1.start } : clips
        var seen = Set<String>(minimumCapacity: clips.count > 1 ? clips.count : 0)
        for (k, c) in sorted.enumerated() {
            try Self.validateShape(c)
            try validateSource(c)
            guard slots[c.id] == nil, clips.count == 1 || seen.insert(c.id).inserted else {
                throw KernelError.invalid("片段 \(c.id) 已存在")
            }
            // 和已有片段只需看插入点两侧；彼此之间按起点排好后只需看相邻的。
            guard fits(c, on: t), k == 0 || sorted[k - 1].end <= c.start else {
                throw KernelError.invalid("片段 \(c.id) 和轨道 \(trackID) 上的片段重叠")
            }
        }
        place(sorted, on: t)
    }

    /// 把轨道上 `start >= from` 的片段整体平移；这些片段应当正好 `count` 个，平移后不为负、不压到前一个。
    /// 返回第一个被平移的片段的下标。
    private mutating func shift(_ s: Shift) throws -> Int {
        guard let t = trackIndex(s.track) else { throw KernelError.invalid("轨道 \(s.track) 不存在") }
        // 这里不把 clips 取到局部变量里：它活着时下面就地平移会先把整条轨道复制一份。
        let i = tracks[t].insertionIndex(for: s.from), n = tracks[t].clips.count
        guard n - i == s.count else {
            throw KernelError.invalid("轨道 \(s.track) 要平移 \(s.count) 个片段，实际 \(n - i) 个")
        }
        guard s.count > 0 else { return i }
        let first = tracks[t].clips[i].start + s.by
        guard first >= 0 else { throw KernelError.invalid("平移后位置为负") }
        if i > 0, tracks[t].clips[i - 1].end > first { throw KernelError.invalid("平移后和前一个片段重叠") }
        move(t, from: i, by: s.by)
        return i
    }

    // MARK: 不检查的底层改动（检查过之后、或撤回时用）

    /// 顺序键的间隔。重新编号时按这个间隔排；两个键之间放不下新键了就整条轨道重新编号（很少发生）。
    private static let keyStride: Int64 = 1 << 32

    /// 放上按起点排好的片段。少的逐个插入（每个一次挪位）；多的（撤销一大段波纹删除）归并一趟后整条重新编号。
    private mutating func place(_ sorted: [Clip], on t: Int) {
        guard let head = sorted.first else { return }
        let track = tracks[t].id
        if sorted.count <= 8 {
            for c in sorted {
                let i = tracks[t].insertionIndex(for: c.start)
                if newKey(t, at: i) == nil { renumber(t) }
                let key = newKey(t, at: i)!
                tracks[t].clips.insert(c, at: i)
                tracks[t].keys.insert(key, at: i)
                slots[c.id] = Slot(track: track, key: key)
            }
        } else {
            let from = tracks[t].insertionIndex(for: head.start)
            let merged = Self.merge(tracks[t].clips[from...], sorted)
            tracks[t].clips.replaceSubrange(from..., with: merged)
            renumber(t)
        }
        for c in sorted { c.forEachAsset { uses[$0, default: 0] += 1 } }
    }

    /// 两列按起点排好的片段归并成一列。单独成函数：切片在这里用完就放掉，调用方原地替换时不会多复制一份。
    private static func merge(_ tail: ArraySlice<Clip>, _ sorted: [Clip]) -> [Clip] {
        var merged: [Clip] = []
        merged.reserveCapacity(tail.count + sorted.count)
        var i = tail.startIndex, j = 0
        while i < tail.endIndex || j < sorted.count {
            if j == sorted.count || (i < tail.endIndex && tail[i].start < sorted[j].start) {
                merged.append(tail[i])
                i += 1
            } else {
                merged.append(sorted[j])
                j += 1
            }
        }
        return merged
    }

    /// 插在第 `i` 个之前的新片段用的顺序键：前后两个键的中间；放不下返回 nil。
    private func newKey(_ t: Int, at i: Int) -> Int64? {
        let keys = tracks[t].keys
        let lo = i > 0 ? keys[i - 1] : 0
        guard i < keys.count else { return lo <= Int64.max - Self.keyStride ? lo + Self.keyStride : nil }
        let hi = keys[i]
        return hi - lo >= 2 ? lo + (hi - lo) / 2 : nil
    }

    /// 整条轨道重新编号，索引跟着改。
    private mutating func renumber(_ t: Int) {
        let track = tracks[t].id
        tracks[t].keys = (0..<tracks[t].clips.count).map { Int64($0 + 1) * Self.keyStride }
        for (c, key) in zip(tracks[t].clips, tracks[t].keys) { slots[c.id] = Slot(track: track, key: key) }
    }

    /// 拿走片段（都在这条轨道上）：连续的一段一次删掉；段多时（不连续地删一大批）从最靠前的起压实一趟。
    private mutating func take(_ clips: [Clip], from t: Int) {
        let at = clips.map { position(of: $0.id)!.index }.sorted()
        var runs: [Range<Int>] = []
        for i in at {
            if let last = runs.last, last.upperBound == i { runs[runs.count - 1] = last.lowerBound..<(i + 1) } else {
                runs.append(i..<(i + 1))
            }
        }
        if runs.count <= 8 {
            for r in runs.reversed() {
                tracks[t].clips.removeSubrange(r)
                tracks[t].keys.removeSubrange(r)
            }
        } else {
            var drop = Set(at), w = at[0]
            for r in at[0]..<tracks[t].clips.count where drop.remove(r) == nil {
                tracks[t].clips[w] = tracks[t].clips[r]
                tracks[t].keys[w] = tracks[t].keys[r]
                w += 1
            }
            tracks[t].clips.removeLast(tracks[t].clips.count - w)
            tracks[t].keys.removeLast(tracks[t].keys.count - w)
        }
        for c in clips {
            slots[c.id] = nil
            c.forEachAsset { a in
                uses[a, default: 0] -= 1
                if uses[a] == 0 { uses[a] = nil }
            }
        }
    }

    /// 平移第 `i` 个起的全部片段。顺序不变，顺序键和索引都不用改。撤回时按下标走，不按时间重找：
    /// 往前平移后，前面没动的片段可能落在「原起点加平移量」之后。
    private mutating func move(_ t: Int, from i: Int, by delta: Ticks) {
        for k in i..<tracks[t].clips.count { tracks[t].clips[k].start += delta }
    }
}
