import Foundation
import WebKit

/// 诺诺浏览器兜底：用隐藏 WKWebView 打开短链，页面自己调 getIvcDetailShow，
/// 注入 JS hook 捕获响应 JSON。浏览器带完整 JS 环境 / Cookie / Referer，
/// 源站风控按真实用户访问处理，不会像纯 HTTP POST 那样累积 403。
///
/// 与服务端 Playwright 渲染兜底同构；串行执行（gate）避免并发触发风控。
final class NuonuoBrowser: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let shared = NuonuoBrowser()

    /// 串行门：并发池里最多一条走浏览器兜底
    private let gate = DispatchSemaphore(value: 1)
    private let stateLock = NSLock()
    private var webView: WKWebView?
    private var waitSem: DispatchSemaphore?
    private var captured: [String: Any]?
    private var signaled = false

    /// 页面加载前注入，hook XHR 与 fetch，捕获接口响应体
    private static let hookJS = """
    (function(){
      function post(t){ try{ window.webkit.messageHandlers.nnCapture.postMessage(t); }catch(e){} }
      var O = XMLHttpRequest.prototype.open, S = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function(m,u){
        this.__nn = String(u||'').indexOf('getIvcDetailShow') >= 0;
        return O.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function(){
        if (this.__nn) {
          this.addEventListener('loadend', function(){ try{ post(this.responseText||''); }catch(e){} });
        }
        return S.apply(this, arguments);
      };
      if (window.fetch) {
        var F = window.fetch;
        window.fetch = function(u,o){
          var nn = String((u && u.url) || u || '').indexOf('getIvcDetailShow') >= 0;
          return F.apply(this, arguments).then(function(r){
            if (nn) { try { r.clone().text().then(post); } catch(e) {} }
            return r;
          });
        };
      }
    })();
    """

    /// 同步取数：后台线程调用，主线程建 WebView，等待接口响应
    /// - Returns: getIvcDetailShow 的 JSON（status=0000 或业务错误原文）
    func fetchJSON(_ url: String, timeout: TimeInterval = 18) -> [String: Any]? {
        // 这里靠 semaphore 等主线程回调，主线程自己调用会死锁。
        // 正常只在 Router 的后台 worker 里触发；万一从主线程进来就放弃兜底。
        guard !Thread.isMainThread, let target = URL(string: url) else { return nil }

        gate.wait()
        defer { gate.signal() }

        stateLock.lock()
        captured = nil
        signaled = false
        let sem = DispatchSemaphore(value: 0)
        waitSem = sem
        stateLock.unlock()

        let build = {
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore = .default()
            cfg.userContentController.add(self, name: "nnCapture")
            cfg.userContentController.addUserScript(
                WKUserScript(source: NuonuoBrowser.hookJS,
                             injectionTime: .atDocumentStart, forMainFrameOnly: false))
            let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: cfg)
            wv.navigationDelegate = self
            self.webView = wv
            wv.load(URLRequest(url: target, timeoutInterval: timeout))
        }
        if Thread.isMainThread { build() } else { DispatchQueue.main.sync(execute: build) }

        _ = sem.wait(timeout: .now() + timeout)

        let cleanup = {
            self.webView?.stopLoading()
            self.webView = nil
        }
        if Thread.isMainThread { cleanup() } else { DispatchQueue.main.sync(execute: cleanup) }

        stateLock.lock()
        let result = captured
        waitSem = nil
        stateLock.unlock()
        return result
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "nnCapture", let text = message.body as? String,
              let data = text.data(using: .utf8),
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        stateLock.lock()
        if captured == nil || (j["status"] as? String) == "0000" { captured = j }
        if !signaled { signaled = true; waitSem?.signal() }
        stateLock.unlock()
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        stateLock.lock()
        if !signaled { signaled = true; waitSem?.signal() }
        stateLock.unlock()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        stateLock.lock()
        if !signaled { signaled = true; waitSem?.signal() }
        stateLock.unlock()
    }
}
