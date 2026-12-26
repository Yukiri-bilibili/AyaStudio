import Foundation
import Network

/// 极简 HTTP/1.1 服务器：只服务 App 内置的静态资源，绑定在 127.0.0.1。
///
/// 它存在的唯一理由：Aya Studio 的 WASM 是 pthreads 构建，必须拿到 SharedArrayBuffer，
/// 而 WebKit 只在 crossOriginIsolated 的页面里放出 SharedArrayBuffer。
/// 要变成 crossOriginIsolated，页面必须由"带 COOP/COEP 响应头"的 HTTP(S) 源提供，
/// `file://` 和 `loadFileURL` 永远做不到，所以这里塞了一个本地源。
final class LocalHTTPServer {

    // MARK: - 配置

    private let root: URL
    private let userDirectory: URL?
    private let injectScript: String
    private let queue = DispatchQueue(label: "aya.http", qos: .userInitiated, attributes: .concurrent)
    private var listener: NWListener?

    private(set) var port: UInt16 = 0
    var baseURL: URL? {
        guard port > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/")
    }

    private static let chunkSize = 1 << 20          // 1MB
    private static let streamThreshold = 4 << 20    // 超过 4MB 走流式发送
    private static let maxHeaderBytes = 64 * 1024

    init(root: URL, userDirectory: URL?, injectScript: String) {
        self.root = root
        self.userDirectory = userDirectory
        self.injectScript = injectScript
    }

    // MARK: - 生命周期

    func start(completion: @escaping (Result<UInt16, Error>) -> Void) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.acceptLocalOnly = true
        // 只监听回环地址，避免触发 iOS 的"本地网络"权限弹窗
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        var created: NWListener?
        do {
            created = try NWListener(using: params, on: .any)
        } catch {
            let fallback = NWParameters.tcp
            fallback.allowLocalEndpointReuse = true
            fallback.acceptLocalOnly = true
            created = try? NWListener(using: fallback, on: .any)
        }
        guard let listener = created else {
            completion(.failure(NSError(domain: "aya.http", code: -10,
                                        userInfo: [NSLocalizedDescriptionKey: "无法创建本地监听端口"])))
            return
        }

        self.listener = listener

