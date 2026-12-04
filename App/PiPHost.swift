//
//  PiPHost.swift
//  App — 画中画宿主 + 倒计时帧渲染
//
//  iOS 不允许第三方 App 在其他 App 上层画浮窗，PiP（画中画）是唯一能跨 App
//  常驻的视频层。做法：把倒计时画成 CVPixelBuffer，经 CMSampleBuffer 塞进
//  AVSampleBufferDisplayLayer，再让 AVPictureInPictureController 接管这一层。
//

import Foundation
import SwiftUI
import AVKit
import AVFoundation
import UIKit
import CoreVideo
import CoreMedia

// MARK: - 帧渲染器

/// 把「剩余秒数」画成 320×180 的 BGRA 帧。PiP 要求持续供帧（约 5 秒无帧会被系统回收），
/// 所以即使 CD 为 0 也以 10fps 推静态帧。
final class PiPFrameRenderer {

    private let w = 320
    private let h = 180
    private var format: CMFormatDescription?
    private var pts = CMTime(value: 0, timescale: 600)

    // 每帧现建 buffer，不复用 CVPixelBufferPool。displayLayer 会一直持有排队中的
    // sample buffer 直到它上屏，pool 里那两三个 buffer 很快被占满，
    // CVPixelBufferPoolCreatePixelBuffer 之后就一直返回失败——画面于是永远停在
    // attach 时画的第一帧（READY 0.0）。320×180 一帧才 225KB，10fps 完全扛得住。
    private let pbAttrs: CFDictionary = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey: 320,
        kCVPixelBufferHeightKey: 180,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        kCVPixelBufferCGImageCompatibilityKey: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey: true
    ] as CFDictionary

    func enqueue(into layer: AVSampleBufferDisplayLayer,
                 remaining: Double,
                 cdSeconds: Double,
                 connected: Bool = true,
                 points: Int = -1,
                 leftChakra: Int = -1,
                 rightChakra: Int = -1,
                 opponentSide: Int = 0,
                 tick: Int = 0,
                 debug: String = "") {
        var pbOut: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                  kCVPixelFormatType_32BGRA,
                                  pbAttrs, &pbOut) == kCVReturnSuccess,
              let pb = pbOut else { return }

        draw(into: pb, remaining: remaining, cdSeconds: cdSeconds, connected: connected,
             points: points, leftChakra: leftChakra, rightChakra: rightChakra,
             opponentSide: opponentSide, tick: tick, debug: debug)

        if format == nil {
            var f: CMFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil,
                                                        imageBuffer: pb,
                                                        formatDescriptionOut: &f)
            format = f
        }
        guard let format else { return }

        pts = CMTimeAdd(pts, CMTime(value: 6, timescale: 600))   // 10fps
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 6, timescale: 600),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)

        var sbOut: CMSampleBuffer?
        let st = CMSampleBufferCreateReadyWithImageBuffer(allocator: nil,
                                                         imageBuffer: pb,
                                                         formatDescription: format,
                                                         sampleTiming: &timing,
                                                         sampleBufferOut: &sbOut)
        guard st == noErr, let sb = sbOut else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        if layer.status == .failed { layer.flush() }
        layer.enqueue(sb)
    }

    /// 时间戳格式化器只建一次：draw 是 10fps 在跑，每帧 new 一个
    /// DateFormatter 是明显的浪费。
    static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func draw(into pb: CVPixelBuffer, remaining: Double, cdSeconds: Double,
                      connected: Bool, points: Int, leftChakra: Int, rightChakra: Int,
                      opponentSide: Int, tick: Int, debug: String) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let bpr = CVPixelBufferGetBytesPerRow(pb)

        guard let ctx = CGContext(data: base,
                                 width: w,
                                 height: h,
                                 bitsPerComponent: 8,
                                 bytesPerRow: bpr,
                                 space: CGColorSpaceCreateDeviceRGB(),
                                 bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue) else { return }

        // UIKit 坐标系（原点左上）
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)

        let ready = remaining <= 0.001
        let accent = ready ? UIColor.systemGreen : UIColor.systemRed

        // 背景
        ctx.setFillColor(UIColor.black.withAlphaComponent(0.78).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // 进度弧：剩余比例
        let ratio = cdSeconds > 0 ? max(0, min(1, remaining / cdSeconds)) : 0
        let cx = Double(w) / 2
        let cy = Double(h) / 2
        let radius = 62.0

        ctx.setLineWidth(10)
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.15).cgColor)
        ctx.addArc(center: CGPoint(x: cx, y: cy), radius: radius,
                   startAngle: 0, endAngle: .pi * 2, clockwise: false)
        ctx.strokePath()

        if !ready {
            ctx.setStrokeColor(accent.cgColor)
            ctx.addArc(center: CGPoint(x: cx, y: cy), radius: radius,
                       startAngle: -.pi / 2,
                       endAngle: -.pi / 2 + .pi * 2 * ratio,
                       clockwise: false)
            ctx.strokePath()
        }

        // 文字
        UIGraphicsPushContext(ctx)

        // 顶部常驻：两侧的奥义点各剩几个。只显示一侧就必须先答对「哪边是敌人」，
        // 而这一层判断一旦错了，数字再准也是反的。两侧一起挂出来，看的人一眼
        // 就能对上号；被监视的那一侧（对手）用橙色标出来。
        if connected {
            let tagFont = UIFont.systemFont(ofSize: 13, weight: .medium)
            let numFont = UIFont.monospacedDigitSystemFont(ofSize: 25, weight: .heavy)
            let dim = UIColor.white.withAlphaComponent(0.45)
            let opp = UIColor.systemOrange

            func seg(_ tag: String, _ v: Int, hot: Bool) -> NSAttributedString {
                let m = NSMutableAttributedString(
                    string: tag + " ",
                    attributes: [.font: tagFont, .foregroundColor: dim])
                m.append(NSAttributedString(
                    string: v >= 0 ? "\(v)" : "–",
                    attributes: [.font: numFont,
                                 .foregroundColor: hot ? opp : UIColor.white.withAlphaComponent(0.75)]))
                return m
            }

            let line = NSMutableAttributedString()
            line.append(seg("左", leftChakra, hot: opponentSide == 0))
            line.append(NSAttributedString(string: "  ", attributes: [.font: tagFont, .foregroundColor: dim]))
            line.append(seg("右", rightChakra, hot: opponentSide == 1))
            let ls = line.size()
            line.draw(at: CGPoint(x: (CGFloat(w) - ls.width) / 2, y: 6))
        }

        let text: String
        let fontSize: CGFloat
        let textColor: UIColor
        if !connected {
            // 扩展没在推数据：明确区分「没接上」和「接上了但没触发」，
            // 否则永远显示 READY，用户没法判断是哪一种。
            text = "NO SIG"
            fontSize = 30
            textColor = UIColor.white.withAlphaComponent(0.45)
        } else if ready {
            text = "READY"
            fontSize = 44
            textColor = accent
        } else {
            text = String(format: "%.1f", remaining)
            fontSize = 66
            textColor = accent
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .heavy),
            .foregroundColor: textColor
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let size = str.size()
        let top = (CGFloat(h) - size.height) / 2 - (connected && ready ? 8 : 0)
        str.draw(at: CGPoint(x: (CGFloat(w) - size.width) / 2, y: top))

        // 接上了但没触发时，把实时分数打在下面。
        // 游戏里只能看到这一小块，没有这个数字就没法判断「到底在检测没有」。
        if connected && ready {
            let sub = NSAttributedString(
                string: points >= 0 ? "\(points)" : "--",
                attributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 22, weight: .semibold),
                             .foregroundColor: UIColor.white.withAlphaComponent(0.55)])
            let ss = sub.size()
            sub.draw(at: CGPoint(x: (CGFloat(w) - ss.width) / 2, y: top + size.height + 2))
        }

        // 右下角时间戳 + 帧序号：这是判断「画面到底有没有在刷新」的唯一可靠
        // 依据。时间不跳 = 渲染或保活出了问题；时间跳而数字不动 = 问题在数据
        // 链路。没有这一行，这两种情况在游戏里长得一模一样。
        let label = NSAttributedString(
            string: "\(PiPFrameRenderer.stampFormatter.string(from: Date())) #\(tick)",
            attributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium),
                         .foregroundColor: UIColor.white.withAlphaComponent(0.42)])
        let ls = label.size()
        label.draw(at: CGPoint(x: CGFloat(w) - ls.width - 9, y: CGFloat(h) - ls.height - 5))

        // 左下角：渲染器真正收到的原始数值。a=锚点秒数 c=本帧算出的剩余
        // n=setRemaining 被调用的次数。画面显示 READY 时看这一行就知道是
        // 「没人推数据」还是「推了但锚点没记住」。
        if !debug.isEmpty {
            let dbg = NSAttributedString(
                string: debug,
                attributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                             .foregroundColor: UIColor.white.withAlphaComponent(0.42)])
            dbg.draw(at: CGPoint(x: 8, y: CGFloat(h) - dbg.size().height - 5))
        }

        UIGraphicsPopContext()
    }
}

