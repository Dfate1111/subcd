//
//  SampleHandler.swift
//  Broadcast Extension — 接收 ReplayKit 的视频帧与音频帧，做替身特效的五通道检测
//
//  Extension 里没有 UI，也不允许起浮窗；它只负责「算」，结果写进 App Group，
//  由主 App 的画中画窗口负责显示。
//
//  五条通道：
//    视频 → FrameAnalyzer      → whiteRatio / meanDiff / fgRatio / fgShift
//    音频 → AudioSpikeDetector → (db, bandRatio, spike)
//  对齐方式：音频帧率（~93Hz）高于视频帧率，不能按帧号对齐，改用「音频 spike 后
//  50ms 内抵达的视频帧算同一时刻」，见 CDMath.audioCoincidenceWindow。
//
//  为什么这么多通道：任何单通道都会在某种场地失效。
//    白亮  → 雪地/白墙地图整片高亮，失效
//    帧差  → 镜头推拉、UI 动画同样跳变，误报
//    前景  → 不依赖颜色，靠背景模型，但对方站着不动时不敏感
//    位移  → 抓「瞬移到身后」，正是替身的本体行为
//    音频  → 视觉被特效糊住时唯一还准的通道（需开 audioSoloTrigger）
//  五条各自出 0..1 的置信度，加权投票，死通道让出权重。
//

import ReplayKit
import CoreMedia
import CoreImage
import CoreVideo
import CoreGraphics
import QuartzCore

// MARK: - 帧分析结果

struct FrameMetrics {
    var whiteRatio: Double = 0
    var meanDiff: Double = 0
    var fgRatio: Double = 0
    var fgShift: Double = 0
    /// ROI 内的平均灰度（0..255）。诊断用：如果是黑帧这里会贴着 0。
    var luma: Double = 0
    /// 源帧的像素格式。诊断用：不是 32BGRA 时会走 CIImage 兜底路径。
    var fmt: UInt32 = 0
}

// MARK: - 帧分析器

/// ROI 内统计四路视觉信号：
///   whiteRatio — 白亮像素占比（替身释放的白烟）
///   meanDiff   — 与上一帧的平均灰度差（替身是瞬发跳变，稳态高光不算）
///   fgRatio    — 前景占比（与慢速背景模型的差异能量，与颜色无关）
///   fgShift    — 前景质心位移（替身 = 人物瞬移到身后，质心必然大跨步）
///
/// 采样策略：ReplayKit 给的视频帧本来就是 32BGRA，直接在原图上按步长取样，
/// 不经过 CIContext 缩放。早先那条「先渲染到 160×90 的 pool」的路径依赖
/// CVPixelBufferPool，pool 一旦创建失败就静默返回全 0 指标——检测彻底不动
/// 却看不出原因。现在 CI 只作为非 BGRA 格式的兜底。
final class FrameAnalyzer {
    private let ciContext = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
    private var pool: CVPixelBufferPool?

    private let aw = CDMath.analysisWidth
    private let ah = CDMath.analysisHeight

    private var prevGray = [UInt8]()
    private var curGray = [UInt8]()
    /// 慢速背景模型：每个采样点的长期灰度均值
    private var bgGray = [UInt8]()
    /// 背景更新的余数累加器。灰度是整数，若只按「差值/48」取整，慢性漂移
    /// （< 48 的持续偏差）会让背景永远追不上场景，最后整块误判成前景。
    private var bgRem = [Int16]()
    private var hasPrev = false
    private var hasBg = false

    private var prevCx: Double = 0.5
    private var prevCy: Double = 0.5
    private var hasCentroid = false

    /// 直接采样原图时的步长。原图 1200×2600 量级，ROI 占四成，步长 4 之后
    /// 每帧只算 4~5 万个点，60fps 绰绰有余。
    private let directStep = 4

    func analyze(_ pixelBuffer: CVPixelBuffer, config: CDConfig) -> FrameMetrics {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)

        switch fmt {
        case kCVPixelFormatType_32BGRA:
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
                return FrameMetrics(fmt: fmt)
            }
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            guard w > 0, h > 0 else { return FrameMetrics(fmt: fmt) }

            let roi = clampedROI(config.roi, w: w, h: h)
            return scan(px: base.assumingMemoryBound(to: UInt8.self),
                        bpr: CVPixelBufferGetBytesPerRow(pixelBuffer),
                        x0: roi.0, x1: roi.1, y0: roi.2, y1: roi.3,
                        step: directStep, config: config, fmt: fmt)

        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            // ReplayKit 在 iOS 26 上给的是 420f（双平面 YUV），不是 BGRA。
            return scanYUV(pixelBuffer, config: config, fmt: fmt)

