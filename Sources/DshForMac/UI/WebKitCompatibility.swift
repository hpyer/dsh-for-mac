import Foundation
import WebKit

enum WebKitCompatibility {
    /// Injects standard/legacy WebKit polyfills into both the main frame and
    /// same-origin iframes (used by DSH 0.3.0's script-realm iframe isolation).
    static func makeUserScript() -> WKUserScript {
        WKUserScript(
            source: script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }
    /// DSH 0.2.0-rc.2 puts the conversation's percentage-height root behind
    /// display:contents slot anchors. Size it as a flex item instead so WebKit
    /// does not depend on percentage-height resolution through those anchors.
    /// Stable slot/phase attributes keep this independent of CSS module hashes.
    ///
    /// DSH is a viewport-sized app shell: every view scrolls inside its own
    /// containers and the document itself never scrolls. Plugins can still
    /// append inline nodes to <body> - a zero-sized sprite or filter holder SVG
    /// is the common pattern - and WebKit gives such a node a line box anyway,
    /// so the document ends up taller than the viewport. Once anything scrolls
    /// the document, the whole shell shifts and the sidebar stops above the
    /// window edge, leaving a strip of page background underneath; a scrollbar
    /// gutter and canvas painting make it far more visible than in Chromium.
    /// Clamp the document rather than patching individual plugins, so every
    /// plugin with the same pattern stays covered. overflow: clip (Safari 16+)
    /// also ignores programmatic scrolling; older WebKit keeps hidden, which
    /// already blocks viewport scrolling.
    static let conversationLayoutScript = """
    (() => {
      if (document.getElementById('dsh-for-mac-conversation-layout')) return;
      const style = document.createElement('style');
      style.id = 'dsh-for-mac-conversation-layout';
      style.textContent = `
        /* The shell owns the viewport; plugins must not scroll the document. */
        html,
        body {
          overflow: hidden;
          overflow: clip;
        }
        [data-slot="main.conversation"] > [data-phase] {
          flex: 1 1 0;
          min-height: 0;
          height: auto;
        }
      `;
      (document.head || document.documentElement).appendChild(style);
    })();
    """

    /// DSH 0.1.6-alpha.2 focuses a row when the model menu opens. WebKit does
    /// not focus a button on mouse-down, so its blur has a null relatedTarget;
    /// DSH closes the menu before mouse-up can deliver the row's click.
    /// Preventing the focus change keeps the row mounted without altering its click.
    static let modelSelectionMouseScript = """
    (() => {
      const menuLabels = new Set(['模型与推理等级', 'Model and reasoning effort']);
      document.addEventListener('mousedown', (event) => {
        if (!(event.target instanceof Element)) return;
        const button = event.target.closest('button');
        const menu = button?.closest('[role="menu"]');
        if (menu && menuLabels.has(menu.getAttribute('aria-label'))) {
          event.preventDefault();
        }
      }, true);
    })();
    """

    /// DSH 0.1.6's xterm DOM renderer names only ordinary monospace fonts.
    /// Explicit local fallback is necessary for private-use Nerd Font symbols.
    /// Restrict the face to symbols so ASCII keeps xterm's original cell metrics.
    static let terminalFontScript = """
    (() => {
      if (document.getElementById('dsh-for-mac-terminal-font')) return;
      const style = document.createElement('style');
      style.id = 'dsh-for-mac-terminal-font';
      style.textContent = `
        @font-face {
          font-family: "DshForMac Terminal Symbols";
          src: local("MesloLGS NF Regular"), local("MesloLGS NF"),
               local("MesloLGS Nerd Font Mono"), local("MesloLGM Nerd Font Mono"),
               local("JetBrainsMono Nerd Font Mono"), local("FiraCode Nerd Font Mono"),
               local("Hack Nerd Font Mono"), local("Symbols Nerd Font Mono");
          unicode-range: U+E000-F8FF, U+F0000-FFFFD, U+100000-10FFFD;
        }
        .xterm .xterm-rows {
          font-family: "DshForMac Terminal Symbols", ui-monospace, SFMono-Regular,
                       Menlo, Consolas, monospace !important;
        }
      `;
      (document.head || document.documentElement).appendChild(style);
    })();
    """

    /// Disables macOS WebKit spellcheck underlines in DSH input controls
    /// (textareas, text inputs, and contenteditable editors), which frequently
    /// flag code, paths, and mixed Chinese/English technical terms.
    static let disableSpellcheckScript = """
    (() => {
      if (window.__dshForMacSpellcheckDisabledInstalled) return;
      window.__dshForMacSpellcheckDisabledInstalled = true;

      const editableSelector = 'textarea, input, [contenteditable], [spellcheck="true"]';

      const disableOn = (element) => {
        if (!(element instanceof HTMLElement)) return;
        if (element.spellcheck !== false) element.spellcheck = false;
        if (element.getAttribute('spellcheck') !== 'false') {
          element.setAttribute('spellcheck', 'false');
        }
      };

      const disableSubtree = (root) => {
        if (root instanceof HTMLElement) {
          if (root === document.documentElement || root === document.body || root.matches(editableSelector)) {
            disableOn(root);
          }
        }
        if (typeof root?.querySelectorAll !== 'function') return;
        for (const element of root.querySelectorAll(editableSelector)) {
          disableOn(element);
        }
      };

      const start = () => {
        if (document.documentElement) disableOn(document.documentElement);
        if (document.body) disableOn(document.body);
        disableSubtree(document);

        document.addEventListener('focusin', (event) => {
          if (event.target instanceof HTMLElement) disableOn(event.target);
        }, true);

        if (!document.documentElement) return;
        const observer = new MutationObserver((mutations) => {
          for (const mutation of mutations) {
            if (mutation.type === 'attributes') {
              if (mutation.target instanceof HTMLElement) disableOn(mutation.target);
            } else {
              for (const node of mutation.addedNodes) {
                if (node instanceof HTMLElement) disableSubtree(node);
              }
            }
          }
        });
        observer.observe(document.documentElement, {
          childList: true,
          subtree: true,
          attributes: true,
          attributeFilter: ['spellcheck', 'contenteditable']
        });
      };

      if (document.documentElement) {
        start();
      } else {
        document.addEventListener('DOMContentLoaded', start, { once: true });
      }
    })();
    """

    /// Supplies Web APIs used by recent DSH web releases but absent from the
    /// WebKit shipped with older supported macOS versions (for example, macOS 13).
    static let script = """
    (() => {
      const installLegacyCompatibility = \(WebKitLegacyAPIs.installer);
      const needsLegacyCompatibility =
        typeof Object.hasOwn !== 'function'
        || typeof Array.prototype.at !== 'function'
        || typeof Array.prototype.findLast !== 'function'
        || typeof Array.prototype.findLastIndex !== 'function'
        || typeof Array.prototype.toSorted !== 'function'
        || typeof Array.prototype.toReversed !== 'function'
        || typeof String.prototype.isWellFormed !== 'function'
        || typeof String.prototype.toWellFormed !== 'function'
        || typeof Symbol.dispose === 'undefined'
        || typeof globalThis.structuredClone !== 'function'
        || typeof ArrayBuffer.prototype.transferToFixedLength !== 'function'
        || typeof Uint8Array.prototype.toBase64 !== 'function'
        || (typeof Response === 'function' && typeof Response.prototype.bytes !== 'function')
        || (typeof ReadableStream === 'function' && typeof ReadableStream.prototype[Symbol.asyncIterator] !== 'function')
        || (typeof AbortSignal === 'function' && typeof AbortSignal.prototype.throwIfAborted !== 'function')
        || (typeof crypto === 'object' && crypto !== null && typeof crypto.randomUUID !== 'function');
      const needsIteratorCompatibility = typeof globalThis.Iterator === 'undefined';
      const needsStandardCompatibility =
        typeof Promise.withResolvers !== 'function'
        || typeof Promise.try !== 'function'
        || typeof globalThis.URL?.parse !== 'function'
        || typeof globalThis.URL?.canParse !== 'function'
        || typeof RegExp.escape !== 'function'
        || typeof Math.sumPrecise !== 'function'
        || typeof Map.prototype.getOrInsertComputed !== 'function'
        || typeof Map.prototype.getOrInsert !== 'function'
        || typeof Set.prototype.intersection !== 'function'
        || typeof Uint8Array.fromBase64 !== 'function';

      // The same installer runs in the page and in DSH's bundled PDF.js worker.
      // Keep it self-contained so its source can be prepended to the worker Blob.
      const installStandardCompatibility = (scope) => {
        if (typeof scope.Promise.withResolvers !== 'function') {
          scope.Promise.withResolvers = function() {
            let resolve, reject;
            const promise = new this((onResolve, onReject) => {
              resolve = onResolve;
              reject = onReject;
            });
            return { promise, resolve, reject };
          };
        }

        if (typeof scope.Promise.try !== 'function') {
          scope.Promise.try = function(callback, ...args) {
            return new this((resolve, reject) => {
              try {
                resolve(callback(...args));
              } catch (error) {
                reject(error);
              }
            });
          };
        }

        if (typeof scope.Math.sumPrecise !== 'function') {
          scope.Math.sumPrecise = (values) => {
            let sum = 0;
            let correction = 0;
            let sawValue = false;
            let onlyNegativeZero = true;
            for (const value of values) {
              if (typeof value !== 'number') throw new TypeError('Expected numbers.');
              sawValue = true;
              if (!Object.is(value, -0)) onlyNegativeZero = false;
              const next = sum + value;
              if (!Number.isFinite(next)) {
                sum = next;
                correction = 0;
              } else {
                correction += Math.abs(sum) >= Math.abs(value)
                  ? (sum - next) + value : (value - next) + sum;
                sum = next;
              }
            }
            if (!sawValue || onlyNegativeZero) return -0;
            return sum + correction;
          };
        }

        if (typeof scope.URL === 'function' && typeof scope.URL.parse !== 'function') {
          scope.URL.parse = function(input, base) {
            try {
              return base === undefined ? new this(input) : new this(input, base);
            } catch (_) {
              return null;
            }
          };
        }

        if (typeof scope.URL === 'function' && typeof scope.URL.canParse !== 'function') {
          scope.URL.canParse = function(input, base) {
            const Constructor = typeof this === 'function' ? this : scope.URL;
            try {
              if (base === undefined) {
                new Constructor(input);
              } else {
                new Constructor(input, base);
              }
              return true;
            } catch (_) {
              return false;
            }
          };
        }

        if (typeof scope.Map.prototype.getOrInsert !== 'function') {
          scope.Map.prototype.getOrInsert = function(key, defaultValue) {
            if (this.has(key)) return this.get(key);
            this.set(key, defaultValue);
            return defaultValue;
          };
        }

        if (typeof scope.Map.prototype.getOrInsertComputed !== 'function') {
          scope.Map.prototype.getOrInsertComputed = function(key, callback) {
            if (this.has(key)) return this.get(key);
            const value = callback(key);
            this.set(key, value);
            return value;
          };
        }

        if (typeof scope.Set.prototype.intersection !== 'function') {
          scope.Set.prototype.intersection = function(other) {
            const result = new scope.Set();
            for (const value of this) {
              if (other.has(value)) result.add(value);
            }
            return result;
          };
        }

        if (typeof scope.RegExp.escape !== 'function') {
          scope.RegExp.escape = (value) => {
            const slash = String.fromCharCode(92);
            return Array.from(String(value), (character, index) => {
              const code = character.charCodeAt(0);
              const hex = code.toString(16).padStart(2, '0');
              if (index === 0 && ((code >= 48 && code <= 57)
                  || (code >= 65 && code <= 90) || (code >= 97 && code <= 122))) {
                return slash + 'x' + hex;
              }
              if (character === slash || '^$.*+?()[]{}|/'.includes(character)) {
                return slash + character;
              }
              if (',-=<>#&!%:;@~'.includes(character) || code === 34
                  || code === 39 || code === 96 || code === 32) {
                return slash + 'x' + hex;
              }
              if (code === 10) return slash + 'n';
              if (code === 13) return slash + 'r';
              if (code === 9) return slash + 't';
              if (code === 11) return slash + 'v';
              if (code === 12) return slash + 'f';
              if (character.trim() === '') {
                return slash + 'u' + code.toString(16).padStart(4, '0');
              }
              return character;
            }).join('');
          };
        }

        if (typeof scope.Uint8Array.fromBase64 !== 'function' && typeof scope.atob === 'function') {
          scope.Uint8Array.fromBase64 = (value) => {
            const decoded = scope.atob(value);
            return scope.Uint8Array.from(decoded, (character) => character.charCodeAt(0));
          };
        }
      };

      const installIteratorCompatibility = (scope) => {
        if (typeof scope.Iterator !== 'undefined') return;

        const arrayIterator = [][Symbol.iterator]();
        const iteratorPrototype = Object.getPrototypeOf(Object.getPrototypeOf(arrayIterator));
        if (!iteratorPrototype) return;

        function Iterator() {
          throw new TypeError('Iterator is not constructible.');
        }
        Iterator.prototype = iteratorPrototype;
        Object.defineProperty(scope, 'Iterator', {
          value: Iterator,
          writable: true,
          configurable: true
        });
      };

      installStandardCompatibility(globalThis);
      installLegacyCompatibility(globalThis);
      installIteratorCompatibility(globalThis);

      // DSH's document preview creates its bundled PDF.js worker from a
      // JavaScript Blob. User scripts do not run in workers, so prepend the
      // missing APIs only to that recognisable worker payload.
      if ((needsIteratorCompatibility || needsStandardCompatibility || needsLegacyCompatibility) && typeof Blob === 'function') {
        const NativeBlob = Blob;
        const workerCompatibilityScript =
          `(${installStandardCompatibility.toString()})(globalThis);\n`
          + `(${installLegacyCompatibility.toString()})(globalThis);\n`
          + `(${installIteratorCompatibility.toString()})(globalThis);\n`;
        // Keep the native prototype: File, slice(), Response.blob() and
        // Response.formData() return native Blobs. A subclass replacement makes
        // those fail DSH's `instanceof Blob` binary attachment validation.
        globalThis.Blob = new Proxy(NativeBlob, {
          construct(target, args, newTarget) {
            const [parts, options] = args;
            const isDSHPDFWorker = options?.type === 'text/javascript'
              && Array.isArray(parts)
              && parts.some((part) => typeof part === 'string'
                && part.includes('globalThis.pdfjsWorker')
                && part.includes('Iterator.prototype.join'));
            return Reflect.construct(target,
              isDSHPDFWorker ? [[workerCompatibilityScript, ...parts], options] : args,
              newTarget);
          }
        });
      }

      if (typeof AbortSignal === 'undefined' || typeof AbortController === 'undefined') return;

      const abortWithSourceReason = (controller, source) => {
        try {
          controller.abort(source && 'reason' in source ? source.reason : undefined);
        } catch (_) {
          controller.abort();
        }
      };

      if (typeof AbortSignal.timeout !== 'function') {
        AbortSignal.timeout = (milliseconds) => {
          const controller = new AbortController();
          const duration = Number(milliseconds);
          const delay = Number.isFinite(duration) ? Math.max(0, duration) : 0;
          window.setTimeout(() => {
            let reason;
            try {
              reason = new DOMException('The operation timed out.', 'TimeoutError');
            } catch (_) {
              reason = new Error('The operation timed out.');
              reason.name = 'TimeoutError';
            }
            try {
              controller.abort(reason);
            } catch (_) {
              controller.abort();
            }
          }, delay);
          return controller.signal;
        };
      }

      if (typeof AbortSignal.any !== 'function') {
        AbortSignal.any = (signals) => {
          const sources = Array.from(signals);
          if (sources.some((source) => !source || typeof source.addEventListener !== 'function')) {
            throw new TypeError('AbortSignal.any expects AbortSignal instances.');
          }

          const controller = new AbortController();
          const listeners = [];
          let didAbort = false;
          const abortFrom = (source) => {
            if (didAbort) return;
            didAbort = true;
            listeners.forEach(({ signal, listener }) => signal.removeEventListener('abort', listener));
            abortWithSourceReason(controller, source);
          };

          for (const source of sources) {
            if (source.aborted) {
              abortFrom(source);
              return controller.signal;
            }
          }

          for (const source of sources) {
            const listener = () => abortFrom(source);
            listeners.push({ signal: source, listener });
            source.addEventListener('abort', listener, { once: true });
          }
          return controller.signal;
        };
      }
    })();
    """
}
