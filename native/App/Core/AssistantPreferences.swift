import Agent
import Combine
import Foundation

/// 密钥由提供方保管。设置只查是否存在，取值只用于 AnthropicClient 的闭包。
protocol KeyStore: Sendable {
    func hasKey() async throws -> Bool
    func setKey(_ key: String?) async throws
    func apiKey() async throws -> String?
}

actor MemoryKeyStore: KeyStore {
    private var key: String?

    func hasKey() -> Bool { key != nil }
    func setKey(_ key: String?) { self.key = key.flatMap { $0.isEmpty ? nil : $0 } }
    func apiKey() -> String? { key }
}

/// 本账户的偏好。调用方可传入单独的 UserDefaults 套件。
@MainActor
final class AssistantPreferences: ObservableObject {
    private let defaults: UserDefaults
    private let modelKey = "assistant.model"
    private let fallbackKey = "assistant.refusalFallback"
    private let consentKey = "assistant.alwaysAllowedScopes"

    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    var modelName: String {
        get { defaults.string(forKey: modelKey) ?? AnthropicConfig().model }
        set { objectWillChange.send(); defaults.set(newValue, forKey: modelKey) }
    }

    var fallbacks: Bool {
        get { defaults.object(forKey: fallbackKey) as? Bool ?? true }
        set { objectWillChange.send(); defaults.set(newValue, forKey: fallbackKey) }
    }

    var alwaysAllowed: Set<DataScope> {
        Set((defaults.stringArray(forKey: consentKey) ?? []).compactMap(DataScope.init(rawValue:)))
    }

    /// 设置页经 AssistantService.clearAlways 调用，一起更新正在使用的对话。
    func removeAlways(_ scope: DataScope) -> Bool {
        var scopes = alwaysAllowed
        guard scopes.remove(scope) != nil else { return false }
        save(scopes)
        return true
    }

    fileprivate func allowAlways(_ scopes: Set<DataScope>) { save(alwaysAllowed.union(scopes)) }

    private func save(_ scopes: Set<DataScope>) {
        objectWillChange.send()
        defaults.set(scopes.sorted().map(\.rawValue), forKey: consentKey)
    }
}

enum ConsentChoice: Sendable {
    case deny, session, always
}

@MainActor
final class PreferenceConsent: ConsentGate {
    typealias Ask = @MainActor @Sendable (Set<DataScope>) async -> [DataScope: ConsentChoice]

    private let preferences: AssistantPreferences
    private let ask: Ask
    private var sessionAllowed: Set<DataScope> = []

    init(preferences: AssistantPreferences, ask: @escaping Ask) {
        self.preferences = preferences
        self.ask = ask
    }

    func request(_ scopes: Set<DataScope>) async -> Set<DataScope> {
        guard !Task.isCancelled else { return [] }
        let always = scopes.intersection(preferences.alwaysAllowed)
        let unknown = scopes.subtracting(always).subtracting(sessionAllowed)
        if !unknown.isEmpty {
            let choices = await ask(unknown)
            guard !Task.isCancelled else { return [] }
            sessionAllowed.formUnion(unknown.filter { choices[$0] == .session })
            let remembered = unknown.filter { choices[$0] == .always }
            if !remembered.isEmpty { preferences.allowAlways(remembered) }
        }
        return scopes.intersection(preferences.alwaysAllowed.union(sessionAllowed))
    }
}
