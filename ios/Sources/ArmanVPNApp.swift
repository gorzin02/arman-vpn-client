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
    @Published var isProxyOn: Bool = false
    @Published var isConnecting: Bool = false
    @Published var statusMessage: String = "در حال راه‌اندازی هسته..."
    @Published var fatalDiagnosis: String? = nil
    @Published var diagnosticLogs: [String] = []
    @Published var showDiagnostics: Bool = false

    private var audioEngine: AVAudioEngine?
    private var statusTimer: Timer?
    private var hasStarted = false

    // MARK: - Logging

    func appendLog(_ line: String) {
        DispatchQueue.main.async {
            let timestamp = ISO8601DateFormatter().string(from: Date())
            self.diagnosticLogs.append("[\(timestamp)] \(line)")
            if self.diagnosticLogs.count > 400 {
                self.diagnosticLogs.removeFirst(self.diagnosticLogs.count - 400)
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

    func fullReport() -> String {
        ([MobileDiagnostics()] + diagnosticLogs).joined(separator: "\n")
    }

    // MARK: - Data directory

    /// Data lives in Application Support (not Documents) and is excluded from backups.
    private func prepareDataDirectory() -> String {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var dir = support.appendingPathComponent("ArmanVPN", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)

        // Move data left by older builds from Documents.
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            for name in ["accounts", "config.json", "dashboard.key"] {
                let old = docs.appendingPathComponent(name)
                let new = dir.appendingPathComponent(name)
                if fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) {
                    try? fm.moveItem(at: old, to: new)
                }
            }
            try? fm.removeItem(at: docs.appendingPathComponent("local-api.token"))
        }
        return dir.path
    }

    // MARK: - Core lifecycle

    func startCore() {
        guard !hasStarted else { return }
        hasStarted = true
        enableBackgroundKeepAlive()
        MobileNetworkChanged(true)
        startStatusPolling()

        DispatchQueue.global(qos: .userInitiated).async {
            let dataDir = self.prepareDataDirectory()
            self.appendLog("Starting Go core")

            var startError: NSError?
            let started = MobileStart(dataDir, true, &startError)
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

            self.appendLog("Core snapshot: \(MobileDiagnostics())")

            if rawAddr.isEmpty {
                self.setDiagnosis("پورت داشبورد محلی باز نشد (DashboardAddress خالی است).\n\(MobileDiagnostics())")
                return
            }
            if token.isEmpty {
                self.setDiagnosis("توکن محلی ساخته نشد (local-api.token).\n\(MobileDiagnostics())")
                return
            }

            let root = rawAddr.hasPrefix("http") ? rawAddr : "http://\(rawAddr)"
            self.checkLocalAPI(root: root, token: token)

            guard let url = URL(string: root + "/app/") else {
                self.setDiagnosis("آدرس داشبورد نامعتبر است: \(root)")
                return
            }
            DispatchQueue.main.async {
                self.proxyAddress = MobileProxyAddress()
                self.exitCountry = MobileExitCountry()
                self.authToken = token
                self.dashboardURL = url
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

    func reloadDashboard() {
        appendLog("Manual reload requested")
        fatalDiagnosis = nil
        let token = MobileDashboardToken()
        let addr = MobileDashboardAddress()
        guard !addr.isEmpty, !token.isEmpty else {
            setDiagnosis("آدرس یا توکن داشبورد هنگام بارگذاری مجدد خالی بود.\n\(MobileDiagnostics())")
            return
        }
        authToken = token
        let root = addr.hasPrefix("http") ? addr : "http://\(addr)"
        guard let url = URL(string: root + "/app/") else { return }
        dashboardURL = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.dashboardURL = url
        }
    }

    // MARK: - Local API (auth: X-Local-Token header)

    private func fetchLocal(
        root: String,
        path: String,
        token: String,
        timeout: TimeInterval = 4,
        completion: @escaping (Int, Data, String?) -> Void
    ) {
        guard let url = URL(string: root + path) else {
            completion(-1, Data(), "bad url")
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue(token, forHTTPHeaderField: "X-Local-Token")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            completion(code, data ?? Data(), err?.localizedDescription)
        }.resume()
    }

    private func snippet(_ data: Data, token: String, limit: Int = 160) -> String {
        var s = String(decoding: data.prefix(limit), as: UTF8.self)
        s = s.replacingOccurrences(of: "\n", with: " ")
        if !token.isEmpty {
            s = s.replacingOccurrences(of: token, with: "***")
        }
        return s
    }

    private func checkLocalAPI(root: String, token: String) {
        for path in ["/api/status", "/api/session"] {
            fetchLocal(root: root, path: path, token: token) { code, data, err in
                self.appendLog("LocalAPI \(path) -> \(code) \(err ?? self.snippet(data, token: token))")
            }
        }
    }

    /// Lists the API paths the dashboard uses and tests the safe GET ones
    /// with the X-Local-Token header.
    func runAPIReport() {
        let addr = MobileDashboardAddress()
        let token = MobileDashboardToken()
        guard !addr.isEmpty, !token.isEmpty else {
            appendLog("API report: address or token is empty")
            return
        }
        let root = addr.hasPrefix("http") ? addr : "http://\(addr)"
        appendLog("API report: started")

        fetchLocal(root: root, path: "/app/app.js", token: token, timeout: 8) { code, data, err in
            guard code == 200, let js = String(data: data, encoding: .utf8) else {
                self.appendLog("API report: app.js -> \(code) \(err ?? "")")
                return
            }

            var found = Set<String>()
            if let re = try? NSRegularExpression(pattern: "/api/[A-Za-z0-9_\\-]+(?:/[A-Za-z0-9_\\-]+)*") {
                let ns = js as NSString
                for m in re.matches(in: js, range: NSRange(location: 0, length: ns.length)) {
                    found.insert(ns.substring(with: m.range))
                }
            }
            let paths = found.sorted()
            self.appendLog("API report: endpoints in app.js = \(paths.joined(separator: " "))")

            // "backup" exports the whole configuration, so it is never fetched here.
            let skip = ["stream", "logout", "quit", "shutdown", "restart", "reset",
                        "delete", "clear", "remove", "update", "install", "upgrade", "backup"]
            for p in paths where !skip.contains(where: { p.lowercased().contains($0) }) {
                self.fetchLocal(root: root, path: p, token: token) { code, data, err in
                    self.appendLog("API GET \(p) -> \(code) \(err ?? self.snippet(data, token: token))")
                }
            }
        }
    }

    // MARK: - Status polling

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

    // MARK: - Background keep-alive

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

// MARK: - UI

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
                        Text("پراکسی خاموش است یا هنوز حسابی اضافه نشده")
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

                Button("API") {
                    coreManager.showDiagnostics = true
                    coreManager.runAPIReport()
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
                            UIPasteboard.general.string = coreManager.fullReport()
                            copiedAlert = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                copiedAlert = false
                            }
                        }
                        .font(.caption2)
                    }
                    ScrollView {
                        Text(coreManager.fullReport())
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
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

        // Raw string: backslashes are literal, interpolation is \#( ).
        let injectionJS = #"""
        (function() {
            const tok = \#(tokenJSON);
            function report(msg) {
                try {
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.diag) {
                        window.webkit.messageHandlers.diag.postMessage(String(msg));
                    }
                } catch (e) {}
            }
            function isLocal(u) {
                return u.startsWith('/') || u.includes('127.0.0.1') || u.includes('localhost');
            }
            function pathOf(u) {
                try { return new URL(u, location.href).pathname; } catch (e) { return u; }
            }

            const origFetch = window.fetch;
            window.fetch = async function(input, init) {
                const reqUrl = (typeof input === 'string') ? input : (input && input.url ? input.url : String(input || ''));
                const method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();

                // The dashboard page decides whether to show its login form from
                // GET /api/session, which only knows the panel-password session.
                // Every other API call is authorized by the X-Local-Token header,
                // so inside this app the local token counts as being signed in.
                if (tok && method === 'GET' && pathOf(reqUrl) === '/api/session') {
                    report('SHIM GET /api/session -> authenticated via local token');
                    return new Response(
                        JSON.stringify({ app_only: true, authenticated: true, login_required: false }),
                        { status: 200, headers: { 'Content-Type': 'application/json' } }
                    );
                }

                const nextInit = Object.assign({}, init || {});
                const headers = new Headers(nextInit.headers || (input && input.headers ? input.headers : undefined));
                if (tok && isLocal(reqUrl)) {
                    headers.set('X-Local-Token', tok);
                }
                nextInit.headers = headers;
                nextInit.credentials = 'include';
                const resp = await origFetch.call(this, input, nextInit);
                try {
                    const ct = resp.headers.get('content-type') || '';
                    if (!ct.includes('event-stream') && (reqUrl.includes('/api/') || !resp.ok)) {
                        resp.clone().text().then(function(t) {
                            var s = String(t).slice(0, 180);
                            if (tok) { s = s.split(tok).join('***'); }
                            report('FETCH ' + method + ' ' + resp.status + ' ' + reqUrl + ' -> ' + s);
                        }).catch(function() {});
                    }
                } catch (e) {}
                return resp;
            };

            // EventSource cannot send headers, so replace it with a fetch-based one.
            class HeaderEventSource {
                constructor(url) {
                    this.url = url;
                    this.readyState = 0;
                    this.onmessage = null;
                    this.onerror = null;
                    this.onopen = null;
                    this._ctl = new AbortController();
                    this._run();
                }
                async _run() {
                    try {
                        const resp = await window.fetch(this.url, {
                            signal: this._ctl.signal,
                            headers: { 'Accept': 'text/event-stream' }
                        });
                        if (!resp.ok || !resp.body) { throw new Error('status ' + resp.status); }
                        this.readyState = 1;
                        if (this.onopen) { this.onopen({}); }
                        const reader = resp.body.getReader();
                        const dec = new TextDecoder();
                        let buf = '';
                        for (;;) {
                            const r = await reader.read();
                            if (r.done) { break; }
                            buf += dec.decode(r.value, { stream: true });
                            let idx;
                            while ((idx = buf.indexOf('\n\n')) >= 0) {
                                const chunk = buf.slice(0, idx);
                                buf = buf.slice(idx + 2);
                                const data = chunk.split('\n')
                                    .filter(function(l) { return l.startsWith('data:'); })
                                    .map(function(l) { return l.slice(5).replace(/^ /, ''); })
                                    .join('\n');
                                if (data && this.onmessage) { this.onmessage({ data: data }); }
                            }
                        }
                        throw new Error('closed');
                    } catch (e) {
                        if (this._ctl.signal.aborted) { return; }
                        this.readyState = 0;
                        if (this.onerror) { this.onerror({}); }
                        var self = this;
                        setTimeout(function() {
                            if (!self._ctl.signal.aborted) { self._run(); }
                        }, 3000);
                    }
                }
                close() {
                    this._ctl.abort();
                    this.readyState = 2;
                }
            }
            window.EventSource = HeaderEventSource;
        })();
        """#

        let script = WKUserScript(source: injectionJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        contentController.addUserScript(script)
        config.userContentController = contentController

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }

        var request = URLRequest(url: url)
        if !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-Local-Token")
        }
        webView.load(request)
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

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            coreManager.appendLog("WebView navigation failed: \(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            coreManager.appendLog("WebView load failed: \(error.localizedDescription)")
        }
    }
}
