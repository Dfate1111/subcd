//
//  CDConfig.swift
//  SubCD — 火影忍者手游 对方替身 CD 计时器
//  五通道融合检测（白亮 / 帧差 / 前景 / 位移 / 音频），画中画显示
//
//  Shared：主 App 与 Broadcast Extension 共用。
//

import Foundation
import CoreGraphics

// MARK: - 常量

enum CDMath {
    /// 分析画布尺寸。所有视觉检测都在 160×90 上做，等价于把 1080p 缩到 1/12，
    /// 每帧约 1.4 万像素，60fps 下 CPU 占用可忽略。
    static let analysisWidth = 160
    static let analysisHeight = 90

    /// 火影手游决斗场替身术基础 CD。会被秘卷/忍具改变，所以是可配置项而非硬编码。
    static let defaultCD: Double = 15.0

    /// 归一化 ROI（原点是左上角，16:9 画布）。
    static let defaultROI = CGRect(x: 0.33, y: 0.42, width: 0.34, height: 0.42)

    /// 音频通道：FFT 点数。512 @48kHz ≈ 10.7ms 一窗。
    static let fftSize = 512

    /// 音频 spike 之后多久内抵达的视频帧算「同一时刻」。
    static let audioCoincidenceWindow: Double = 0.05

    /// 音频流多久没来就算这条通道死了（权重自动让出）
    static let audioDeadAfter: Double = 2.0

    /// 把 x 从 [lo, hi] 线性映射到 [0, 1] 并夹紧。
    /// 融合层用它把原始物理量换成「通道置信度」。
    static func ramp(_ x: Double, _ lo: Double, _ hi: Double) -> Double {
        guard hi > lo else { return x >= hi ? 1 : 0 }
        return min(1, max(0, (x - lo) / (hi - lo)))
    }
}

// MARK: - 配置

struct CDConfig: Codable, Equatable {

    // ── 基础 ──

    /// 替身 CD 秒数
    var cdSeconds: Double = CDMath.defaultCD

    /// 触发后锁定秒数，避免一次替身重复计数
    var lockSeconds: Double = 3.0

    /// 连续多少帧过线才确认
    var framesToTrigger: Int = 4

    /// 开始采集后的预热秒数：这段内不触发，留给背景模型建立（开局加载动画很亮）
    var warmupSeconds: Double = 1.5

    // ── 通道 1/2：白亮 + 帧差（视觉主判据） ──

    /// 判为「白亮」的通道阈值（R/G/B 全部 >= 该值）
    var whiteLevel: Int = 200
    /// 白亮占比相对慢速基线的**跃升**门槛（不是绝对值门槛）。
    /// 替身烟在深色地面上能把占比从 0.05 拉到 0.6，跃升 0.55 远高于 0.12；
    /// 而站在浅色地面/S 级白地图上，常态白亮就有 0.4～0.5，跃升接近 0，不会误开表。
    var whiteRatioMin: Double = 0.12
    var meanDiffMin: Double = 0.045

    // ── 通道 3/4：前景 + 位移（背景模型） ──

    /// 灰度与背景模型差多少算「前景像素」
    var fgPixelThreshold: Int = 22

    /// 前景占比相对基线的跃升门槛（同样是跃升量，不是绝对值）
    var fgRatioMin: Double = 0.20

    /// 前景质心位移门槛（归一化到 ROI 宽高，0.22 ≈ 横向跳 1/5 个 ROI）
    var fgShiftMin: Double = 0.22

    // ── 通道 5：音频 ──

    var useAudio: Bool = true
    var audioSpikeDb: Double = 9.0
    var audioFloorDb: Double = -38.0
    var audioBandRatioMin: Double = 0.35
    /// 音频能否单独触发（雪地/白屏等视觉失效场地）
    var audioSoloTrigger: Bool = false

    // ── 融合权重（谁更可信） ──

