import Foundation

enum AppMetadata {
    static let version = "0.4.14"
    /// Bump only when a release intentionally stops supporting older DSH runtimes.
    static let minimumSupportedDSHVersion = "0.2.1-rc.1"
}

enum PackageRegistry: String, CaseIterable, Sendable {
    case tencent
    case npmmirror
    case yarn
    case npm

    var displayName: String {
        switch self {
        case .tencent: "腾讯云镜像（默认）"
        case .npmmirror: "npmmirror"
        case .yarn: "Yarn 镜像"
        case .npm: "npm 官方"
        }
    }

    var url: String {
        switch self {
        case .tencent: "https://mirrors.cloud.tencent.com/npm/"
        case .npmmirror: "https://registry.npmmirror.com/"
        case .yarn: "https://registry.yarnpkg.com/"
        case .npm: "https://registry.npmjs.org/"
        }
    }
}

enum DSHUpdateCheckInterval: String, CaseIterable, Sendable {
    case everyLaunch
    case daily
    case weekly
    case monthly
    case never

    var displayName: String {
        switch self {
        case .everyLaunch: "每次启动"
        case .daily: "每天"
        case .weekly: "每周"
        case .monthly: "每月"
        case .never: "不检查"
        }
    }

    var minimumInterval: TimeInterval? {
        switch self {
        case .everyLaunch: 0
        case .daily: 24 * 60 * 60
        case .weekly: 7 * 24 * 60 * 60
        case .monthly: 30 * 24 * 60 * 60
        case .never: nil
        }
    }
}

enum DSHUpdateChannel: String, CaseIterable, Sendable {
    case alpha
    case next

    var displayName: String {
        switch self {
        case .alpha: "alpha"
        case .next: "next"
        }
    }

    var additionalTag: String { rawValue }
}

@MainActor
final class AppSettings {
    static let shared = AppSettings()

    static func migrateLegacyBundlePreferencesIfNeeded() {
        let currentBundleIdentifier = "cn.hpyer.dshformac"
        guard Bundle.main.bundleIdentifier == currentBundleIdentifier else { return }
        migratePreferences(
            in: .standard,
            from: "com.hpyer.dshformac",
            to: currentBundleIdentifier
        )
    }

    static func migratePreferences(in defaults: UserDefaults, from legacyDomain: String, to currentDomain: String) {
        let migrationKey = "dshForMacMigratedLegacyBundlePreferences"
        var current = defaults.persistentDomain(forName: currentDomain) ?? [:]
        guard current[migrationKey] == nil,
              let legacy = defaults.persistentDomain(forName: legacyDomain)
        else { return }
        for (key, value) in legacy where current[key] == nil {
            current[key] = value
        }
        current[migrationKey] = true
        defaults.setPersistentDomain(current, forName: currentDomain)
    }

    private enum Key {
        static let registry = "packageRegistry"
        static let selectedRuntimeVersion = "selectedRuntimeVersion"
        static let port = "dshPort"
        static let updateCheckInterval = "dshUpdateCheckInterval"
        static let additionalUpdateTagEnabled = "dshAdditionalUpdateTagEnabled"
        static let updateChannel = "dshUpdateChannel"
        static let updateTags = "dshUpdateTags"
        static let lastUpdateCheckDate = "dshLastUpdateCheckDate"
        static let availableUpdateVersion = "dshAvailableUpdateVersion"
        static let availableUpdateIsDownloaded = "dshAvailableUpdateIsDownloaded"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var registry: PackageRegistry {
        get {
            guard let value = defaults.string(forKey: Key.registry),
                  let registry = PackageRegistry(rawValue: value)
            else {
                return .tencent
            }
            return registry
        }
        set {
            guard registry != newValue else { return }
            defaults.set(newValue.rawValue, forKey: Key.registry)
            lastUpdateCheckDate = nil
        }
    }

    var selectedRuntimeVersion: String? {
        get { defaults.string(forKey: Key.selectedRuntimeVersion) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Key.selectedRuntimeVersion)
            } else {
                defaults.removeObject(forKey: Key.selectedRuntimeVersion)
            }
        }
    }

    var port: Int {
        get {
            let value = defaults.object(forKey: Key.port) as? Int ?? 3080
            return (1...65_535).contains(value) ? value : 3080
        }
        set {
            defaults.set(newValue, forKey: Key.port)
        }
    }

    var updateCheckInterval: DSHUpdateCheckInterval {
        get {
            guard let value = defaults.string(forKey: Key.updateCheckInterval),
                  let interval = DSHUpdateCheckInterval(rawValue: value)
            else {
                return .everyLaunch
            }
            return interval
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.updateCheckInterval)
        }
    }

    /// Always includes latest; older single-tag preferences remain effective until edited.
    var updateTags: [String] {
        get {
            let selected: [String]
            if let stored = defaults.stringArray(forKey: Key.updateTags) {
                selected = stored
            } else if defaults.bool(forKey: Key.additionalUpdateTagEnabled) {
                let storedChannel = defaults.string(forKey: Key.updateChannel)
                if let channel = storedChannel.flatMap(DSHUpdateChannel.init(rawValue:)) {
                    selected = [channel.rawValue]
                } else {
                    selected = storedChannel == nil ? [DSHUpdateChannel.alpha.rawValue] : []
                }
            } else {
                selected = []
            }
            return ["latest"] + DSHUpdateChannel.allCases.map(\.rawValue).filter { selected.contains($0) }
        }
        set {
            let normalized = ["latest"] + DSHUpdateChannel.allCases.map(\.rawValue).filter { newValue.contains($0) }
            let changed = updateTags != normalized
            defaults.set(normalized, forKey: Key.updateTags)
            if changed { lastUpdateCheckDate = nil }
        }
    }

    var lastUpdateCheckDate: Date? {
        get { defaults.object(forKey: Key.lastUpdateCheckDate) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Key.lastUpdateCheckDate)
            } else {
                defaults.removeObject(forKey: Key.lastUpdateCheckDate)
            }
        }
    }

    var availableUpdateVersion: String? {
        get { defaults.string(forKey: Key.availableUpdateVersion) }
        set {
            if availableUpdateVersion != newValue { availableUpdateIsDownloaded = false }
            if let newValue {
                defaults.set(newValue, forKey: Key.availableUpdateVersion)
            } else {
                defaults.removeObject(forKey: Key.availableUpdateVersion)
            }
        }
    }

    var availableUpdateIsDownloaded: Bool {
        get { defaults.bool(forKey: Key.availableUpdateIsDownloaded) }
        set { defaults.set(newValue, forKey: Key.availableUpdateIsDownloaded) }
    }

    func shouldCheckForUpdates(
        now: Date = Date(), isApplicationLaunch: Bool = true, lastAttemptDate: Date? = nil
    ) -> Bool {
        if updateCheckInterval == .everyLaunch { return isApplicationLaunch }
        guard let minimumInterval = updateCheckInterval.minimumInterval else { return false }
        if !isApplicationLaunch, let lastAttemptDate, now.timeIntervalSince(lastAttemptDate) < 15 * 60 {
            return false
        }
        guard let lastUpdateCheckDate else { return true }
        return now.timeIntervalSince(lastUpdateCheckDate) >= minimumInterval
    }
}
