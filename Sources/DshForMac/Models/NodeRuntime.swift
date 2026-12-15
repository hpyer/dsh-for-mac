import Foundation

struct NodeRuntime: Equatable, Sendable {
    let nodeURL: URL
    let npmURL: URL?
    let pnpmURL: URL?
    let corepackURL: URL?
    let npxURL: URL?
    let version: SemanticVersion
    let architecture: String

    var supportsDSH: Bool {
        (version.major == 22 && version.minor >= 19) || version.major >= 24
    }

    func supportsDSHVersion(_ dshVersion: String) -> Bool {
        guard let target = SemanticVersion(string: dshVersion) else {
            return supportsDSH
        }
        if let modernBoundary = SemanticVersion(string: "0.2.3-alpha.2"), target >= modernBoundary {
            // DSH >= 0.2.3-alpha.2 requires `^24.22.3 || >=26.13.1`.
            let supports24 = version.major == 24
                && (version.minor > 22 || (version.minor == 22 && version.patch >= 3))
            let supports26 = version.major > 26
                || (version.major == 26 && (version.minor > 13 || (version.minor == 13 && version.patch >= 1)))
            return supports24 || supports26
        }
        if let node24Boundary = SemanticVersion(string: "0.2.2-alpha.2"), target >= node24Boundary {
            // DSH 0.2.2-alpha.2 .. 0.2.3-alpha.1 requires `>=24.9.0`.
            return version.major > 24 || (version.major == 24 && version.minor >= 9)
        }
        return supportsDSH
    }

    static func requiredNodeDescription(for dshVersion: String) -> String {
        guard let target = SemanticVersion(string: dshVersion) else {
            return "22.19+（仅 v22）或 v24+"
        }
        if let modernBoundary = SemanticVersion(string: "0.2.3-alpha.2"), target >= modernBoundary {
            return "24.22.3+（24.x）或 26.13.1+"
        }
        if let node24Boundary = SemanticVersion(string: "0.2.2-alpha.2"), target >= node24Boundary {
            return "24.9.0+"
        }
        return "22.19+（仅 v22）或 v24+"
    }
}

enum NodeRuntimeStatus: Equatable, Sendable {
    case ready(NodeRuntime)
    case unsupported(NodeRuntime)
    case missingNpm(NodeRuntime)
    case missingNpx(NodeRuntime)
    case notFound
    case failed(String)
}

extension NodeRuntimeStatus {
    var title: String {
        switch self {
        case .ready: "Node.js 已就绪"
        case .unsupported: "Node.js 版本不兼容"
        case .missingNpm: "未找到 npm"
        case .missingNpx: "未找到 npx"
        case .notFound: "未找到 Node.js"
        case .failed: "Node.js 检测失败"
        }
    }

    var detail: String {
        switch self {
        case let .ready(runtime):
            "Node \(runtime.version) · \(runtime.architecture) · \(runtime.nodeURL.path)"
        case let .unsupported(runtime):
            "检测到 Node \(runtime.version)。DSH 0.3.0+ 需要 Node 24.22.3+（24.x）或 26.13.1+；旧版 DSH 最低需要 22.19+（仅 v22）或 v24+。"
        case let .missingNpm(runtime):
            "检测到 Node \(runtime.version)，但未找到配套 npm。请重新安装 Node.js。"
        case let .missingNpx(runtime):
            "检测到 Node \(runtime.version)，但未找到配套 npx。请重新安装 Node.js。"
        case .notFound:
            "请安装兼容的 Node.js，然后返回此处重新检测。"
        case let .failed(message):
            message
        }
    }
}