    /// 白烟是替身最独有的特征，权重给到 2.0：它单独满分就能顶起大半分数
    var wWhite: Double = 2.0
    var wDiff: Double = 1.0
    var wFg: Double = 0.8
    var wShift: Double = 1.0
    var wAudio: Double = 1.2

    /// 白亮跃升需要连续满足的帧数。
    /// 刀光、暴击白闪、冲击波都是一两帧的尖峰；替身烟团会连成 0.3 秒以上。
    /// 这一条比调门槛数值更管用——把门槛往上调，真替身也会一起漏掉。
    var whiteFrames: Int = 4

    /// 触发所需融合分数。默认 2.6 ≈ 白烟满分(2.0) + 任意一路及格。
    var fireLevel: Double = 2.6

    /// 单帧即触发的高置信门槛。默认 3.4 ≈ 白烟 + 帧差 + 位移全满。
    var instantLevel: Double = 3.4

    /// 允许音频单独触发时的门槛（音频满分 1.2 > 1.0，所以能过）
    var audioSoloLevel: Double = 1.0

    // ── 通道 6：奥义点（确定性信号，优先级最高） ──

    /// 火影手游里替身术固定扣 1 个奥义点，奥义扣 4 个。
    /// 所以「点数恰好减 1」几乎等价于「对面用了替身」——这是离散事件，
    /// 不像画面亮度那样要靠猜。它一旦可用就不该再让视觉通道抢答。
    var useChakra: Bool = true

    /// 左边的第一颗点在屏幕上的归一化横坐标。
    /// 1920×1080 基准下实测 206 像素（左方第一豆），换算成 0.107。
    var chakraX: Double = 0.1073

    /// 点中心的归一化纵坐标。1920×1080 基准下 110 像素，换算 0.102。
    var chakraY: Double = 0.1019

    /// 相邻两颗点之间的归一化横距。实测 30.5 像素，换算 0.0159。
    var chakraStepX: Double = 0.0159

    /// 右边（对方）第一颗点的归一化横坐标。实测 1708 像素，换算 0.890。
    /// 注意右侧的点是从右往左排的，第一颗最靠右。
    var chakraRightX: Double = 0.8896

    /// 采样半径（归一化，已不参与判定：单点固定取 3×3 平均）
    var chakraRadius: Double = 0.0040

    /// 亮度门槛（YUV 路径用）。暗青 Y 上界约 60、亮蓝下界约 89，取 70 最稳。
    var chakraLevel: Int = 70

    /// 一排几个点。普通忍者 4 个，部分忍者 6 个。
    var chakraCount: Int = 4

    /// 监视哪一侧：0 = 左（我方），1 = 右（对方）。默认盯对方。
    /// 读哪一侧的奥义点：0 = 左（对手在左），1 = 右（对手在右）。
    /// 判不准就留空让 myNickname 自动判定，别手动猜。
    var chakraSide: Int = 0
    /// 自己的游戏昵称。血条旁会显示玩家名，读到它就知道哪条血条是自己的。
    var myNickname: String = "妖猫"

    // ── 通道 7：替身音效模板 ──

    /// 录一次替身音效，之后按频谱形状认它。这是唯一能回答「这是不是替身」
    /// 而不是「有没有动静」的一路——代价是要先录模板。
    var useTemplate: Bool = false

    /// 相似度门槛。0.82 是归一化互相关的常用档；误报多就上调到 0.88。
    var templateMinScore: Double = 0.82

    // ── ROI（归一化） ──

    var roiX: Double = Double(CDMath.defaultROI.minX)
    var roiY: Double = Double(CDMath.defaultROI.minY)
    var roiW: Double = Double(CDMath.defaultROI.width)
    var roiH: Double = Double(CDMath.defaultROI.height)

    var roi: CGRect {        get { CGRect(x: roiX, y: roiY, width: roiW, height: roiH) }
        set {
            roiX = Double(newValue.minX); roiY = Double(newValue.minY)
            roiW = Double(newValue.width); roiH = Double(newValue.height)
        }
    }

