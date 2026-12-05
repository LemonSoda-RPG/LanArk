import CryptoKit
import Foundation

/// App-managed local encrypted storage for LANraragi API keys (keyed by server profile ID).
/// Stored inside ~/Library/Application Support/LanArk/ with 0600 permissions so macOS
/// Keychain never prompts for passwords after local rebuilds or app replacements.
enum KeychainStore {
    private static let lock = NSLock()

    private static var appSupportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("LanArk", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        return dir
    }

    private static var vaultFileURL: URL {
        appSupportDir.appendingPathComponent("credentials.bin")
    }

    private static var keyFileURL: URL {
        appSupportDir.appendingPathComponent(".vault_key")
    }

    static func save(apiKey: String, for profileId: String) {
        lock.lock()
        defer { lock.unlock() }

        var dict = loadAllUnlocked()
        if apiKey.isEmpty {
            dict.removeValue(forKey: profileId)
        } else {
            dict[profileId] = apiKey
        }
        saveAllUnlocked(dict)
    }

    static func load(for profileId: String) -> String {
        lock.lock()
        defer { lock.unlock() }

        return loadAllUnlocked()[profileId] ?? ""
    }

    static func delete(for profileId: String) {
        lock.lock()
        defer { lock.unlock() }

        var dict = loadAllUnlocked()
        if dict.removeValue(forKey: profileId) != nil {
            saveAllUnlocked(dict)
        }
    }

    // MARK: - Private Encrypted Storage

    private static func loadOrCreateSymmetricKey() -> SymmetricKey? {
        if let keyData = try? Data(contentsOf: keyFileURL), keyData.count == 32 {
            return SymmetricKey(data: keyData)
        }
        let newKey = SymmetricKey(size: .bits256)
        let raw = newKey.withUnsafeBytes { Data($0) }
        do {
            try raw.write(to: keyFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFileURL.path)
            return newKey
        } catch {
            AppLog.error("credentials", "failed to write vault key: \(error.localizedDescription)")
            return nil
        }
    }

    private static func loadAllUnlocked() -> [String: String] {
        guard FileManager.default.fileExists(atPath: vaultFileURL.path),
              let combined = try? Data(contentsOf: vaultFileURL),
              let key = loadOrCreateSymmetricKey(),
              let sealedBox = try? AES.GCM.SealedBox(combined: combined),
              let plaintext = try? AES.GCM.open(sealedBox, using: key),
              let dict = try? JSONDecoder().decode([String: String].self, from: plaintext) else {
            return [:]
        }
        return dict
    }

    private static func saveAllUnlocked(_ dict: [String: String]) {
        guard let key = loadOrCreateSymmetricKey(),
              let plaintext = try? JSONEncoder().encode(dict),
              let sealed = try? AES.GCM.seal(plaintext, using: key),
              let combined = sealed.combined else {
            return
        }
        do {
            try combined.write(to: vaultFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: vaultFileURL.path)
        } catch {
            AppLog.error("credentials", "failed to save credentials: \(error.localizedDescription)")
        }
    }
}
