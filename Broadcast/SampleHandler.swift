//
//  SampleHandler.swift
//  SubCD（广播扩展）
//
//  每帧只做三件事：
//  1. 从左上、右上两排奥义点各读一个数；
//  2. 偶尔用一次文字识别，看自己的昵称在哪侧，确定哪排是对手的；
//  3. 对手那排比上一帧少 1 点，就开表并把倒计时推给主 App。
//
//  不做整屏统计。读点是 8 个像素、判阵营几秒一次，60fps 下开销可以忽略。
//

import ReplayKit
import CoreMedia
import CoreVideo
import Foundation

final class SampleHandler: RPBroadcastSampleHandler {

    // MARK: 状态

    private var state = SubstituteCDState(config: SharedStore.loadConfig())
    private let nickReader = NickReader()
    /// 文字识别要几十到几百毫秒，绝不能在 60fps 线程上跑
    private let nickQueue = DispatchQueue(label: "subcd.nick", qos: .utility)
    private var nickBusy = false
    private var lastNickTry: CFTimeInterval = -.greatestFiniteMagnitude
    /// 我方在左(0)/在右(1)，-1 表示这局还没判出来
    private var sideDetected: Int = -1

    private var lastFrameTime = CACurrentMediaTime()
    private var lastPublish = CACurrentMediaTime()
    private var lastWrittenRemaining: Double = -1
    private var lastConfigAsk: Double = 0
    private var lastAlive: Double = 0

    // MARK: 生命周期

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        SharedStore.setActive(true)
        SharedStore.writeRemaining(0)

        state = SubstituteCDState(config: SharedStore.loadConfig())
        state.beginWarmup()

        sideDetected = -1
        lastNickTry = -.greatestFiniteMagnitude
        lastWrittenRemaining = -1
        lastFrameTime = CACurrentMediaTime()
        lastPublish = CACurrentMediaTime()

        // 两端各开自己那口回环端口：Darwin 通知在扩展进程里经常发不出去，
        // 本地 TCP 才是真正稳定的那条线。
        BusRoute.peerPort = BusRoute.appListen
        BusTCP.startServer(port: BusRoute.extListen) { [weak self] line in
            guard let self, let parts = SharedBus.split(line: line) else { return }
            DispatchQueue.main.async { self.handleBus(parts.0, parts.1) }
        }

        startListening()

        // 告诉主 App「扩展起来了」
        SharedBus.post("hello")
        requestConfig()

        NSLog("SubCD: broadcast started")
    }

    override func broadcastFinished() {
        SharedStore.setActive(false)
        SharedStore.writeRemaining(0)
        SharedBus.stop()
        NSLog("SubCD: broadcast finished")
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        handleVideo(pixelBuffer)
    }

    // MARK: 主循环

    private func handleVideo(_ pixelBuffer: CVPixelBuffer) {
        let now = CACurrentMediaTime()
        let dt = min(0.25, max(0.0, now - lastFrameTime))
        lastFrameTime = now

        // 配置以推送为准，这里只取当前值
        let cfg = state.config

        // 1. 两侧各读一个数
        let leftPoints = cfg.useChakra
            ? ChakraScanner.points(pixelBuffer, side: 0, config: cfg)
            : -1
        let rightPoints = cfg.useChakra
            ? ChakraScanner.points(pixelBuffer, side: 1, config: cfg)
            : -1

        // 2. 还没判出阵营就试着认昵称
        detectSideIfNeeded(pixelBuffer, cfg: cfg)

        // 昵称判定优先；没判出来时退回手动设置
        let opponentSide = sideDetected >= 0 ? (1 - sideDetected) : cfg.chakraSide
        if sideDetected >= 0 && state.config.chakraSide != opponentSide {
            state.config.chakraSide = opponentSide
        }
        let chakra = (opponentSide == 1) ? rightPoints : leftPoints

        // 3. 点数差分 → 开表
        let remaining = state.update(chakra: chakra, dt: dt)

        // 5Hz 上报。每条都是一次跨进程通知，再快没意义。
        if now - lastPublish >= 0.2 {
            lastPublish = now

            SharedStore.writeMetrics(SharedStore.Metrics(
                chakra: state.chakraPoints,
                leftChakra: leftPoints,
                rightChakra: rightPoints,
                mySide: sideDetected,
                reason: state.lastFireReason,
                bufW: CVPixelBufferGetWidth(pixelBuffer),
                bufH: CVPixelBufferGetHeight(pixelBuffer)))

            if abs(remaining - lastWrittenRemaining) > 0.005 {
                lastWrittenRemaining = remaining
                SharedStore.writeRemaining(remaining)
            }
        }

        // 2Hz 心跳：主 App 靠它判断扩展是不是还活着
        if now - lastAlive >= 0.5 {
            lastAlive = now
            SharedBus.post("alive")
        }
    }

    // MARK: 阵营判定

    /// 决斗场两条血条、两排点在视觉上完全对称，画面里唯一能当身份锚点的
    /// 就是血条旁边那行玩家昵称。读到自己的名字，另一侧才是要计时的对手。
    private func detectSideIfNeeded(_ pixelBuffer: CVPixelBuffer, cfg: CDConfig) {
        guard sideDetected < 0, !nickBusy, !cfg.myNickname.isEmpty else { return }
        let now = CACurrentMediaTime()
        guard now - lastNickTry >= 3.0 else { return }
        lastNickTry = now
        nickBusy = true

        let mine = cfg.myNickname
        let pb = pixelBuffer
        nickQueue.async { [weak self] in
            guard let self else { return }
            let s = self.nickReader.side(of: mine, in: pb)
            DispatchQueue.main.async {
                if let s = s, self.sideDetected < 0 {
                    self.sideDetected = s
                    SharedBus.post("side", String(s))
                }
                self.nickBusy = false
            }
        }
    }

    // MARK: 总线

    private func startListening() {
        SharedBus.listen { [weak self] kind, payload in
            guard let self else { return }
            self.handleBus(kind, payload)
        }
    }

    private func handleBus(_ kind: String, _ payload: String) {
        switch kind {
        case "cfg":
            if let cfg = SharedBus.config(fromBase64: payload) {
                let nicknameChanged = cfg.myNickname != self.state.config.myNickname
                self.state.config = cfg
                SharedStore.cacheConfig(cfg)
                // 换了昵称就重判阵营
                if nicknameChanged { self.sideDetected = -1 }
            }

        case "hello", "wantcfg":
            // 主 App 起来了，或者反过来问我们要配置
            self.requestConfig()

        case "sidecalib":
            // 昵称改了 / 换人了：清掉判定结果，下一帧重新认
            self.sideDetected = -1
            self.lastNickTry = -.greatestFiniteMagnitude
            SharedBus.post("sidelisten")

        default:
            break
        }
    }

    /// 主动索取一次配置。扩展可能比主 App 晚启动，那时主 App 早就发过 cfg 了，
    /// 不主动要就一直在用默认参数——表现就是「怎么调都不生效」。
    private func requestConfig() {
        let now = CACurrentMediaTime()
        guard now - lastConfigAsk > 0.5 else { return }
        lastConfigAsk = now
        SharedBus.post("wantcfg")
    }
}