    init() {}

    // 手写解码：老版本存下来的 JSON 缺少新字段时必须回落到默认值，
    // 否则合成的 Codable 会因 key 缺失整份解码失败，用户校准全丢。
    enum CodingKeys: String, CodingKey {
        case cdSeconds, lockSeconds, framesToTrigger, warmupSeconds
        case whiteLevel, whiteRatioMin, meanDiffMin
        case fgPixelThreshold, fgRatioMin, fgShiftMin
        case useAudio, audioSpikeDb, audioFloorDb, audioBandRatioMin, audioSoloTrigger
        case wWhite, wDiff, wFg, wShift, wAudio, whiteFrames
        case useChakra = "useChakraV2"
        case chakraX = "chakraX2", chakraY = "chakraY2"
        case chakraStepX = "chakraStepX2", chakraRightX = "chakraRightX2"
        case chakraRadius, chakraLevel = "chakraLevel2", chakraCount = "chakraCount2"
        case chakraSide
        case myNickname
        case useTemplate, templateMinScore
        case fireLevel, instantLevel, audioSoloLevel
        case roiX, roiY, roiW, roiH
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CDConfig()
        cdSeconds   = try c.decodeIfPresent(Double.self, forKey: .cdSeconds) ?? d.cdSeconds
        lockSeconds = try c.decodeIfPresent(Double.self, forKey: .lockSeconds) ?? d.lockSeconds
        framesToTrigger = try c.decodeIfPresent(Int.self, forKey: .framesToTrigger) ?? d.framesToTrigger
        whiteFrames = try c.decodeIfPresent(Int.self, forKey: .whiteFrames) ?? d.whiteFrames
        warmupSeconds = try c.decodeIfPresent(Double.self, forKey: .warmupSeconds) ?? d.warmupSeconds
        whiteLevel  = try c.decodeIfPresent(Int.self, forKey: .whiteLevel) ?? d.whiteLevel
        whiteRatioMin = try c.decodeIfPresent(Double.self, forKey: .whiteRatioMin) ?? d.whiteRatioMin
        meanDiffMin = try c.decodeIfPresent(Double.self, forKey: .meanDiffMin) ?? d.meanDiffMin
        fgPixelThreshold = try c.decodeIfPresent(Int.self, forKey: .fgPixelThreshold) ?? d.fgPixelThreshold
        fgRatioMin  = try c.decodeIfPresent(Double.self, forKey: .fgRatioMin) ?? d.fgRatioMin
        fgShiftMin  = try c.decodeIfPresent(Double.self, forKey: .fgShiftMin) ?? d.fgShiftMin
        useAudio    = try c.decodeIfPresent(Bool.self, forKey: .useAudio) ?? d.useAudio
        audioSpikeDb = try c.decodeIfPresent(Double.self, forKey: .audioSpikeDb) ?? d.audioSpikeDb
        audioFloorDb = try c.decodeIfPresent(Double.self, forKey: .audioFloorDb) ?? d.audioFloorDb
        audioBandRatioMin = try c.decodeIfPresent(Double.self, forKey: .audioBandRatioMin) ?? d.audioBandRatioMin
        audioSoloTrigger = try c.decodeIfPresent(Bool.self, forKey: .audioSoloTrigger) ?? d.audioSoloTrigger
        wWhite = try c.decodeIfPresent(Double.self, forKey: .wWhite) ?? d.wWhite
        wDiff  = try c.decodeIfPresent(Double.self, forKey: .wDiff) ?? d.wDiff
        wFg    = try c.decodeIfPresent(Double.self, forKey: .wFg) ?? d.wFg
        wShift = try c.decodeIfPresent(Double.self, forKey: .wShift) ?? d.wShift
        wAudio = try c.decodeIfPresent(Double.self, forKey: .wAudio) ?? d.wAudio
        fireLevel = try c.decodeIfPresent(Double.self, forKey: .fireLevel) ?? d.fireLevel
        instantLevel = try c.decodeIfPresent(Double.self, forKey: .instantLevel) ?? d.instantLevel
        audioSoloLevel = try c.decodeIfPresent(Double.self, forKey: .audioSoloLevel) ?? d.audioSoloLevel
        useChakra = try c.decodeIfPresent(Bool.self, forKey: .useChakra) ?? d.useChakra
        chakraX = try c.decodeIfPresent(Double.self, forKey: .chakraX) ?? d.chakraX
        chakraY = try c.decodeIfPresent(Double.self, forKey: .chakraY) ?? d.chakraY
        chakraStepX = try c.decodeIfPresent(Double.self, forKey: .chakraStepX) ?? d.chakraStepX
        chakraRightX = try c.decodeIfPresent(Double.self, forKey: .chakraRightX) ?? d.chakraRightX
        chakraRadius = try c.decodeIfPresent(Double.self, forKey: .chakraRadius) ?? d.chakraRadius
        chakraLevel = try c.decodeIfPresent(Int.self, forKey: .chakraLevel) ?? d.chakraLevel
        chakraCount = try c.decodeIfPresent(Int.self, forKey: .chakraCount) ?? d.chakraCount
        chakraSide = try c.decodeIfPresent(Int.self, forKey: .chakraSide) ?? d.chakraSide
        myNickname = try c.decodeIfPresent(String.self, forKey: .myNickname) ?? d.myNickname
        useTemplate = try c.decodeIfPresent(Bool.self, forKey: .useTemplate) ?? d.useTemplate
        templateMinScore = try c.decodeIfPresent(Double.self, forKey: .templateMinScore) ?? d.templateMinScore
        roiX = try c.decodeIfPresent(Double.self, forKey: .roiX) ?? d.roiX
        roiY = try c.decodeIfPresent(Double.self, forKey: .roiY) ?? d.roiY
        roiW = try c.decodeIfPresent(Double.self, forKey: .roiW) ?? d.roiW
        roiH = try c.decodeIfPresent(Double.self, forKey: .roiH) ?? d.roiH
    }

