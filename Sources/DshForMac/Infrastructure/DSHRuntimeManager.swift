import Foundation
import Darwin

struct DSHRelease: Decodable, Sendable {
    let version: String
    let integrity: String
    let sourceTags: Set<String>

    enum CodingKeys: String, CodingKey {
        case version
        case integrity = "dist.integrity"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        version = try container.decode(String.self, forKey: DynamicCodingKey("version"))

        if let dist = try? container.decode(Distribution.self, forKey: DynamicCodingKey("dist")) {
            integrity = dist.integrity
        } else {
            integrity = try container.decode(String.self, forKey: DynamicCodingKey("dist.integrity"))
        }
        sourceTags = []
    }

    init(version: String, integrity: String, sourceTags: Set<String>) {
        self.version = version
        self.integrity = integrity
        self.sourceTags = sourceTags
    }

    private struct Distribution: Decodable, Sendable {
        let integrity: String
    }
}

struct DSHStartupResult: Sendable {
    let address: URL
    let version: String
}

struct DSHUpdateCheckResult: Sendable {
    let release: DSHRelease
    let isInstalled: Bool
    let unavailableTags: [String]

    var version: String { release.version }
}

private struct DSHRuntimeMetadata: Codable {
    let sourceTags: Set<String>
}

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?

    init(_ stringValue: String) {
        self.stringValue = stringValue
    }

    init?(stringValue: String) {
        self.init(stringValue)
    }

    init?(intValue: Int) {
        return nil
    }
}

enum DSHRuntimeError: LocalizedError {
    case npmUnavailable
    case metadataInvalid
    case installFailed(String)
    case integrityMismatch
    case executableMissing
    case nativeDependencyMissing(String)
    case selectedVersionUnavailable(String)
    case versionBelowMinimum(String)
    case nodeVersionIncompatible(dshVersion: String, nodeVersion: SemanticVersion, requirement: String)
    case portInUse(Int)
    case startupFailed(String)
    case startupTimedOut(String)
    case recommendedPluginUnavailable(String)
    case recommendedPluginCommandFailed(String)

    var requiresUpgrade: Bool {
        if case .versionBelowMinimum = self { return true }
        return false
    }

    var requiresNodeUpgrade: Bool {
        if case .nodeVersionIncompatible = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .npmUnavailable:
            "未找到可用的 npm，无法安装 DSH。"
        case .metadataInvalid:
            "无法从 npm registry 解析 DSH 的版本信息。"
        case let .installFailed(detail):
            "DSH 安装失败。\(detail)"
        case .integrityMismatch:
            "已安装包的完整性校验失败，未启动 DSH。"
        case .executableMissing:
            "安装完成后未找到 DSH 可执行文件。"
        case let .nativeDependencyMissing(module):
            "原生依赖 \(module) 未构建成功。请检查 Node.js 开发工具链后重试下载。"
        case let .selectedVersionUnavailable(version):
            "所选 DSH 版本 \(version) 不可用。请选择另一个已安装版本。"
        case let .versionBelowMinimum(version):
            "DSH \(version) 低于当前 DshForMac 要求的最低版本 \(DSHCompatibility.minimumVersion)。请升级 DSH。"
        case let .nodeVersionIncompatible(dshVersion, nodeVersion, requirement):
            "DSH \(dshVersion) 需要 Node.js \(requirement)，当前为 Node \(nodeVersion)。请升级或切换 Node.js 后重试。"
        case let .startupFailed(reason):
            "DSH 启动失败。\(reason)"
        case let .startupTimedOut(log):
            "DSH 启动超时。\(log)"
        case let .portInUse(port):
            "本机端口 \(port) 已被其他服务占用。请先停止该服务，或在设置中选择其他端口。"
        case let .recommendedPluginUnavailable(plugin):
            "推荐插件 \(plugin) 的本地资源不可用。"
        case let .recommendedPluginCommandFailed(detail):
            "插件操作失败。\(detail)"
        }
    }
}

@MainActor
final class DSHRuntimeManager {
    static let defaultRegistry = PackageRegistry.tencent.url
    static let defaultPort = 30_80

    private let settings: AppSettings
    private let supportDirectory: URL?
    private let fileManager: FileManager
    private let statusHandler: (String) -> Void
    private let unexpectedTerminationHandler: (Int32, String?) -> Void
    private var dshProcess: Process?
    private var managedServerPID: pid_t?
    private var expectedProcessTerminations = Set<pid_t>()
    private var recentOutput = ""
    private(set) var lastAttemptedVersion: String?

    private enum PackageManager {
        case pnpm(URL)
        case npm(URL)

        var executableURL: URL {
            switch self {
            case let .pnpm(url), let .npm(url):
                url
            }
        }

        var installArguments: [String] {
            switch self {
            case .pnpm:
                ["install", "--prod", "--no-frozen-lockfile", "--config.confirmModulesPurge=false"]
            case .npm:
                ["install", "--omit=dev", "--no-audit", "--no-fund"]
            }
        }

        var rebuildArguments: [String] {
            switch self {
            case .pnpm: ["rebuild", "--pending"]
            case .npm: ["rebuild"]
            }
        }

        var displayName: String {
            switch self {
            case .pnpm: "pnpm"
            case .npm: "npm"
            }
        }
    }

    init(
        fileManager: FileManager = .default,
        settings: AppSettings = .shared,
        supportDirectory: URL? = nil,
        statusHandler: @escaping (String) -> Void,
        unexpectedTerminationHandler: @escaping (Int32, String?) -> Void = { _, _ in }
    ) {
        self.fileManager = fileManager
        self.settings = settings
        self.supportDirectory = supportDirectory
        self.statusHandler = statusHandler
        self.unexpectedTerminationHandler = unexpectedTerminationHandler
    }

    func start(using runtime: NodeRuntime) async throws -> DSHStartupResult {
        let rootDirectory = try applicationSupportDirectory()
        let versionsDirectory = runtimeVersionsDirectory(in: rootDirectory)
        let environment = processEnvironment(for: runtime)
        let port = settings.port

        if let selectedVersion = settings.selectedRuntimeVersion {
            return try await startInstalledRuntime(
                version: selectedVersion,
                in: versionsDirectory,
                rootDirectory: rootDirectory,
                runtime: runtime,
                port: port,
                environment: environment
            )
        }

        if let currentVersion = currentRuntimeVersion(in: rootDirectory) {
            return try await startInstalledRuntime(
                version: currentVersion,
                in: versionsDirectory,
                rootDirectory: rootDirectory,
                runtime: runtime,
                port: port,
                environment: environment
            )
        }

        let update = try await checkForUpdates(using: runtime)
        try await downloadRelease(update.release, using: runtime)
        return try await startInstalledRuntime(
            version: update.version,
            in: versionsDirectory,
            rootDirectory: rootDirectory,
            runtime: runtime,
            port: port,
            environment: environment
        )
    }

