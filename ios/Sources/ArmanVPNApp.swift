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
            for _ in 0..<25 {
                let addr: String? = MobileDashboardAddress()
                if let validAddr = addr, !validAddr.isEmpty {
                    rawAddr = validAddr
                    break
                }
                Thread.sleep(forTimeInterval: 0.2)
            }
            let base = rawAddr.isEmpty ? "127.0.0.1:10820" : rawAddr
            let fullURL = base.hasPrefix("http") ? "\(base)/app/" : "http://\(base)/app/"
            DispatchQueue.main.async {
                self.dashboardURL = URL(string: fullURL)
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
            print("Background keep-alive warning: \(error)")
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var coreManager: CoreManager

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("پراکسی محلی: 127.0.0.1:10810 (SOCKS5 / HTTP)")
                    .font(.caption)
                    .bold()
                Spacer()
                Button("بارگذاری مجدد") {
                    if let url = coreManager.dashboardURL {
                        coreManager.dashboardURL = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            coreManager.dashboardURL = url
                        }
                    }
                }
                .font(.caption)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.systemGroupedBackground))

            if let url = coreManager.dashboardURL {
                DashboardWebView(url: url)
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

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
