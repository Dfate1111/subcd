import Foundation

/// 跨进程总线：Darwin 通知中心，payload 直接编码在 notification name 里。
///
/// 为什么不用 App Group 当主通道：免费 Apple ID（Personal Team）不授予
/// App Groups capability，带该 entitlement 的 profile 根本签不出来，
/// 装到手机上会直接签名失败。Darwin 通知不需要任何 entitlement，是免证书
/// 场景下唯一零权限的跨进程通道。
///
/// 两个实现细节决定了它能不能用：
/// 1. 注册时 name 传 NULL，可以收到中心上「全部」通知——这是接收端能读到
///    payload 的前提，否则它不知道完整 name 就注册不上。
/// 2. 收发都用 .deliverImmediately。默认投递模式依赖 runloop，扩展进程在
///    后台没有活跃 runloop，通知会攒着不发甚至直接丢。
enum SharedBus {

    static let root = "subcd"

    // MARK: - 发送

    /// kind: fire / cfg / metrics / active / alive / hello / wantcfg / remain。
    /// 同一条消息走两条腿：Darwin 通知 + 本地 TCP。哪条通就用哪条——
    /// Darwin 便宜但可能被扩展沙箱吞掉，TCP 稳但要多一份 socket 开销，
    /// 两边都发才能真正做到「总有一条能到」。
    static func post(_ kind: String, _ payload: String = "") {
        let name = payload.isEmpty ? "\(root).\(kind)" : "\(root).\(kind).\(payload)"
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString),
            nil,
            nil,
            true)
        let body = payload.isEmpty ? kind : "\(kind)|\(payload)"
        BusTCP.send(body, port: BusRoute.peerPort)
    }

    /// 配置下发（主 App → 扩展）。JSON 走 base64 避免 "." 与分隔符冲突。
    static func postConfig(_ cfg: CDConfig) {
        guard let data = try? JSONEncoder().encode(cfg) else { return }
        post("cfg", data.base64EncodedString())
    }

    static func postActive(_ on: Bool) {
        post("active", on ? "1" : "0")
    }

    /// 指标上报（扩展 → 主 App）。用紧凑竖线分隔而不是 JSON：
    /// 5Hz 跑 JSONEncoder 的分配开销没必要，而字符串拼接几乎不花钱。
    static func postMetrics(_ m: SharedStore.Metrics) {
        let f = { (v: Double) in String(format: "%.4f", v) }
        let parts = [
            f(m.white), f(m.diff), f(m.fgRatio), f(m.fgShift),
            f(m.audioDb), f(m.bandRatio),
            m.audioSpike ? "1" : "0",
            f(m.score),
            m.audioAlive ? "1" : "0",
            m.reason.isEmpty ? "-" : m.reason,
            String(m.fmt),
            f(m.luma),
            String(m.chakra),
            f(m.templateScore),
            String(m.leftChakra),
            String(m.rightChakra),
            String(m.mySide)
        ]
        post("metrics", parts.joined(separator: "|"))
    }

    // MARK: - 接收

    private static var box: HandlerBox?

    /// 启动监听。handler 固定在主线程回调。
    /// kind 为去掉 "subcd." 前缀的第二段，payload 为剩余部分。
    /// 重复调用会替换上一个 handler：同一个扩展进程里重新开始采集时
    /// SampleHandler 是新实例，旧闭包里的 weak self 已经废了。
    static func listen(_ handler: @escaping (_ kind: String, _ payload: String) -> Void) {
        stop()
        let b = HandlerBox(handler)
        box = b

        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(b).toOpaque(),
            { _, observer, name, _, _ in
                guard let observer, let name else { return }
                let b = Unmanaged<HandlerBox>.fromOpaque(observer).takeUnretainedValue()
                b.receive(name.rawValue as String)
            },
            nil,
            nil,
            .deliverImmediately)
    }

    static func stop() {
        guard let b = box else { return }
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(b).toOpaque(),
            nil,
            nil)
        box = nil
    }

    final class HandlerBox {
        let handler: (String, String) -> Void
        init(_ h: @escaping (String, String) -> Void) { handler = h }

        func receive(_ name: String) {
            // "subcd.metrics.0.10|0.02|..." → ["subcd", "metrics", "0.10|0.02|..."]
            let parts = name.split(separator: ".", maxSplits: 2).map(String.init)
            guard parts.count >= 2, parts[0] == root else { return }
            let kind = parts[1]
            let payload = parts.count >= 3 ? parts[2] : ""
            // 不切线程：扩展侧的回调本就该落在采集线程上（配置与检测同线程，
            // 不用加锁），主 App 需要主线程时自己切。
            handler(kind, payload)
        }
    }

    /// 把 TCP 收到的一行拆成 (kind, payload)，与 Darwin 回调同构。
    /// "metrics|0.10|0.02|..." → ("metrics", "0.10|0.02|...")
    static func split(line: String) -> (String, String)? {
        let parts = line.split(separator: "|", maxSplits: 1).map(String.init)
        guard let kind = parts.first, !kind.isEmpty else { return nil }
        return (kind, parts.count > 1 ? parts[1] : "")
    }

    // MARK: - 解码

    static func config(fromBase64 b64: String) -> CDConfig? {
        guard let data = Data(base64Encoded: b64),
              let cfg = try? JSONDecoder().decode(CDConfig.self, from: data) else {
            return nil
        }
        return cfg
    }

    static func metrics(fromPayload payload: String) -> SharedStore.Metrics? {
        let p = payload.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard p.count >= 10 else { return nil }
        let d = { (i: Int) in Double(p[i]) ?? 0 }
        return SharedStore.Metrics(
            white: d(0),
            diff: d(1),
            fgRatio: d(2),
            fgShift: d(3),
            audioDb: d(4),
            bandRatio: d(5),
            audioSpike: p[6] == "1",
            score: d(7),
            reason: p[9] == "-" ? "" : p[9],
            audioAlive: p[8] == "1",
            luma: p.count >= 12 ? (Double(p[11]) ?? 0) : 0,
            fmt: p.count >= 12 ? (Int(p[10]) ?? 0) : 0,
            chakra: p.count >= 13 ? (Int(p[12]) ?? -1) : -1,
            templateScore: p.count >= 14 ? (Double(p[13]) ?? 0) : 0,
            leftChakra: p.count >= 15 ? (Int(p[14]) ?? -1) : -1,
            rightChakra: p.count >= 16 ? (Int(p[15]) ?? -1) : -1,
            mySide: p.count >= 17 ? (Int(p[16]) ?? -1) : -1)
    }
}