// MARK: - 画中画宿主

final class PiPHost: NSObject, ObservableObject {

    @Published var active = false
    @Published var lastError: String?

    private let displayLayer = AVSampleBufferDisplayLayer()
    private let renderer = PiPFrameRenderer()
    private var pipController: AVPictureInPictureController?
    private var ticker: Timer?

    private var currentRemaining: Double = 0
    /// 已推给小窗的帧数，画在画面右下角。只看数字动没动，分不清「渲染停了」
    /// 和「数据没来」，这个计数把它们分开。
    private(set) var sentFrames = 0
    /// setRemaining 被调用的次数，画在左下角。
    private var pushCount = 0
    /// 对手那排的读数，PiP 里直接显示，用来判断检测到底在不在跑
    private var points: Int = -1
    /// 对手奥义点剩余数，常驻在画面上沿
    private var leftChakra: Int = -1
    private var rightChakra: Int = -1
    private var opponentSide: Int = 0
    /// 倒计时锚点：收到一次「还剩 N 秒」就记下时刻，之后本地按时间自己走。
    /// 不靠 10fps 的推送喂数值——推送 5Hz 而画面 10fps，直接显示会把倒计时
    /// 跳成一格一格的；而且主 App 在后台时推送频率会被压，锚点法更稳。
    private var anchorTime = Date()
    private var anchorValue: Double = 0
    private var cdSeconds: Double = CDMath.defaultCD
    private var connected = false

