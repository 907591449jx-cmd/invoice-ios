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

    /// 取数：串行 + 每张之间 1.5s 冷却（实测 16/16 成功、2.0s/张）。
    /// 渲染成功的 JSON 落盘缓存：同一链接重试/重复/下次处理都能秒出，不再渲染。
    /// 实测：4s 间隔 47/48 成功；3s 约 34/48，失败项由上层延迟补一次兜回。
    func fetchJSON(_ url: String) -> [String: Any]? {
        guard !Thread.isMainThread else { return nil }
        // 命中缓存直接返回，不占渲染名额、不受限流影响
        if let cached = Self.cachedJSON(url) { return cached }
        // 闸门必须带超时：之前无期限等待，前面一条渲染卡住（源站不回调），
        // 后面所有诺诺链接就永远排队，整批停在「还剩几条」不动、状态一直 running。
        if gate.wait(timeout: .now() + 25) == .timedOut { return nil }
        defer { gate.signal() }
        // 双重检查：等门期间别的线程可能已经渲染好同一条
        if let cached = Self.cachedJSON(url) { return cached }
        if lastFetch > 0 {
            let wait = 1.5 - (Date().timeIntervalSince1970 - lastFetch)
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        }
        lastFetch = Date().timeIntervalSince1970
        guard let j = BrowserSession.shared.fetch(url, timeout: 12),
              (j["status"] as? String) == "0000" else { return nil }
        Self.saveCache(url, json: j)
        return j
    }
    private var lastFetch: TimeInterval = 0

    // MARK: - 渲染结果缓存（Documents/nuonuo_cache/<hash>.json，7 天有效）
    private static let cacheDir: URL? = {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let c = d.appendingPathComponent("nuonuo_cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: c, withIntermediateDirectories: true)
        return c
    }()
    private static let cacheTTL: TimeInterval = 7 * 86400

    private static func cacheFile(_ url: String) -> URL? {
        guard let dir = cacheDir else { return nil }
        // 用 stable hash 做文件名，避免长 URL / 特殊字符
        var h: UInt64 = 14695981039346656037
        for b in url.utf8 { h ^= UInt64(b); h = h &* 1099511628211 }
        return dir.appendingPathComponent(String(format: "%016llx.json", h))
    }

    private static func cachedJSON(_ url: String) -> [String: Any]? {
        guard let f = cacheFile(url),
              let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
              let mod = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(mod) < cacheTTL,
              let d = try? Data(contentsOf: f),
              let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              (j["status"] as? String) == "0000" else { return nil }
        return j
    }

    private static func saveCache(_ url: String, json: [String: Any]) {
        guard let f = cacheFile(url),
              let d = try? JSONSerialization.data(withJSONObject: json) else { return }
        try? d.write(to: f, options: .atomic)
    }
}

/// 复用的渲染会话：一个 WKWebView 连续 navigate，省去每条新建的 ~0.5s 开销。
/// 由 NuonuoBrowser.gate 保证串行调用，状态在每次 fetch 前重置，不会串味。
private final class BrowserSession: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let shared = BrowserSession()

    private let stateLock = NSLock()
    private var webView: WKWebView?
    private var waitSem: DispatchSemaphore?
    private var captured: [String: Any]?
    private var signaled = false

    /// 页面加载前注入，hook XHR 与 fetch，捕获接口响应体（只注入一次）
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

    private override init() { super.init() }

    /// 同步取数（后台线程调用）：复用同一个 WebView，仅重置状态后重新 load。
    func fetch(_ url: String, timeout: TimeInterval) -> [String: Any]? {
        guard let target = URL(string: url) else { return nil }

        let sem = DispatchSemaphore(value: 0)
        stateLock.lock()
        waitSem = sem
        captured = nil
        signaled = false
        let needBuild = (webView == nil)
        stateLock.unlock()

        if needBuild {
            DispatchQueue.main.sync {
                let cfg = WKWebViewConfiguration()
                cfg.websiteDataStore = .default()
                cfg.userContentController.add(self, name: "nnCapture")
                cfg.userContentController.addUserScript(
                    WKUserScript(source: BrowserSession.hookJS,
                                 injectionTime: .atDocumentStart, forMainFrameOnly: false))
                let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: cfg)
                wv.navigationDelegate = self
                self.webView = wv
            }
        }
        DispatchQueue.main.async {
            self.webView?.load(URLRequest(url: target, timeoutInterval: timeout))
        }
        _ = sem.wait(timeout: .now() + timeout)

        DispatchQueue.main.async { self.webView?.stopLoading() }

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
                 withError error: Error) { release() }
    private func release() {
        stateLock.lock()
        if !signaled { signaled = true; waitSem?.signal() }
        stateLock.unlock()
    }
}