        default:
            return analyzeViaCI(pixelBuffer, config: config, fmt: fmt)
        }
    }

    /// 把两条扫描路径共用的收尾（质心、帧差、返回）收在一处，
    /// 免得 BGRA 与 YUV 两份循环各写一遍、改一份忘一份。
    private func finalize(count: Int, roiW: Int, roiH: Int,
                          white: Int, diffSum: Int,
                          fgCount: Int, sumX: Int, sumY: Int, lumaSum: Int,
                          fmt: UInt32) -> FrameMetrics {
        var fgRatio = 0.0
        var fgShift = 0.0
        let minFg = max(4, count / 100)   // 少于 1% 采样点不算有前景，避免噪声抖动
        if fgCount >= minFg {
            fgRatio = Double(fgCount) / Double(max(count, 1))
            let cx = Double(sumX) / Double(fgCount) / Double(max(roiW, 1))
            let cy = Double(sumY) / Double(fgCount) / Double(max(roiH, 1))
            if hasCentroid {
                let dx = cx - prevCx
                let dy = cy - prevCy
                fgShift = (dx * dx + dy * dy).squareRoot()
            }
            prevCx = cx
            prevCy = cy
            hasCentroid = true
        }

        swap(&prevGray, &curGray)
        let whiteRatio = Double(white) / Double(max(count, 1))
        let meanDiff: Double
        if hasPrev {
            meanDiff = Double(diffSum) / Double(max(count, 1)) / 255.0
        } else {
            meanDiff = 0
            hasPrev = true
        }
        let luma = Double(lumaSum) / Double(max(count, 1))

        return FrameMetrics(whiteRatio: whiteRatio,
                            meanDiff: meanDiff,
                            fgRatio: fgRatio,
                            fgShift: fgShift,
                            luma: luma,
                            fmt: fmt)
    }

    /// 420f / 420v 双平面 YUV：Y 平面本身就是亮度，直接取，不做任何色彩空间转换。
    /// 白亮检测看「Y 够高 + Cb/Cr 贴近中性 128」——纯白在 YUV 里就是高亮度加零彩度，
    /// 这比先转成 RGB 再比三个通道更准，也不受 YUV→RGB 的矩阵误差影响。
    private func scanYUV(_ pb: CVPixelBuffer, config: CDConfig, fmt: UInt32) -> FrameMetrics {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        guard let yRaw = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else {
            return FrameMetrics(fmt: fmt)
        }
        let yBpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0 else { return FrameMetrics(fmt: fmt) }

        let cRaw = CVPixelBufferGetBaseAddressOfPlane(pb, 1)
        let cBpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)

        let roi = clampedROI(config.roi, w: w, h: h)
        let (x0, x1, y0, y1) = roi
        let step = directStep
        let cols = (x1 - x0) / step
        let rows = (y1 - y0) / step
        guard cols > 0, rows > 0 else { return FrameMetrics(fmt: fmt) }

        let count = cols * rows
        let roiW = cols * step
        let roiH = rows * step

        if curGray.count != count { curGray = [UInt8](repeating: 0, count: count) }
        if prevGray.count != count { prevGray = [UInt8](repeating: 0, count: count) }
        if bgGray.count != count { bgGray = [UInt8](repeating: 0, count: count) }
        if bgRem.count != count { bgRem = [Int16](repeating: 0, count: count) }

        let level = config.whiteLevel
        let fgTh = config.fgPixelThreshold
        let chromaTol = 30

        let py = yRaw.assumingMemoryBound(to: UInt8.self)
        let pc = cRaw?.assumingMemoryBound(to: UInt8.self)

        var white = 0
        var diffSum = 0
        var fgCount = 0
        var sumX = 0
        var sumY = 0
        var lumaSum = 0
        var idx = 0

        for ry in 0..<rows {
            let y = y0 + ry * step
            let yRow = py + y * yBpr
            let cRow = pc.map { $0 + (y / 2) * cBpr }
            for cx in 0..<cols {
                let x = x0 + cx * step
                let gray = yRow[x]
                curGray[idx] = gray
                lumaSum += Int(gray)

                if Int(gray) >= level {
                    if let cRow {
                        let ci = (x / 2) * 2
                        let cb = Int(cRow[ci])
                        let cr = Int(cRow[ci + 1])
                        if abs(cb - 128) <= chromaTol && abs(cr - 128) <= chromaTol { white += 1 }
                    } else {
                        white += 1
                    }
                }

                diffSum += abs(Int(gray) - Int(prevGray[idx]))

                if hasBg {
                    let bgv = Int(bgGray[idx])
                    let d = abs(Int(gray) - bgv)
                    if d > fgTh {
                        fgCount += 1
                        sumX += cx * step
                        sumY += ry * step
                    }
                    let acc = Int(bgRem[idx]) + (Int(gray) - bgv)
                    let s = acc / 48
                    if s != 0 {
                        bgGray[idx] = UInt8(clamping: bgv + s)
                        bgRem[idx] = Int16(acc - s * 48)
                    } else {
                        bgRem[idx] = Int16(acc)
                    }
                } else {
                    bgGray[idx] = gray
                    bgRem[idx] = 0
                }

                idx += 1
            }
        }
        if !hasBg { hasBg = true }

        return finalize(count: count, roiW: roiW, roiH: roiH,
                        white: white, diffSum: diffSum,
                        fgCount: fgCount, sumX: sumX, sumY: sumY, lumaSum: lumaSum,
                        fmt: fmt)
    }

    private func clampedROI(_ roi: CGRect, w: Int, h: Int) -> (Int, Int, Int, Int) {
        let x0 = max(0, min(w - 1, Int(roi.minX * Double(w))))
        let x1 = min(w, max(x0 + 1, Int(roi.maxX * Double(w))))
        let y0 = max(0, min(h - 1, Int(roi.minY * Double(h))))
        let y1 = min(h, max(y0 + 1, Int(roi.maxY * Double(h))))
        return (x0, x1, y0, y1)
    }

    // MARK: 兜底路径（非 BGRA）

    private func makePool() -> CVPixelBufferPool? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: aw,
            kCVPixelBufferHeightKey: ah,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        var p: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p) == kCVReturnSuccess else {
            return nil
        }
        return p
    }

    private func analyzeViaCI(_ pixelBuffer: CVPixelBuffer, config: CDConfig, fmt: UInt32) -> FrameMetrics {
        if pool == nil { pool = makePool() }
        guard let pool else { return FrameMetrics(fmt: fmt) }

        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess,
              let dst = out else { return FrameMetrics(fmt: fmt) }

        let srcW = Double(CVPixelBufferGetWidth(pixelBuffer))
        let srcH = Double(CVPixelBufferGetHeight(pixelBuffer))
        guard srcW > 0, srcH > 0 else { return FrameMetrics(fmt: fmt) }

        let scaled = CIImage(cvPixelBuffer: pixelBuffer)
            .transformed(by: CGAffineTransform(scaleX: Double(aw) / srcW, y: Double(ah) / srcH))
        ciContext.render(scaled, to: dst)

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(dst) else { return FrameMetrics(fmt: fmt) }

        let roi = clampedROI(config.roi, w: aw, h: ah)
        return scan(px: base.assumingMemoryBound(to: UInt8.self),
                    bpr: CVPixelBufferGetBytesPerRow(dst),
                    x0: roi.0, x1: roi.1, y0: roi.2, y1: roi.3,
                    step: 1, config: config, fmt: fmt)
    }

    // MARK: 统计核心（BGRA 输入）

    private func scan(px: UnsafePointer<UInt8>,
                      bpr: Int,
                      x0: Int, x1: Int, y0: Int, y1: Int,
                      step: Int,
                      config: CDConfig,
                      fmt: UInt32) -> FrameMetrics {
        let cols = (x1 - x0) / step
        let rows = (y1 - y0) / step
        guard cols > 0, rows > 0 else { return FrameMetrics(fmt: fmt) }

        let count = cols * rows
        let roiW = cols * step
        let roiH = rows * step

        if curGray.count != count { curGray = [UInt8](repeating: 0, count: count) }
        if prevGray.count != count { prevGray = [UInt8](repeating: 0, count: count) }
        if bgGray.count != count { bgGray = [UInt8](repeating: 0, count: count) }
        if bgRem.count != count { bgRem = [Int16](repeating: 0, count: count) }

        let level = config.whiteLevel
        let fgTh = config.fgPixelThreshold

        var white = 0
        var diffSum = 0
        var fgCount = 0
        var sumX = 0
        var sumY = 0
        var lumaSum = 0
        var idx = 0

        for ry in 0..<rows {
            let y = y0 + ry * step
            let row = px + y * bpr
            for cx in 0..<cols {
                let x = x0 + cx * step
                let p = row + x * 4              // BGRA
                let b = Int(p[0])
                let g = Int(p[1])
                let r = Int(p[2])
                let gray = UInt8((r * 299 + g * 587 + b * 114) / 1000)
                curGray[idx] = gray
                lumaSum += Int(gray)

                if r >= level && g >= level && b >= level { white += 1 }
                diffSum += abs(Int(gray) - Int(prevGray[idx]))

                // 前景：与背景模型差超过阈值。首帧没有背景模型，全部记作背景。
                if hasBg {
                    let bgv = Int(bgGray[idx])
                    let d = abs(Int(gray) - bgv)
                    if d > fgTh {
                        fgCount += 1
                        sumX += cx * step
                        sumY += ry * step
                    }
                    // 慢速 EMA（约 1/48 ≈ 0.02）：静止背景缓慢吸收，人物站久了也会被
                    // 吸收成背景，所以「站着不动」不产生假前景；而瞬移只有 1~2 帧，
                    // 在吸收之前就已经被捕获。余数累加保证慢性漂移也能跟上。
                    let acc = Int(bgRem[idx]) + (Int(gray) - bgv)
                    let s = acc / 48
                    if s != 0 {
                        bgGray[idx] = UInt8(clamping: bgv + s)
                        bgRem[idx] = Int16(acc - s * 48)
                    } else {
                        bgRem[idx] = Int16(acc)
                    }
                } else {
                    bgGray[idx] = gray
                    bgRem[idx] = 0
                }

                idx += 1
            }
        }
        if !hasBg { hasBg = true }

        return finalize(count: count, roiW: roiW, roiH: roiH,
                        white: white, diffSum: diffSum,
                        fgCount: fgCount, sumX: sumX, sumY: sumY, lumaSum: lumaSum,
                        fmt: fmt)
    }

    func resetHistory() {
        hasPrev = false
        hasBg = false
        hasCentroid = false
        prevCx = 0.5
        prevCy = 0.5
        prevGray = [UInt8]()
        curGray = [UInt8]()
        bgGray = [UInt8]()
        bgRem = [Int16]()
    }
}