    // MARK: 装配

    /// 把内联的 displayLayer 贴到某个宿主视图上（PiP 需要有一个 inline 起点）。
    func attach(to view: UIView) {
        // SwiftUI 会重建承载视图（旋转、列表重排、状态刷新都可能触发），
        // 而 displayLayer 只有一个。换宿主时必须把 layer 挪过去，
        // 否则新视图是空的、旧视图已销毁，预览区看着就是一块黑。
        if displayLayer.superlayer !== view.layer {
            displayLayer.removeFromSuperlayer()
            displayLayer.frame = view.bounds
            displayLayer.videoGravity = .resizeAspect
            displayLayer.backgroundColor = UIColor.black.cgColor
            view.layer.addSublayer(displayLayer)
        }

        if pipController == nil {
            // PiP 靠 controlTimebase 判断「这一层确实在播」。不给它 timebase，
            // 即使帧一直在推，isPictureInPicturePossible 也会一直返回 false，
            // 点启动就弹「当前不可启动画中画」。
            var tb: CMTimebase?
            if CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
                                               sourceClock: CMClockGetHostTimeClock(),
                                               timebaseOut: &tb) == noErr, let tb {
                CMTimebaseSetTime(tb, time: CMTime(value: 0, timescale: 600))
                CMTimebaseSetRate(tb, rate: 1.0)
                displayLayer.controlTimebase = tb
            }

            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self)
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            pipController = controller
        }

        startTicker()
    }

    /// 10fps 持续供帧。用 Timer + 手动加 .common，而不是 scheduledTimer：
    /// 后者会先被塞进 default mode，再 add 一次 common，同一个 timer 挂两个
    /// mode 的行为没有文档保证。
    private func startTicker() {
        guard ticker == nil else { return }

        renderer.enqueue(into: displayLayer, remaining: 0, cdSeconds: cdSeconds, tick: 0)

        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            // 锚点递减：触发时刻记下「还剩几秒」，之后自己跑，不再读任何缓存。
            let elapsed = Date().timeIntervalSince(self.anchorTime)
            self.currentRemaining = max(0, self.anchorValue - elapsed)
            self.sentFrames += 1
            let dbg = String(format: "a%.1f c%.1f n%d", self.anchorValue, self.currentRemaining, self.pushCount)
            self.renderer.enqueue(into: self.displayLayer,
                                  remaining: self.currentRemaining,
                                  cdSeconds: self.cdSeconds,
                                  connected: self.connected,
                                  points: self.points,
                                  leftChakra: self.leftChakra,
                                  rightChakra: self.rightChakra,
                                  opponentSide: self.opponentSide,
                                  tick: self.sentFrames,
                                  debug: dbg)
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    /// 扩展检测到替身时由外部注入「还剩几秒」。只在数值真的变了时重置锚点，
    /// 否则每 0.2 秒一次的推送会把倒计时钉死在起点。
    func setRemaining(_ v: Double) {
        pushCount += 1
        // 扩展以 5Hz 推来真实剩余秒数。这里只在「确实出现新一次触发」时才
        // 挪锚点：推送值明显大于本地投影（新开表），或者已经归零。
        // 否则每 0.5 秒无条件重锚，倒计时就会被钉在推送值上来回跳。
        let projected = max(0, anchorValue - Date().timeIntervalSince(anchorTime))
        if v > projected + 0.4 || (v <= 0.001 && projected > 0.05) {
            anchorValue = max(0, v)
            anchorTime = Date()
        }
    }

    func setConnected(_ on: Bool) {
        connected = on
    }

    /// 实时融合分数，未触发时显示在 READY 下面。
    func setPoints(_ v: Int) {
        points = v
    }

    /// 两侧奥义点，常驻显示在画面顶部；对手那侧用橙色标出来。
    func setChakra(left: Int, right: Int, opponentSide: Int) {
        leftChakra = left
        rightChakra = right
        self.opponentSide = opponentSide
    }

    func setCD(_ seconds: Double) {
        cdSeconds = max(1, seconds)
    }

    // MARK: 控制

    func startPiP() {
        // PiP 起播需要 active 的 playback session，否则 startPictureInPicture 会失败
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            lastError = "音频会话启动失败：\(error.localizedDescription)"
        }

        // 关键：切到游戏后系统会把「没在放音频」的 App 挂起，挂起后这里的
        // 10fps 定时器就停了，小窗只能冻在最后一帧。灌一段静音让 App 一直
        // 有后台执行权，画中画才能真正跟着倒计时走。
        SilentKeeper.shared.start()

        guard pipController != nil else {
            lastError = "PiP 控制器未初始化，先 attach 到视图"
            return
        }
        lastError = nil

        // 内联画面必须先真的出过一帧，isPictureInPicturePossible 才会转 true。
        // 这一帧刚入队、layer 还没消费完，立刻判断必然是 false，所以下面带重试。
        sentFrames += 1
        renderer.enqueue(into: displayLayer,
                         remaining: currentRemaining,
                         cdSeconds: cdSeconds,
                         connected: connected,
                         points: points,
                         tick: sentFrames)

        attemptStart(retries: 8)
    }

    /// 拉起画中画。isPictureInPicturePossible 是异步就绪的（layer 要真正
    /// 渲染过内容、timebase 要跑起来），点一次就判死会误报，这里每 0.4 秒
    /// 重试一次，最多 8 次（约 3.2 秒）。
    private func attemptStart(retries: Int) {
        guard let pipController else { return }
        if pipController.isPictureInPicturePossible {
            pipController.startPictureInPicture()
            return
        }
        guard retries > 0 else {
            lastError = "画中画仍不可用：确认已点「开始直播」，并在系统设置里允许本 App 使用画中画"
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.active else { return }
            self.attemptStart(retries: retries - 1)
        }
    }

    func stopPiP() {
        pipController?.stopPictureInPicture()
    }
}