    func restart(using runtime: NodeRuntime, preferredVersion: String?) async throws -> DSHStartupResult {
        let rootDirectory = try applicationSupportDirectory()
        let versionsDirectory = runtimeVersionsDirectory(in: rootDirectory)
        let environment = processEnvironment(for: runtime)
        let version = runtimeVersionForRestart(preferredVersion: preferredVersion)

        guard let version else {
            return try await start(using: runtime)
        }

        return try await startInstalledRuntime(
            version: version,
            in: versionsDirectory,
            rootDirectory: rootDirectory,
            runtime: runtime,
            port: settings.port,
            environment: environment
        )
    }

    func downloadLatestAndStart(using runtime: NodeRuntime) async throws -> DSHStartupResult {
        let update = try await checkForUpdates(using: runtime)
        try await downloadRelease(update.release, using: runtime)
        let rootDirectory = try applicationSupportDirectory()
        return try await startInstalledRuntime(
            version: update.version,
            in: runtimeVersionsDirectory(in: rootDirectory),
            rootDirectory: rootDirectory,
            runtime: runtime,
            port: settings.port,
            environment: processEnvironment(for: runtime)
        )
    }

    func checkForUpdates(
        using runtime: NodeRuntime,
        reportsProgress: Bool = true,
        updateStatusHandler: ((String) -> Void)? = nil
    ) async throws -> DSHUpdateCheckResult {
        guard let npmURL = runtime.npmURL else {
            throw DSHRuntimeError.npmUnavailable
        }

        let rootDirectory = try applicationSupportDirectory()
        let versionsDirectory = runtimeVersionsDirectory(in: rootDirectory)
        let environment = processEnvironment(for: runtime)
        if reportsProgress {
            statusHandler("正在检查 DSH 更新…")
        }
        updateStatusHandler?("正在检查 DSH 更新…")
        let resolvedRelease = try await resolveUpdateRelease(npmURL: npmURL, environment: environment)
        let release = resolvedRelease.release
        let runtimeDirectory = versionsDirectory.appendingPathComponent(release.version, isDirectory: true)
        return DSHUpdateCheckResult(
            release: release,
            isInstalled: isReleaseInstalled(release, in: runtimeDirectory),
            unavailableTags: resolvedRelease.unavailableTags
        )
    }

    /// Resolves the exact version the user chose, even if registry tags have moved.
    func downloadVersion(_ version: String, using runtime: NodeRuntime) async throws {
        guard DSHCompatibility.supports(version) else {
            throw DSHRuntimeError.versionBelowMinimum(version)
        }
        guard runtime.supportsDSHVersion(version) else {
            throw DSHRuntimeError.nodeVersionIncompatible(
                dshVersion: version,
                nodeVersion: runtime.version,
                requirement: NodeRuntime.requiredNodeDescription(for: version)
            )
        }
        guard let npmURL = runtime.npmURL else { throw DSHRuntimeError.npmUnavailable }
        let resolvedRelease = try await resolveRelease(
            tag: version, npmURL: npmURL, environment: processEnvironment(for: runtime)
        )
        guard resolvedRelease.version == version else { throw DSHRuntimeError.metadataInvalid }
        let environment = processEnvironment(for: runtime)
        var sourceTags = Set<String>()
        for tag in settings.updateTags {
            if let taggedRelease = try? await resolveRelease(tag: tag, npmURL: npmURL, environment: environment),
               taggedRelease.version == version
            {
                sourceTags.insert(tag)
            }
        }
        let release = DSHRelease(
            version: resolvedRelease.version,
            integrity: resolvedRelease.integrity,
            sourceTags: sourceTags.isEmpty ? ["manual"] : sourceTags
        )
        try await downloadRelease(release, using: runtime, reportsProgress: false)
    }

    private func isReleaseInstalled(_ release: DSHRelease, in directory: URL) -> Bool {
        guard fileManager.isExecutableFile(atPath: directory.appendingPathComponent("node_modules/.bin/dsh").path)
        else { return false }
        guard !hasMissingNativeDependencies(in: directory) else { return false }
        return (try? verifyNpmIntegrity(of: release, in: directory)) != nil
            || (try? verifyPnpmIntegrity(of: release, in: directory)) != nil
    }