        let lock = NSLock()
        var settled = false
        func finish(_ result: Result<UInt16, Error>) {
            lock.lock()
            let alreadyDone = settled
            settled = true
            lock.unlock()
            guard !alreadyDone else { return }
            DispatchQueue.main.async { completion(result) }
        }

        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                let value = listener.port?.rawValue ?? 0
                self?.port = value
                finish(.success(value))
            case .failed(let error):
                finish(.failure(error))
            case .cancelled:
                finish(.failure(NSError(domain: "aya.http", code: -11,
                                        userInfo: [NSLocalizedDescriptionKey: "本地服务器被取消"])))
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        listener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    // MARK: - 请求读取

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        readRequest(connection, buffer: Data())
    }

    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var data = buffer
            if let chunk { data.append(chunk) }

            if data.count > Self.maxHeaderBytes {
                connection.cancel()
                return
            }
            if let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(to: data.subdata(in: 0..<headerEnd.lowerBound), on: connection)
                return
            }
            if error != nil || isComplete {
                connection.cancel()
                return
            }
            self.readRequest(connection, buffer: data)
        }
    }

    // MARK: - 路由

    private func respond(to head: Data, on connection: NWConnection) {
        guard let text = String(data: head, encoding: .utf8) else {
            connection.cancel()
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            connection.cancel()
            return
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            connection.cancel()
            return
        }
        let method = String(parts[0]).uppercased()
        var path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { headers[key] = value }
        }

        if let query = path.firstIndex(of: "?") {
            path = String(path[path.startIndex..<query])
        }
        if let decoded = path.removingPercentEncoding { path = decoded }

        guard method == "GET" || method == "HEAD" else {
            send(status: 405, headers: ["Content-Type": "text/plain; charset=utf-8"],
                 body: Data("method not allowed".utf8), on: connection)
            return
        }

        switch path {
        case "/__aya/ios-shim.js":
            send(status: 200,
                 headers: ["Content-Type": "text/javascript; charset=utf-8", "Cache-Control": "no-store"],
                 body: Data(injectScript.utf8), on: connection)
            return
        default:
            break
        }

        if path.hasPrefix("/user/"), let userDirectory {
            let name = String(path.dropFirst("/user/".count))
            let file = userDirectory.appendingPathComponent((name as NSString).lastPathComponent)
            sendFile(at: file, headers: headers, on: connection)
            return
        }

        var relative = path.hasPrefix("/") ? String(path.dropFirst()) : path
        if relative.isEmpty { relative = "index.html" }
        let file = root.appendingPathComponent(relative).standardizedFileURL
        guard file.path.hasPrefix(root.standardizedFileURL.path) else {
            send(status: 403, headers: [:], body: Data("forbidden".utf8), on: connection)
            return
        }
        var target = file
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue {
            target = target.appendingPathComponent("index.html")
        }
        // 原始压缩包里没有 welcome.html，而 Qt 的开始页 iframe 会去要它，
        // 缺了就是一个 "not found" 页面。这里用自带的欢迎页兜底。
        if !FileManager.default.fileExists(atPath: target.path), relative == "welcome.html" {
            let fallback = root.appendingPathComponent("inject/welcome.html")
            if FileManager.default.fileExists(atPath: fallback.path) {
                target = fallback
            }
        }
        guard FileManager.default.fileExists(atPath: target.path) else {
            send(status: 404, headers: ["Content-Type": "text/plain; charset=utf-8"],
                 body: Data("not found: \(target.lastPathComponent)".utf8), on: connection)
            return
        }
        sendFile(at: target, headers: headers, on: connection)
    }

    // MARK: - 文件响应

    private func sendFile(at url: URL, headers: [String: String], on connection: NWConnection) {
        let ext = url.pathExtension.lowercased()
        let contentType = Self.mimeType(for: ext)

        // HTML 需要注入垫片脚本（原生侧同时也用 WKUserScript 注入，二者幂等）
        if ext == "html" || ext == "htm" {
            guard let raw = try? Data(contentsOf: url) else {
                send(status: 500, headers: [:], body: Data("read failed".utf8), on: connection)
                return
            }
            let body = Self.injectingShim(into: raw)
            send(status: 200,
                 headers: ["Content-Type": contentType, "Cache-Control": "no-cache"],
                 body: body, on: connection)
            return
        }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue else {
            send(status: 404, headers: [:], body: Data("not found".utf8), on: connection)
            return
        }

        // Range 支持：Safari/WKWebView 在拉大文件时会用 Range 探测或续传
        var start = 0
        var end = max(0, size - 1)
        var partial = false
        if let raw = headers["range"], raw.hasPrefix("bytes=") {
            let spec = raw.dropFirst("bytes=".count).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                let first = bounds[0].trimmingCharacters(in: .whitespaces)
                let second = bounds[1].trimmingCharacters(in: .whitespaces)
                if first.isEmpty, let tail = Int(second) {
                    start = max(0, size - tail)
                    partial = true
                } else if let s = Int(first), s < size {
                    start = s
                    if let e = Int(second), e >= s { end = min(e, size - 1) }
                    partial = true
                }
            }
            if partial, start > end {
                send(status: 416, headers: ["Content-Range": "bytes */\(size)"], body: Data(), on: connection)
                return
            }
        }
        if size == 0 {
            send(status: 200, headers: ["Content-Type": contentType], body: Data(), on: connection)
            return
        }

        let length = end - start + 1
        var responseHeaders = baseHeaders()
        responseHeaders["Content-Type"] = contentType
        responseHeaders["Content-Length"] = String(length)
        responseHeaders["Connection"] = "close"
        responseHeaders["Cache-Control"] = Self.cacheControl(for: ext)
        if partial {
            responseHeaders["Content-Range"] = "bytes \(start)-\(end)/\(size)"
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            send(status: 500, headers: [:], body: Data("open failed".utf8), on: connection)
            return
        }
        if start > 0 {
            do { try handle.seek(toOffset: UInt64(start)) } catch {
                try? handle.close()
                connection.cancel()
                return
            }
        }

        let head = Self.httpHead(status: partial ? 206 : 200, headers: responseHeaders)
        connection.send(content: Data(head.utf8), completion: .contentProcessed { error in
            if error != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            self.pump(handle: handle, remaining: length, on: connection)
        })
    }

    /// 分块推送，每块等上一次发送完成，避免 245MB 直接把内存打爆
    private func pump(handle: FileHandle, remaining: Int, on connection: NWConnection) {
        guard remaining > 0 else {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let want = min(Self.chunkSize, remaining)
        let chunk: Data?
        do {
            chunk = try handle.read(upToCount: want)
        } catch {
            try? handle.close()
            connection.cancel()
            return
        }
        guard let chunk, !chunk.isEmpty else {
            try? handle.close()
            connection.cancel()
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            self?.pump(handle: handle, remaining: remaining - chunk.count, on: connection)
        })
    }

    private func send(status: Int, headers: [String: String], body: Data, on connection: NWConnection) {
        var merged = baseHeaders()
        for (key, value) in headers { merged[key] = value }
        merged["Content-Length"] = String(body.count)
        merged["Connection"] = "close"
        if merged["Content-Type"] == nil { merged["Content-Type"] = "text/plain; charset=utf-8" }

        var payload = Data(Self.httpHead(status: status, headers: merged).utf8)
        payload.append(body)
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: - 工具

    private func baseHeaders() -> [String: String] {
        [
            // 跨域隔离三件套：有它们才有 SharedArrayBuffer
            "Cross-Origin-Opener-Policy": "same-origin",
            "Cross-Origin-Embedder-Policy": "require-corp",
            "Cross-Origin-Resource-Policy": "cross-origin",
            "Access-Control-Allow-Origin": "*",
            "Accept-Ranges": "bytes"
        ]
    }

    private static func cacheControl(for ext: String) -> String {
        switch ext {
        case "html", "htm", "js":
            return "no-cache"
        case "wasm", "data":
            // 文件名带 ?v=buildId，可以长期缓存
            return "public, max-age=31536000, immutable"
        default:
            return "public, max-age=86400"
        }
    }

    private static func httpHead(status: Int, headers: [String: String]) -> String {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 206: reason = "Partial Content"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 416: reason = "Range Not Satisfiable"
        case 500: reason = "Internal Server Error"
        default: reason = "OK"
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (key, value) in headers {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"
        return head
    }

    private static func mimeType(for ext: String) -> String {
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "wasm": return "application/wasm"
        case "data", "bin": return "application/octet-stream"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "ttf": return "font/ttf"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }

    private static func injectingShim(into data: Data) -> Data {
        let tag = Data("<script src=\"/__aya/ios-shim.js\"></script>".utf8)
        if data.range(of: tag) != nil { return data }
        guard let text = String(data: data, encoding: .utf8) else { return data }
        guard let headRange = text.range(of: "<head", options: .caseInsensitive),
              let headEnd = text.range(of: ">", range: headRange.upperBound..<text.endIndex) else {
            return tag + data
        }
        var output = text
        output.insert(contentsOf: "\n    <script src=\"/__aya/ios-shim.js\"></script>", at: headEnd.upperBound)
        return Data(output.utf8)
    }
}
