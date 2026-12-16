import JavaScriptCore
import WebKit
import XCTest
@testable import DshForMac

final class WebKitCompatibilityTests: XCTestCase {
    func testKeepsModelMenuButtonsMountedDuringMousePress() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(
            """
            globalThis.Element = class Element {
              constructor(tag, parent = null, label = null) {
                this.tag = tag;
                this.parent = parent;
                this.label = label;
              }
              closest(selector) {
                for (let node = this; node; node = node.parent) {
                  if (selector === 'button' && node.tag === 'button') return node;
                  if (selector === '[role="menu"]' && node.tag === 'menu') return node;
                }
                return null;
              }
              getAttribute(name) { return name === 'aria-label' ? this.label : null; }
            };
            globalThis.document = {
              addEventListener(name, listener, capture) {
                this.name = name;
                this.listener = listener;
                this.capture = capture;
              }
            };
            """
        )
        context.evaluateScript(WebKitCompatibility.modelSelectionMouseScript)

        XCTAssertTrue(context.exception == nil)
        let result = context.evaluateScript(
            """
            function press(label, tag = 'button') {
              const menu = new Element('menu', null, label);
              const button = new Element(tag, menu);
              const target = new Element('span', button);
              const event = { target, prevented: false, preventDefault() { this.prevented = true; } };
              document.listener(event);
              return event.prevented;
            }
            JSON.stringify({
              event: document.name,
              capture: document.capture,
              chineseModel: press('模型与推理等级'),
              englishModel: press('Model and reasoning effort'),
              otherMenu: press('Other menu'),
              nonButton: press('模型与推理等级', 'div')
            });
            """
        )
        XCTAssertTrue(
            result?.toString()
                == #"{"event":"mousedown","capture":true,"chineseModel":true,"englishModel":true,"otherMenu":false,"nonButton":false}"#
        )
    }

    func testInstallsIteratorOnTheSharedIteratorPrototype() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("globalThis.Iterator = undefined")
        context.evaluateScript(WebKitCompatibility.script)

        XCTAssertTrue(context.exception == nil)
        let result = context.evaluateScript(
            """
            Iterator.prototype.join = function(separator) { return [...this].join(separator); };
            [1, 2, 3].values().join('-');
            """
        )
        XCTAssertTrue(result?.toString() == "1-2-3")
    }

    func testPreservesAnExistingIteratorImplementation() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(
            """
            globalThis.Iterator = function NativeIterator() {};
            globalThis.originalIterator = globalThis.Iterator;
            """
        )
        context.evaluateScript(WebKitCompatibility.script)

        XCTAssertTrue(context.exception == nil)
        XCTAssertTrue(context.evaluateScript("Iterator === originalIterator")?.toBool() == true)
    }

    func testSuppliesStandardAPIsUsedBySessionsAndPDFPreview() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(
            """
            Promise.withResolvers = undefined;
            Promise.try = undefined;
            globalThis.URL = class URL {
              constructor(input, base) {
                if (input === 'bad') throw new TypeError('invalid URL');
                this.href = base ? base + input : input;
              }
            };
            RegExp.escape = undefined;
            Math.sumPrecise = undefined;
            Map.prototype.getOrInsert = undefined;
            Map.prototype.getOrInsertComputed = undefined;
            Set.prototype.intersection = undefined;
            Uint8Array.fromBase64 = undefined;
            globalThis.atob = (value) => value === 'AQID' ? String.fromCharCode(1, 2, 3) : '';
            """
        )
        context.evaluateScript(WebKitCompatibility.script)

        XCTAssertTrue(context.exception == nil)
        let result = context.evaluateScript(
            """
            (() => {
              const deferred = Promise.withResolvers();
              const map = new Map([['present', 0]]);
              let computed = 0;
              const existing = map.getOrInsertComputed('present', () => ++computed);
              const inserted = map.getOrInsertComputed('missing', (key) => key.length);
              const bytes = Uint8Array.fromBase64('AQID');
              return JSON.stringify({
                deferred: deferred.promise instanceof Promise
                  && typeof deferred.resolve === 'function'
                  && typeof deferred.reject === 'function',
                promiseTry: Promise.try((a, b) => a + b, 2, 3) instanceof Promise,
                preciseSum: Math.sumPrecise([1e16, 1, -1e16]),
                emptySum: Object.is(Math.sumPrecise([]), -0),
                url: URL.parse('child', 'base/').href,
                invalidURL: URL.parse('bad') === null,
                canParseValid: URL.canParse('child', 'base/') === true,
                canParseInvalid: URL.canParse('bad') === false,
                canParseDetached: (() => {
                  const fn = URL.canParse;
                  return fn('child', 'base/') === true && fn('bad') === false;
                })(),
                existing, inserted, computed,
                defaultValue: map.getOrInsert('present', 9),
                intersection: Array.from(new Set([1, 2, 3]).intersection(new Set([2, 3, 4]))),
                escaped: new RegExp(RegExp.escape('a-b.c[1]')).test('a-b.c[1]'),
                notOvermatched: !new RegExp(RegExp.escape('a-b.c[1]')).test('axbxc1'),
                bytes: Array.from(bytes)
              });
            })();
            """
        )
        XCTAssertTrue(
            result?.toString()
                == #"{"deferred":true,"promiseTry":true,"preciseSum":1,"emptySum":true,"url":"base/child","invalidURL":true,"canParseValid":true,"canParseInvalid":true,"canParseDetached":true,"existing":0,"inserted":7,"computed":0,"defaultValue":0,"intersection":[2,3],"escaped":true,"notOvermatched":true,"bytes":[1,2,3]}"#
        )
    }

    func testPrependsCompatibilityOnlyToTheDSHPDFWorker() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(
            """
            globalThis.Iterator = undefined;
            globalThis.Blob = class NativeBlob {
              constructor(parts, options) {
                this.parts = parts;
                this.options = options;
              }
            };
            """
        )
        context.evaluateScript(WebKitCompatibility.script)

        XCTAssertTrue(context.exception == nil)
        let result = context.evaluateScript(
            """
            globalThis.pdf = new Blob(
              ['Iterator.prototype.join; globalThis.pdfjsWorker = {};'],
              { type: 'text/javascript' }
            );
            const ordinary = new Blob(['ordinary worker'], { type: 'text/javascript' });
            JSON.stringify({
              pdfParts: pdf.parts.length,
              pdfHasShim: pdf.parts[0].includes("Object.defineProperty(scope, 'Iterator'"),
              pdfHasPromiseShim: pdf.parts[0].includes('scope.Promise.withResolvers'),
              ordinaryParts: ordinary.parts.length,
              ordinarySource: ordinary.parts[0]
            });
            """
        )
        XCTAssertTrue(
            result?.toString()
                == #"{"pdfParts":2,"pdfHasShim":true,"pdfHasPromiseShim":true,"ordinaryParts":1,"ordinarySource":"ordinary worker"}"#
        )

        let workerSource = try XCTUnwrap(context.evaluateScript("pdf.parts[0]")?.toString())
        let worker = try XCTUnwrap(JSContext())
        worker.evaluateScript(
            """
            globalThis.Iterator = undefined;
            Promise.withResolvers = undefined;
            Promise.try = undefined;
            RegExp.escape = undefined;
            Math.sumPrecise = undefined;
            Map.prototype.getOrInsert = undefined;
            Map.prototype.getOrInsertComputed = undefined;
            Set.prototype.intersection = undefined;
            Uint8Array.fromBase64 = undefined;
            globalThis.URL = class URL { constructor(value) { this.href = value; } };
            globalThis.atob = () => String.fromCharCode(1);
            """
        )
        worker.evaluateScript(workerSource)
        XCTAssertTrue(worker.exception == nil)
        XCTAssertTrue(
            worker.evaluateScript(
                """
                typeof Iterator === 'function'
                  && typeof Promise.withResolvers === 'function'
                  && typeof Promise.try === 'function'
                  && typeof URL.parse === 'function'
                  && typeof URL.canParse === 'function'
                  && typeof Map.prototype.getOrInsertComputed === 'function'
                  && typeof Set.prototype.intersection === 'function'
                  && typeof Uint8Array.fromBase64 === 'function'
                """
            )?.toBool() == true
        )
    }

    func testSuppliesDeferredPromisesUsedBySessions() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("Promise.withResolvers = undefined")
        context.evaluateScript(WebKitCompatibility.script)
        XCTAssertNil(context.exception)

        context.evaluateScript(
            """
            globalThis.resolved = null;
            globalThis.rejected = null;
            const success = Promise.withResolvers();
            const failure = Promise.withResolvers();
            success.promise.then(value => { resolved = value; });
            failure.promise.catch(reason => { rejected = reason; });
            success.resolve(42);
            failure.reject('cancelled');
            class SessionPromise extends Promise {};
            globalThis.subclass = SessionPromise.withResolvers().promise instanceof SessionPromise;
            """
        )
        XCTAssertNil(context.exception)
        XCTAssertEqual(
            context.evaluateScript("JSON.stringify({ resolved, rejected, subclass })")?.toString(),
            #"{"resolved":42,"rejected":"cancelled","subclass":true}"#
        )
    }

    func testPreservesAnExistingDeferredPromiseImplementation() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(
            """
            Promise.withResolvers = function nativeWithResolvers() {};
            globalThis.originalWithResolvers = Promise.withResolvers;
            """
        )
        context.evaluateScript(WebKitCompatibility.script)
        XCTAssertNil(context.exception)
        XCTAssertTrue(context.evaluateScript("Promise.withResolvers === originalWithResolvers")?.toBool() == true)
    }

    @MainActor
    func testSuppliesURLCanParseInWebKitAndPreservesNativeImplementation() async throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(
            """
            globalThis.URL = class URL {};
            URL.canParse = function nativeCanParse() { return true; };
            globalThis.originalCanParse = URL.canParse;
            """
        )
        context.evaluateScript(WebKitCompatibility.script)
        XCTAssertNil(context.exception)
        XCTAssertTrue(context.evaluateScript("URL.canParse === originalCanParse")?.toBool() == true)

        let configuration = WKWebViewConfiguration()
        let setup = """
        Object.defineProperty(URL, 'canParse', { value: undefined, configurable: true, writable: true });
        """
        configuration.userContentController.addUserScript(WKUserScript(
            source: setup + "\n" + WebKitCompatibility.script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        ))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        webView.loadHTMLString("<!doctype html><title>URL.canParse test</title>", baseURL: URL(string: "http://127.0.0.1:3080/"))
        for _ in 0..<500 {
            if !webView.isLoading { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(webView.isLoading)

        let result: Any = try await withCheckedThrowingContinuation { continuation in
            webView.callAsyncJavaScript(
                """
                const fn = URL.canParse;
                return {
                  https: URL.canParse('https://motrix.app/zh/manual/plugin-development/'),
                  relPath: URL.canParse('src/foo.ts'),
                  readme: URL.canParse('README.md'),
                  withBase: URL.canParse('/docs', 'https://example.com'),
                  badBase: URL.canParse('/docs', 'not-a-base'),
                  detached: fn('https://example.com') === true && fn('README.md') === false
                };
                """,
                arguments: [:],
                in: nil,
                in: .page
            ) { continuation.resume(with: $0) }
        }
        let values = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(values["https"] as? Bool, true)
        XCTAssertEqual(values["relPath"] as? Bool, false)
        XCTAssertEqual(values["readme"] as? Bool, false)
        XCTAssertEqual(values["withBase"] as? Bool, true)
        XCTAssertEqual(values["badBase"] as? Bool, false)
        XCTAssertEqual(values["detached"] as? Bool, true)
    }

    @MainActor
    func testCompatibilityUserScriptAppliesToSameOriginIframes() async throws {
        let userScript = WebKitCompatibility.makeUserScript()
        XCTAssertFalse(userScript.isForMainFrameOnly)

        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addUserScript(userScript)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        webView.loadHTMLString(
            "<!doctype html><iframe id=\"realm\" srcdoc=\"<!doctype html><title>iframe</title>\"></iframe>",
            baseURL: URL(string: "http://127.0.0.1:3080/")
        )
        for _ in 0..<500 {
            if !webView.isLoading { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(webView.isLoading)

        let result: Any = try await withCheckedThrowingContinuation { continuation in
            webView.callAsyncJavaScript(
                """
                const iframe = document.getElementById('realm');
                const win = iframe.contentWindow;
                return {
                  promiseWithResolvers: typeof win.Promise.withResolvers === 'function',
                  urlCanParse: typeof win.URL.canParse === 'function',
                  abortSignalAny: typeof win.AbortSignal.any === 'function',
                  toWellFormed: typeof win.String.prototype.toWellFormed === 'function'
                };
                """,
                arguments: [:],
                in: nil,
                in: .page
            ) { continuation.resume(with: $0) }
        }
        let values = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(values["promiseWithResolvers"] as? Bool, true)
        XCTAssertEqual(values["urlCanParse"] as? Bool, true)
        XCTAssertEqual(values["abortSignalAny"] as? Bool, true)
        XCTAssertEqual(values["toWellFormed"] as? Bool, true)
    }

    @MainActor
    func testDisableSpellcheckScriptCoversStaticDynamicAndReenabledInputs() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addUserScript(WKUserScript(
            source: WebKitCompatibility.disableSpellcheckScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        ))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        webView.loadHTMLString(
            """
            <!doctype html>
            <textarea id="composer" spellcheck="true"></textarea>
            <input id="search" type="text">
            <div id="editor" contenteditable="true" spellcheck="true"></div>
            <div id="mount"></div>
            """,
            baseURL: URL(string: "http://127.0.0.1:3080/")
        )
        for _ in 0..<500 {
            if !webView.isLoading { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(webView.isLoading)

        let result: Any = try await withCheckedThrowingContinuation { continuation in
            webView.callAsyncJavaScript(
                """
                const composer = document.getElementById('composer');
                const search = document.getElementById('search');
                const editor = document.getElementById('editor');

                // Dynamically added input and an attribute flipped back to true
                const dynamicArea = document.createElement('textarea');
                dynamicArea.setAttribute('spellcheck', 'true');
                document.getElementById('mount').appendChild(dynamicArea);
                composer.setAttribute('spellcheck', 'true');

                await new Promise((resolve) => setTimeout(resolve, 30));

                return {
                  htmlAttr: document.documentElement.getAttribute('spellcheck'),
                  bodyAttr: document.body.getAttribute('spellcheck'),
                  composer: composer.spellcheck === false && composer.getAttribute('spellcheck') === 'false',
                  search: search.spellcheck === false && search.getAttribute('spellcheck') === 'false',
                  editor: editor.spellcheck === false && editor.getAttribute('spellcheck') === 'false',
                  dynamicArea: dynamicArea.spellcheck === false && dynamicArea.getAttribute('spellcheck') === 'false'
                };
                """,
                arguments: [:],
                in: nil,
                in: .page
            ) { continuation.resume(with: $0) }
        }
        let values = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(values["htmlAttr"] as? String, "false")
        XCTAssertEqual(values["bodyAttr"] as? String, "false")
        XCTAssertEqual(values["composer"] as? Bool, true)
        XCTAssertEqual(values["search"] as? Bool, true)
        XCTAssertEqual(values["editor"] as? Bool, true)
        XCTAssertEqual(values["dynamicArea"] as? Bool, true)
    }
}