// MARK: - 广播处理

final class SampleHandler: RPBroadcastSampleHandler {

    private let analyzer = FrameAnalyzer()
    private let audioDetector = AudioSpikeDetector()
    private let matcher = AudioTemplateMatcher()
    private let nickReader = NickReader()
    private let nickQueue = DispatchQueue(label: "subcd.nick", qos: .utility)
    /// 昵称识别很慢（几十到几百毫秒），必须离开 60fps 的采集线程
    private var nickBusy = false
    private var lastNickTry: CFTimeInterval = -.greatestFiniteMagnitude
    /// 我方在左(0)/在右(1)，-1 表示这局还没判出来
    private var sideDetected: Int = -1
    private var templateScore: Double = 0
    private var lastTemplateHit: CFTimeInterval = -.greatestFiniteMagnitude
    private var capturing = false

    private var state = SubstituteCDState(config: SharedStore.loadConfig())

    private var lastFrameTime = CACurrentMediaTime()
    private var lastPublish = CACurrentMediaTime()
    private var lastWrittenRemaining = -1.0

    /// 最近一次音频 spike 的绝对时间（CACurrentMediaTime 口径）
    private var lastAudioHitTime: Double = -.greatestFiniteMagnitude
    /// 最近一次收到任何音频帧的时间，用来判断音频通道是否活着
    private var lastAudioSampleTime: Double = -.greatestFiniteMagnitude
    /// 最近一次音频分析结果，用于指标展示
    private var audioLast = AudioSpikeDetector.Result()

