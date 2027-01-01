import Foundation
import Security

extension URL {
    static let remoteASMRScheme = "asmr-remote"

    var isRemoteASMRURL: Bool {
        scheme == Self.remoteASMRScheme
    }

    var remoteASMRServerID: UUID? {
        guard isRemoteASMRURL, let host else { return nil }
        return UUID(uuidString: host)
    }

    /// Decoded remote path on the server (always starts with `/`).
    var remoteASMRPath: String? {
        guard isRemoteASMRURL else { return nil }
        let p = self.path
        if p.isEmpty { return "/" }
        return p.hasPrefix("/") ? p : "/" + p
    }
}

enum RemoteURLHelper {
    static func normalizeRemotePath(_ raw: String) -> String {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.isEmpty { return "/" }
        if !p.hasPrefix("/") { p = "/" + p }
        while p.contains("//") {
            p = p.replacingOccurrences(of: "//", with: "/")
        }
        while p.count > 1 && p.hasSuffix("/") {
            p.removeLast()
        }
        return p
    }

    static func join(parent: String, child: String) -> String {
        let base = normalizeRemotePath(parent)
        let cleanChild = child.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleanChild.isEmpty { return base }
        if base == "/" { return "/" + cleanChild }
        return base + "/" + cleanChild
    }

    static func parentDirectory(of path: String) -> String {
        let normalized = normalizeRemotePath(path)
        guard normalized != "/" else { return "/" }
        let parts = normalized.split(separator: "/").map(String.init)
        if parts.count <= 1 { return "/" }
        return "/" + parts.dropLast().joined(separator: "/")
    }

    static func lastPathComponent(of path: String) -> String {
        let normalized = normalizeRemotePath(path)
        guard normalized != "/" else { return "" }
        return normalized.split(separator: "/").last.map(String.init) ?? ""
    }

    static func makeURL(serverID: UUID, remotePath: String) -> URL {
        var comps = URLComponents()
        comps.scheme = URL.remoteASMRScheme
        comps.host = serverID.uuidString
        comps.path = normalizeRemotePath(remotePath)
        if let url = comps.url {
            return url
        }
        // Fallback manual percent encoding without force-unwrap
        let encoded = normalizeRemotePath(remotePath)
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "/"
        if let fallback = URL(string: "\(URL.remoteASMRScheme)://\(serverID.uuidString)\(encoded)") {
            return fallback
        }
        return URL(fileURLWithPath: normalizeRemotePath(remotePath))
    }
}

/// Stores remote server passwords in iOS Keychain, with an automatic Application Support fallback
/// so unsigned sideloaded builds (AltStore / SideStore / TrollStore) never fail with `-34018`.
enum RemotePasswordStore {
    private static let service = "com.asmrsleep.player.remotePassword"

    private static var fallbackFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        if !FileManager.default.fileExists(atPath: appSupport.path) {
            try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        }
        return appSupport.appendingPathComponent("RemoteCredentials.bin")
    }

    static func savePassword(_ password: String, for serverID: UUID) {
        let account = serverID.uuidString
        let data = Data(password.utf8)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(addQuery as CFDictionary, nil)

        if status != errSecSuccess {
            saveFallback(password: password, for: account)
        } else {
            removeFallback(for: account)
        }
    }

    static func loadPassword(for serverID: UUID) -> String {
        let account = serverID.uuidString
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess,
           let data = result as? Data,
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return loadFallback(for: account) ?? ""
    }

    static func deletePassword(for serverID: UUID) {
        let account = serverID.uuidString
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        removeFallback(for: account)
    }

    // MARK: - Fallback for Sideloaded Environments Without Keychain Entitlements

    private static func loadFallbackMap() -> [String: String] {
        guard let data = try? Data(contentsOf: fallbackFileURL),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return map
    }

    private static func saveFallbackMap(_ map: [String: String]) {
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: fallbackFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private static func saveFallback(password: String, for account: String) {
        var map = loadFallbackMap()
        map[account] = password
        saveFallbackMap(map)
    }

    private static func loadFallback(for account: String) -> String? {
        loadFallbackMap()[account]
    }

    private static func removeFallback(for account: String) {
        var map = loadFallbackMap()
        if map.removeValue(forKey: account) != nil {
            saveFallbackMap(map)
        }
    }
}