    /// 所有通道满权重之和，融合层做归一化用
    var nominalWeight: Double { wWhite + wDiff + wFg + wShift + wAudio }
}

// MARK: - 通道输入

/// 一帧里五个通道的原始观测量
struct ChannelSignals {
    var whiteRatio: Double = 0
    var meanDiff: Double = 0
    var fgRatio: Double = 0
    var fgShift: Double = 0
    var audioDb: Double = -120
    var bandRatio: Double = 0
    var audioSpike: Bool = false
}

/// 每条通道当前是否可信。死通道的权重让出来，避免拖累总分。
struct ChannelHealth {
    var audio: Bool = true
    var video: Bool = true
}

// MARK: - 状态机（纯逻辑，两端共用，可单测）

/// 五通道加权投票 + 帧数确认 + 锁定。
///
/// 每个通道先把自己映射成 0..1 的「置信度」，再按权重累加成分数：
///
///     score = wWhite·v白亮 + wDiff·v帧差 + wFg·v前景 + wShift·v位移 + wAudio·v音频
///
/// 死通道（音频流断了）会把权重让出来并重新归一化，所以少一条通道时
/// 剩下几条依然能被判到满分——这是「不因单点故障而整体失准」的关键。
struct SubstituteCDState {
    var config: CDConfig
    var fps: Double = 60

    private(set) var remaining: Double = 0
    private(set) var lastSignals = ChannelSignals()
    private(set) var lastScore: Double = 0
    private(set) var lastInstant: Bool = false
    /// 当前画面被判为「纯静态白屏」（多半是 SubCD 自己的界面或加载页），此时分数归零
    private(set) var isStaticWhite: Bool = false
    private(set) var lastFireReason: String = ""
    private(set) var triggerCount: Int = 0

