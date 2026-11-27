import SwiftUI
import WebKit
import AVFoundation
import UIKit
import Core

@main
struct ArmanVPNApp: App {
    @StateObject private var coreManager = CoreManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(coreManager)
                .onAppear {
                    coreManager.startCore()
                }
        }
    }
}

final class CoreManager: ObservableObject {
    @Published var dashboardURL: URL?
    @Published var authToken: String = ""
    @Published var proxyAddress: String = ""
    @Published var exitCountry: String = ""
    @Published var statusMessage: String = "در حال راه‌اندازی هسته..."
    @Published var fatalDiagnosis: String? = nil
    @Published var diagnosticLogs: [String] = []
    @Published var showDiagnostics: Bool = false

    private var audioEngine: AVAudioEngine?
    private var statusTimer: Timer?
    private var hasStarted = false

    func appendLog(_ line: String) {
        DispatchQueue.main.async {
            let timestamp = ISO8601DateFormatter().string(from: Date())
            self.diagnosticLogs.append("[\(timestamp)] \(line)")
            if self.diagnosticLogs.count > 100 {
                self.diagnosticLogs.removeFirst(self.diagnosticLogs.count - 100)
            }
        }
    }

    func setDiagnosis(_ reason: String) {
        appendLog("DIAGNOSIS: \(reason)")
        DispatchQueue.main.async {
            self.fatalDiagnosis = reason
            self.showDiagnostics = true
        }
    }

    func startCore() {
        guard !hasStarted else { return }
        hasStarted = true
        enableBackgroundKeepAlive()
        MobileNetworkChanged(true)
        startStatusPolling()

        DispatchQueue.global(qos: .userInitiated).async {
            let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!.path
            self.appendLog("Starting Go core in \(docsDir)")

            var startError: NSError?
            let started = MobileStart(docsDir, true, &startError)
            if !started {
                let errText = startError?.localizedDescription ?? MobileLastError()
                let diag = MobileDiagnostics()
                self.setDiagnosis("خطا در اجرای هسته Go (MobileStart): \(errText)\nجزئیات: \(diag)")
                DispatchQueue.main.async {
                    self.statusMessage = "خطا در اجرای هسته"
                }
                return
            }

            var rawAddr = ""
            var token = ""
            for _ in 0..<50 {
                if !MobileRunning() {
                    let stopReason = MobileLastError()
                    self.setDiagnosis("هسته Go بلافاصله پس از اجرا متوقف شد. علت: \(stopReason.isEmpty ? "نامشخص" : stopReason)")
                    return
                }
                if rawAddr.isEmpty {
                    let addr = MobileDashboardAddress()
                    if !addr.isEmpty {
                        rawAddr = addr
                        self.appendLog("DashboardAddress resolved: \(addr)")
                    }
                }
                if token.isEmpty {
                    let tok = MobileDashboardToken()
                    if !tok.isEmpty {
                        token = tok
                        self.appendLog("DashboardToken resolved (length=\(tok.count))")
                    }
                }
                if !rawAddr.isEmpty && !token.isEmpty {
                    break
                }
                Thread.sleep(forTimeInterval: 0.2)
            }

            let coreSnap = MobileDiagnostics()
            self.appendLog("Core Snapshot: \(coreSnap)")

            if rawAddr.isEmpty {
                self.setDiagnosis("پورت داشبورد محلی باز نشد (DashboardAddress خالی است).\n\(coreSnap)")
                return
            }

            if token.isEmpty {
                self.setDiagnosis("فایل توکن ورود توسط هسته ساخته نشد (DashboardToken خالی است).\n\(coreSnap)")
            }

            let root = rawAddr.hasPrefix("http") ? rawAddr : "http://\(rawAddr)"
            self.inspectFrontendAuthLogic(root: root)

            let finalURL = self.buildAuthenticatedAppURL(root: root, token: token)
            let liveProxy = MobileProxyAddress()
            let liveCountry = MobileExitCountry()

            self.appendLog("Opening WebView URL: \(finalURL.absoluteString)")
            DispatchQueue.main.async {
                self.proxyAddress = liveProxy
                self.exitCountry = liveCountry
                self.authToken = token
                self.dashboardURL = finalURL
            }
        }
    }

