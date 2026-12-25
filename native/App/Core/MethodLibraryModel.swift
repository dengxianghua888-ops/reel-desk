import Agent
import Combine
import Foundation

@MainActor
final class MethodLibraryModel: ObservableObject {
    let library: MethodLibrary
    private let gate = FileGate(label: "methods")
    private var opened: Set<String> = []
    @Published private(set) var detail: MethodDefinition?
    @Published private(set) var records: [MethodRecord] = []
    @Published private(set) var status = ""
    @Published private var pending = 0
    var busy: Bool { pending > 0 }

    init(_ library: MethodLibrary) { self.library = library }

    var enabledMethods: [MethodDefinition] { records.filter(\.enabled).map(\.definition) }

    @discardableResult
    func openBody(_ id: String) -> MethodDefinition? {
        guard let record = records.first(where: { $0.definition.id == id }) else { return nil }
        opened.insert(id)
        detail = record.definition
        return detail
    }

    func canToggle(_ id: String) -> Bool {
        guard let record = records.first(where: { $0.definition.id == id }) else { return false }
        return record.verified || record.enabled || opened.contains(id)
    }

    func setEnabled(_ id: String, _ enabled: Bool, confirm: () async -> Bool) async {
        guard !busy, canToggle(id), let record = records.first(where: { $0.definition.id == id }) else { return }
        if enabled && !record.verified, !(await confirm()) { return }
        await update { try $0.setEnabled(id, enabled); return enabled ? "已启用" : "已停用" }
    }

    func refresh() async { await update { _ in nil } }

    func importFile(_ url: URL) async {
        await update { library in
            guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            // 额外读一个字节，让核心给出原有的 size 拒绝原因。
            let data = try file.read(upToCount: 256 * 1024 + 1) ?? Data()
            if url.pathExtension.lowercased() == "md" {
                try library.importSkill(data)
            } else {
                let imported = try library.importPackage(data)
                if let id = try? JSONValue.parse(data)["method"]?["id"]?.stringValue, id != imported.definition.id {
                    return "已作为副本导入"
                }
            }
            return "已导入"
        }
    }

    func exportFile(_ id: String, to url: URL) async {
        await update { library in
            let destination = url.resolvingSymlinksInPath().path
            let store = URL(fileURLWithPath: library.path).resolvingSymlinksInPath().path
            guard url.isFileURL, destination.caseInsensitiveCompare(store) != .orderedSame else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            try library.exportPackage(id).write(to: url, options: .withoutOverwriting)
            return "已导出"
        }
    }

    private func update(_ operation: @escaping @Sendable (MethodLibrary) throws -> String?) async {
        pending += 1
        await withCheckedContinuation { done in
            gate.run({ [library] in
                let message = try operation(library)
                return (try library.all(), message)
            }, completion: { result in
                MainActor.assumeIsolated {
                    switch result {
                    case .success(let (records, message)):
                        self.records = records
                        if let message { self.status = message }
                    case .failure(let error): self.status = error.localizedDescription
                    }
                    self.pending -= 1
                    done.resume()
                }
            })
        }
    }
}