    /// 各通道置信度，UI 上用来判断调哪个
    private(set) var vWhite: Double = 0
    private(set) var vDiff: Double = 0
    private(set) var vFg: Double = 0
    private(set) var vShift: Double = 0
    private(set) var vAudio: Double = 0

    private var lockLeft: Double = 0
    private var warmLeft: Double = 0
    private var hits: Int = 0
    /// 白亮占比与前景占比的慢速基线。负数表示还没初始化。
    /// 这两个指标看绝对值会误判（浅色地面、雪地、白地图常态就高于门槛），
    /// 减去基线只看跃升量，才抓得住「突然冒出一团白烟」这个本体特征。
    private var whiteBase: Double = -1
    private var fgBase: Double = -1
    /// 白亮跃升连续满足的帧数。刀光只顶一两帧，烟团顶十几帧。
    private var whiteStreak: Int = 0
    /// 上一帧读到的奥义点数，-1 表示这一帧没读到
    private var lastChakra: Int = -1
    /// 最近一次读到的奥义点数，UI 上用来确认框有没有对准
    private(set) var chakraPoints: Int = -1

    init(config: CDConfig = CDConfig(), fps: Double = 60) {
        self.config = config
        self.fps = fps
    }

    /// 开始采集时调用：进入预热期，期间只累计命中不触发。
    /// 开局加载动画、切场景白闪都在这段时间内，不预热会开局就开表。
    mutating func beginWarmup() {
        warmLeft = max(0, config.warmupSeconds)
    }

    mutating func reset() {
        remaining = 0; lockLeft = 0; warmLeft = 0; hits = 0
        lastSignals = ChannelSignals()
        lastScore = 0; lastInstant = false
        isStaticWhite = false
        vWhite = 0; vDiff = 0; vFg = 0; vShift = 0; vAudio = 0
        whiteBase = -1; fgBase = -1; whiteStreak = 0
    }

