import Foundation
import Network

public enum LoopbackProxyStartFailure: Error, Equatable, Sendable {
    case invalidPort
    case listenerFailed(String)
    case timedOut
}

/// 回环代理的监听器与连接生命周期：只监听 127.0.0.1，管理连接注销与运行期失败。
final class LoopbackProxyListener: @unchecked Sendable {
    let port: UInt16
    var onRuntimeFailure: (@Sendable (String) -> Void)?

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: ProxyConnection] = [:]
    private let makeConnection: (NWConnection, DispatchQueue) -> ProxyConnection

    init(
        port: UInt16,
        queueLabel: String,
        makeConnection: @escaping (NWConnection, DispatchQueue) -> ProxyConnection
    ) {
        self.port = port
        self.queue = DispatchQueue(label: queueLabel)
        self.makeConnection = makeConnection
    }

    func start(timeout: TimeInterval = 3) -> Result<UInt16, LoopbackProxyStartFailure> {
        lock.lock()
        if listener != nil {
            lock.unlock()
            return .failure(.listenerFailed("代理已在运行"))
        }
        lock.unlock()

        let nwPort: NWEndpoint.Port
        if port == 0 {
            nwPort = .any
        } else {
            guard let p = NWEndpoint.Port(rawValue: port) else {
                return .failure(.invalidPort)
            }
            nwPort = p
        }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)
        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            return .failure(.listenerFailed("无法初始化本地监听：\(error.localizedDescription)"))
        }

        let state = ListenerStartState()
        let semaphore = DispatchSemaphore(value: 0)
        let configuredPort = self.port
        newListener.stateUpdateHandler = { [weak newListener, weak self] stateUpdate in
            switch stateUpdate {
            case .ready:
                let boundPort = newListener?.port?.rawValue ?? 0
                if state.resolve(.success(boundPort)) { semaphore.signal() }
            case .failed(let error):
                newListener?.cancel()
                let detail = "无法监听 127.0.0.1:\(configuredPort)：\(error.localizedDescription)"
                if state.resolve(.failure(.listenerFailed(detail))) {
                    semaphore.signal()
                } else {
                    self?.handleRuntimeListenerFailure(detail)
                }
            default:
                break
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        lock.lock()
        listener = newListener
        lock.unlock()
        newListener.start(queue: queue)

        if semaphore.wait(timeout: .now() + max(0.1, timeout)) == .timedOut {
            newListener.cancel()
            lock.lock()
            if listener === newListener { listener = nil }
            lock.unlock()
            return .failure(.timedOut)
        }

        switch state.result {
        case .success(let boundPort):
            return .success(boundPort)
        case .failure(let failure):
            lock.lock()
            if listener === newListener { listener = nil }
            lock.unlock()
            newListener.cancel()
            return .failure(failure)
        case .none:
            newListener.cancel()
            lock.lock()
            if listener === newListener { listener = nil }
            lock.unlock()
            return .failure(.timedOut)
        }
    }

    func stop() {
        lock.lock()
        let currentListener = listener
        listener = nil
        let allConnections = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        currentListener?.cancel()
        for connection in allConnections { connection.cancel() }
    }

    private func handleRuntimeListenerFailure(_ detail: String) {
        stop()
        onRuntimeFailure?(detail)
    }

    private func accept(_ connection: NWConnection) {
        let client = makeConnection(connection, queue)
        let key = ObjectIdentifier(client)
        client.onClose = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.connections.removeValue(forKey: key)
            self.lock.unlock()
        }
        lock.lock()
        connections[key] = client
        lock.unlock()
        client.start()
    }
}

private final class ListenerStartState: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false
    private var stored: Result<UInt16, LoopbackProxyStartFailure>?

    var result: Result<UInt16, LoopbackProxyStartFailure>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func resolve(_ result: Result<UInt16, LoopbackProxyStartFailure>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !settled else { return false }
        settled = true
        stored = result
        return true
    }
}

/// 单请求 HTTP/1.1 回环连接：监听状态、请求解码、100-continue、断连取消与连接收尾都在此收敛；
/// 具体代理只负责 `handleRequest` 与错误信封。
class ProxyConnection: @unchecked Sendable {
    let connection: NWConnection
    let queue: DispatchQueue
    let upstreamClient: any ProxyUpstreamClient
    var onClose: (() -> Void)?
    private var decoder = ProxyHTTPRequestDecoder()
    private var sentContinue = false
    private let stateLock = NSLock()
    private var processingTask: Task<Void, Never>?
    private var cancelled = false
    private let closeLock = NSLock()
    private var didClose = false

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        upstreamClient: any ProxyUpstreamClient
    ) {
        self.connection = connection
        self.queue = queue
        self.upstreamClient = upstreamClient
    }

    func handleRequest(_ request: ParsedProxyRequest) {
        preconditionFailure("subclass must implement handleRequest")
    }

    func sendError(status: Int, message: String) {
        preconditionFailure("subclass must implement sendError")
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receiveMore()
            case .failed, .cancelled:
                self.cancelProcessing()
                self.finishClose()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func cancel() {
        cancelProcessing()
        connection.cancel()
        finishClose()
    }

    func finishClose() {
        closeLock.lock()
        let first = !didClose
        didClose = true
        closeLock.unlock()
        guard first else { return }
        onClose?()
    }

    func setTask(_ task: Task<Void, Never>) {
        stateLock.lock()
        if cancelled {
            stateLock.unlock()
            task.cancel()
        } else {
            processingTask = task
            stateLock.unlock()
        }
    }

    func cancelProcessing() {
        stateLock.lock()
        cancelled = true
        let task = processingTask
        stateLock.unlock()
        task?.cancel()
    }

    private func receiveMore() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                self.closeFromPeer()
                return
            }
            switch self.decoder.append(data ?? Data()) {
            case .incomplete(let expectContinue):
                if expectContinue && !self.sentContinue {
                    self.sentContinue = true
                    self.connection.send(
                        content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                        completion: .contentProcessed { _ in }
                    )
                }
                if isComplete {
                    self.closeFromPeer()
                } else {
                    self.receiveMore()
                }
            case .complete(let request):
                self.decoder = ProxyHTTPRequestDecoder()
                self.handleRequest(request)
            case .badRequest(let status, let message):
                self.decoder = ProxyHTTPRequestDecoder()
                self.sendError(status: status, message: message)
            }
        }
    }

    private func closeFromPeer() {
        cancelProcessing()
        connection.cancel()
        finishClose()
    }

    /// 请求解析完成后继续保持一次 receive：对端关闭（FIN / RST）时立刻取消上游任务。
    func watchForDisconnect() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                self.cancelProcessing()
                return
            }
            self.watchForDisconnect()
        }
    }

    func sendAsync(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func finishAfterResponse() {
        connection.send(
            content: nil,
            contentContext: .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] _ in
                guard let self else { return }
                self.connection.cancel()
                self.finishClose()
            }
        )
    }
}