    /// 心跳用：名字固定不变（subcd.alive），notifyd 里只会占一个槽位。
    /// 千万别把数值拼进通知名做心跳，那样每秒都会新建 name，跑十几分钟就把
    /// 系统的 name 表撑爆，连系统通知都会一起失效。
    private var lastAlive: Double = 0
    /// 主动索取配置的时间戳
    private var lastConfigAsk: Double = 0

    // MARK: 生命周期

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        SharedStore.setActive(true)
        SharedStore.writeRemaining(0)
        state = SubstituteCDState(config: SharedStore.loadConfig())
        state.beginWarmup()
        analyzer.resetHistory()
        audioDetector.reset()
        matcher.install(SharedStore.loadTemplate())
        templateScore = 0
        lastTemplateHit = -.greatestFiniteMagnitude
        // 每次开始广播都重判阵营：中途可能换了对手、也可能换了边
        sideDetected = -1
        lastNickTry = -.greatestFiniteMagnitude
        capturing = false
        audioLast = AudioSpikeDetector.Result()
        lastAudioHitTime = -.greatestFiniteMagnitude
        lastAudioSampleTime = -.greatestFiniteMagnitude
        lastFrameTime = CACurrentMediaTime()
        lastPublish = lastFrameTime
        lastWrittenRemaining = -1
        lastAlive = 0
        lastConfigAsk = 0

