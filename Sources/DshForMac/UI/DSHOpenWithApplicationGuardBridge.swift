import Foundation

/// Prevents opening DSH's file-application chooser on macOS versions older
/// than 12.0, where `NSWorkspace.urlsForApplications(toOpen:)` is unavailable.
enum DSHOpenWithApplicationGuardBridge {
    static let handlerName = "dshOpenWithApplicationGuardBridge"
    static let minimumSupportedMajorVersion = 12

    static var isCurrentSystemSupported: Bool {
        isSupported(majorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
    }

    static func isSupported(majorVersion: Int) -> Bool {
        majorVersion >= minimumSupportedMajorVersion
    }

    static func isValidPayload(_ payload: [String: Any], expectedToken: String) -> Bool {
        payload["token"] as? String == expectedToken
    }

    static func alertContent(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> (title: String, message: String) {
        let versionText = "\(osVersion.majorVersion).\(osVersion.minorVersion)"
        return (
            title: "需要 macOS 12 或更高版本",
            message: "「用其他应用打开」依赖 macOS 12 及以上系统框架，当前系统（macOS \(versionText)）不支持获取关联应用列表。"
        )
    }

    static func script(token: String) -> String {
        """
        (() => {
          const bridge = window.webkit?.messageHandlers?.\(handlerName);
          if (!bridge || window.__dshForMacOpenWithApplicationGuardInstalled) return;
          window.__dshForMacOpenWithApplicationGuardInstalled = true;

          document.addEventListener('click', (event) => {
            if (!(event.target instanceof Element)) return;
            const button = event.target.closest('[data-open-target="file"] button[aria-haspopup="menu"]');
            if (!(button instanceof HTMLButtonElement)) return;
            if (button.disabled) return;
            if (button.getAttribute('aria-expanded') === 'true') return;

            event.preventDefault();
            event.stopImmediatePropagation();
            bridge.postMessage({ token: '\(token)' });
          }, true);
        })();
        """
    }
}
