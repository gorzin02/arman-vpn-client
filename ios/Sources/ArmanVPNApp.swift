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

final class RedirectCookieCatcher: NSObject, URLSessionTaskDelegate {
    var onResponse: ((HTTPURLResponse, URL?) -> Void)?

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        onResponse?(response, task.currentRequest?.url ?? response.url)
        completionHandler(request)
    }
}

final class CoreManager: ObservableObject {
    @Published var dashboardURL: URL?
    @Published var authToken: String = ""
    @Published var serverCookies: [HTTPCookie] = []
    @Published var proxyAddress: String = ""
    @Published var exitCountry: String = ""
    @Published var isProxyOn: Bool = false
    @Published var isConnecting: Bool = false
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
            if self.diagnosticLogs.count > 160 {
                self.diagnosticLogs.removeFirst(self.diagnosticLogs.count - 160)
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

            let root = rawAddr.hasPrefix("http") ? rawAddr : "http://\(rawAddr)"
            self.inspectAppJSHead(root: root)

            self.discoverSignInLinkAndSession(root: root, token: token) { capturedCookies, targetURL in
                let liveProxy = MobileProxyAddress()
                let liveCountry = MobileExitCountry()

                self.appendLog("Opening WebView URL: \(targetURL.absoluteString) (cookies=\(capturedCookies.count))")
                DispatchQueue.main.async {
                    self.proxyAddress = liveProxy
                    self.exitCountry = liveCountry
                    self.authToken = token
                    self.serverCookies = capturedCookies
                    self.dashboardURL = targetURL
                }
            }
        }
    }

    func toggleConnection() {
        if isProxyOn || isConnecting {
            appendLog("User tapped Disconnect (MobileSetOn(false))")
            MobileSetOn(false)
            isProxyOn = false
            isConnecting = false
        } else {
            appendLog("User tapped Connect (MobileConnect())")
            MobileConnect()
            isConnecting = true
        }
    }

    private func inspectAppJSHead(root: String) {
        guard let jsURL = URL(string: "\(root)/app/app.js") else { return }
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: jsURL) { data, _, _ in
            defer { sem.signal() }
            guard let data = data, let text = String(data: data, encoding: .utf8) else { return }
            let head = String(text.prefix(1200)).replacingOccurrences(of: "\n", with: " ")
            self.appendLog("app.js head: \(head)")
            if let range = text.range(of: "async function start") ?? text.range(of: "function start(") {
                let end = text.index(range.lowerBound, offsetBy: 900, limitedBy: text.endIndex) ?? text.endIndex
                let startBody = String(text[range.lowerBound..<end]).replacingOccurrences(of: "\n", with: " ")
                self.appendLog("app.js start(): \(startBody)")
            }
        }.resume()
        _ = sem.wait(timeout: .now() + 2.0)
    }

    private func discoverSignInLinkAndSession(
        root: String,
        token: String,
        completion: @escaping ([HTTPCookie], URL) -> Void
    ) {
        let fallbackURL = URL(string: "\(root)/app/")!
        guard !token.isEmpty else {
            completion([], fallbackURL)
            return
        }

        let encoded = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        let candidateStrings: [String] = [
            // Query variants on / and /app/
            "\(root)/?token=\(encoded)",
            "\(root)/?t=\(encoded)",
            "\(root)/?key=\(encoded)",
            "\(root)/?secret=\(encoded)",
            "\(root)/?code=\(encoded)",
            "\(root)/?auth=\(encoded)",
            "\(root)/?session=\(encoded)",
            "\(root)/?access_token=\(encoded)",
            "\(root)/?local_token=\(encoded)",
            "\(root)/?api_token=\(encoded)",
            "\(root)/?signin=\(encoded)",
            "\(root)/?login=\(encoded)",
            "\(root)/app/?t=\(encoded)",
            "\(root)/app/?key=\(encoded)",
            "\(root)/app/?secret=\(encoded)",
            "\(root)/app/?code=\(encoded)",
            "\(root)/app/?session=\(encoded)",
            "\(root)/app/?access_token=\(encoded)",
            "\(root)/app/?signin=\(encoded)",
            "\(root)/app/?login=\(encoded)",
            // Subpath + query variants
            "\(root)/signin?token=\(encoded)",
            "\(root)/sign-in?token=\(encoded)",
            "\(root)/callback?token=\(encoded)",
            "\(root)/session?token=\(encoded)",
            "\(root)/token?token=\(encoded)",
            "\(root)/local?token=\(encoded)",
            "\(root)/local-login?token=\(encoded)",
            "\(root)/autologin?token=\(encoded)",
            "\(root)/auto-login?token=\(encoded)",
            "\(root)/open?token=\(encoded)",
            "\(root)/enter?token=\(encoded)",
            "\(root)/start?token=\(encoded)",
            "\(root)/dashboard?token=\(encoded)",
            "\(root)/app/signin?token=\(encoded)",
            "\(root)/app/sign-in?token=\(encoded)",
            "\(root)/app/login?token=\(encoded)",
            "\(root)/app/auth?token=\(encoded)",
            "\(root)/app/callback?token=\(encoded)",
            "\(root)/app/session?token=\(encoded)",
            "\(root)/app/token?token=\(encoded)",
            "\(root)/app/local?token=\(encoded)",
            "\(root)/app/open?token=\(encoded)",
            "\(root)/api/signin?token=\(encoded)",
            "\(root)/api/sign-in?token=\(encoded)",
            "\(root)/api/callback?token=\(encoded)",
            "\(root)/api/local?token=\(encoded)",
            "\(root)/api/auto-login?token=\(encoded)",
            "\(root)/api/autologin?token=\(encoded)",
            "\(root)/api/exchange?token=\(encoded)",
            "\(root)/api/redeem?token=\(encoded)",
            "\(root)/api/open?token=\(encoded)",
            // Path parameter variants
            "\(root)/signin/\(encoded)",
            "\(root)/sign-in/\(encoded)",
            "\(root)/login/\(encoded)",
            "\(root)/auth/\(encoded)",
            "\(root)/token/\(encoded)",
            "\(root)/session/\(encoded)",
            "\(root)/callback/\(encoded)",
            "\(root)/local/\(encoded)",
            "\(root)/open/\(encoded)",
            "\(root)/dashboard/\(encoded)",
            "\(root)/app/signin/\(encoded)",
            "\(root)/app/login/\(encoded)",
            "\(root)/app/auth/\(encoded)",
            "\(root)/app/token/\(encoded)",
            "\(root)/app/session/\(encoded)",
            "\(root)/app/callback/\(encoded)",
            "\(root)/api/session/\(encoded)",
            "\(root)/api/auth/\(encoded)",
            "\(root)/api/login/\(encoded)",
            "\(root)/api/token/\(encoded)"
        ]

        let lock = NSLock()
        var collectedCookies: [HTTPCookie] = []
        var winningURL: URL? = nil
        let group = DispatchGroup()

        for urlStr in candidateStrings {
            guard let probeURL = URL(string: urlStr) else { continue }
            group.enter()

            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .always
            config.httpShouldSetCookies = true

            let catcher = RedirectCookieCatcher()
            catcher.onResponse = { httpResp, reqURL in
                if let fields = httpResp.allHeaderFields as? [String: String],
                   let cookieURL = reqURL ?? httpResp.url {
                    let parsed = HTTPCookie.cookies(withResponseHeaderFields: fields, for: cookieURL)
                    if !parsed.isEmpty {
                        self.appendLog("Redirect Set-Cookie on \(probeURL.path)?\(probeURL.query ?? ""): \(parsed.map { $0.name })")
                        lock.lock()
                        collectedCookies.append(contentsOf: parsed)
                        if winningURL == nil { winningURL = probeURL }
                        lock.unlock()
                    }
                }
            }

            let session = URLSession(configuration: config, delegate: catcher, delegateQueue: nil)
            var req = URLRequest(url: probeURL)
            req.timeoutInterval = 2.0

            session.dataTask(with: req) { _, response, _ in
                defer {
                    session.finishTasksAndInvalidate()
                    group.leave()
                }
                guard let httpResp = response as? HTTPURLResponse else { return }
                let pathAndQuery = probeURL.query != nil ? "\(probeURL.path)?\(probeURL.query!.prefix(14))..." : probeURL.path
                if httpResp.statusCode != 404 && probeURL.path != "/" && probeURL.path != "/app/" {
                    self.appendLog("Probe \(pathAndQuery) -> HTTP \(httpResp.statusCode)")
                }
                if let fields = httpResp.allHeaderFields as? [String: String],
                   let cookieURL = httpResp.url {
                    let parsed = HTTPCookie.cookies(withResponseHeaderFields: fields, for: cookieURL)
                    if !parsed.isEmpty {
                        self.appendLog("Response Set-Cookie on \(pathAndQuery): \(parsed.map { $0.name })")
                        lock.lock()
                        collectedCookies.append(contentsOf: parsed)
                        if winningURL == nil { winningURL = probeURL }
                        lock.unlock()
                    }
                }
                if let stored = config.httpCookieStorage?.cookies, !stored.isEmpty {
                    lock.lock()
                    collectedCookies.append(contentsOf: stored)
                    if winningURL == nil { winningURL = probeURL }
                    lock.unlock()
                }
            }.resume()
        }

        group.notify(queue: .global(qos: .userInitiated)) {
            let uniqueCookies = self.deduplicateCookies(collectedCookies)
            let finalTarget = winningURL ?? URL(string: "\(root)/app/?token=\(encoded)#token=\(encoded)")!
            self.appendLog("Auth discovery complete: winningURL=\(winningURL?.absoluteString ?? "none"), cookies=\(uniqueCookies.count)")
            completion(uniqueCookies, finalTarget)
        }
    }

    private func deduplicateCookies(_ cookies: [HTTPCookie]) -> [HTTPCookie] {
        var seen = Set<String>()
        var result: [HTTPCookie] = []
        for c in cookies {
            let key = "\(c.name)=\(c.value)"
            if !seen.contains(key) {
                seen.insert(key)
                result.append(c)
            }
        }
        return result
    }

    private func startStatusPolling() {
        DispatchQueue.main.async {
            self.statusTimer?.invalidate()
            self.statusTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                let p = MobileProxyAddress()
                let c = MobileExitCountry()
                let on = MobileIsOn()
                let pending = MobileConnectPending()

                if self.proxyAddress != p { self.proxyAddress = p }
                if self.exitCountry != c { self.exitCountry = c }
                if self.isProxyOn != on { self.isProxyOn = on }
                if self.isConnecting != pending { self.isConnecting = pending }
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
        discoverSignInLinkAndSession(root: root, token: authToken) { capturedCookies, targetURL in
            DispatchQueue.main.async {
                self.serverCookies = capturedCookies
                self.dashboardURL = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    self.dashboardURL = targetURL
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
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if !coreManager.proxyAddress.isEmpty {
                        Text("پراکسی فعال: \(coreManager.proxyAddress) \(coreManager.exitCountry.isEmpty ? "" : "(\(coreManager.exitCountry))")")
                            .font(.caption)
                            .bold()
                            .foregroundColor(.green)
                    } else if coreManager.isConnecting {
                        Text("در حال اتصال به سرور...")
                            .font(.caption)
                            .bold()
                            .foregroundColor(.orange)
                    } else {
                        Text("پراکسی محلی: 127.0.0.1:10810 (آماده)")
                            .font(.caption)
                            .bold()
                    }
                    Text("SOCKS5 / HTTP")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Spacer()

                Button(coreManager.isProxyOn || coreManager.isConnecting ? "قطع" : "اتصال") {
                    coreManager.toggleConnection()
                }
                .font(.system(size: 12, weight: .bold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background((coreManager.isProxyOn || coreManager.isConnecting) ? Color.red.opacity(0.2) : Color.green.opacity(0.2))
                .foregroundColor((coreManager.isProxyOn || coreManager.isConnecting) ? .red : .green)
                .cornerRadius(6)

                Button(coreManager.showDiagnostics ? "بستن" : "گزارش") {
                    coreManager.showDiagnostics.toggle()
                }
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.secondary.opacity(0.15))
                .cornerRadius(6)

                Button("↻") {
                    coreManager.reloadDashboard()
                }
                .font(.system(size: 13, weight: .bold))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.secondary.opacity(0.15))
                .cornerRadius(6)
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
                let snippet = '';
                try { snippet = (await resp.clone().text()).slice(0, 180); } catch (e) {}
                if (reqUrl.includes('/api/') || !resp.ok) {
                    report('FETCH ' + resp.status + ' ' + reqUrl + ' -> ' + snippet);
                }
                return resp;
            };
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

        if cookies.isEmpty {
            webView.load(request)
            return webView
        }

        let group = DispatchGroup()
        for cookie in cookies {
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
            }
        }
    }
}
