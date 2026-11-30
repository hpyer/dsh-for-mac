import JavaScriptCore
import WebKit
import XCTest
@testable import DshForMac

final class WebKitAnchorPositioningTests: XCTestCase {
    private func makeContext(nativeSupport: Bool = false) throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(
            """
            globalThis.window = globalThis;
            globalThis.CSS = { supports: () => \(nativeSupport) };
            globalThis.document = {
              readyState: 'loading',
              addEventListener() {},
              querySelectorAll() { return []; },
              documentElement: { clientWidth: 1280, clientHeight: 900 },
              head: null,
              body: null
            };
            globalThis.getComputedStyle = (element) => ({
              getPropertyValue(name) {
                return element && element.vars && element.vars[name] || '';
              },
              justifySelf: 'start',
              alignSelf: 'start'
            });
            globalThis.HTMLElement = function HTMLElement() {};
            globalThis.CSSStyleDeclaration = function CSSStyleDeclaration() {};
            CSSStyleDeclaration.prototype.setProperty = function() {};
            CSSStyleDeclaration.prototype.getPropertyValue = function() { return ''; };
            CSSStyleDeclaration.prototype.removeProperty = function() { return ''; };
            CSSStyleDeclaration.prototype.getPropertyPriority = function() { return ''; };
            """
        )
        return context
    }

    func testInstallsAsASingleDocumentStartScript() {
        let controller = WKUserContentController()
        WebKitAnchorPositioning.configure(controller)
        XCTAssertEqual(controller.userScripts.count, 1)
        XCTAssertEqual(controller.userScripts.first?.injectionTime, .atDocumentStart)
        XCTAssertEqual(controller.userScripts.first?.isForMainFrameOnly, true)
        XCTAssertTrue(controller.userScripts.first?.source.contains("__dshForMacAnchorPositioning") == true)
    }

    func testBundlesTheCompatibilityScript() {
        let script = WebKitAnchorPositioning.script
        XCTAssertFalse(script.isEmpty)
        XCTAssertTrue(script.contains("anchor-name: --dsh-probe"))
        XCTAssertTrue(script.contains("__dshForMacAnchorPositioning"))
        XCTAssertTrue(script.contains("position-try-fallbacks"))
    }

    func testSkipsInstallationWhenAnchorPositioningIsNative() throws {
        let context = try makeContext(nativeSupport: true)
        context.evaluateScript(WebKitAnchorPositioning.script)
        XCTAssertNil(context.exception)
        XCTAssertTrue(
            context.evaluateScript("typeof window.__dshForMacAnchorPositioning")?.toString() == "undefined"
        )
    }

    func testInstallsWithoutANativeAnchorAPI() throws {
        let context = try makeContext()
        context.evaluateScript(WebKitAnchorPositioning.script)
        XCTAssertNil(context.exception)
        XCTAssertTrue(
            context.evaluateScript("typeof window.__dshForMacAnchorPositioning")?.toString() == "object"
        )
    }

    func testKeepsReactInlineAnchorPropertiesOutOfTheNativeStyleParser() throws {
        // WebKit drops anchor-name/position-anchor set through CSSStyleDeclaration
        // on macOS 13-15. React sets them that way, so the polyfill records them.
        let context = try makeContext()
        context.evaluateScript(WebKitAnchorPositioning.script)
        XCTAssertNil(context.exception)
        let result = context.evaluateScript(
            """
            (() => {
              const style = new CSSStyleDeclaration();
              style.positionAnchor = '--panel';
              style.anchorName = '--trigger';
              const anchorName = style.anchorName;
              style.setProperty('position-anchor', '--panel-2');
              style.removeProperty('anchor-name');
              return JSON.stringify({
                anchorName,
                positionAnchor: style.getPropertyValue('position-anchor'),
                removedAnchor: style.getPropertyValue('anchor-name'),
                priority: style.getPropertyPriority('position-anchor')
              });
            })();
            """
        )
        XCTAssertEqual(
            result?.toString(),
            #"{"anchorName":"--trigger","positionAnchor":"--panel-2","removedAnchor":"","priority":""}"#
        )
    }

    func testParsesDeclarationsAndPositionTryBlocks() throws {
        let context = try makeContext()
        context.evaluateScript(WebKitAnchorPositioning.script)
        XCTAssertNil(context.exception)
        let result = context.evaluateScript(
            """
            (() => {
              const api = window.__dshForMacAnchorPositioning;
              const declarations = api.parseDeclarations(
                'top: max(12px, calc(anchor(bottom) + 4px)); position-anchor: --menu !important; color: red'
              );
              const sheet = { rules: [], tryRules: new Map() };
              api.parseStylesheet(
                '.menu { position-anchor: var(--trigger); top: anchor(bottom); }'
                + '@position-try --above { bottom: calc(anchor(top) + 4px); }'
                + '@media (min-width: 1px) { .menu { right: 12px; } }',
                0,
                sheet
              );
              return JSON.stringify({
                declarations,
                rules: sheet.rules.length,
                selector: sheet.rules[0].selector,
                properties: sheet.rules[0].declarations.map(item => item.property),
                tryRules: Array.from(sheet.tryRules.keys())
              });
            })();
            """
        )
        XCTAssertTrue(
            result?.toString() == #"{"declarations":[{"property":"top","value":"max(12px, calc(anchor(bottom) + 4px))","important":false},{"property":"position-anchor","value":"--menu","important":true},{"property":"color","value":"red","important":false}],"rules":1,"selector":".menu","properties":["position-anchor","top"],"tryRules":["--above"]}"#
        )
    }

    func testResolvesCustomPropertyFallbacks() throws {
        let context = try makeContext()
        context.evaluateScript(WebKitAnchorPositioning.script)
        XCTAssertNil(context.exception)
        let result = context.evaluateScript(
            """
            (() => {
              const api = window.__dshForMacAnchorPositioning;
              const element = { vars: { '--space': 'max(4px, 8px)', '--empty': '' } };
              return JSON.stringify({
                nested: api.resolveVars('max(12px, var(--space))', element),
                fallback: api.resolveVars('var(--missing, var(--space))', element),
                empty: api.resolveVars('var(--empty, 3px)', element),
                missing: api.resolveVars('var(--missing)', element)
              });
            })();
            """
        )
        XCTAssertEqual(
            result?.toString(),
            #"{"nested":"max(12px, max(4px, 8px))","fallback":"max(4px, 8px)","empty":"3px","missing":""}"#
        )
    }

    func testAlignsWithinTheInsetModifiedContainingBlock() throws {
        let context = try makeContext()
        context.evaluateScript(WebKitAnchorPositioning.script)
        XCTAssertNil(context.exception)
        let result = context.evaluateScript(
            """
            (() => {
              const api = window.__dshForMacAnchorPositioning;
              return JSON.stringify({
                end: api.computeAxis(100, 12, 200, 1280, 'end', false),
                center: api.computeAxis(100, 12, 200, 1280, 'center', false),
                start: api.computeAxis(100, 12, 200, 1280, 'start', false),
                rightOnly: api.computeAxis('auto', 12, 200, 1280, 'start', false),
                leftOnly: api.computeAxis(100, 'auto', 200, 1280, 'end', false),
                safeEnd: api.computeAxis(100, 12, 1200, 1280, 'end', true),
                unsafeEnd: api.computeAxis(100, 12, 1200, 1280, 'end', false),
                alignment: api.parseAlignment('safe end'),
                defaultAlignment: api.parseAlignment('')
              });
            })();
            """
        )
        XCTAssertEqual(
            result?.toString(),
            #"{"end":1068,"center":584,"start":100,"rightOnly":1068,"leftOnly":100,"safeEnd":100,"unsafeEnd":68,"alignment":{"alignment":"end","safe":true},"defaultAlignment":{"alignment":"start","safe":false}}"#
        )
    }

    func testExpandsInsetAndPlaceSelfShorthands() throws {
        let context = try makeContext()
        context.evaluateScript(WebKitAnchorPositioning.script)
        XCTAssertNil(context.exception)
        let result = context.evaluateScript(
            """
            (() => {
              const api = window.__dshForMacAnchorPositioning;
              const toMap = (css) => Object.fromEntries(api.parseDeclarations(css).map(d => [d.property, d.value]));
              return JSON.stringify({
                three: toMap('inset: 0 8px 8px'),
                nested: toMap('inset: max(12px, var(--top, 12px)) 12px 12px'),
                four: toMap('inset: 4px 8px 12px 16px'),
                one: toMap('inset: 10px'),
                placeTwo: toMap('place-self: safe end start'),
                placeOne: toMap('place-self: start')
              });
            })();
            """
        )
        XCTAssertEqual(
            result?.toString(),
            #"{"three":{"top":"0","right":"8px","bottom":"8px","left":"8px"},"nested":{"top":"max(12px, var(--top, 12px))","right":"12px","bottom":"12px","left":"12px"},"four":{"top":"4px","right":"8px","bottom":"12px","left":"16px"},"one":{"top":"10px","right":"10px","bottom":"10px","left":"10px"},"placeTwo":{"align-self":"safe end","justify-self":"start"},"placeOne":{"align-self":"start","justify-self":"start"}}"#
        )
    }

    func testParsesPositionAreaAndFlipTactics() throws {
        let context = try makeContext()
        context.evaluateScript(WebKitAnchorPositioning.script)
        XCTAssertNil(context.exception)
        let result = context.evaluateScript(
            """
            (() => {
              const api = window.__dshForMacAnchorPositioning;
              const base = new Map(api.parseDeclarations(
                'position-area: inline-end span-block-end; inset: 0 8px 8px 4px; justify-self: start; align-self: end'
              ).map(d => [d.property, d]));
              const flippedInline = api.applyFlipTactics(base, ['flip-inline']);
              const flippedBlock = api.applyFlipTactics(base, ['flip-block']);
              return JSON.stringify({
                compact: api.parsePositionArea('inline-end span-block-end'),
                low: api.parsePositionArea('inline-end span-all'),
                below: api.parsePositionArea('block-end span-inline-end'),
                above: api.parsePositionArea('block-start span-inline-end'),
                held: api.parsePositionArea('span-all'),
                none: api.parsePositionArea('none'),
                flipInlineArea: api.parsePositionArea(flippedInline.get('position-area').value),
                flipInlineLeft: flippedInline.get('left').value,
                flipInlineRight: flippedInline.get('right').value,
                flipInlineJustify: flippedInline.get('justify-self').value,
                flipBlockArea: api.parsePositionArea(flippedBlock.get('position-area').value),
                flipBlockTop: flippedBlock.get('top').value,
                flipBlockBottom: flippedBlock.get('bottom').value,
                flipBlockAlign: flippedBlock.get('align-self').value
              });
            })();
            """
        )
        XCTAssertEqual(
            result?.toString(),
            #"{"compact":{"h":"end","v":"span-end"},"low":{"h":"end","v":"span-all"},"below":{"h":"span-end","v":"end"},"above":{"h":"span-end","v":"start"},"held":{"h":"span-all","v":"span-all"},"none":null,"flipInlineArea":{"h":"start","v":"span-end"},"flipInlineLeft":"8px","flipInlineRight":"4px","flipInlineJustify":"end","flipBlockArea":{"h":"end","v":"span-start"},"flipBlockTop":"8px","flipBlockBottom":"0","flipBlockAlign":"start"}"#
        )
    }

    @MainActor
    func testPositionsCompactHoverCardWithPositionAreaInWebKit() async throws {
        let configuration = WKWebViewConfiguration()
        let stubNative = """
        (() => {
          const originalSupports = CSS.supports.bind(CSS);
          CSS.supports = (first, second) => {
            if (typeof first === 'string' && /anchor-name/i.test(first)) return false;
            return second === undefined ? originalSupports(first) : originalSupports(first, second);
          };
        })();
        """
        configuration.userContentController.addUserScript(WKUserScript(
            source: stubNative + "\n" + WebKitAnchorPositioning.script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        ))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let html = """
        <!doctype html>
        <style>
          html, body { margin: 0; padding: 0; width: 100%; height: 100%; }
          .anchor { position: fixed; width: 200px; height: 32px; background: #333; }
          .card { z-index: 100; box-sizing: border-box; width: 244px; padding: 12px 16px; position: fixed; }
          .compact {
            position-area: inline-end span-block-end;
            position-try-fallbacks: flip-inline, --dsh-hover-card-low, --dsh-hover-card-low flip-inline, --dsh-hover-card-below, --dsh-hover-card-above, --dsh-hover-card-held;
            inset: 0 8px 8px;
          }
          @position-try --dsh-hover-card-low { position-area: inline-end span-all; align-self: end; }
          @position-try --dsh-hover-card-below { position-area: block-end span-inline-end; inset: 8px 8px 8px 0; }
          @position-try --dsh-hover-card-above { position-area: block-start span-inline-end; inset: 8px 8px 8px 0; }
          @position-try --dsh-hover-card-held { position-area: span-all; justify-self: end; align-self: end; }
        </style>
        <span id="anchor" class="anchor">Sidebar row</span>
        <div id="card" class="card compact">
          <div>Project Title</div>
          <div>~/workspace/project</div>
          <div>Created 1 hour ago</div>
        </div>
        """
        webView.loadHTMLString(html, baseURL: URL(string: "http://127.0.0.1:3080/"))
        for _ in 0..<500 {
            if !webView.isLoading { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(webView.isLoading)

        func measure(left: Double, top: Double, width: Double = 200) async throws -> [String: Double] {
            let result: Any = try await withCheckedThrowingContinuation { continuation in
                webView.callAsyncJavaScript(
                    """
                    const anchor = document.getElementById('anchor');
                    const card = document.getElementById('card');
                    anchor.style.left = left + 'px';
                    anchor.style.top = top + 'px';
                    anchor.style.width = width + 'px';
                    anchor.style.anchorName = '--dsh-hover-card-test';
                    card.style.positionAnchor = '--dsh-hover-card-test';
                    window.__dshForMacAnchorPositioning.refresh();
                    const a = anchor.getBoundingClientRect();
                    const c = card.getBoundingClientRect();
                    return {
                      aLeft: a.left, aTop: a.top, aRight: a.right, aBottom: a.bottom,
                      cLeft: c.left, cTop: c.top, cRight: c.right, cBottom: c.bottom,
                      cWidth: c.width, cHeight: c.height,
                      vw: document.documentElement.clientWidth,
                      vh: document.documentElement.clientHeight
                    };
                    """,
                    arguments: ["left": left, "top": top, "width": width],
                    in: nil,
                    in: .page
                ) { continuation.resume(with: $0) }
            }
            return try XCTUnwrap(result as? [String: Double])
        }

        // 1. Sidebar item near top-left: beside right edge at natural compact height.
        let topLeft = try await measure(left: 12, top: 80)
        XCTAssertLessThan(topLeft["cHeight"] ?? 999, 150)
        XCTAssertGreaterThan(topLeft["cHeight"] ?? 0, 40)
        XCTAssertEqual(topLeft["cLeft"] ?? 0, (topLeft["aRight"] ?? 0) + 8, accuracy: 1)
        XCTAssertEqual(topLeft["cTop"] ?? 0, topLeft["aTop"] ?? 0, accuracy: 1)

        // 2. Sidebar item near bottom edge: falls back to --dsh-hover-card-low.
        let bottomLeft = try await measure(left: 12, top: 550)
        XCTAssertLessThan(bottomLeft["cHeight"] ?? 999, 150)
        XCTAssertEqual(bottomLeft["cLeft"] ?? 0, (bottomLeft["aRight"] ?? 0) + 8, accuracy: 1)
        XCTAssertEqual(bottomLeft["cBottom"] ?? 0, (bottomLeft["vh"] ?? 0) - 8, accuracy: 1)

        // 3. Anchor near right edge: falls back to flip-inline (left of anchor).
        let topRight = try await measure(left: 580, top: 80)
        XCTAssertLessThan(topRight["cHeight"] ?? 999, 150)
        XCTAssertEqual(topRight["cRight"] ?? 0, (topRight["aLeft"] ?? 0) - 8, accuracy: 1)
        XCTAssertEqual(topRight["cTop"] ?? 0, topRight["aTop"] ?? 0, accuracy: 1)

        // 4. Narrow viewport where neither side fits: falls back to --dsh-hover-card-below,
        //    then --dsh-hover-card-above when also near the bottom.
        webView.frame.size = NSSize(width: 300, height: 600)
        try await Task.sleep(nanoseconds: 50_000_000)

        let narrowBelow = try await measure(left: 28, top: 80, width: 244)
        XCTAssertLessThan(narrowBelow["cHeight"] ?? 999, 150)
        XCTAssertEqual(narrowBelow["cLeft"] ?? 0, narrowBelow["aLeft"] ?? 0, accuracy: 1)
        XCTAssertEqual(narrowBelow["cTop"] ?? 0, (narrowBelow["aBottom"] ?? 0) + 8, accuracy: 1)

        let narrowAbove = try await measure(left: 28, top: 540, width: 244)
        XCTAssertLessThan(narrowAbove["cHeight"] ?? 999, 150)
        XCTAssertEqual(narrowAbove["cLeft"] ?? 0, narrowAbove["aLeft"] ?? 0, accuracy: 1)
        XCTAssertEqual(narrowAbove["cBottom"] ?? 0, (narrowAbove["aTop"] ?? 0) - 8, accuracy: 1)
    }
}