    private func buildAuthenticatedAppURL(root: String, token: String) -> URL {
        guard !token.isEmpty else {
            return URL(string: "\(root)/app/")!
        }
        let encoded = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        var components = URLComponents(string: "\(root)/app/")
        components?.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "key", value: token),
            URLQueryItem(name: "auth", value: token)
        ]
        // Pass raw token in hash (#<token>) as used by desktop tray "Web dashboard"
        components?.percentEncodedFragment = encoded
        return components?.url ?? URL(string: "\(root)/app/#\(encoded)")!
    }

    private func inspectFrontendAuthLogic(root: String) {
        guard let appURL = URL(string: "\(root)/app/") else { return }
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: appURL) { data, _, _ in
            defer { sem.signal() }
            guard let data = data, let html = String(data: data, encoding: .utf8) else { return }
            self.extractAuthSnippet(from: html, source: "/app/index.html")

            // Find inline or linked JS script src
            let pattern = #"<script[^>]+src=["']([^"']+)["']"#
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
                let matches = regex.matches(in: html, options: [], range: nsRange)
                for match in matches {
                    if let srcRange = Range(match.range(at: 1), in: html) {
                        let src = String(html[srcRange])
                        let scriptURL: URL?
                        if src.hasPrefix("http") {
                            scriptURL = URL(string: src)
                        } else if src.hasPrefix("/") {
                            scriptURL = URL(string: "\(root)\(src)")
                        } else {
                            scriptURL = URL(string: "\(root)/app/\(src)")
                        }
                        if let sURL = scriptURL {
                            let jsSem = DispatchSemaphore(value: 0)
                            URLSession.shared.dataTask(with: sURL) { jsData, _, _ in
                                defer { jsSem.signal() }
                                if let jsData = jsData, let jsText = String(data: jsData, encoding: .utf8) {
                                    self.extractAuthSnippet(from: jsText, source: sURL.lastPathComponent)
                                }
                            }.resume()
                            _ = jsSem.wait(timeout: .now() + 2.0)
                        }
                    }
                }
            }
        }.resume()
        _ = sem.wait(timeout: .now() + 2.5)
    }

    private func extractAuthSnippet(from text: String, source: String) {
        let needles = ["Sign in to the proxy console", "proxy console", "local-api.token", "location.hash"]
        for needle in needles {
            if let range = text.range(of: needle, options: .caseInsensitive) {
                let start = text.index(range.lowerBound, offsetBy: -220, limitedBy: text.startIndex) ?? text.startIndex
                let end = text.index(range.upperBound, offsetBy: 260, limitedBy: text.endIndex) ?? text.endIndex
                let snippet = String(text[start..<end]).replacingOccurrences(of: "\n", with: " ")
                self.appendLog("JS[\(source)] matched '\(needle)': \(snippet)")
                break
            }
        }
    }

    private func startStatusPolling() {
        DispatchQueue.main.async {
            self.statusTimer?.invalidate()
            self.statusTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                let p = MobileProxyAddress()
                let c = MobileExitCountry()
                if self.proxyAddress != p {
                    self.proxyAddress = p
                }
                if self.exitCountry != c {
                    self.exitCountry = c
                }
            }
        }
    }

    func reloadDashboard() {
        appendLog("Manual reload requested")
        fatalDiagnosis = nil
        let latestToken = MobileDashboardToken()
        if !latestToken.isEmpty {
            authToken = latestToken
        }
        let rawAddr = MobileDashboardAddress()
        if rawAddr.isEmpty {
            setDiagnosis("آدرس داشبورد هنگام بارگذاری مجدد خالی بود.\n\(MobileDiagnostics())")
            return
        }
        let root = rawAddr.hasPrefix("http") ? rawAddr : "http://\(rawAddr)"
        let refreshedURL = buildAuthenticatedAppURL(root: root, token: authToken)
        dashboardURL = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.dashboardURL = refreshedURL
        }
    }

    private func enableBackgroundKeepAlive() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let engine = AVAudioEngine()
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
            let silentNode = AVAudioSourceNode { _, _, frameCount, audioBufferList -> OSStatus in
                let ablPointer = UnsafeMutableAudioBufferListPointer(audioBufferList)
                for buffer in ablPointer {
                    memset(buffer.mData, 0, Int(buffer.mDataByteSize))
                }
                return noErr
            }
            engine.attach(silentNode)
            engine.connect(silentNode, to: engine.mainMixerNode, format: format)
            try engine.start()
            self.audioEngine = engine
        } catch {
            appendLog("Background audio warning: \(error.localizedDescription)")
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var coreManager: CoreManager
    @State private var copiedAlert = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    if coreManager.proxyAddress.isEmpty {
                        Text("پراکسی محلی: در انتظار اتصال (127.0.0.1:10810)")
                            .font(.caption)
                            .bold()
                    } else {
                        Text("پراکسی فعال: \(coreManager.proxyAddress) \(coreManager.exitCountry.isEmpty ? "" : "(\(coreManager.exitCountry))")")
                            .font(.caption)
                            .bold()
                            .foregroundColor(.green)
                    }
                    Text("SOCKS5 / HTTP")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(coreManager.showDiagnostics ? "بستن گزارش" : "عیب‌یابی") {
                    coreManager.showDiagnostics.toggle()
                }
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(coreManager.fatalDiagnosis != nil ? Color.red.opacity(0.2) : Color.secondary.opacity(0.15))
                .cornerRadius(6)

                Button("بارگذاری مجدد") {
                    coreManager.reloadDashboard()
                }
                .font(.caption)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.systemGroupedBackground))

            if let diagnosis = coreManager.fatalDiagnosis {
                VStack(alignment: .leading, spacing: 6) {
                    Text("علت مشکل شناسایی شد:")
                        .font(.caption)
                        .bold()
                        .foregroundColor(.red)
                    Text(diagnosis)
                        .font(.caption2)
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.red.opacity(0.12))
            }

            if coreManager.showDiagnostics {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("گزارش فنی هسته و شبکه")
                            .font(.caption)
                            .bold()
                        Spacer()
                        Button(copiedAlert ? "کپی شد ✓" : "کپی گزارش") {
                            let fullReport = ([MobileDiagnostics()] + coreManager.diagnosticLogs).joined(separator: "\n")
                            UIPasteboard.general.string = fullReport
                            copiedAlert = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                copiedAlert = false
                            }
                        }
                        .font(.caption2)
                    }
                    ScrollView {
                        Text(([MobileDiagnostics()] + coreManager.diagnosticLogs).joined(separator: "\n"))
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                }
                .padding(10)
                .background(Color(.secondarySystemBackground))
            }

            if let url = coreManager.dashboardURL {
                DashboardWebView(
                    url: url,
                    token: coreManager.authToken,
                    coreManager: coreManager
                )
            } else {
                Spacer()
                ProgressView(coreManager.statusMessage)
                Spacer()
            }
        }
    }
}