    private func hasMissingNativeDependencies(in runtimeDirectory: URL) -> Bool {
        guard hasInstalledPackage(named: "fs-ext", in: runtimeDirectory) else { return false }
        let packageDirectories = (try? fileManager.contentsOfDirectory(
            at: runtimeDirectory.appendingPathComponent("node_modules/.pnpm", isDirectory: true),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        guard let fsExtDirectory = packageDirectories.first(where: { $0.lastPathComponent.hasPrefix("fs-ext@") }) else {
            return true
        }
        return !fileManager.fileExists(atPath: fsExtDirectory
            .appendingPathComponent("node_modules/fs-ext/build/Release/fs_ext.node").path)
    }

    private func downloadRelease(
        _ release: DSHRelease,
        using runtime: NodeRuntime,
        reportsProgress: Bool = true
    ) async throws {
        guard DSHCompatibility.supports(release.version) else {
            throw DSHRuntimeError.versionBelowMinimum(release.version)
        }
        guard runtime.supportsDSHVersion(release.version) else {
            throw DSHRuntimeError.nodeVersionIncompatible(
                dshVersion: release.version,
                nodeVersion: runtime.version,
                requirement: NodeRuntime.requiredNodeDescription(for: release.version)
            )
        }
        guard let npmURL = runtime.npmURL else { throw DSHRuntimeError.npmUnavailable }
        let rootDirectory = try applicationSupportDirectory()
        let runtimeDirectory = runtimeVersionsDirectory(in: rootDirectory)
            .appendingPathComponent(release.version, isDirectory: true)
        if isReleaseInstalled(release, in: runtimeDirectory) {
            try writeRuntimeMetadata(for: release, to: runtimeDirectory)
            return
        }
        // Never repair an installation while its server is running.
        if dshProcess?.isRunning == true,
           dshProcess?.currentDirectoryURL?.standardizedFileURL == runtimeDirectory.standardizedFileURL {
            throw DSHRuntimeError.integrityMismatch
        }
        let environment = processEnvironment(for: runtime)
        var packageManager = await packageManager(
            for: runtime, npmURL: npmURL, environment: environment, reportsProgress: reportsProgress
        )
        let executableURL = runtimeDirectory.appendingPathComponent("node_modules/.bin/dsh")

        try fileManager.createDirectory(at: runtimeDirectory, withIntermediateDirectories: true)
        try removeIncompleteInstallation(in: runtimeDirectory)
        if reportsProgress {
            statusHandler("正在通过 \(packageManager.displayName) 下载 DSH \(release.version)…")
        }
        try writeManifest(for: release, to: runtimeDirectory)
        try writePnpmWorkspaceConfig(to: runtimeDirectory)
        var installResult = try await runToCompletion(
            executableURL: packageManager.executableURL,
            arguments: packageManager.installArguments,
            directoryURL: runtimeDirectory,
            environment: environment
        )
        if installResult.exitCode != 0, case .pnpm = packageManager {
            // pnpm can reject a newly published dependency tree because of its
            // version-specific build approval or lockfile behavior. npm uses
            // the same registry and manifest, so retry there before exposing a
            // transient package-manager incompatibility to the user.
            if reportsProgress {
                statusHandler("pnpm 安装失败，正在改用 npm 重试…")
            }
            try removeIncompleteInstallation(in: runtimeDirectory)
            try writeManifest(for: release, to: runtimeDirectory)
            try writePnpmWorkspaceConfig(to: runtimeDirectory)
            packageManager = .npm(npmURL)
            installResult = try await runToCompletion(
                executableURL: packageManager.executableURL,
                arguments: packageManager.installArguments,
                directoryURL: runtimeDirectory,
                environment: environment
            )
        }
        if installResult.exitCode != 0 {
            do {
                guard fileManager.isExecutableFile(atPath: executableURL.path) else {
                    throw DSHRuntimeError.executableMissing
                }
                try verifyIntegrity(of: release, in: runtimeDirectory, packageManager: packageManager)
            } catch {
                throw DSHRuntimeError.installFailed(compact(installResult.standardError + installResult.standardOutput))
            }
        }
        if reportsProgress {
            statusHandler("正在构建 DSH 原生依赖…")
        }
        var rebuildArguments = packageManager.rebuildArguments
        if case .pnpm = packageManager, hasInstalledPackage(named: "fs-ext", in: runtimeDirectory) {
            rebuildArguments.insert("fs-ext", at: 1)
        }
        let rebuildResult = try await runToCompletion(
            executableURL: packageManager.executableURL,
            arguments: rebuildArguments,
            directoryURL: runtimeDirectory,
            environment: environment
        )
        guard rebuildResult.exitCode == 0 else {
            throw DSHRuntimeError.installFailed(
                compact(rebuildResult.standardError + rebuildResult.standardOutput)
            )
        }
        if hasMissingNativeDependencies(in: runtimeDirectory) {
            throw DSHRuntimeError.nativeDependencyMissing("fs-ext/build/Release/fs_ext.node")
        }
        try verifyIntegrity(of: release, in: runtimeDirectory, packageManager: packageManager)
        try writeRuntimeMetadata(for: release, to: runtimeDirectory)
    }

    private func hasInstalledPackage(named name: String, in runtimeDirectory: URL) -> Bool {
        let virtualStore = runtimeDirectory.appendingPathComponent("node_modules/.pnpm", isDirectory: true)
        return (try? fileManager.contentsOfDirectory(atPath: virtualStore.path))?.contains {
            $0 == name || $0.hasPrefix("\(name)@")
        } == true
    }

    func installedVersions() -> [String] {
        guard let rootDirectory = try? applicationSupportDirectory() else { return [] }
        let versionsDirectory = runtimeVersionsDirectory(in: rootDirectory)
        return versionDirectories(in: versionsDirectory).map(\.version)
    }

    func runtimeVersionsDirectoryURL() -> URL? {
        guard let rootDirectory = try? applicationSupportDirectory() else { return nil }
        return runtimeVersionsDirectory(in: rootDirectory)
    }

    func recommendedPluginStates() -> [RecommendedDSHPluginState] {
        let enabledPackages = profileEnabledPackages()
        return RecommendedDSHPlugin.allCases.map { plugin in
            let isEnabled = enabledPackages.contains(plugin.packageName)
            return RecommendedDSHPluginState(
                plugin: plugin,
                isEnabled: isEnabled,
                isAvailable: !plugin.isBundled || isEnabled || bundledPluginSourceDirectory(plugin) != nil
            )
        }
    }

    func setRecommendedPlugin(
        _ plugin: RecommendedDSHPlugin,
        enabled: Bool,
        using runtime: NodeRuntime,
        dshVersion: String
    ) async throws -> [RecommendedDSHPluginState] {
        if enabled, !plugin.supportsDSHVersion(dshVersion) {
            throw DSHRuntimeError.recommendedPluginUnavailable("\(plugin.title) 需要 DSH \(plugin.minimumDSHVersion ?? "") 或更高版本")
        }
        let rootDirectory = try applicationSupportDirectory()
        let runtimeDirectory = runtimeVersionsDirectory(in: rootDirectory).appendingPathComponent(dshVersion, isDirectory: true)
        let entryPoint = runtimeDirectory.appendingPathComponent("node_modules/@deepseek-ai/dsh/lib/bin.js")
        guard fileManager.isReadableFile(atPath: entryPoint.path) else {
            throw DSHRuntimeError.selectedVersionUnavailable(dshVersion)
        }

        let packageSpecifier: String
        if enabled, plugin.isBundled {
            guard let sourceDirectory = bundledPluginSourceDirectory(plugin) else {
                throw DSHRuntimeError.recommendedPluginUnavailable(plugin.title)
            }
            packageSpecifier = sourceDirectory.path
        } else {
            packageSpecifier = plugin.packageName
        }

        let result = try await runToCompletion(
            executableURL: runtime.nodeURL,
            arguments: [
                entryPoint.path,
                "plugin",
                "--profile", "web",
                enabled ? "add" : "remove",
                packageSpecifier,
            ],
            directoryURL: runtimeDirectory,
            environment: processEnvironment(for: runtime)
        )
        guard result.exitCode == 0 else {
            throw DSHRuntimeError.recommendedPluginCommandFailed(compact(result.standardError + result.standardOutput))
        }
        return recommendedPluginStates()
    }

    func preferredRuntimeVersion() -> String? {
        guard let rootDirectory = try? applicationSupportDirectory() else { return nil }
        return settings.selectedRuntimeVersion
            ?? currentRuntimeVersion(in: rootDirectory)
            ?? versionDirectories(in: runtimeVersionsDirectory(in: rootDirectory)).first?.version
    }

    func runtimeVersionForRestart(preferredVersion: String? = nil) -> String? {
        preferredVersion ?? settings.selectedRuntimeVersion ?? lastAttemptedVersion ?? preferredRuntimeVersion()
    }

    func sessionBackupsDirectory() throws -> URL {
        try applicationSupportDirectory().appendingPathComponent("session-backups", isDirectory: true)
    }

    /// Runs only against the selected managed package, using the user's detected Node.
    /// The helper returns counts/digests; session text and third-party errors never leave it.
    func operateOnSession(
        action: String,
        request: DSHSessionRepairRequest? = nil,
        digest: String? = nil,
        manifest: URL? = nil,
        version: String,
        using runtime: NodeRuntime
    ) async throws -> DSHSessionRepairResult {
        guard DSHCompatibility.supports(version) else {
            throw DSHSessionRepairError(code: "unsupportedVersion")
        }
        guard let script = AppResourceBundle.url(forResource: "session-repair", withExtension: "mjs") else {
            throw DSHSessionRepairError(code: "operationFailed")
        }
        let root = try applicationSupportDirectory()
        let directory = runtimeVersionsDirectory(in: root).appendingPathComponent(version, isDirectory: true)
        var payload: [String: Any] = [
            "action": action, "version": version, "runtimeDirectory": directory.path,
            "sessionsRoot": fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".dsh/sessions").path,
            "backupRoot": try sessionBackupsDirectory().path,
        ]
        payload["sessionId"] = request?.sessionId
        payload["file"] = request?.file
        payload["digest"] = digest
        payload["manifest"] = manifest?.path
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard let argument = String(data: data, encoding: .utf8) else {
            throw DSHSessionRepairError(code: "operationFailed")
        }
        if action != "analyze" {
            await stopRunningProcess()
            // Also handles a surviving managed process from an earlier app launch.
            try await stopExistingManagedServer(in: root, port: settings.port)
        }
        let result = try await runToCompletion(
            executableURL: runtime.nodeURL, arguments: ["--no-warnings", script.path, argument],
            directoryURL: directory, environment: processEnvironment(for: runtime)
        )
        guard let output = result.standardOutput.data(using: .utf8),
              let response = try? JSONDecoder().decode(DSHSessionRepairResult.self, from: output)
        else { throw DSHSessionRepairError(code: "operationFailed") }
        guard response.ok, result.exitCode == 0 else {
            throw DSHSessionRepairError(code: response.code ?? "operationFailed")
        }
        return response
    }

    /// `current` still points to the last healthy runtime when a new version fails.
    func rollbackRuntimeVersion(excluding failedVersion: String?) -> String? {
        guard let root = try? applicationSupportDirectory(),
              let version = currentRuntimeVersion(in: root), version != failedVersion,
              DSHCompatibility.supports(version),
              fileManager.isExecutableFile(atPath: runtimeVersionsDirectory(in: root)
                .appendingPathComponent(version).appendingPathComponent("node_modules/.bin/dsh").path)
        else { return nil }
        return version
    }

    func removeRuntimeVersion(_ version: String) throws {
        let rootDirectory = try applicationSupportDirectory()
        let runtimeDirectory = runtimeVersionsDirectory(in: rootDirectory).appendingPathComponent(version, isDirectory: true)
        guard fileManager.fileExists(atPath: runtimeDirectory.path) else { return }
        try fileManager.removeItem(at: runtimeDirectory)

        if currentRuntimeVersion(in: rootDirectory) == version {
            let currentLink = rootDirectory.appendingPathComponent("runtimes/current")
            try? fileManager.removeItem(at: currentLink)
        }
        if settings.selectedRuntimeVersion == version {
            settings.selectedRuntimeVersion = nil
        }
    }

    func stop() {
        if let dshProcess {
            expectedProcessTerminations.insert(dshProcess.processIdentifier)
            dshProcess.terminate()
        }
        dshProcess = nil
        if let managedServerPID {
            kill(managedServerPID, SIGTERM)
            self.managedServerPID = nil
        }
    }

    private func applicationSupportDirectory() throws -> URL {
        let base = try supportDirectory ?? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let root = base.appendingPathComponent("DshForMac", isDirectory: true)
        let runtimeRoot = root.appendingPathComponent("runtimes", isDirectory: true)
        let versionsDirectory = runtimeVersionsDirectory(in: root)
        try fileManager.createDirectory(at: runtimeRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: versionsDirectory, withIntermediateDirectories: true)
        try migrateLegacyRuntimeDirectories(from: runtimeRoot, to: versionsDirectory)
        return root
    }

    private func profileEnabledPackages() -> Set<String> {
        guard let manifest = webProfileManifest() else { return [] }
        let dependencies = (manifest["dependencies"] as? [String: Any]).map { Set($0.keys) } ?? []
        let bundles = (((manifest["dsh"] as? [String: Any])?["profile"] as? [String: Any])?["bundles"] as? [String]) ?? []
        return dependencies.union(bundles)
    }

    private func webProfileManifest() -> [String: Any]? {
        let profileURL = dshHomeDirectory().appendingPathComponent("profiles/web/package.json")
        guard let data = try? Data(contentsOf: profileURL) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func linkSpecifier(_ specifier: String, pointsTo directory: URL) -> Bool {
        guard specifier.hasPrefix("link:") else { return false }
        let linkedPath = String(specifier.dropFirst("link:".count))
        return URL(fileURLWithPath: linkedPath)
            .standardizedFileURL
            .path == directory.standardizedFileURL.path
    }

    private func dshHomeDirectory() -> URL {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["DSH_HOME"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".dsh", isDirectory: true)
    }

    private func workspaceDrop2AddSourceDirectory() -> URL? {
        bundledPluginSourceDirectory(.workspaceDrop2Add)
    }

    private func bundledPluginSourceDirectory(_ plugin: RecommendedDSHPlugin) -> URL? {
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("dsh-plugins/\(plugin.packageName)", isDirectory: true),
            URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
                .appendingPathComponent("dsh-plugins/\(plugin.packageName)", isDirectory: true),
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("dsh-plugins/\(plugin.packageName)", isDirectory: true),
        ].compactMap { $0 }
        return candidates.first { fileManager.fileExists(atPath: $0.appendingPathComponent("package.json").path) }
    }

    private func processEnvironment(for runtime: NodeRuntime) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = Self.processPath(for: runtime, basePath: environment["PATH"])
        environment["npm_config_registry"] = settings.registry.url
        return environment
    }

