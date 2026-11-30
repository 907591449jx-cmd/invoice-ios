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
        // 前端把导出文件转成 base64 走这里存盘，比依赖 WKDownload 更可靠（低版本也生效）
        config.userContentController.add(context.coordinator, name: "saveFile")
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.scrollView.bounces = false
        wv.navigationDelegate = context.coordinator
        if let url = URL(string: "http://127.0.0.1:8766/") {
            // 装新包必须跑新 HTML：清缓存 + 强制忽略本地缓存。
            // 否则老页面会被 WKWebView 缓存继续执行（改完像没生效、处理完还跑秒）。
            URLCache.shared.removeAllCachedResponses()
            wv.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    /// 处理导出下载：WKWebView 默认不接管 Content-Disposition 附件，
    /// 不实现这里点「导出 Excel」会没有任何反应。
    class Coordinator: NSObject, WKNavigationDelegate, WKDownloadDelegate, WKScriptMessageHandler {
        private var destination: URL?
        private var retryCount = 0

        /// 前端 postMessage({name, data: base64}) → 写 Documents 并弹分享面板
        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.name == "saveFile",
                  let body = message.body as? [String: Any],
                  let name = body["name"] as? String,
                  let b64 = body["data"] as? String,
                  let data = Data(base64Encoded: b64), !data.isEmpty else { return }
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let safeName = name.replacingOccurrences(of: "/", with: "_")
            let url = dir.appendingPathComponent(safeName)
            guard (try? data.write(to: url)) != nil else { return }
            presentShare(url)
        }

        /// 弹出系统分享面板（可存到「文件」或直接发给别人）
        private func presentShare(_ url: URL) {
            DispatchQueue.main.async {
                guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                      let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene.windows.first?.rootViewController else { return }
                var top = root
                while let presented = top.presentedViewController { top = presented }
                let ac = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                ac.popoverPresentationController?.sourceView = top.view
                ac.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX,
                                                                     y: top.view.bounds.maxY - 80,
                                                                     width: 1, height: 1)
                top.present(ac, animated: true)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if #available(iOS 14.5, *), navigationAction.shouldPerformDownload {
                decisionHandler(.download)
            } else {
                decisionHandler(.allow)
            }
        }

        /// 冷启动时本地服务器（NWListener）尚未就绪，首次 load 会连接失败。
        /// 之前没有失败回调，一次失败就永久白屏，只能退出 App 重进 —— 这里限时自动重试。
        private func retryBoot(_ webView: WKWebView) {
            retryCount += 1
            guard retryCount <= 4 else {
                let html = "<html><body style='margin:0;background:#fff;color:#333;font:16px -apple-system;display:flex;align-items:center;justify-content:center;height:100vh'>"
                    + "<div style='text-align:center'><div>启动失败，请重试</div>"
                    + "<button style='margin-top:14px;padding:10px 22px;border:0;border-radius:20px;background:#007aff;color:#fff;font-size:15px' onclick=\"location.href='http://127.0.0.1:8766/'\">重新加载</button>"
                    + "</div></body></html>"
                webView.loadHTMLString(html, baseURL: nil)
                return
            }
            let delay = Double(retryCount) * 0.4
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { webView.reload() }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            retryBoot(webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            retryBoot(webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            retryCount = 0
        }

        // MARK: - JS 弹窗代理（alert / confirm / prompt）
        //
        // 关键：设置了 uiDelegate 就必须实现这三个方法，否则原生弹窗不显示、
        // completionHandler 永不回调，JS 里 confirm() 会永久卡死 —— 表现就是
        // 按钮点了毫无反应。这里统一用 UIAlertController 显示。

        private func topVC() -> UIViewController? {
            guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return nil }
            var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
                ?? scene.windows.first?.rootViewController
            while let presented = top?.presentedViewController { top = presented }
            return top
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping () -> Void) {
            DispatchQueue.main.async {
                let ac = UIAlertController(title: nil, message: message, preferredStyle: .alert)
                ac.addAction(UIAlertAction(title: "好的", style: .default) { _ in completionHandler() })
                self.topVC()?.present(ac, animated: true) { }
            }
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (Bool) -> Void) {
            DispatchQueue.main.async {
                let ac = UIAlertController(title: nil, message: message, preferredStyle: .alert)
                ac.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
                ac.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
                self.topVC()?.present(ac, animated: true) { }
            }
        }

        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                     defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (String?) -> Void) {
            DispatchQueue.main.async {
                let ac = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
                ac.addTextField { $0.text = defaultText }
                ac.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
                ac.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                    completionHandler(ac.textFields?.first?.text)
                })
                self.topVC()?.present(ac, animated: true) { }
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
