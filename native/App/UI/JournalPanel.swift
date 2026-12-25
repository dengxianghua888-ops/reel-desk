import SwiftUI

struct JournalPanel: View {
    @ObservedObject var page: JournalPage
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已提交的记录").font(.headline)
                Spacer()
                Button("收起", action: close).accessibilityLabel("收起记录")
            }
            Text("草稿在采用后才会出现在这里。")
                .font(.caption).foregroundStyle(.secondary)
            if page.loading {
                Text("正在读取记录…")
            } else if page.failed {
                Text("记录读取失败")
            } else if page.rows.isEmpty {
                Text("还没有已提交的记录")
            }
            if page.hasUpdates && !page.loading {
                Button("有新记录 · 回到最新", action: page.latest)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(page.rows) { row in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("第 \(row.id) 步　\(row.action)").fontWeight(.medium)
                            Text(verbatim: "\(row.source) · \(row.date.formatted(date: .numeric, time: .standard))")
                                .font(.caption).foregroundStyle(.secondary)
                            if !row.detail.isEmpty { Text(verbatim: row.detail).font(.caption) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        .accessibilityHint(Text(verbatim: row.identifiers))
                        .help(row.identifiers)
                        Divider()
                    }
                }
            }
            .id(page.rows.first?.id)
            HStack {
                if page.hasOlder { Button("更早", action: page.older) }
                if page.hasNewer {
                    Button("较新", action: page.newer)
                    if !page.hasUpdates { Button("回到最新", action: page.latest) }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: Theme.panel))
    }
}