    /// Finder-launched apps do not inherit a user's shell PATH. Keep the selected
    /// runtime first, preserve inherited entries, then supply Homebrew and system
    /// fallbacks so DSH's interactive shells can load tools from the user's rc files.
    nonisolated static func processPath(
        for runtime: NodeRuntime,
        basePath: String?,
        systemDirectories: [String] = SystemSearchPath.directories()
    ) -> String {
        let requiredDirectories = [
            runtime.nodeURL.deletingLastPathComponent().path,
            runtime.pnpmURL?.deletingLastPathComponent().path,
        ].compactMap { $0 }
        let existingDirectories = (basePath ?? "").split(separator: ":").map(String.init)
        let fallbackDirectories = [
            "/opt/homebrew/bin", "/opt/homebrew/sbin",
            "/usr/local/bin", "/usr/local/sbin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]
        var seenDirectories = Set<String>()
        return (requiredDirectories + existingDirectories + systemDirectories + fallbackDirectories)
            .filter { seenDirectories.insert($0).inserted }
            .joined(separator: ":")
    }

    private func packageManager(
        for runtime: NodeRuntime,
        npmURL: URL,
        environment: [String: String],
        reportsProgress: Bool = true
    ) async -> PackageManager {
        if let pnpmURL = runtime.pnpmURL {
            return .pnpm(pnpmURL)
        }

        guard let corepackURL = runtime.corepackURL else {
            return .npm(npmURL)
        }

        if reportsProgress {
            statusHandler("未检测到 pnpm，正在通过 Corepack 启用…")
        }
        guard let result = try? await runToCompletion(
            executableURL: corepackURL,
            arguments: ["enable", "pnpm"],
            directoryURL: nil,
            environment: environment
        ), result.exitCode == 0 else {
            return .npm(npmURL)
        }

        let pnpmURL = runtime.nodeURL
            .deletingLastPathComponent()
            .appendingPathComponent("pnpm")
        return fileManager.isExecutableFile(atPath: pnpmURL.path) ? .pnpm(pnpmURL) : .npm(npmURL)
    }

    private func updateCurrentRuntimeLink(to version: String, in rootDirectory: URL) throws {
        let runtimeRoot = rootDirectory.appendingPathComponent("runtimes", isDirectory: true)
        let currentLink = runtimeRoot.appendingPathComponent("current")
        let temporaryLink = runtimeRoot.appendingPathComponent(".current-\(UUID().uuidString)")

        try fileManager.createSymbolicLink(
            atPath: temporaryLink.path,
            withDestinationPath: "versions/\(version)"
        )

        do {
            if fileManager.fileExists(atPath: currentLink.path)
                || (try? fileManager.destinationOfSymbolicLink(atPath: currentLink.path)) != nil
            {
                try fileManager.removeItem(at: currentLink)
            }
            try fileManager.moveItem(at: temporaryLink, to: currentLink)
        } catch {
            try? fileManager.removeItem(at: temporaryLink)
            throw error
        }
    }

    private func currentRuntimeVersion(in rootDirectory: URL) -> String? {
        let currentLink = rootDirectory.appendingPathComponent("runtimes/current")
        guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: currentLink.path) else {
            return nil
        }
        let version = URL(fileURLWithPath: destination).lastPathComponent
        return SemanticVersion(string: version) == nil ? nil : version
    }

