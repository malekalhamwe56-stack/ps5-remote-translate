// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Gets the PSN Account ID the way chiaki-ng's desktop app does (gui/include/psnaccountid.h):
// the user signs in on Sony's own page and the one-time code is traded for the account number.
// Unofficial: these are the Remote Play client's identifiers and Sony does not endorse this.
// Nothing is kept: no password, no token, no cookies. Only the Account ID leaves this file.
import SwiftUI
import WebKit

enum PSNAuth {
    private static let clientID = "ba495a24-818c-472b-b12d-ff231c1b5745"
    private static let clientSecret = "mvaiZkRsAsI1IBkY"
    private static let authorizeURL = "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/authorize"
    private static let tokenURL = "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/token"
    static let redirect = "https://remoteplay.dl.playstation.net/remoteplay/redirect"
    private static let scope = "psn:clientapp referenceDataService:countryConfig.read "
        + "pushNotification:webSocket.desktop.connect sessionManager:remotePlaySession.system.update"

    static func loginURL() -> URL {
        let random = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        var parts = URLComponents(string: authorizeURL)!
        parts.queryItems = [
            ("service_entity", "urn:service-entity:psn"), ("response_type", "code"),
            ("client_id", clientID), ("redirect_uri", redirect), ("scope", scope),
            ("request_locale", "en_US"), ("ui", "pr"), ("service_logo", "ps"),
            ("layout_type", "popup"), ("smcid", "remoteplay"), ("prompt", "always"),
            ("PlatformPrivacyWs1", "minimal"), ("duid", "0000000700410080" + random),
        ].map { URLQueryItem(name: $0.0, value: $0.1) }
        return parts.url!
    }

    static func fetchAccountID(code: String) async throws -> String {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let basic = "Basic " + Data("\(clientID):\(clientSecret)".utf8).base64EncodedString()
        let unreserved = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func escaped(_ text: String) -> String {
            text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
        }

        var request = URLRequest(url: URL(string: tokenURL)!)
        request.httpMethod = "POST"
        request.setValue(basic, forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let form = [("grant_type", "authorization_code"), ("code", code),
                    ("scope", scope), ("redirect_uri", redirect)]
        request.httpBody = Data(form.map { "\($0.0)=\(escaped($0.1))" }.joined(separator: "&").utf8)
        let token = try await string("access_token", from: request, session: session, step: "رمز الدخول")

        guard let url = URL(string: "\(tokenURL)/\(escaped(token))") else {
            throw PSNError(step: "معلومات الحساب", status: 0)
        }
        var info = URLRequest(url: url)
        info.setValue(basic, forHTTPHeaderField: "Authorization")
        let userID = try await string("user_id", from: info, session: session, step: "معلومات الحساب")

        // The numeric user ID as 8 little-endian bytes, in Base64.
        guard let number = Int64(userID) else { throw PSNError(step: "رقم الحساب", status: 0) }
        return withUnsafeBytes(of: number.littleEndian) { Data($0) }.base64EncodedString()
    }

    private static func string(_ key: String, from request: URLRequest,
                               session: URLSession, step: String) async throws -> String {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = object[key] as? String
        else { throw PSNError(step: step, status: status) }
        return value
    }
}

struct PSNError: LocalizedError {
    let step: String
    let status: Int
    var errorDescription: String? { "\(step) (HTTP \(status))" }
}

struct PSNSignInSheet: View {
    let onAccountID: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var loginURL = PSNAuth.loginURL()
    @State private var host = ""
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                // Shows whose page the password is being typed into.
                Text(host)
                    .font(.caption.monospaced())
                    .environment(\.layoutDirection, .leftToRight)
                if let failure {
                    Text(failure).foregroundStyle(.red)
                    Button("أعد المحاولة") {
                        self.failure = nil
                        loginURL = PSNAuth.loginURL()
                    }
                }
                ZStack {
                    PSNWebView(url: loginURL,
                               onHost: { host = $0 },
                               onCode: { finish($0) },
                               onFailure: { failure = $0 })
                        .id(loginURL)
                    if working {
                        ProgressView("جارٍ جلب Account ID…")
                            .padding()
                            .background(.regularMaterial)
                    }
                }
            }
            .navigationTitle("PlayStation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("إلغاء") { dismiss() }
                }
            }
        }
    }

    private func finish(_ code: String?) {
        guard let code else {
            failure = "لم يكتمل تسجيل الدخول."
            return
        }
        working = true
        Task { @MainActor in
            do {
                let accountID = try await PSNAuth.fetchAccountID(code: code)
                onAccountID(accountID)
                dismiss()
            } catch {
                failure = "تعذر جلب Account ID: \(error.localizedDescription)"
                working = false
            }
        }
    }
}

private struct PSNWebView: UIViewRepresentable {
    let url: URL
    let onHost: (String) -> Void
    let onCode: (String?) -> Void
    let onFailure: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let parent: PSNWebView
        private var done = false

        init(_ parent: PSNWebView) {
            self.parent = parent
        }

        // The async form: the callback form silently stops matching across SDK versions.
        func webView(_ webView: WKWebView,
                     decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .allow }
            if url.absoluteString.hasPrefix(PSNAuth.redirect) {
                if !done {
                    done = true
                    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                    parent.onCode(items?.first { $0.name == "code" }?.value)
                }
                return .cancel
            }
            if action.targetFrame == nil { // a link that wants a new window
                webView.load(action.request)
                return .cancel
            }
            if action.targetFrame?.isMainFrame == true {
                Trail.note("page \(url.host ?? "")") // host only: the address carries codes
                parent.onHost(url.host ?? "")
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            // Cancelling the redirect above also ends up here.
            if !done && (error as NSError).code != NSURLErrorCancelled {
                parent.onFailure(error.localizedDescription)
            }
        }
    }
}
