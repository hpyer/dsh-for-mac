import AppKit
import WebKit
import XCTest
@testable import DshForMac

@MainActor
final class DSHOpenWithApplicationGuardBridgeTests: XCTestCase {
    func testMacOSSupportVersionThreshold() {
        XCTAssertFalse(DSHOpenWithApplicationGuardBridge.isSupported(majorVersion: 11))
        XCTAssertTrue(DSHOpenWithApplicationGuardBridge.isSupported(majorVersion: 12))
        XCTAssertTrue(DSHOpenWithApplicationGuardBridge.isSupported(majorVersion: 13))
        XCTAssertTrue(DSHOpenWithApplicationGuardBridge.isSupported(majorVersion: 14))
    }

    func testPayloadValidationAndAlertContent() {
        XCTAssertTrue(
            DSHOpenWithApplicationGuardBridge.isValidPayload(["token": "tok"], expectedToken: "tok")
        )
        XCTAssertFalse(
            DSHOpenWithApplicationGuardBridge.isValidPayload(["token": "wrong"], expectedToken: "tok")
        )
        XCTAssertFalse(
            DSHOpenWithApplicationGuardBridge.isValidPayload([:], expectedToken: "tok")
        )

        let macOS11 = OperatingSystemVersion(majorVersion: 11, minorVersion: 7, patchVersion: 10)
        let content = DSHOpenWithApplicationGuardBridge.alertContent(osVersion: macOS11)
        XCTAssertTrue(content.title.contains("12"))
        XCTAssertTrue(content.message.contains("11.7"))
        XCTAssertTrue(content.message.contains("用其他应用打开"))
    }

    func testOnlyInterceptsFileMoreMenuAndLeavesDirectoryAndPrimaryButtonsUntouched() async throws {
        let configuration = WKWebViewConfiguration()
        let receiver = OpenWithApplicationMessageReceiver()
        configuration.userContentController.add(
            receiver, name: DSHOpenWithApplicationGuardBridge.handlerName
        )
        let script = DSHOpenWithApplicationGuardBridge.script(token: "test-open-with-token")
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
            <div data-open-target="file">
              <button id="file-primary" type="button" data-open-path-open=""><span>打开</span></button>
              <button id="file-more" type="button" aria-haspopup="menu" aria-expanded="false" aria-label="更多打开方式" data-open-path-more=""><span>v</span></button>
            </div>
            <div data-open-target="directory">
              <button id="dir-more" type="button" aria-haspopup="menu" aria-expanded="false" aria-label="更多打开方式"><span>v</span></button>
            </div>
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
            let filePrimaryClicks = 0;
            let fileMoreClicks = 0;
            let dirMoreClicks = 0;

            const filePrimary = document.getElementById('file-primary');
            const fileMore = document.getElementById('file-more');
            const dirMore = document.getElementById('dir-more');

            filePrimary.addEventListener('click', () => { filePrimaryClicks += 1; });
            fileMore.addEventListener('click', () => { fileMoreClicks += 1; });
            dirMore.addEventListener('click', () => { dirMoreClicks += 1; });

            filePrimary.firstElementChild.click();
            fileMore.firstElementChild.click();
            dirMore.firstElementChild.click();

            return { filePrimaryClicks, fileMoreClicks, dirMoreClicks };
            """, arguments: [:], in: nil, in: .page) { result in
                continuation.resume(with: result)
            }
        }

        let values = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(values["filePrimaryClicks"] as? Int, 1)
        XCTAssertEqual(values["fileMoreClicks"] as? Int, 0)
        XCTAssertEqual(values["dirMoreClicks"] as? Int, 1)
        XCTAssertEqual(receiver.tokens, ["test-open-with-token"])
    }
}

private final class OpenWithApplicationMessageReceiver: NSObject, WKScriptMessageHandler {
    var tokens: [String] = []

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let payload = message.body as? [String: Any], let token = payload["token"] as? String {
            tokens.append(token)
        }
    }
}