    private func runtimeVersionsDirectory(in rootDirectory: URL) -> URL {
        rootDirectory
            .appendingPathComponent("runtimes", isDirectory: true)
            .appendingPathComponent("versions", isDirectory: true)
    }

    private func migrateLegacyRuntimeDirectories(from runtimeRoot: URL, to versionsDirectory: URL) throws {
        let contents = try fileManager.contentsOfDirectory(
            at: runtimeRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        for item in contents {
            let name = item.lastPathComponent
            guard name != "versions", name != "current",
                  SemanticVersion(string: name) != nil,
                  let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true,
                  values.isSymbolicLink != true
            else {
                continue
            }

            let destination = versionsDirectory.appendingPathComponent(name, isDirectory: true)
            guard !fileManager.fileExists(atPath: destination.path) else { continue }
            try fileManager.moveItem(at: item, to: destination)
        }
    }

    private func startInstalledRuntime(
        version: String,
        in versionsDirectory: URL,
        rootDirectory: URL,
        runtime: NodeRuntime,
        port: Int,
        environment: [String: String]
    ) async throws -> DSHStartupResult {
        lastAttemptedVersion = version
        guard DSHCompatibility.supports(version) else {
            throw DSHRuntimeError.versionBelowMinimum(version)
        }
        guard runtime.supportsDSHVersion(version) else {
            throw DSHRuntimeError.nodeVersionIncompatible(
                dshVersion: version,
                nodeVersion: runtime.version,
                requirement: NodeRuntime.requiredNodeDescription(for: version)
            )
        }
        let nodeURL = runtime.nodeURL
        let runtimeDirectory = versionsDirectory.appendingPathComponent(version, isDirectory: true)
        let executableURL = runtimeDirectory.appendingPathComponent("node_modules/.bin/dsh")
        guard fileManager.isExecutableFile(atPath: executableURL.path) else {
            throw DSHRuntimeError.selectedVersionUnavailable(version)
        }

        for plugin in [RecommendedDSHPlugin.workspaceDrop2Add, .taskNotifications] {
            try await migrateBundledPluginIfNeeded(
                plugin,
                runtimeDirectory: runtimeDirectory,
                nodeURL: nodeURL,
                environment: environment
            )
        }

        statusHandler("正在启动 DSH \(version)")
        let address = URL(string: "http://127.0.0.1:\(port)/")!
        await stopRunningProcess()
        try await stopExistingManagedServer(in: rootDirectory, port: port)
        let serverOutput = try startServer(
            nodeURL: nodeURL,
            directoryURL: runtimeDirectory,
            port: port,
            environment: environment
        )
        try await waitUntilHealthy(address: address, output: serverOutput)
        let webAddress = try await waitForWebAddress(
            fallback: address,
            port: port,
            output: serverOutput
        )
        try updateCurrentRuntimeLink(to: version, in: rootDirectory)
        try removeOlderRuntimeVersions(in: versionsDirectory, currentVersion: version)
        return DSHStartupResult(address: webAddress, version: version)
    }

    /// Moves the local plugin link into the application bundle after the app is
    /// installed or updated. The DSH profile is user-owned, so only DshForMac's
    /// former package name and local `link:` specifiers are changed; registry
    /// installs of the same package remain untouched.
    private func migrateBundledPluginIfNeeded(
        _ plugin: RecommendedDSHPlugin,
        runtimeDirectory: URL,
        nodeURL: URL,
        environment: [String: String]
    ) async throws {
        guard let sourceDirectory = bundledPluginSourceDirectory(plugin),
              let manifest = webProfileManifest()
        else {
            return
        }

        let dependencies = manifest["dependencies"] as? [String: Any] ?? [:]
        let bundles = (((manifest["dsh"] as? [String: Any])?["profile"] as? [String: Any])?["bundles"] as? [String]) ?? []
        let legacyPackage = "@dshformac/workspace-drop"
        let hasLegacyPlugin = plugin == .workspaceDrop2Add &&
            (dependencies[legacyPackage] != nil || bundles.contains(legacyPackage))
        let currentSpecifier = dependencies[plugin.packageName] as? String
        let needsSourceMigration = currentSpecifier.map {
            $0.hasPrefix("link:") && !linkSpecifier($0, pointsTo: sourceDirectory)
        } ?? false

        guard hasLegacyPlugin || needsSourceMigration else { return }

        statusHandler("正在更新本地 \(plugin.title) 插件…")
        let entryPoint = runtimeDirectory.appendingPathComponent("node_modules/@deepseek-ai/dsh/lib/bin.js")
        if hasLegacyPlugin {
            try await runProfilePluginCommand(
                entryPoint: entryPoint,
                nodeURL: nodeURL,
                action: "remove",
                packageSpecifier: legacyPackage,
                directoryURL: runtimeDirectory,
                environment: environment
            )
        }
        try await runProfilePluginCommand(
            entryPoint: entryPoint,
            nodeURL: nodeURL,
            action: "add",
            packageSpecifier: sourceDirectory.path,
            directoryURL: runtimeDirectory,
            environment: environment
        )
    }

    private func runProfilePluginCommand(
        entryPoint: URL,
        nodeURL: URL,
        action: String,
        packageSpecifier: String,
        directoryURL: URL,
        environment: [String: String]
    ) async throws {
        let result = try await runToCompletion(
            executableURL: nodeURL,
            arguments: [
                entryPoint.path,
                "plugin",
                "--profile", "web",
                action,
                packageSpecifier,
            ],
            directoryURL: directoryURL,
            environment: environment
        )
        guard result.exitCode == 0 else {
            throw DSHRuntimeError.recommendedPluginCommandFailed(compact(result.standardError + result.standardOutput))
        }
    }

    private func versionDirectories(in versionsDirectory: URL) -> [(version: String, url: URL)] {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: versionsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return contents.compactMap { item in
            guard SemanticVersion(string: item.lastPathComponent) != nil,
                  (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            else {
                return nil
            }
            return (item.lastPathComponent, item)
        }.sorted { lhs, rhs in
            let leftVersion = SemanticVersion(string: lhs.version)!
            let rightVersion = SemanticVersion(string: rhs.version)!
            if leftVersion == rightVersion {
                return lhs.version > rhs.version
            }
            return leftVersion > rightVersion
        }
    }

    private func removeOlderRuntimeVersions(in versionsDirectory: URL, currentVersion: String) throws {
        let protectedVersions = Set([currentVersion, settings.selectedRuntimeVersion].compactMap { $0 })
        let versions = versionDirectories(in: versionsDirectory)
        let taggedVersions = versions.map { version in
            (version: version.version, tags: runtimeTags(for: version.url, version: version.version))
        }
        let retainedVersions = Self.retainedRuntimeVersions(taggedVersions, protectedVersions: protectedVersions)
        for version in versions where !retainedVersions.contains(version.version) {
            try fileManager.removeItem(at: version.url)
        }
    }

    nonisolated static func retainedRuntimeVersions(
        _ versions: [(version: String, tags: Set<String>)],
        protectedVersions: Set<String>
    ) -> Set<String> {
        var retained = protectedVersions
        let tags = Set(versions.flatMap(\.tags))
        for tag in tags {
            let limit = tag == "latest" ? 3 : 2
            retained.formUnion(versions.filter { $0.tags.contains(tag) }.prefix(limit).map(\.version))
        }
        return retained
    }

    private func runtimeTags(for directory: URL, version: String) -> Set<String> {
        let metadataURL = directory.appendingPathComponent(".dshformac-runtime.json")
        if let data = try? Data(contentsOf: metadataURL),
           let metadata = try? JSONDecoder().decode(DSHRuntimeMetadata.self, from: data),
           !metadata.sourceTags.isEmpty
        {
            return metadata.sourceTags
        }
        guard let parsed = SemanticVersion(string: version), let channel = parsed.prereleaseChannel else {
            return ["latest"]
        }
        return [channel]
    }

    private func writeRuntimeMetadata(for release: DSHRelease, to directory: URL) throws {
        let metadata = DSHRuntimeMetadata(sourceTags: release.sourceTags.isEmpty ? ["manual"] : release.sourceTags)
        let data = try JSONEncoder().encode(metadata)
        try data.write(to: directory.appendingPathComponent(".dshformac-runtime.json"), options: .atomic)
    }

    private func resolveUpdateRelease(
        npmURL: URL,
        environment: [String: String]
    ) async throws -> (release: DSHRelease, unavailableTags: [String]) {
        let tags = settings.updateTags
        var releases = [DSHRelease]()
        var unavailableTags = [String]()

        for tag in tags {
            do {
                releases.append(try await resolveRelease(tag: tag, npmURL: npmURL, environment: environment))
            } catch {
                unavailableTags.append(tag)
            }
        }

        guard let preferredRelease = releases.max(by: { lhs, rhs in
            guard let leftVersion = SemanticVersion(string: lhs.version),
                  let rightVersion = SemanticVersion(string: rhs.version)
            else {
                return lhs.version < rhs.version
            }
            return leftVersion < rightVersion
        }) else {
            throw DSHRuntimeError.metadataInvalid
        }
        guard DSHCompatibility.supports(preferredRelease.version) else {
            throw DSHRuntimeError.versionBelowMinimum(preferredRelease.version)
        }

        let matchingTags = releases
            .filter { $0.version == preferredRelease.version }
            .reduce(into: Set<String>()) { $0.formUnion($1.sourceTags) }
        return (
            DSHRelease(
                version: preferredRelease.version,
                integrity: preferredRelease.integrity,
                sourceTags: matchingTags
            ),
            unavailableTags
        )
    }

    private func resolveRelease(
        tag: String,
        npmURL: URL,
        environment: [String: String]
    ) async throws -> DSHRelease {
        let result = try await runToCompletion(
            executableURL: npmURL,
            arguments: [
                "view",
                "@deepseek-ai/dsh@\(tag)",
                "version",
                "dist.integrity",
                "--json",
            ],
            directoryURL: nil,
            environment: environment
        )
        guard result.exitCode == 0,
              let data = result.standardOutput.data(using: .utf8),
              let release = try? JSONDecoder().decode(DSHRelease.self, from: data),
              SemanticVersion(string: release.version) != nil,
              release.integrity.hasPrefix("sha")
        else {
            throw DSHRuntimeError.metadataInvalid
        }
        return DSHRelease(version: release.version, integrity: release.integrity, sourceTags: [tag])
    }

    private func writeManifest(for release: DSHRelease, to directory: URL) throws {
        let manifest: [String: Any] = [
            "name": "dshformac-runtime-\(release.version)",
            "private": true,
            "dependencies": ["@deepseek-ai/dsh": release.version],
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent("package.json"), options: .atomic)
    }

    private func writePnpmWorkspaceConfig(to directory: URL) throws {
        let config = """
        allowBuilds:
          '@deepseek-ai/dsh-subprocess-local': true
          '@google/genai': true
          fs-ext: true
          koffi: true
          node-pty: true
          protobufjs: true
        """
        try config.write(
            to: directory.appendingPathComponent("pnpm-workspace.yaml"),
            atomically: true,
            encoding: .utf8
        )
    }

    private func removeIncompleteInstallation(in directory: URL) throws {
        let paths = ["node_modules", "package-lock.json", "pnpm-lock.yaml", "pnpm-workspace.yaml"]
        for path in paths {
            let item = directory.appendingPathComponent(path)
            if fileManager.fileExists(atPath: item.path) {
                try fileManager.removeItem(at: item)
            }
        }
    }

    private func verifyIntegrity(
        of release: DSHRelease,
        in directory: URL,
        packageManager: PackageManager
    ) throws {
        switch packageManager {
        case .npm:
            try verifyNpmIntegrity(of: release, in: directory)
        case .pnpm:
            try verifyPnpmIntegrity(of: release, in: directory)
        }
    }

    private func verifyNpmIntegrity(of release: DSHRelease, in directory: URL) throws {
        let lockfileURL = directory.appendingPathComponent("package-lock.json")
        guard let data = try? Data(contentsOf: lockfileURL),
              let lockfile = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let packages = lockfile["packages"] as? [String: Any],
              let dshEntry = packages["node_modules/@deepseek-ai/dsh"] as? [String: Any],
              dshEntry["integrity"] as? String == release.integrity
        else {
            throw DSHRuntimeError.integrityMismatch
        }
    }

    private func verifyPnpmIntegrity(of release: DSHRelease, in directory: URL) throws {
        let lockfileURL = directory.appendingPathComponent("pnpm-lock.yaml")
        guard let lockfile = try? String(contentsOf: lockfileURL, encoding: .utf8),
              lockfile.contains("@deepseek-ai/dsh@\(release.version)"),
              lockfile.contains(release.integrity)
        else {
            throw DSHRuntimeError.integrityMismatch
        }
    }

    private func startServer(
        nodeURL: URL,
        directoryURL: URL,
        port: Int,
        environment: [String: String]
    ) throws -> OutputCollector {
        recentOutput = ""

        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        let outputCollector = OutputCollector()
        let entryPointURL = directoryURL.appendingPathComponent("node_modules/@deepseek-ai/dsh/lib/bin.js")
        process.executableURL = nodeURL
        process.arguments = [
            entryPointURL.path,
            "web",
            "--no-open",
            "--port",
            String(port),
        ]
        process.currentDirectoryURL = directoryURL
        process.environment = environment
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        captureOutput(from: outputPipe, collector: outputCollector)
        captureOutput(from: errorPipe, collector: outputCollector)
        process.terminationHandler = { [weak self] terminatedProcess in
            // The last diagnostic may still be waiting in a pipe when Process
            // invokes this callback. Drain both streams before interpreting it.
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            outputCollector.append(outputPipe.fileHandleForReading.readDataToEndOfFile())
            outputCollector.append(errorPipe.fileHandleForReading.readDataToEndOfFile())
            let runtimeOutput = outputCollector.string

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.recentOutput = String(runtimeOutput.suffix(2_000))
                let wasExpected = self.expectedProcessTerminations.remove(terminatedProcess.processIdentifier) != nil
                guard self.dshProcess === terminatedProcess else { return }
                self.dshProcess = nil
                self.managedServerPID = nil
                guard !wasExpected else { return }
                self.statusHandler("DSH 已退出（状态码 \(terminatedProcess.terminationStatus)）。")
                self.unexpectedTerminationHandler(
                    terminatedProcess.terminationStatus,
                    Self.conciseRuntimeFailure(from: runtimeOutput)
                        ?? Self.conciseMissingModuleFailure(from: runtimeOutput)
                )
            }
        }

        try process.run()
        dshProcess = process
        managedServerPID = process.processIdentifier
        return outputCollector
    }

    private func stopRunningProcess() async {
        guard let process = dshProcess else { return }
        expectedProcessTerminations.insert(process.processIdentifier)
        process.terminate()
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        if dshProcess === process {
            dshProcess = nil
            managedServerPID = nil
        }
    }

    private func stopExistingManagedServer(in rootDirectory: URL, port: Int) async throws {
        guard let processID = try await listeningProcessID(port: port) else { return }
        let command = try await processCommand(for: processID)
        guard command.contains(rootDirectory.path) else {
            throw DSHRuntimeError.portInUse(port)
        }

        kill(processID, SIGTERM)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if try await listeningProcessID(port: port) == nil {
                return
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw DSHRuntimeError.portInUse(port)
    }

    private func listeningProcessID(port: Int) async throws -> pid_t? {
        let result = try await runToCompletion(
            executableURL: URL(fileURLWithPath: "/usr/sbin/lsof"),
            arguments: ["-nP", "-t", "-iTCP:\(port)", "-sTCP:LISTEN"],
            directoryURL: nil,
            environment: ProcessInfo.processInfo.environment
        )
        guard result.exitCode == 0,
              let firstLine = result.standardOutput.split(whereSeparator: \.isNewline).first,
              let processID = pid_t(firstLine)
        else {
            return nil
        }
        return processID
    }

    private func processCommand(for processID: pid_t) async throws -> String {
        let result = try await runToCompletion(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-p", String(processID), "-o", "command="],
            directoryURL: nil,
            environment: ProcessInfo.processInfo.environment
        )
        return result.standardOutput
    }

    private func waitUntilHealthy(address: URL, output: OutputCollector) async throws {
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            if dshProcess == nil {
                throw DSHRuntimeError.startupFailed(
                    Self.conciseRuntimeFailure(from: output.string)
                        ?? Self.conciseMissingModuleFailure(from: output.string)
                        ?? "DSH 进程在完成健康检查前退出。"
                )
            }
            if await respondsAt(address) {
                return
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        stop()
        throw DSHRuntimeError.startupTimedOut(compact(output.string))
    }

    private func waitForWebAddress(
        fallback: URL,
        port: Int,
        output: OutputCollector
    ) async throws -> URL {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let address = Self.authenticatedWebURL(from: output.string, port: port) {
                return address
            }
            if dshProcess == nil {
                throw DSHRuntimeError.startupFailed(
                    Self.conciseRuntimeFailure(from: output.string)
                        ?? Self.conciseMissingModuleFailure(from: output.string)
                        ?? "DSH 进程在完成健康检查前退出。"
                )
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return fallback
    }

    nonisolated static func conciseRuntimeFailure(from output: String) -> String? {
        let pattern = "failed to import loader entry ([^\\s]+) \\(([^)]+)\\): The requested module '([^']+)' does not provide an export named '([^']+)'"
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(output.startIndex..., in: output)
        guard let match = expression.firstMatch(in: output, range: range), match.numberOfRanges == 5,
              let pluginRange = Range(match.range(at: 2), in: output),
              let moduleRange = Range(match.range(at: 3), in: output),
              let exportRange = Range(match.range(at: 4), in: output)
        else {
            return nil
        }
        let plugin = output[pluginRange]
        let module = output[moduleRange]
        let exportName = output[exportRange]
        return "插件不兼容：\(plugin) 无法使用 \(module) 的 \(exportName) 导出。请选择兼容的已安装版本。"
    }

    nonisolated static func conciseMissingModuleFailure(from output: String) -> String? {
        let pattern = "Cannot find module '([^']+)'"
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
              let moduleRange = Range(match.range(at: 1), in: output)
        else { return nil }
        return "DSH 启动依赖缺失：找不到模块 \(output[moduleRange])。请重新下载该 DSH 版本以重建原生依赖。"
    }

    nonisolated static func authenticatedWebURL(from output: String, port: Int) -> URL? {
        let pattern = "dsh web:\\s*(http://127\\.0\\.0\\.1:\(port)[^\\s]*)"
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(output.startIndex..., in: output)
        guard let match = expression.firstMatch(in: output, range: range),
              let urlRange = Range(match.range(at: 1), in: output),
              let url = URL(string: String(output[urlRange])),
              url.scheme == "http",
              url.host == "127.0.0.1",
              url.port == port
        else {
            return nil
        }
        return url
    }

    private func respondsAt(_ address: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            URLSession.shared.dataTask(with: address) { _, response, _ in
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                continuation.resume(returning: (200..<500).contains(statusCode))
            }.resume()
        }
    }

    private func runToCompletion(
        executableURL: URL,
        arguments: [String],
        directoryURL: URL?,
        environment: [String: String]
    ) async throws -> CommandResult {
        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = directoryURL
        process.environment = environment
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        let outputCollector = OutputCollector()
        let errorCollector = OutputCollector()
        outputPipe.fileHandleForReading.readabilityHandler = { handle in
            outputCollector.append(handle.availableData)
        }
        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            errorCollector.append(handle.availableData)
        }

        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { completedProcess in
                outputPipe.fileHandleForReading.readabilityHandler = nil
                errorPipe.fileHandleForReading.readabilityHandler = nil
                outputCollector.append(outputPipe.fileHandleForReading.readDataToEndOfFile())
                errorCollector.append(errorPipe.fileHandleForReading.readDataToEndOfFile())
                continuation.resume(returning: CommandResult(
                    exitCode: completedProcess.terminationStatus,
                    standardOutput: outputCollector.string,
                    standardError: errorCollector.string
                ))
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private func captureOutput(from pipe: Pipe, collector: OutputCollector) {
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            collector.append(data)
        }
    }

    private func compact(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline)
        guard let diagnostic = lines.last(where: {
            $0.contains("[ERR_") || $0.localizedCaseInsensitiveContains("error")
        }) ?? lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        else {
            return ""
        }
        return " \(String(diagnostic.trimmingCharacters(in: .whitespaces).suffix(800)))"
    }
}

private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storedData = Data()

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        storedData.append(data)
        lock.unlock()
    }

    var string: String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: storedData, encoding: .utf8) ?? ""
    }
}
