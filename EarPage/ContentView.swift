import SwiftUI
import WebKit

struct ContentView: View {
    var body: some View {
        WebView()
            .ignoresSafeArea()
    }
}

private final class ShellWebView: WKWebView {
    var onSafeAreaChange: ((UIEdgeInsets) -> Void)?

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        onSafeAreaChange?(safeAreaInsets)
    }
}

private struct WebView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false

        let webView = ShellWebView(frame: .zero, configuration: configuration)
        #if DEBUG
        webView.isInspectable = true
        NSLog("EARPAGE WebView inspection enabled (Safari > Develop)")
        #endif
        webView.navigationDelegate = context.coordinator
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = false
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white

        let coordinator = context.coordinator
        let bridge = BridgeHost(webView: webView) { message in
            guard message.frameInfo.isMainFrame, let url = message.webView?.url else { return false }
            return coordinator.isAppLocal(url)
        }
        coordinator.bridge = bridge
        coordinator.controller = controller
        controller.add(bridge, name: BridgeHost.channel)

        let recorder = RecorderCapability(bridge: bridge)
        coordinator.recorder = recorder
        recorder.register()

        let assessment = AssessmentCapability(bridge: bridge) { [weak recorder] sessionId in
            recorder?.recording(for: sessionId)
        }
        coordinator.assessment = assessment
        assessment.register()

        webView.onSafeAreaChange = { [weak coordinator, weak webView] insets in
            guard let coordinator, let webView else { return }
            coordinator.safeAreaDidChange(insets, in: webView)
        }

        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        guard let shell = webView as? ShellWebView else { return }
        context.coordinator.loadIfNeeded(in: shell)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var bridge: BridgeHost?
        var recorder: RecorderCapability?
        var assessment: AssessmentCapability?
        var controller: WKUserContentController?

        private var wwwDirectory: URL?
        private var didLoad = false
        private var lastInsets: UIEdgeInsets = .zero

        func isAppLocal(_ url: URL) -> Bool {
            guard let root = wwwDirectory else { return false }
            return url.isFileURL && url.path.hasPrefix(root.path)
        }

        func loadIfNeeded(in webView: ShellWebView) {
            guard !didLoad else { return }
            didLoad = true

            let insets = resolvedInsets(for: webView)
            lastInsets = insets
            installHostInterface(with: insets)

            guard let index = Bundle.main.url(
                forResource: "index",
                withExtension: "html",
                subdirectory: "www"
            ) else {
                NSLog("EARPAGE web bundle not found (EarPageWeb/www)")
                webView.loadHTMLString(
                    "<h1 style='padding:40px'>Web bundle not deployed</h1>",
                    baseURL: nil
                )
                return
            }

            wwwDirectory = index.deletingLastPathComponent()
            NSLog("EARPAGE loading %@", index.absoluteString)
            webView.loadFileURL(index, allowingReadAccessTo: index.deletingLastPathComponent())
        }

        private func resolvedInsets(for webView: WKWebView) -> UIEdgeInsets {
            if let window = webView.window {
                return window.safeAreaInsets
            }
            return UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.keyWindow }
                .first?.safeAreaInsets ?? .zero
        }

        private func insetsJSON(_ insets: UIEdgeInsets) -> String {
            let values = [insets.top, insets.right, insets.bottom, insets.left]
                .map { String(format: "%.2f", $0) }
            return "{\"top\":\(values[0]),\"right\":\(values[1]),\"bottom\":\(values[2]),\"left\":\(values[3])}"
        }

        /// One host interface, injected before page scripts:
        /// env for boot values, postMessage for web -> native, _dispatch for the reverse.
        private func installHostInterface(with insets: UIEdgeInsets) {
            let selfTest = ProcessInfo.processInfo.arguments.contains("-earPageSelfTest")
            let script = """
            (function () {
              var queue = [];
              var handler = null;
              window.earPageBridge = {
                env: { "safeArea": \(insetsJSON(insets)) },
                postMessage: function (message) {
                  window.webkit.messageHandlers.earPageBridge.postMessage(String(message));
                },
                onMessage: function (fn) {
                  handler = fn;
                  while (queue.length) { fn(queue.shift()); }
                },
                _dispatch: function (message) {
                  if (handler) { handler(message); } else { queue.push(message); }
                }
              };
              window.__earPageSelfTestRequested = \(selfTest);
            })();
            """
            controller?.addUserScript(
                WKUserScript(
                    source: script,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
            NSLog("EARPAGE host interface installed env=%@", insetsJSON(insets))
        }

        func safeAreaDidChange(_ insets: UIEdgeInsets, in webView: WKWebView) {
            let json = insetsJSON(insets)
            guard didLoad else {
                lastInsets = insets
                return
            }
            guard json != insetsJSON(lastInsets) else { return }
            lastInsets = insets
            NSLog("EARPAGE safe-area event insets=%@", json)
            bridge?.emit("safe-area", data: ["insets": [
                "top": insets.top,
                "right": insets.right,
                "bottom": insets.bottom,
                "left": insets.left,
            ]])
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            if isAppLocal(url) {
                decisionHandler(.allow)
                return
            }
            NSLog("EARPAGE blocked navigation %@", url.absoluteString)
            decisionHandler(.cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            NSLog("EARPAGE didFinish %@", webView.url?.absoluteString ?? "nil")
            #if DEBUG
            runDebugHooks(webView)
            #endif
        }

        #if DEBUG
        private func runDebugHooks(_ webView: WKWebView) {
            let arguments = ProcessInfo.processInfo.arguments

            if arguments.contains("-earPageStartAtReview") {
                webView.evaluateJavaScript("window.location.hash = '#/review'", completionHandler: nil)
            }

            if arguments.contains("-earPageSelfTest") {
                webView.evaluateJavaScript(
                    "window.earPageSelfTest && window.earPageSelfTest();",
                    completionHandler: nil
                )
                DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
                    webView.evaluateJavaScript("JSON.stringify(window.__earPageSelfTestResult || null)") { value, _ in
                        NSLog("EARPAGE self-test result=%@", String(describing: value))
                    }
                }
            }

            if arguments.contains("-earPageSafeAreaTest") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    NSLog("EARPAGE safe-area event insets={\"top\":100,\"right\":0,\"bottom\":50,\"left\":0} (synthetic)")
                    self?.bridge?.emit("safe-area", data: ["insets": [
                        "top": 100, "right": 0, "bottom": 50, "left": 0,
                    ]])
                }
            }

            if arguments.contains("-earPageNavigationTest") {
                webView.evaluateJavaScript("location.href='https://example.com/'", completionHandler: nil)
            }
        }
        #endif

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            NSLog("EARPAGE didFail %@", error.localizedDescription)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            NSLog("EARPAGE didFailProvisional %@", error.localizedDescription)
        }
    }
}
