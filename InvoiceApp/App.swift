import SwiftUI
import WebKit
import UIKit

class AppDelegate: NSObject, UIApplicationDelegate {
    let server = LocalServer(port: 8766, router: InvoiceRouter())
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        server.start()
        return true
    }
}

@main
struct InvoiceApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    var body: some View {
        WebView().ignoresSafeArea()
    }
}

struct WebView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.scrollView.bounces = false
        wv.navigationDelegate = context.coordinator
        if let url = URL(string: "http://127.0.0.1:8766/") {
            wv.load(URLRequest(url: url))
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    /// 处理导出下载：WKWebView 默认不接管 Content-Disposition 附件，
    /// 不实现这里点「导出 Excel」会没有任何反应。
    class Coordinator: NSObject, WKNavigationDelegate, WKDownloadDelegate {
        private var destination: URL?

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.shouldPerformDownload {
                if #available(iOS 14.5, *) {
                    decisionHandler(.download)
                } else {
                    decisionHandler(.cancel)
                }
            } else {
                decisionHandler(.allow)
            }
        }

        @available(iOS 14.5, *)
        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        @available(iOS 14.5, *)
        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        @available(iOS 14.5, *)
        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                      suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let url = dir.appendingPathComponent(suggestedFilename)
            try? FileManager.default.removeItem(at: url)
            destination = url
            completionHandler(url)
        }

        @available(iOS 14.5, *)
        func downloadDidFinish(_ download: WKDownload) {
            guard let url = destination else { return }
            DispatchQueue.main.async {
                guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                      let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
                let ac = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                ac.popoverPresentationController?.sourceView = root.view
                ac.popoverPresentationController?.sourceRect = CGRect(x: root.view.bounds.midX,
                                                                     y: root.view.bounds.maxY - 80,
                                                                     width: 1, height: 1)
                root.present(ac, animated: true)
            }
        }

        @available(iOS 14.5, *)
        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            destination = nil
        }
    }
}