    /// 喂一帧，返回剩余 CD（秒）。
    @discardableResult
    mutating func update(_ s: ChannelSignals,
                         health: ChannelHealth = ChannelHealth(),
                         chakra: Int = -1,
                         templateHit: Bool = false) -> Double {
        let frame = 1.0 / max(fps, 1.0)
        let cfg = config
        lastSignals = s

        // 1) 各通道 → 0..1
        //    门槛设在「刚好满分」，半门槛开始给分，这样弱信号也能累积
        if whiteBase < 0 { whiteBase = s.whiteRatio }
        if fgBase < 0 { fgBase = s.fgRatio }
        let whiteLift = max(0, s.whiteRatio - whiteBase)
        let fgLift    = max(0, s.fgRatio    - fgBase)

        vWhite = CDMath.ramp(whiteLift,    cfg.whiteRatioMin * 0.5, cfg.whiteRatioMin)
        vDiff  = CDMath.ramp(s.meanDiff,   cfg.meanDiffMin  * 0.5, cfg.meanDiffMin)
        vFg    = CDMath.ramp(fgLift,       cfg.fgRatioMin   * 0.5, cfg.fgRatioMin)
        vShift = CDMath.ramp(s.fgShift,    cfg.fgShiftMin   * 0.5, cfg.fgShiftMin)
        vAudio = (cfg.useAudio && s.audioSpike) ? 1.0 : 0.0

        // 2) 按健康度加权求和，并把权重缺口补回来
        var raw = 0.0
        var live = 0.0
        if health.video {
            raw += cfg.wWhite * vWhite
            raw += cfg.wDiff  * vDiff
            raw += cfg.wFg    * vFg
            raw += cfg.wShift * vShift
            live += cfg.wWhite + cfg.wDiff + cfg.wFg + cfg.wShift
        }
        if health.audio && cfg.useAudio {
            raw += cfg.wAudio * vAudio
            live += cfg.wAudio
        }
        let nominal = max(cfg.nominalWeight, 0.001)
        var score = live > 0.001 ? raw * (nominal / live) : 0

        // 纯静态白屏不算：SubCD 自己的白色界面、加载页、纯白过场都会让白亮通道
        // 满值。整块白 + 帧差为零是这类画面的指纹——真替身哪怕在雪地，也会带着
        // 位移和色彩抖动，不会两帧之间一点变化都没有。
        isStaticWhite = (s.whiteRatio > 0.92 && s.meanDiff < 0.002)
        if isStaticWhite { score = 0 }

        // 3) 三条触发路径
        //    替身必有白烟，而且烟团是「持续」的：刀光、暴击白闪、冲击波只有
        //    一两帧，烟团能顶十几帧。所以这里既要求白亮在场，也要求它连续在场。
        //    光调门槛数值挡不住攻击——攻击白光的跃升本来就跟烟团一样高。
        if vWhite >= 0.35 { whiteStreak += 1 } else { whiteStreak = 0 }
        let whitePresent = whiteStreak >= cfg.whiteFrames

        lastScore = score

        // 严格判据：白烟、前景、位移必须**同帧**在场。
        // 只要放宽到「任意一路满分就能凑够分数」，血条滚动、技能图标转圈、
        // 连击数字、回合横幅进出的那几帧都能把某一路顶到 1.0，于是乱开表。
        // 真正的替身是一团白烟 + 人物换了位置，三件事必然同时发生。
        let triplePresent = vWhite >= 0.5 && vFg >= 0.5 && vShift >= 0.3

        // 单帧即触发也必须有白亮底子，否则连打的白闪照样能瞬间开表
        lastInstant = score >= cfg.instantLevel && whiteStreak >= 2 && triplePresent

        let audioOnly = cfg.audioSoloTrigger && vAudio >= 1 && score >= cfg.audioSoloLevel
        let passed = audioOnly || (whitePresent && triplePresent && score >= cfg.fireLevel)

        // 4b) 替身音效命中：只有「当前没有在计时」才算新事件。
        //     已经在冷却里说明这次多半是自己放的、或者是对手刚才那一下的尾音，
        //     重复开表会把对手真正的 CD 顶掉。
        let templateFire = cfg.useTemplate && templateHit && remaining < 0.5

        // 4) 奥义点：确定性最高的一路。替身固定扣 1 点，奥义扣 4 点。
        //    只要读到「恰好少 1 点」，就不必等视觉通道投票，当帧直接开表。
        //    少 2 点以上不认——那是放奥义或被连招打到，不是替身。
        //    点数回涨（自然回复）不认。
        chakraPoints = chakra
        var chakraFire = false
        if cfg.useChakra && chakra >= 0 && chakra <= cfg.chakraCount {
            if lastChakra >= 0 && chakra == lastChakra - 1 { chakraFire = true }
            lastChakra = chakra
        } else {
            lastChakra = -1
        }

        hits = passed ? hits + 1 : 0

        // 4c) 点数读得到的时候，视觉通道一律闭嘴。
        //     参考同类工具的做法：既然能直接数出「少了一点」，就没必要再去猜
        //     「这团白是不是烟」。血条滚动、技能图标转圈、回合横幅进出都会
        //     在视觉通道上留下满分的假信号，而点数不会说谎。
        let chakraTrusted = cfg.useChakra && chakra >= 0 && chakra <= cfg.chakraCount
        let visualFire = !chakraTrusted

        var fire = false
        var reason = ""
        if lockLeft <= 0 && warmLeft <= 0 {
            if chakraFire {
                fire = true
                reason = "C"
            } else if visualFire, lastInstant {
                fire = true
                reason = "!" + dominantChannel()
            } else if visualFire, passed, hits >= cfg.framesToTrigger {
                fire = true
                reason = dominantChannel()
            }
        }

        // 音效命中不受帧数确认约束（声音本身就是瞬时事件），但受 remaining 门控，
        // 所以放在上面的分支之后单独判，不跟视觉投票抢优先级。
        if templateFire && !fire {
            fire = true
            reason = "T"
        }

        if fire {
            remaining = cfg.cdSeconds
            lockLeft = cfg.lockSeconds
            hits = 0
            triggerCount += 1
            lastFireReason = reason
        }

        if warmLeft > 0 { warmLeft = max(0, warmLeft - frame) }
        if lockLeft > 0 { lockLeft = max(0, lockLeft - frame) }
        if remaining > 0 { remaining = max(0, remaining - frame) }

        // 基线只在「没开表、不在预热」时缓慢跟随。让烟本身参与基线更新的话，
        // 一团持续七八帧的白烟会把基线抬上去，下一刀就抓不到了。
        if !fire && warmLeft <= 0 {
            whiteBase = whiteBase * 0.98 + s.whiteRatio * 0.02
            fgBase    = fgBase    * 0.98 + s.fgRatio    * 0.02
        }
        return remaining
    }

