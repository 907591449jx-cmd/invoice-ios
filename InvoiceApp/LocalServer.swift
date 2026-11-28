import Foundation
import Network

struct HTTPReq {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
    var cookie: String? { headers["cookie"] }
}

struct HTTPResp {
    var status: Int = 200
    var headers: [String: String] = [:]
    var body: Data = Data()

    static func json(_ obj: Any, status: Int = 200, extra: [String: String] = [:]) -> HTTPResp {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        var h = ["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"]
        for (k, v) in extra { h[k] = v }
        return HTTPResp(status: status, headers: h, body: data)
    }

    static func data(_ d: Data, type: String, extra: [String: String] = [:]) -> HTTPResp {
        var h = ["Content-Type": type]
        for (k, v) in extra { h[k] = v }
        return HTTPResp(status: 200, headers: h, body: d)
    }

    func serialized() -> Data {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 304: reason = "Not Modified"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        default: reason = "Error"
        }
        var s = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "Content-Length: \(body.count)\r\n"
        s += "Connection: close\r\n\r\n"
        var out = Data(s.utf8)
        out.append(body)
        return out
    }
}

class LocalServer {
    private var listener: NWListener?
    // 并发队列：大文件下载/转图不会阻塞状态轮询（串行时 UI 会假死）
    private let queue = DispatchQueue(label: "com.jiangfeng.jizhang.serve", qos: .userInitiated, attributes: .concurrent)
    let router: InvoiceRouter
    let port: UInt16

    init(port: UInt16, router: InvoiceRouter) {
        self.port = port
        self.router = router
    }

    func start() {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: port)!
        )
        let l = try? NWListener(using: params)
        let q = queue
        l?.newConnectionHandler = { [weak self] conn in
            conn.start(queue: q)
            self?.handle(conn)
        }
        l?.start(queue: q)
        self.listener = l
    }

    private func handle(_ conn: NWConnection) {
        var buffer = Data()
        func pump() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, end, error in
                if let d = data { buffer.append(d) }
                let sep = Data("\r\n\r\n".utf8)
                if let headRange = buffer.range(of: sep), buffer.count >= headRange.upperBound {
                    let head = String(data: buffer[..<headRange.lowerBound], encoding: .utf8) ?? ""
                    var contentLength = 0
                    for line in head.components(separatedBy: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            contentLength = Int(line.split(separator: ":").dropFirst().joined().trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                    }
                    let bodyStart = headRange.upperBound
                    if buffer.count >= bodyStart + contentLength {
                        let body = Data(buffer[bodyStart..<(bodyStart + contentLength)])
                        let resp = self.router.route(self.parse(head: head, body: body))
                        let payload = resp.serialized()
                        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                }
                if end || error != nil {
                    conn.cancel()
                    return
                }
                pump()
            }
        }
        pump()
    }

    private func parse(head: String, body: Data) -> HTTPReq {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        let method = String(parts.first ?? "GET")
        let raw = String(parts.dropFirst().first ?? "/")
        var path = raw
        var query: [String: String] = [:]
        if let q = raw.firstIndex(of: "?") {
            path = String(raw[..<q])
            for pair in raw[raw.index(after: q)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    query[String(kv[0])] = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                }
            }
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let i = line.firstIndex(of: ":") {
                headers[String(line[..<i]).lowercased()] = String(line[line.index(after: i)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return HTTPReq(method: method, path: path, query: query, headers: headers, body: body)
    }
}
