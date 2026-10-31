import Foundation
import WebKit

struct BridgeFailure: Error {
    let code: String
    let message: String
}

/// iOS side of the bridge contract. Methods are registered by their
/// capability-qualified name; unknown methods answer METHOD_NOT_FOUND so a
/// caller never hangs.
final class BridgeHost: NSObject, WKScriptMessageHandler {
    static let channel = "earPageBridge"

    typealias Completion = (Any?, BridgeFailure?) -> Void

    private var handlers: [String: (Any?) throws -> Any?] = [:]
    private var asyncHandlers: [String: (Any?, @escaping Completion) -> Void] = [:]
    private weak var webView: WKWebView?
    private let isAllowedSender: (WKScriptMessage) -> Bool

    init(webView: WKWebView, isAllowedSender: @escaping (WKScriptMessage) -> Bool) {
        self.webView = webView
        self.isAllowedSender = isAllowedSender
    }

    func register(_ method: String, handler: @escaping (Any?) throws -> Any?) {
        handlers[method] = handler
    }

    func registerAsync(_ method: String, handler: @escaping (Any?, @escaping Completion) -> Void) {
        asyncHandlers[method] = handler
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard isAllowedSender(message) else {
            NSLog(
                "EARPAGE ignored bridge message (main=%@ url=%@)",
                message.frameInfo.isMainFrame ? "true" : "false",
                message.webView?.url?.absoluteString ?? "nil"
            )
            return
        }

        let raw: String
        if let text = message.body as? String {
            raw = text
        } else if let object = message.body as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: object),
                  let text = String(data: data, encoding: .utf8) {
            raw = text
        } else {
            return
        }

        handle(raw)
    }

    private func handle(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = request["id"] as? String,
              !id.isEmpty
        else {
            NSLog("EARPAGE ignored malformed bridge request")
            return
        }

        let method = request["method"] as? String ?? ""
        let params = request["params"]

        if let asyncHandler = asyncHandlers[method] {
            var settled = false
            asyncHandler(params) { [weak self] result, failure in
                guard !settled else { return }
                settled = true
                self?.respond(id: id, method: method, result: result, failure: failure)
            }
            return
        }

        guard let handler = handlers[method] else {
            respond(
                id: id,
                method: method,
                result: nil,
                failure: BridgeFailure(code: "METHOD_NOT_FOUND", message: "\(method) is not implemented")
            )
            return
        }

        do {
            respond(id: id, method: method, result: try handler(params), failure: nil)
        } catch let failure as BridgeFailure {
            respond(id: id, method: method, result: nil, failure: failure)
        } catch {
            NSLog("EARPAGE bridge handler %@ failed: %@", method, error.localizedDescription)
            respond(
                id: id,
                method: method,
                result: nil,
                failure: BridgeFailure(code: "INTERNAL", message: error.localizedDescription)
            )
        }
    }

    private func respond(id: String, method: String, result: Any?, failure: BridgeFailure?) {
        var response: [String: Any] = ["id": id]
        if let failure {
            response["ok"] = false
            response["error"] = ["code": failure.code, "message": failure.message]
        } else {
            response["ok"] = true
            response["result"] = result ?? NSNull()
        }
        send(response)
        NSLog(
            "EARPAGE bridge %@ id=%@ ok=%@",
            method,
            id,
            (response["ok"] as? Bool) == true ? "true" : "false"
        )
    }

    func emit(_ event: String, data: Any?) {
        send(["event": event, "data": data ?? NSNull()])
    }

    private func send(_ object: [String: Any]) {
        guard let webView,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let json = String(data: data, encoding: .utf8)
        else {
            return
        }

        let escaped = json
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        let script = "window.earPageBridge && window.earPageBridge._dispatch(\(escaped));"
        DispatchQueue.main.async {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
    }
}