    /// 分数贡献最大的那条通道。只用 ASCII 代号：reason 会进 Darwin 通知名，
    /// 非 ASCII 在中英混排的 name 里跨进程传输不稳。
    /// W=白亮 D=帧差 F=前景 S=位移 A=音频
    private func dominantChannel() -> String {
        let cfg = config
        let pairs: [(String, Double)] = [
            ("W", cfg.wWhite * vWhite),
            ("D", cfg.wDiff  * vDiff),
            ("F", cfg.wFg    * vFg),
            ("S", cfg.wShift * vShift),
            ("A", cfg.wAudio * vAudio)
        ]
        return pairs.max { $0.1 < $1.1 }?.0 ?? "-"
    }
}

// MARK: - 跨进程共享存储

/// 存储策略：能拿到 App Group 就用它（付费账号，命中即生效、零通知开销），
/// 拿不到就退回本进程 standard —— 此时跨进程同步完全依赖 SharedBus 的
/// Darwin 通知 payload。写入一律「本地落盘 + 发通知」，两种账号走同一条代码路径。
enum SharedStore {
    /// 有 App Group capability 时填这里，与 project.yml 里的一致
    static let groupID = "group.com.example.subcd"

    /// 探针法在这里是失效的：没有 App Groups entitlement 时
    /// `UserDefaults(suiteName:)` 并不返回 nil，它会给一个落在本进程容器里的
    /// 「假 group」，写进去读回来都成功，探针根本区分不出来。
    /// 后果是主 App 每 0.5 秒 pull 一次，从那个空 suite 读出 0，把扩展推过来的
    /// 真值覆盖掉——画中画就永远显示 READY，而这看起来跟「检测没触发」一模一样。
    /// 所以这里直接认定没有 App Group，跨进程一律走 Darwin 通知 + 本地 TCP，
    /// 配置与状态只在本进程的 standard 里留一份缓存。
    static var groupAvailable: Bool { false }

    static let remainingKey = "subcd.remaining"     // Double
    static let configKey = "subcd.config"           // Data(JSON)
    static let activeKey = "subcd.broadcastActive"  // Bool

    // 调试指标
    static let whiteKey = "subcd.whiteRatio"
    static let diffKey = "subcd.meanDiff"
    static let fgRatioKey = "subcd.fgRatio"
    static let fgShiftKey = "subcd.fgShift"
    static let audioDbKey = "subcd.audioDb"
    static let bandKey = "subcd.audioBandRatio"
    static let audioSpikeKey = "subcd.audioSpike"
    static let scoreKey = "subcd.score"
    static let reasonKey = "subcd.reason"
    static let audioAliveKey = "subcd.audioAlive"

    static var defaults: UserDefaults { .standard }

    // MARK: 配置

