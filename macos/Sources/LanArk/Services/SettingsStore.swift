import Foundation

/// Persists server profiles (URLs & names in UserDefaults, API keys in app-managed local encrypted storage),
/// library settings, and reader settings.
final class SettingsStore {
    static let shared = SettingsStore()

    private let defaults = UserDefaults.standard
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private enum Keys {
        static let serverProfiles = "lanark.server_profiles"
        static let activeServerId = "lanark.active_server_id"
        static let librarySettings = "lanark.library_settings"
        static let readerSettings = "lanark.reader_settings"
    }

    private init() {}

    // MARK: - Server Profiles

    func loadServerProfiles() -> [ServerProfile] {
        guard let data = defaults.data(forKey: Keys.serverProfiles),
              var profiles = try? decoder.decode([ServerProfile].self, from: data) else {
            return []
        }
        for idx in profiles.indices {
            profiles[idx].apiKey = KeychainStore.load(for: profiles[idx].id)
        }
        return profiles
    }

    func saveServerProfiles(_ profiles: [ServerProfile]) {
        if let data = try? encoder.encode(profiles) {
            defaults.set(data, forKey: Keys.serverProfiles)
        }
        for profile in profiles {
            KeychainStore.save(apiKey: profile.apiKey, for: profile.id)
        }
    }

    func deleteServerProfile(id: String) {
        KeychainStore.delete(for: id)
        var profiles = loadServerProfiles()
        profiles.removeAll { $0.id == id }
        if let data = try? encoder.encode(profiles) {
            defaults.set(data, forKey: Keys.serverProfiles)
        }
        if activeServerId == id {
            activeServerId = profiles.first?.id
        }
    }

    var activeServerId: String? {
        get { defaults.string(forKey: Keys.activeServerId) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: Keys.activeServerId)
            } else {
                defaults.removeObject(forKey: Keys.activeServerId)
            }
        }
    }

    // MARK: - Library Settings

    func loadLibrarySettings() -> LibrarySettings {
        guard let data = defaults.data(forKey: Keys.librarySettings),
              let settings = try? decoder.decode(LibrarySettings.self, from: data) else {
            return LibrarySettings()
        }
        return settings
    }

    func saveLibrarySettings(_ settings: LibrarySettings) {
        if let data = try? encoder.encode(settings) {
            defaults.set(data, forKey: Keys.librarySettings)
        }
    }

    // MARK: - Reader Settings

    func loadReaderSettings() -> ReaderSettings {
        guard let data = defaults.data(forKey: Keys.readerSettings),
              let settings = try? decoder.decode(ReaderSettings.self, from: data) else {
            return ReaderSettings()
        }
        return settings
    }

    func saveReaderSettings(_ settings: ReaderSettings) {
        if let data = try? encoder.encode(settings) {
            defaults.set(data, forKey: Keys.readerSettings)
        }
    }
}
