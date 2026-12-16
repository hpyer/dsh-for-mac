import Foundation

/// Prevents enabling DSH's macOS Computer Use feature on macOS versions older
/// than 14.0, where DSH's bundled `dsh-cua-native` helper cannot launch.
enum DSHComputerUseGuardBridge {
    static let handlerName = "dshComputerUseGuardBridge"
    static let minimumSupportedMajorVersion = 14

    enum Reason: String {
        case attempt
        case autoDisabled
    }

    static var isCurrentSystemSupported: Bool {
        isSupported(majorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
    }

    static func isSupported(majorVersion: Int) -> Bool {
        majorVersion >= minimumSupportedMajorVersion
    }

    static func reason(from payload: [String: Any], expectedToken: String) -> Reason? {
        guard payload["token"] as? String == expectedToken,
              let rawReason = payload["reason"] as? String
        else {
            return nil
        }
        return Reason(rawValue: rawReason)
    }

    static func alertContent(
        for reason: Reason,
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> (title: String, message: String) {
        let versionText = "\(osVersion.majorVersion).\(osVersion.minorVersion)"
        switch reason {
        case .attempt:
            return (
                title: "需要 macOS 14 或更高版本",
                message: "「自动电脑操作」依赖 macOS 14 及以上系统框架，当前系统（macOS \(versionText)）不支持开启该功能。"
            )
        case .autoDisabled:
            return (
                title: "需要 macOS 14 或更高版本",
                message: "「自动电脑操作」依赖 macOS 14 及以上系统框架，当前系统（macOS \(versionText)）不支持，已自动关闭该功能。"
            )
        }
    }

    static func script(token: String) -> String {
        """
        (() => {
          const bridge = window.webkit?.messageHandlers?.\(handlerName);
          if (!bridge || window.__dshForMacComputerUseGuardInstalled) return;
          window.__dshForMacComputerUseGuardInstalled = true;

          const switchLabels = new Set([
            '启用自动电脑操作',
            'Enable computer use',
            'コンピューター操作を有効にする',
            'Activar el uso del ordenador',
            'Activer le contrôle de l’ordinateur',
            "Activer le contrôle de l'ordinateur",
            'Computersteuerung aktivieren',
            'Включить управление компьютером',
            'Ativar o uso do computador',
          ]);

          const isComputerUseSwitch = (element) => {
            if (!(element instanceof HTMLButtonElement)) return false;
            if (element.getAttribute('role') !== 'switch') return false;
            const label = element.getAttribute('aria-label');
            return typeof label === 'string' && switchLabels.has(label);
          };

          const findComputerUseSwitches = () => {
            const matches = [];
            const candidates = document.querySelectorAll('button[role="switch"][aria-label]');
            for (const candidate of candidates) {
              if (isComputerUseSwitch(candidate)) matches.push(candidate);
            }
            return matches;
          };

          let autoDisableInFlight = false;
          let autoDisableResetTimer = null;

          const notify = (reason) => {
            bridge.postMessage({ token: '\(token)', reason });
          };

          const disableIfAlreadyEnabled = () => {
            const switches = findComputerUseSwitches();
            if (switches.length === 0) return;

            const anyChecked = switches.some((el) => el.getAttribute('aria-checked') === 'true');
            if (!anyChecked) {
              autoDisableInFlight = false;
              if (autoDisableResetTimer !== null) {
                window.clearTimeout(autoDisableResetTimer);
                autoDisableResetTimer = null;
              }
              return;
            }

            if (autoDisableInFlight) return;

            const activeSwitch = switches.find(
              (el) => el.getAttribute('aria-checked') === 'true' && !el.disabled
            );
            if (!activeSwitch) return;

            autoDisableInFlight = true;
            autoDisableResetTimer = window.setTimeout(() => {
              autoDisableInFlight = false;
              autoDisableResetTimer = null;
            }, 3000);

            notify('autoDisabled');
            activeSwitch.click();
          };

          document.addEventListener('click', (event) => {
            if (!(event.target instanceof Element)) return;
            const button = event.target.closest('button[role="switch"]');
            if (!button || !isComputerUseSwitch(button)) return;
            if (button.disabled) return;
            if (button.getAttribute('aria-checked') === 'true') return;

            event.preventDefault();
            event.stopImmediatePropagation();
            notify('attempt');
          }, true);

          const observer = new MutationObserver(() => {
            disableIfAlreadyEnabled();
          });

          const startObserving = () => {
            if (!document.documentElement) return;
            observer.observe(document.documentElement, {
              childList: true,
              subtree: true,
              attributes: true,
              attributeFilter: ['aria-checked', 'disabled', 'aria-label'],
            });
            disableIfAlreadyEnabled();
          };

          if (document.documentElement) {
            startObserving();
          } else {
            document.addEventListener('DOMContentLoaded', startObserving, { once: true });
          }
        })();
        """
    }
}