    static func loadConfig() -> CDConfig {
        guard let data = defaults.data(forKey: configKey),
              let cfg = try? JSONDecoder().decode(CDConfig.self, from: data) else {
            return CDConfig()
        }
        return cfg
    }

    /// 只写本地，不发通知。给接收方用，避免 cfg 通知在两端来回反射。
    static func cacheConfig(_ cfg: CDConfig) {
        guard let data = try? JSONEncoder().encode(cfg) else { return }
        defaults.set(data, forKey: configKey)
    }

    static func saveConfig(_ cfg: CDConfig) {
        cacheConfig(cfg)
        SharedBus.postConfig(cfg)
    }

    // MARK: 倒计时

    static func writeRemaining(_ v: Double) {
        defaults.set(v, forKey: remainingKey)
        SharedBus.post("remain", String(format: "%.4f", v))
    }

    static func readRemaining() -> Double {
        defaults.double(forKey: remainingKey)
    }

    // MARK: 调试指标

    struct Metrics {
        var white: Double = 0
        var diff: Double = 0
        var fgRatio: Double = 0
        var fgShift: Double = 0
        var audioDb: Double = -120
        var bandRatio: Double = 0
        var audioSpike: Bool = false
        var score: Double = 0
        var reason: String = ""
        var audioAlive: Bool = false
        /// ROI 内的平均灰度（0..255）。贴 0 说明扩展拿到的是黑帧，
        /// 这时候所有视觉通道都会归零，和「阈值太高」完全是两回事。
        var luma: Double = 0
        /// 源帧像素格式（FourCC）。不是 32BGRA 时走 CIImage 兜底路径。
        var fmt: Int = 0
        /// 奥义点读数（0..chakraCount），-1 表示没读到
        var chakra: Int = -1
        /// 音效模板相似度 0..1
        var templateScore: Double = 0
        /// 左侧那排奥义点（给用户核对哪边是自己）
        var leftChakra: Int = -1
        /// 右侧那排奥义点
        var rightChakra: Int = -1
        /// 自动判定出来的「我方在左(0)/在右(1)」，-1 表示还没判定出来
        var mySide: Int = -1
    }

    static func writeMetrics(_ m: Metrics) {
        defaults.set(m.white, forKey: whiteKey)
        defaults.set(m.diff, forKey: diffKey)
        defaults.set(m.fgRatio, forKey: fgRatioKey)
        defaults.set(m.fgShift, forKey: fgShiftKey)
        defaults.set(m.audioDb, forKey: audioDbKey)
        defaults.set(m.bandRatio, forKey: bandKey)
        defaults.set(m.audioSpike ? 1 : 0, forKey: audioSpikeKey)
        defaults.set(m.score, forKey: scoreKey)
        defaults.set(m.reason, forKey: reasonKey)
        defaults.set(m.audioAlive ? 1 : 0, forKey: audioAliveKey)
        SharedBus.postMetrics(m)
    }

    static func readMetrics() -> Metrics {
        Metrics(white: defaults.double(forKey: whiteKey),
                diff: defaults.double(forKey: diffKey),
                fgRatio: defaults.double(forKey: fgRatioKey),
                fgShift: defaults.double(forKey: fgShiftKey),
                audioDb: defaults.double(forKey: audioDbKey),
                bandRatio: defaults.double(forKey: bandKey),
                audioSpike: defaults.integer(forKey: audioSpikeKey) != 0,
                score: defaults.double(forKey: scoreKey),
                reason: defaults.string(forKey: reasonKey) ?? "",
                audioAlive: defaults.integer(forKey: audioAliveKey) != 0)
    }

    // MARK: 广播状态

    static func setActive(_ v: Bool) {
        defaults.set(v, forKey: activeKey)
        SharedBus.postActive(v)
    }

    static func isActive() -> Bool {
        defaults.bool(forKey: activeKey)
    }
}

