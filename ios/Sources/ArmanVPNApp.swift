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
    @Published var serverCookies: [HTTPCookie] = []
    @Published var proxyAddress: String = "127.0.0.1:10810"
    @Published var statusMessage: String = "در حال راه‌اندازی هسته..."
    @Published var fatalDiagnosis: String? = nil
    @Published var diagnosticLogs: [String] = []
    @Published var showDiagnostics: Bool = false

    private var audioEngine: AVAudioEngine?
    private var hasStarted = false

    func appendLog(_ line: String) {
        DispatchQueue.main.async {
            let timestamp = ISO8601DateFormatter().string(from: Date())
            self.diagnosticLogs.append("[\(timestamp)] \(line)")
            if self.diagnosticLogs.count > 80 {
                self.diagnosticLogs.removeFirst(self.diagnosticLogs.count - 80)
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

            let liveProxy = MobileProxyAddress()
            let base = rawAddr
            let root = base.hasPrefix("http") ? base : "http://\(base)"

            self.performServerAuthHandshake(root: root, token: token) { capturedCookies, finalAppURL in
                DispatchQueue.main.async {
                    if !liveProxy.isEmpty {
                        self.proxyAddress = liveProxy
                    }
                    self.authToken = token
                    self.serverCookies = capturedCookies
                    self.dashboardURL = finalAppURL
                }
            }
        }
    }

    private func performServerAuthHandshake(
        root: String,
        token: String,
        completion: @escaping ([HTTPCookie], URL) -> Void
    ) {
        let group = DispatchGroup()
        var allCookies: [HTTPCookie] = []
        let cookieLock = NSLock()

        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        let session = URLSession(configuration: config)

        let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        let probeStrings = token.isEmpty
            ? ["\(root)/app/"]
            : [
                "\(root)/?token=\(encodedToken)",
                "\(root)/auth?token=\(encodedToken)",
                "\(root)/login?token=\(encodedToken)",
                "\(root)/app/?token=\(encodedToken)"
            ]

        for urlStr in probeStrings {
            guard let probeURL = URL(string: urlStr) else { continue }
            group.enter()
            var req = URLRequest(url: probeURL)
            req.timeoutInterval = 3.0
            if !token.isEmpty {
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.setValue(token, forHTTPHeaderField: "X-Token")
                req.setValue(token, forHTTPHeaderField: "X-Local-Token")
            }

            session.dataTask(with: req) { _, response, error in
                defer { group.leave() }
                if let error = error {
                    self.appendLog("Handshake [\(probeURL.path)] error: \(error.localizedDescription)")
                    return
                }
                if let httpResp = response as? HTTPURLResponse {
                    self.appendLog("Handshake [\(probeURL.path)] -> HTTP \(httpResp.statusCode)")
                    if let headerFields = httpResp.allHeaderFields as? [String: String],
                       let respURL = httpResp.url {
                        let parsed = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: respURL)
                        if !parsed.isEmpty {
                            self.appendLog("Captured \(parsed.count) cookie(s) from \(probeURL.path)")
                            cookieLock.lock()
                            allCookies.append(contentsOf: parsed)
                            cookieLock.unlock()
                        }
                    }
                }
            }.resume()
        }

        group.notify(queue: .global(qos: .userInitiated)) {
            if let stored = config.httpCookieStorage?.cookies {
                cookieLock.lock()
                allCookies.append(contentsOf: stored)
                cookieLock.unlock()
            }

            var components = URLComponents(string: "\(root)/app/")
            if !token.isEmpty {
                components?.queryItems = [URLQueryItem(name: "token", value: token)]
                components?.fragment = "token=\(encodedToken)"
            }
            let finalURL = components?.url ?? URL(string: "\(root)/app/")!
            self.appendLog("Final WebView URL: \(finalURL.absoluteString) (cookies=\(allCookies.count))")
            completion(allCookies, finalURL)
        }
    }

    func reloadDashboard() {
        appendLog("Manual reload requested")
        fatalDiagnosis = nil
        let latestToken = MobileDashboardToken()
        if !latestToken.isEmpty {
            authToken = latestToken
        }
        let liveProxy = MobileProxyAddress()
        if !liveProxy.isEmpty {
            proxyAddress = liveProxy
        }
        let rawAddr = MobileDashboardAddress()
        if rawAddr.isEmpty {
            setDiagnosis("آدرس داشبورد هنگام بارگذاری مجدد خالی بود.\n\(MobileDiagnostics())")
            return
        }
        let root = rawAddr.hasPrefix("http") ? rawAddr : "http://\(rawAddr)"
        performServerAuthHandshake(root: root, token: authToken) { capturedCookies, finalAppURL in
            DispatchQueue.main.async {
                self.serverCookies = capturedCookies
                self.dashboardURL = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    self.dashboardURL = finalAppURL
                }
            }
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
                    Text("پراکسی: \(coreManager.proxyAddress)")
                        .font(.caption)
                        .bold()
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
                    .frame(maxHeight: 150)
                }
                .padding(10)
                .background(Color(.secondarySystemBackground))
            }

            if let url = coreManager.dashboardURL {
                DashboardWebView(
                    url: url,
                    token: coreManager.authToken,
                    cookies: coreManager.serverCookies,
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
    let cookies: [HTTPCookie]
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
                try {
                    localStorage.setItem('token', tok);
                    localStorage.setItem('auth_token', tok);
                    localStorage.setItem('local_token', tok);
                    localStorage.setItem('access_token', tok);
                    localStorage.setItem('arman_token', tok);
                    sessionStorage.setItem('token', tok);
                    sessionStorage.setItem('local_token', tok);
                } catch (e) {
                    report('Storage error: ' + e);
                }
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

        var cookiesToSet = cookies
        if !token.isEmpty {
            for cookieName in ["token", "session", "auth_token", "local_token"] {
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
