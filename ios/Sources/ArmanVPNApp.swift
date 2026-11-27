import SwiftUI
import WebKit
import AVFoundation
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
    @Published var proxyAddress: String = "127.0.0.1:10810"
    @Published var statusMessage: String = "در حال راه‌اندازی هسته..."
    private var audioEngine: AVAudioEngine?

    func startCore() {
        enableBackgroundKeepAlive()

        DispatchQueue.global(qos: .userInitiated).async {
            let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!.path
            var startError: NSError?
            let started = MobileStart(docsDir, true, &startError)
            if !started {
                let errText = startError?.localizedDescription ?? "خطای نامشخص"
                DispatchQueue.main.async {
                    self.statusMessage = "خطا در اجرای هسته: \(errText)"
                }
                return
            }

            var rawAddr = ""
            var token = ""
            for _ in 0..<35 {
                if rawAddr.isEmpty {
                    let validAddr = MobileDashboardAddress()
                    if !validAddr.isEmpty {
                        rawAddr = validAddr
                    }
                }
                if token.isEmpty {
                    let validToken = MobileDashboardToken()
                    if !validToken.isEmpty {
                        token = validToken
                    }
                }
                if !rawAddr.isEmpty && !token.isEmpty {
                    break
                }
                Thread.sleep(forTimeInterval: 0.2)
            }

            let liveProxy = MobileProxyAddress()
            let base = rawAddr.isEmpty ? "127.0.0.1:10820" : rawAddr
            let root = base.hasPrefix("http") ? base : "http://\(base)"
            var components = URLComponents(string: "\(root)/app/")
            if !token.isEmpty {
                components?.queryItems = [URLQueryItem(name: "token", value: token)]
            }
            let finalURL = components?.url ?? URL(string: "\(root)/app/")

            DispatchQueue.main.async {
                if !liveProxy.isEmpty {
                    self.proxyAddress = liveProxy
                }
                self.authToken = token
                self.dashboardURL = finalURL
            }
        }
    }

    func reloadDashboard() {
        let latestToken = MobileDashboardToken()
        if !latestToken.isEmpty {
            authToken = latestToken
        }
        let liveProxy = MobileProxyAddress()
        if !liveProxy.isEmpty {
            proxyAddress = liveProxy
        }
        let rawAddr = MobileDashboardAddress()
        let base = rawAddr.isEmpty ? "127.0.0.1:10820" : rawAddr
        let root = base.hasPrefix("http") ? base : "http://\(base)"
        var components = URLComponents(string: "\(root)/app/")
        if !authToken.isEmpty {
            components?.queryItems = [URLQueryItem(name: "token", value: authToken)]
        }
        let refreshedURL = components?.url ?? dashboardURL ?? URL(string: "\(root)/app/")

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
            print("Background keep-alive warning: \(error)")
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var coreManager: CoreManager

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("پراکسی محلی: \(coreManager.proxyAddress) (SOCKS5 / HTTP)")
                    .font(.caption)
                    .bold()
                Spacer()
                Button("بارگذاری مجدد") {
                    coreManager.reloadDashboard()
                }
                .font(.caption)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.systemGroupedBackground))

            if let url = coreManager.dashboardURL {
                DashboardWebView(url: url, token: coreManager.authToken)
            } else {
                Spacer()
                ProgressView(coreManager.statusMessage)
                Spacer()
            }
        }
    }
}

struct DashboardWebView: UIViewRepresentable {
    let url: URL
    let token: String

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let webView = WKWebView(frame: .zero, configuration: config)

        var request = URLRequest(url: url)
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let cookieProps: [HTTPCookiePropertyKey: Any] = [
                .domain: url.host ?? "127.0.0.1",
                .path: "/",
                .name: "token",
                .value: token
            ]
            if let cookie = HTTPCookie(properties: cookieProps) {
                config.websiteDataStore.httpCookieStore.setCookie(cookie) {
                    webView.load(request)
                }
                return webView
            }
        }

        webView.load(request)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
