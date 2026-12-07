import Foundation
import Network
import GrannyCore

/// Local HTTP endpoint the browser extension talks to.
/// GET /decide?url=…&title=…  -> verdict JSON, requires X-Granny-Token.
/// GET /status, GET /health.
final class DecisionServer {
    private let engine: DecisionEngine
    private let token: String
    private let port: UInt16

    /// Request-size guards: one read chunk, and the largest body accepted
    /// before the connection is dropped.
    private static let maxRequestChunk = 65536
    private static let maxRequestBytes = 131072
    private static let maxBindRetries = 10
    private static let bindRetryDelay: TimeInterval = 0.3
    private let stateProvider: () -> (DayState, Phase)
    /// The enforcement truth: the phase minus a running pomodoro break. The
    /// server is the single decision source, so the lift is answered here -
    /// a break that clears the hosts but leaves Facebook blocked by the
    /// extension would be incoherent.
    private let enforcementProvider: () -> Bool
    private let onWarnContinued: ((String, String, [String]) -> Void)?
    private let onError: (() -> Void)?
    private let queue = DispatchQueue(label: "io.github.happyvoxel.granny.decision-server", qos: .userInitiated)
    private var listener: NWListener?
    private var stopped = false
    private var retryCount = 0

    init(
        engine: DecisionEngine,
        token: String,
        port: UInt16,
        stateProvider: @escaping () -> (DayState, Phase),
        enforcementProvider: @escaping () -> Bool,
        onWarnContinued: ((String, String, [String]) -> Void)? = nil,
        onError: (() -> Void)? = nil
    ) {
        self.engine = engine
        self.token = token
        self.port = port
        self.stateProvider = stateProvider
        self.enforcementProvider = enforcementProvider
        self.onWarnContinued = onWarnContinued
        self.onError = onError
    }

    func start() throws {
        guard NWEndpoint.Port(rawValue: port) != nil else {
            throw NSError(domain: "granny", code: 1, userInfo: [NSLocalizedDescriptionKey: "bad port"])
        }
        try queue.sync {
            stopped = false
            retryCount = 0
            try startListenerLocked()
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            listener?.cancel()
            listener = nil
        }
    }

    /// Binds on `queue`. `NWListener` reports `EADDRINUSE` asynchronously via
    /// `stateUpdateHandler`, so a handover while a previous granny is still
    /// exiting retries briefly before surfacing `onError`.
    private func startListenerLocked() throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener, !self.stopped else { return }
            switch state {
            case .ready:
                self.retryCount = 0
            case .failed:
                listener.cancel()
                self.listener = nil
                if self.retryCount < Self.maxBindRetries {
                    self.retryCount += 1
                    self.queue.asyncAfter(deadline: .now() + Self.bindRetryDelay) { [weak self] in
                        guard let self, !self.stopped else { return }
                        try? self.startListenerLocked()
                    }
                } else {
                    self.onError?()
                }
            default:
                break
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestChunk) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                Task { await self.respond(connection: connection, head: head) }
            } else if error != nil || isComplete || buffer.count > Self.maxRequestBytes {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(connection: NWConnection, head: String) async {
        let lines = head.split(separator: "\r\n", omittingEmptySubsequences: false).map(String.init)
        guard let requestLine = lines.first else { connection.cancel(); return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { connection.cancel(); return }
        let method = String(parts[0])
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        let path = String(target.split(separator: "?").first ?? "")

        // Pairing endpoint for the browser extension: tokenless on loopback,
        // hands out the local token so users never paste it. The token only
        // gates decision queries - unlocking stays in the app UI. Only a
        // loopback Host is answered: a page using DNS rebinding to 127.0.0.1
        // must not be able to read the token.
        if method == "GET", path == "/hello" {
            let host = (headers["host"] ?? "").lowercased()
            // Exact loopback names only: a prefix check lets a DNS-rebound
            // "127.0.0.1.attacker.com" read the token. Strip the port, keeping
            // a bracketed IPv6 literal whole.
            let hostname: String
            if let bracket = host.firstIndex(of: "]") {
                hostname = String(host[...bracket])
            } else {
                hostname = String(host.split(separator: ":").first ?? "")
            }
            let loopback = hostname == "127.0.0.1" || hostname == "localhost" || hostname == "[::1]"
            guard loopback else {
                send(connection, status: 403, json: ["error": "loopback only"])
                return
            }
            send(connection, status: 200, json: [
                "ok": true,
                "port": Int(port),
                "token": token,
            ])
            return
        }

        guard headers["x-granny-token"] == token else {
            send(connection, status: 401, json: ["error": "invalid token"])
            return
        }

        switch (method, path) {
        case ("GET", "/health"):
            send(connection, status: 200, json: ["ok": true])
        case ("GET", "/status"):
            let (state, phase) = stateProvider()
            send(connection, status: 200, json: [
                "phase": phase.rawValue,
                "blocksActive": enforcementProvider(),
                "dayOff": state.dayOff,
                "tasks": state.tasks.map { ["title": $0.title, "done": $0.done] },
            ])
        case ("GET", "/decide"):
            let (state, phase) = stateProvider()
            if !enforcementProvider() {
                // A running break is a holiday: no rules verdict, no context
                // dance, no model tier, no cache write - every kind of URL,
                // shorts included, gets a plain allow, in the same four-key
                // wire format, so the extension needs no change. When the
                // phase wants no blocks either, the phase is what lifted
                // them, and the reason says so exactly as the rules would.
                let lifted = phase.blocksActive
                send(connection, status: 200, json: [
                    "action": DecisionAction.allow.rawValue,
                    "message": "",
                    "reason": lifted ? "pomodoro break" : "phase \(phase.rawValue)",
                    "source": lifted ? "break" : "rules",
                ])
                return
            }
            let query = parseQuery(target)
            let context = PageContext(
                url: query["url"] ?? "",
                title: query["title"],
                channel: query["channel"],
                description: query["description"],
                kind: query["kind"])
            let force = query["force"] == "1" || query["force"] == "true"
            let decision = await engine.decide(
                context: context, tasks: state.tasks, phase: phase, force: force)
            send(connection, status: 200, json: [
                "action": decision.action.rawValue,
                "message": decision.message ?? "",
                "reason": decision.reason,
                "source": decision.source,
            ])
        case ("GET", "/warn-continued"), ("POST", "/warn-continued"):
            let query = parseQuery(target)
            let url = query["url"] ?? ""
            let title = query["title"] ?? ""
            let (state, _) = stateProvider()
            let openTaskIDs = state.tasks.filter { !$0.done }.map(\.id)
            onWarnContinued?(url, title, openTaskIDs)
            send(connection, status: 200, json: ["ok": true])
        default:
            send(connection, status: 404, json: ["error": "not found"])
        }
    }

    private func send(_ connection: NWConnection, status: Int, json: [String: Any]) {
        guard let body = JSON.data(from: json) else { connection.cancel(); return }
        let reason = status == 200 ? "OK" : (status == 401 ? "Unauthorized" : "Not Found")
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var data = Data(head.utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
