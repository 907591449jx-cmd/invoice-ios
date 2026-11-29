import Foundation
import WebKit

/// 诺诺浏览器渲染：隐藏 WKWebView 打开短链，页面自己调 getIvcDetailShow，
/// 注入 JS hook 捕获响应 JSON。浏览器带完整 JS 环境 / Cookie / Referer，
/// 源站风控按真实用户访问处理，不会像纯 HTTP POST 那样累积 403。
///
/// 串行渲染（稳定优先），失败自动重试 3 次。每次请求用独立 session，
/// 避免并发共享状态互相覆盖。
final class NuonuoBrowser {
    static let shared = NuonuoBrowser()

    /// 串行门：实测 2 路并发会触发源站业务限流（「请求频繁」），
    /// 串行 0.4s/张稳定。稳定性优先，不提速。
    private let gate = DispatchSemaphore(value: 1)

    /// 取数，失败自动重试 3 次（共 4 次尝试）
    func fetchJSON(_ url: String, attempts: Int = 3) -> [String: Any]? {
        guard !Thread.isMainThread else { return nil }
        for i in 0...attempts {
            gate.wait()
            let result = BrowserSession(url: url, timeout: 12).fetch()
            gate.signal()
            if let j = result, (j["status"] as? String) == "0000" { return j }
            if i < attempts {
                // 「请求频繁」是业务限流，立刻重试只会再次被拒。
                // 实测 4s 间隔成功率 47/48，这里给足冷却时间。
                Thread.sleep(forTimeInterval: 4.0)
            }
        }
        return nil
    }
}

/// 单次渲染会话：自己的 WebView + 状态，并发之间完全隔离
private final class BrowserSession: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private let url: String
    private let timeout: TimeInterval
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

    init(url: String, timeout: TimeInterval) {
        self.url = url
        self.timeout = timeout
    }

    /// 同步取数：后台线程调用，主线程建 WebView，等待接口响应
    func fetch() -> [String: Any]? {
        guard let target = URL(string: url) else { return nil }

        let sem = DispatchSemaphore(value: 0)
        stateLock.lock()
        waitSem = sem
        stateLock.unlock()

        let build = {
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore = .default()
            cfg.userContentController.add(self, name: "nnCapture")
            cfg.userContentController.addUserScript(
                WKUserScript(source: BrowserSession.hookJS,
                             injectionTime: .atDocumentStart, forMainFrameOnly: false))
            let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: cfg)
            wv.navigationDelegate = self
            self.webView = wv
            wv.load(URLRequest(url: target, timeoutInterval: self.timeout))
        }
        DispatchQueue.main.sync(execute: build)

        _ = sem.wait(timeout: .now() + timeout)

        DispatchQueue.main.sync {
            self.webView?.stopLoading()
            self.webView = nil
        }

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
        release()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        release()
    }

    private func release() {
        stateLock.lock()
        if !signaled { signaled = true; waitSem?.signal() }
        stateLock.unlock()
    }
}
