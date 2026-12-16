import AppKit
import WebKit
import XCTest
@testable import DshForMac

@MainActor
final class DSHComputerUseGuardBridgeTests: XCTestCase {
    func testMacOSSupportVersionThreshold() {
        XCTAssertFalse(DSHComputerUseGuardBridge.isSupported(majorVersion: 11))
        XCTAssertFalse(DSHComputerUseGuardBridge.isSupported(majorVersion: 12))
        XCTAssertFalse(DSHComputerUseGuardBridge.isSupported(majorVersion: 13))
        XCTAssertTrue(DSHComputerUseGuardBridge.isSupported(majorVersion: 14))
        XCTAssertTrue(DSHComputerUseGuardBridge.isSupported(majorVersion: 15))
    }

    func testPayloadValidationAndAlertContent() {
        XCTAssertEqual(
            DSHComputerUseGuardBridge.reason(
                from: ["token": "tok", "reason": "attempt"],
                expectedToken: "tok"
            ),
            .attempt
        )
        XCTAssertEqual(
            DSHComputerUseGuardBridge.reason(
                from: ["token": "tok", "reason": "autoDisabled"],
                expectedToken: "tok"
            ),
            .autoDisabled
        )
        XCTAssertNil(
            DSHComputerUseGuardBridge.reason(
                from: ["token": "wrong", "reason": "attempt"],
                expectedToken: "tok"
            )
        )
        XCTAssertNil(
            DSHComputerUseGuardBridge.reason(
                from: ["token": "tok", "reason": "unknown"],
                expectedToken: "tok"
            )
        )

        let macOS13 = OperatingSystemVersion(majorVersion: 13, minorVersion: 7, patchVersion: 8)
        let attempt = DSHComputerUseGuardBridge.alertContent(for: .attempt, osVersion: macOS13)
        XCTAssertTrue(attempt.title.contains("14"))
        XCTAssertTrue(attempt.message.contains("13.7"))
        XCTAssertTrue(attempt.message.contains("自动电脑操作"))

        let autoDisabled = DSHComputerUseGuardBridge.alertContent(for: .autoDisabled, osVersion: macOS13)
        XCTAssertTrue(autoDisabled.message.contains("自动关闭"))
    }

    func testBlocksEnablingAndAutoDisablesAlreadyEnabledComputerUseSwitch() async throws {
        let configuration = WKWebViewConfiguration()
        let receiver = ComputerUseGuardMessageReceiver()
        configuration.userContentController.add(receiver, name: DSHComputerUseGuardBridge.handlerName)
        let script = DSHComputerUseGuardBridge.script(token: "test-cua-token")
        configuration.userContentController.addUserScript(WKUserScript(
            source: script,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            in: .page
        ))

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 500), configuration: configuration)
        webView.loadHTMLString(
            """
            <!doctype html>
            <button id="cua-zh" type="button" role="switch" aria-checked="false" aria-label="启用自动电脑操作"><span></span></button>
            <button id="other" type="button" role="switch" aria-checked="false" aria-label="允许请求使用系统鼠标和键盘"><span></span></button>
            <div id="mount"></div>
            """,
            baseURL: URL(string: "http://127.0.0.1:3080/")
        )
        for _ in 0..<500 {
            if !webView.isLoading { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(webView.isLoading)

        // Reinstallation must be idempotent.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            webView.evaluateJavaScript(script) { _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }

        let result: Any = try await withCheckedThrowingContinuation { continuation in
            webView.callAsyncJavaScript("""
            const cuaZh = document.getElementById('cua-zh');
            const other = document.getElementById('other');
            let cuaEnableClicks = 0;
            let otherClicks = 0;

            cuaZh.addEventListener('click', () => {
              const next = cuaZh.getAttribute('aria-checked') !== 'true';
              if (next) cuaEnableClicks += 1;
              cuaZh.setAttribute('aria-checked', String(next));
            });
            other.addEventListener('click', () => {
              otherClicks += 1;
              const next = other.getAttribute('aria-checked') !== 'true';
              other.setAttribute('aria-checked', String(next));
            });

            // 1. Attempt to turn ON Computer Use (clicking inner thumb span).
            cuaZh.firstElementChild.click();

            // 2. Unrelated switch must still toggle normally.
            other.click();

            // 3. Dynamically mounted switch that is already ON must be auto-disabled.
            let autoDisabledClicks = 0;
            const dynamicSwitch = document.createElement('button');
            dynamicSwitch.type = 'button';
            dynamicSwitch.setAttribute('role', 'switch');
            dynamicSwitch.setAttribute('aria-checked', 'true');
            dynamicSwitch.setAttribute('aria-label', 'Enable computer use');
            dynamicSwitch.addEventListener('click', () => {
              autoDisabledClicks += 1;
              dynamicSwitch.setAttribute('aria-checked', 'false');
            });
            document.getElementById('mount').appendChild(dynamicSwitch);

            await new Promise((resolve) => setTimeout(resolve, 50));

            return {
              cuaChecked: cuaZh.getAttribute('aria-checked'),
              cuaEnableClicks,
              otherChecked: other.getAttribute('aria-checked'),
              otherClicks,
              dynamicChecked: dynamicSwitch.getAttribute('aria-checked'),
              autoDisabledClicks,
            };
            """, arguments: [:], in: nil, in: .page) { result in
                continuation.resume(with: result)
            }
        }

        let values = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(values["cuaChecked"] as? String, "false")
        XCTAssertEqual(values["cuaEnableClicks"] as? Int, 0)
        XCTAssertEqual(values["otherChecked"] as? String, "true")
        XCTAssertEqual(values["otherClicks"] as? Int, 1)
        XCTAssertEqual(values["dynamicChecked"] as? String, "false")
        XCTAssertEqual(values["autoDisabledClicks"] as? Int, 1)
        XCTAssertEqual(receiver.events, [
            "test-cua-token:attempt",
            "test-cua-token:autoDisabled",
        ])
    }
}

private final class ComputerUseGuardMessageReceiver: NSObject, WKScriptMessageHandler {
    var events: [String] = []

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let payload = message.body as? [String: Any],
           let token = payload["token"] as? String,
           let reason = payload["reason"] as? String {
            events.append("\(token):\(reason)")
        }
    }
}