        // 配置由主 App 通过 Darwin 通知下发。没有 App Group 权限时本进程
        // 的 UserDefaults 与主 App 完全隔离，轮询本地永远读不到用户在 App
        // 里拖出来的新值——只能靠通知推过来。
        // 同一条消息也走本地 TCP：Darwin 通知在 rpd 托管的扩展进程里可能被
        // 沙箱静默丢弃（表现为主 App 永远 NO SIG），TCP 是兜底。本端监听
        // extListen，发往主 App 的 appListen。
        BusRoute.peerPort = BusRoute.appListen
        BusTCP.startServer(port: BusRoute.extListen) { [weak self] line in
            guard let self, let (kind, payload) = SharedBus.split(line: line) else { return }
            self.handleBus(kind, payload)
        }
        SharedBus.listen { [weak self] kind, payload in
            self?.handleBus(kind, payload)
        }

        // 告诉主 App「扩展起来了」。主 App 收到后会回推配置。
        SharedBus.post("hello")
    }

    /// Darwin 与 TCP 两条腿共用同一套消息处理。
    private func handleBus(_ kind: String, _ payload: String) {
        switch kind {
        case "cfg":
            if let cfg = SharedBus.config(fromBase64: payload) {
                state.config = cfg
                SharedStore.cacheConfig(cfg)
            }
        case "hello", "wantcfg":
            // 主 App 在等我们，让它把配置再推一遍
            requestConfig()
        case "recstart":
            // 主 App 点「录制替身音效」：开始采 4 秒，结束后自动存最响的一段
            capturing = true
            matcher.startRecording()
        case "recping":
            if !matcher.isRecording { capturing = false }
        case "sidecalib":
            // 昵称改了或者换人了：清掉判定结果，下一帧重新认
            sideDetected = -1
            lastNickTry = -.greatestFiniteMagnitude
            SharedBus.post("sidelisten")
        default:
            break
        }
    }

    /// 靠血条旁的昵称把「我在哪一侧」判出来。
    ///
    /// 决斗场两条血条、两排奥义点在视觉上是对称的，画面里唯一能当身份锚点的
    /// 就是玩家昵称自己那行字。判出昵称在左还是右之后，另一侧才是要计时的对手，
    /// 结果写进 config.chakraSide，整局不再跑 OCR。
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

    /// 主动索取一次配置。扩展可能比主 App 晚启动，那时主 App 早就发过 cfg 了，
    /// 不主动要就一直在用默认参数——表现就是「怎么调都不生效」。
    private func requestConfig() {
        SharedBus.post("wantcfg")
    }

    override func broadcastPaused() {}
    override func broadcastResumed() {}

    override func broadcastFinished() {
        SharedStore.writeRemaining(0)
        SharedStore.setActive(false)
    }

    // MARK: 每帧

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .audioApp:
            handleAudio(sampleBuffer)
        case .video:
            handleVideo(sampleBuffer)
        default:
            break
        }
    }

    /// 音频通道：只做检测，不改倒计时状态（融合发生在视频帧里）
    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        // 先记活，再判断是否启用 —— 关掉音频通道时也要能看出「流是活的」
        lastAudioSampleTime = CACurrentMediaTime()
        guard state.config.useAudio else { return }
        let r = audioDetector.feed(sampleBuffer, config: state.config)
        audioLast = r
        if r.spike {
            lastAudioHitTime = CACurrentMediaTime()
        }

        // 音效模板：喂样本 → 算相似度。命中写时间戳，由视频帧消费。
        matcher.feed(sampleBuffer)
        templateScore = matcher.similarity()
        if state.config.useTemplate, templateScore >= state.config.templateMinScore {
            lastTemplateHit = CACurrentMediaTime()
        }

        // 录制结束判定：录满一段就把最响的那截存成模板
        if capturing && !matcher.isRecording {
            capturing = false
            if let t = matcher.finishRecording() {
                SharedStore.saveTemplate(t)
                SharedBus.post("captured")
            } else {
                SharedBus.post("capturefail")
            }
        }
    }

    /// 视频通道：出指标 → 融合 → 更新倒计时 → 发布
    private func handleVideo(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let now = CACurrentMediaTime()
        let dt = now - lastFrameTime
        lastFrameTime = now
        if dt > 0.001 { state.fps = 1.0 / dt }

        let cfg = state.config
        let m = analyzer.analyze(pixelBuffer, config: cfg)

        // 音频 spike 是否落在本视频帧的「同一时刻」窗口内
        let audioRecent = cfg.useAudio
            && (now - lastAudioHitTime) <= CDMath.audioCoincidenceWindow

        // 音频流 2 秒没来 → 这条通道判死，权重让给视觉四路
        let audioAlive = cfg.useAudio
            && (now - lastAudioSampleTime) <= CDMath.audioDeadAfter

        let signals = ChannelSignals(whiteRatio: m.whiteRatio,
                                     meanDiff: m.meanDiff,
                                     fgRatio: m.fgRatio,
                                     fgShift: m.fgShift,
                                     audioDb: Double(audioLast.db),
                                     bandRatio: Double(audioLast.bandRatio),
                                     audioSpike: audioRecent)

        let health = ChannelHealth(audio: audioAlive, video: true)

        // 两侧都读——判阵营、以及给界面核对用
        let leftPoints = ChakraScanner.points(pixelBuffer, side: 0, config: cfg)
        let rightPoints = ChakraScanner.points(pixelBuffer, side: 1, config: cfg)
        detectSideIfNeeded(pixelBuffer, cfg: cfg)

        // 昵称判定优先；还没判出来时退回手动设置
        let opponentSide = sideDetected >= 0 ? (1 - sideDetected) : cfg.chakraSide
        if sideDetected >= 0 && state.config.chakraSide != opponentSide {
            state.config.chakraSide = opponentSide
        }
        let chakra = (opponentSide == 1) ? rightPoints : leftPoints

        let before = state.triggerCount
        let templateHit = cfg.useTemplate
            && (now - lastTemplateHit) <= 0.25
        let remaining = state.update(signals,
                                     health: health,
                                     chakra: chakra,
                                     templateHit: templateHit)

        // 只要判定成一次替身，就让音频那边回看这一段——自动学习不用用户动手
        if state.triggerCount > before {
            matcher.markEvent()
        }

        // 5Hz 发布。每条指标都是一次跨进程通知，10Hz 会让 60fps 的采集线程
        // 平白多出一倍 IPC；数字显示 5Hz 已经够跟手。
        if now - lastPublish >= 0.2 {
            lastPublish = now
            SharedStore.writeMetrics(SharedStore.Metrics(
                white: m.whiteRatio,
                diff: m.meanDiff,
                fgRatio: m.fgRatio,
                fgShift: m.fgShift,
                audioDb: Double(audioLast.db),
                bandRatio: Double(audioLast.bandRatio),
                audioSpike: audioRecent,
                score: state.lastScore,
                reason: state.lastFireReason,
                audioAlive: audioAlive,
                luma: m.luma,
                fmt: Int(m.fmt),
                chakra: state.chakraPoints,
                templateScore: templateScore,
                leftChakra: leftPoints,
                rightChakra: rightPoints,
                mySide: sideDetected))
            if abs(remaining - lastWrittenRemaining) > 0.005 {
                lastWrittenRemaining = remaining
                SharedStore.writeRemaining(remaining)
            }
        }

        // 心跳 2Hz（固定名字，不泄漏 notifyd 槽位）：主 App 靠它判断扩展是否活着。
        // 没心跳时画中画显示 NO SIG，和「接上了但没触发」的 READY 区分开。
        if now - lastAlive >= 0.5 {
            lastAlive = now
            SharedBus.post("alive")
        }
        // 每 3 秒要一次配置，兜住「扩展晚于主 App 启动」的时序问题
        if now - lastConfigAsk >= 3.0 {
            lastConfigAsk = now
            requestConfig()
        }
    }
}