// MARK: - PiP Delegate

extension PiPHost: AVPictureInPictureControllerDelegate {

    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        DispatchQueue.main.async { self.active = true }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        DispatchQueue.main.async { self.active = false }
    }

    func pictureInPictureController(_ c: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        DispatchQueue.main.async { self.lastError = error.localizedDescription }
    }

    func pictureInPictureController(_ c: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
                                    completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}

// MARK: - SampleBuffer Playback Delegate

extension PiPHost: AVPictureInPictureSampleBufferPlaybackDelegate {

    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
        // 不需要真实播放状态
    }

    /// 返回无限时长，让 PiP 不显示进度条和快进按钮
    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool {
        false
    }

    func pictureInPictureController(_ c: AVPictureInPictureController,
                                    didTransitionToRenderSize newSize: CMVideoDimensions) {
        // 可在此按新尺寸重排绘制，当前固定 320×180 已足够
    }

    func pictureInPictureController(_ c: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

// MARK: - 把 displayLayer 塞进 SwiftUI

/// 一个承载 AVSampleBufferDisplayLayer 的 UIView，SwiftUI 里当背景板用。
struct PiPLayerView: UIViewRepresentable {

    final class HostView: UIView {
        var onReady: ((UIView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onReady?(self) }
        }
    }

    let pip: PiPHost

    func makeUIView(context: Context) -> HostView {
        let v = HostView()
        v.backgroundColor = .clear
        v.onReady = { [weak pip] host in
            pip?.attach(to: host)
        }
        return v
    }

    func updateUIView(_ uiView: HostView, context: Context) {}
}