final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

struct DashboardWebView: UIViewRepresentable {
    let url: URL
    let token: String
    let coreManager: CoreManager

    func makeCoordinator() -> Coordinator {
        Coordinator(coreManager: coreManager)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let contentController = WKUserContentController()
        contentController.add(WeakScriptMessageHandler(delegate: context.coordinator), name: "diag")

        let tokenJSON: String = {
            if let data = try? JSONSerialization.data(withJSONObject: [token]),
               let str = String(data: data, encoding: .utf8),
               str.count >= 2 {
                return String(str.dropFirst().dropLast())
            }
            return "\"\""
        }()

        let injectionJS = """
        (function() {
            const tok = \(tokenJSON);
            function report(msg) {
                try {
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.diag) {
                        window.webkit.messageHandlers.diag.postMessage(String(msg));
                    }
                } catch (e) {}
            }
            if (tok) {
                if (!window.location.hash || window.location.hash.length < 10) {
                    try { window.location.hash = tok; } catch (e) {}
                }
                const keys = [
                    'token', 'local-api.token', 'local_api_token', 'localApiToken',
                    'dashboard_token', 'dashboardToken', 'dashboard.token',
                    'api_token', 'apiToken', 'auth_token', 'authToken',
                    'local_token', 'localToken', 'access_token', 'console_token', 'arman_token'
                ];
                for (const k of keys) {
                    try { localStorage.setItem(k, tok); } catch (e) {}
                    try { sessionStorage.setItem(k, tok); } catch (e) {}
                }
                try {
                    document.cookie = 'token=' + tok + '; path=/';
                    document.cookie = 'local-api.token=' + tok + '; path=/';
                    document.cookie = 'dashboard_token=' + tok + '; path=/';
                } catch (e) {}
            }
            const origFetch = window.fetch;
            window.fetch = async function(input, init) {
                const reqUrl = (typeof input === 'string') ? input : (input && input.url ? input.url : '');
                const nextInit = Object.assign({}, init || {});
                const headers = new Headers(nextInit.headers || (input && input.headers ? input.headers : undefined));
                if (tok && (reqUrl.startsWith('/') || reqUrl.includes('127.0.0.1') || reqUrl.includes('localhost'))) {
                    if (!headers.has('Authorization')) headers.set('Authorization', 'Bearer ' + tok);
                    if (!headers.has('X-Token')) headers.set('X-Token', tok);
                    if (!headers.has('X-Local-Token')) headers.set('X-Local-Token', tok);
                }
                nextInit.headers = headers;
                nextInit.credentials = 'include';
                const resp = await origFetch.call(this, input, nextInit);
                if (!resp.ok) {
                    let snippet = '';
                    try { snippet = (await resp.clone().text()).slice(0, 180); } catch (e) {}
                    report('FETCH ' + resp.status + ' ' + reqUrl + ' -> ' + snippet);
                }
                return resp;
            };
            const origOpen = XMLHttpRequest.prototype.open;
            const origSend = XMLHttpRequest.prototype.send;
            XMLHttpRequest.prototype.open = function(method, xhrUrl) {
                this._diagUrl = xhrUrl;
                return origOpen.apply(this, arguments);
            };
            XMLHttpRequest.prototype.send = function() {
                if (tok && this._diagUrl && (this._diagUrl.startsWith('/') || this._diagUrl.includes('127.0.0.1'))) {
                    try {
                        this.setRequestHeader('Authorization', 'Bearer ' + tok);
                        this.setRequestHeader('X-Token', tok);
                        this.setRequestHeader('X-Local-Token', tok);
                    } catch (e) {}
                }
                this.addEventListener('load', () => {
                    if (this.status >= 400) {
                        report('XHR ' + this.status + ' ' + this._diagUrl + ' -> ' + String(this.responseText || '').slice(0, 180));
                    }
                });
                return origSend.apply(this, arguments);
            };
            window.addEventListener('error', function(e) {
                report('JS Error: ' + e.message);
            });
        })();
        """

        let script = WKUserScript(source: injectionJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        contentController.addUserScript(script)
        config.userContentController = contentController

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator

        var request = URLRequest(url: url)
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(token, forHTTPHeaderField: "X-Token")
            request.setValue(token, forHTTPHeaderField: "X-Local-Token")
        }

        var cookiesToSet: [HTTPCookie] = []
        if !token.isEmpty {
            for cookieName in ["token", "local-api.token", "dashboard_token", "session", "auth_token"] {
                let props: [HTTPCookiePropertyKey: Any] = [
                    .domain: url.host ?? "127.0.0.1",
                    .path: "/",
                    .name: cookieName,
                    .value: token
                ]
                if let c = HTTPCookie(properties: props) {
                    cookiesToSet.append(c)
                }
            }
        }

        if cookiesToSet.isEmpty {
            webView.load(request)
            return webView
        }

        let group = DispatchGroup()
        for cookie in cookiesToSet {
            group.enter()
            config.websiteDataStore.httpCookieStore.setCookie(cookie) {
                group.leave()
            }
        }
        group.notify(queue: .main) {
            webView.load(request)
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let coreManager: CoreManager

        init(coreManager: CoreManager) {
            self.coreManager = coreManager
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if let text = message.body as? String {
                coreManager.appendLog("WebView: \(text)")
                if text.contains("401") || text.contains("403") {
                    coreManager.setDiagnosis("سرور داشبورد درخواست احراز هویت را رد کرد (\(text)). دکمه «کپی گزارش» را بزنید.")
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            coreManager.setDiagnosis("خطای بارگذاری صفحه داشبورد: \(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            coreManager.setDiagnosis("اتصال به داشبورد محلی برقرار نشد: \(error.localizedDescription)")
        }
    }
}
