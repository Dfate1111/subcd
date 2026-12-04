import Foundation
import Network

/// 端口分配。两端各自监听一个，往对方那个发。
enum BusRoute {
    /// 主 App 监听：扩展往这里连。
    static let appListen: UInt16 = 47571
    /// 扩展监听：主 App 往这里连（下发配置用）。
    static let extListen: UInt16 = 47572
    /// 本端要发往的端口，0 表示还没定。
    static var peerPort: UInt16 = 0
}

/// 127.0.0.1 上的本地 TCP 通道，属于「能不用就不用，但必须有一条能通」的兜底。
///
/// 为什么需要它：ReplayKit 广播扩展是 rpd 启动的独立进程，跑在自己的沙箱里。
/// 没有 App Group 时 Darwin 通知可能被静默丢弃——表现就是主 App 一个字节都收
/// 不到，画中画永远 NO SIG。而 127.0.0.1 的出站连接是这个扩展保证可用的能力
/// （它的本职就是往服务器推流），loopback 也不触发 Local Network 权限，
/// 不需要任何 entitlement，所以这条通道在免证书场景下是稳的。
///
/// 协议：一行一条，`kind|payload`，以 \n 结尾。payload 内部允许再出现 |。
final class BusTCP {

    static let shared = BusTCP()

    private let queue = DispatchQueue(label: "subcd.tcp", qos: .utility)
    private var listener: NWListener?
    private var serverPort: UInt16 = 0
    private var connections: [NWConnection] = []
    private var buffers: [ObjectIdentifier: String] = [:]
    private var clients: [UInt16: NWConnection] = [:]
    private var pending: [UInt16: [Data]] = [:]
    private var handler: ((String) -> Void)?

    private init() {}

    // MARK: - 服务端

    /// 起监听。同一个端口重复调用会被忽略（扩展重新开始采集时 SampleHandler
    /// 是新实例，但进程还是那个进程）。
    static func startServer(port: UInt16, handler: @escaping (String) -> Void) {
        shared.handler = handler
        if shared.serverPort == port, shared.listener != nil { return }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredInterfaceType = .loopback
        params.acceptLocalOnly = true
        guard let p = NWEndpoint.Port(rawValue: port),
              let l = try? NWListener(using: params, on: p) else { return }

        shared.listener?.cancel()
        shared.listener = l
        shared.serverPort = port
        l.newConnectionHandler = { conn in shared.accept(conn) }
        l.start(queue: shared.queue)
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        connections.append(conn)
        read(conn)
    }

    private func read(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isDone, err in
            let key = ObjectIdentifier(conn)
            if let data, !data.isEmpty, let chunk = String(data: data, encoding: .utf8) {
                // 一次 receive 可能切在一条消息的中间，按 \n 攒够再派发。
                var buf = (self.buffers[key] ?? "") + chunk
                while let nl = buf.firstIndex(of: "\n") {
                    let line = String(buf[buf.startIndex..<nl])
                    buf = String(buf[buf.index(after: nl)...])
                    if !line.isEmpty { self.handler?(line) }
                }
                self.buffers[key] = buf.count > 16384 ? "" : buf
            }
            if isDone || err != nil {
                self.buffers[key] = nil
                self.connections.removeAll { $0 === conn }
                return
            }
            self.read(conn)
        }
    }

    // MARK: - 客户端

    static func send(_ line: String, port: UInt16) {
        guard port != 0, let d = (line + "\n").data(using: .utf8) else { return }
        shared.enqueue(d, port: port)
    }

    private func enqueue(_ data: Data, port: UInt16) {
        queue.async {
            if let c = self.clients[port], c.state == .ready {
                c.send(content: data, completion: .contentProcessed { _ in })
                return
            }
            var q = self.pending[port] ?? []
            q.append(data)
            // 对端没起来时最多攒 40 条（约 8 秒的指标），别无限涨。
            if q.count > 40 { q.removeFirst() }
            self.pending[port] = q
            if self.clients[port] == nil { self.connect(port) }
        }
    }

    private func connect(_ port: UInt16) {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        guard let p = NWEndpoint.Port(rawValue: port) else { return }
        let c = NWConnection(to: .hostPort(host: "127.0.0.1", port: p), using: params)
        clients[port] = c
        c.stateUpdateHandler = { st in
            switch st {
            case .ready:
                self.queue.async {
                    for d in self.pending[port] ?? [] {
                        c.send(content: d, completion: .contentProcessed { _ in })
                    }
                    self.pending[port] = []
                }
            case .failed, .cancelled:
                self.queue.async { [weak self] in
                    guard let self else { return }
                    if self.clients[port] === c { self.clients[port] = nil }
                }
                c.stateUpdateHandler = nil
            default:
                break
            }
        }
        c.start(queue: queue)
    }
}
