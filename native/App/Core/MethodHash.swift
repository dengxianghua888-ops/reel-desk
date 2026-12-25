import Agent
import CryptoKit
import Foundation

enum MethodHash {
    static func sha256(_ markdown: String) -> String {
        sha256Bytes(Data(markdown.utf8))
    }

    static func sha256Bytes(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func library(directory: String, builtins: [MethodDefinition] = []) -> MethodLibrary {
        MethodLibrary(directory: directory, builtins: builtins, accountName: NSUserName(), sha256: sha256)
    }
}
