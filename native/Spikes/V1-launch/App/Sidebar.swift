// 左边作品列表：SwiftUI。
import AppKit
import SwiftUI

extension ProjectRow: Identifiable {}

private let rowDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "M月d日 HH:mm"
    return f
}()

/// 选中项。不用 @State：这台机器只有命令行工具，SDK 里 @State 是宏，宏插件不在命令行工具里。
final class SidebarSelection: ObservableObject {
    @Published var id: Int64?
    init(_ id: Int64?) { self.id = id }
}

struct ProjectListView: View {
    let rows: [ProjectRow]
    @ObservedObject private var selection: SidebarSelection

    init(rows: [ProjectRow], current: Int64) {
        self.rows = rows
        _selection = ObservedObject(wrappedValue: SidebarSelection(current))
    }

    var body: some View {
        List(rows, selection: $selection.id) { row in
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).lineLimit(1)
                Text("\(rowDateFormatter.string(from: Date(timeIntervalSince1970: row.updated))) · \(row.clips) 个片段 · \(Int(row.seconds / 60)) 分钟")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.vertical, 2)
            .tag(row.id)
        }
        .listStyle(.sidebar)
        .frame(minWidth: 200)
    }
}

/// 对照用：同样的列表用 AppKit 表格做（SPIKE_SIDEBAR=appkit），量 SwiftUI 在启动路径上占多少。
final class AppKitProjectList: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    private let rows: [ProjectRow]
    private let table = NSTableView()

    init(rows: [ProjectRow], current: Int64) {
        self.rows = rows
        super.init(frame: .zero)
        let col = NSTableColumn(identifier: .init("name"))
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 40
        table.style = .sourceList
        table.dataSource = self
        table.delegate = self
        documentView = table
        hasVerticalScroller = true
        if let i = rows.firstIndex(where: { $0.id == current }) {
            table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let title = NSTextField(labelWithString: r.name)
        let sub = NSTextField(labelWithString: "\(rowDateFormatter.string(from: Date(timeIntervalSince1970: r.updated))) · \(r.clips) 个片段 · \(Int(r.seconds / 60)) 分钟")
        sub.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        sub.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [title, sub])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        return stack
    }
}
