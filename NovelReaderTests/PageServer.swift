import Foundation
import Network

/// Answers every GET on loopback with the page `page` makes of its path, and remembers what
/// it was asked for. A page put at a path with `serve` goes ahead of that.
final class PageServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "PageServer")
    private let listener: NWListener
    private let page: @Sendable (String) -> String
    private var paths: [String] = []
    private var pages: [String: String] = [:]

    var address: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)" }
    var asked: [String] { queue.sync { paths } }

    init(page: @escaping @Sendable (String) -> String = { _ in "" }) throws {
        self.page = page
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] in self?.answer($0) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    func stop() { listener.cancel() }

    func serve(_ html: String, at path: String = "/") -> URL {
        queue.sync { pages[path] = html }
        return URL(string: address + path)!
    }

    private func answer(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, _, _ in
            let words = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ", maxSplits: 2)
            guard words.count > 1 else { return connection.cancel() }
            let path = String(words[1])
            paths.append(path)
            let body = Data((pages[path] ?? page(path)).utf8)
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"
                + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
