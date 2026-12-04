//
//  CDConfig.swift
//  SubCD（App 与广播扩展共享）
//
//  只做一件事：盯着对手那排奥义点，减 1 就开表。
//
//  为什么砍到只剩这一路：
//  替身术固定消耗自己 1 个奥义点，这是游戏写死的规则，读数减 1 就是替身，
//  不需要任何图像统计去猜。之前那套白亮/帧差/前景/位移/音频的加权投票，
//  遇到血条滚动、技能图标转圈、回合横幅进出都会把某一路顶满，误报压不住。
//  像素级读点 + 昵称判阵营，两件事就够了，而且快、稳、不耗电。
//

import Foundation
import CoreGraphics

enum CDMath {
    /// 替身的基础冷却。会被秘卷/忍具改，所以做成可调。
    static let defaultCD: Double = 15.0
}

struct CDConfig: Codable, Equatable {

    // MARK: 计时

    /// 替身 CD（秒）
    var cdSeconds: Double = CDMath.defaultCD
    /// 开表后的静默期。防止一次替身被读成连续两次。
    var lockSeconds: Double = 3.0
    /// 进入对局后的热身：读数稳定前不判定，避开加载画面和回合横幅。
    var warmupSeconds: Double = 1.5

    // MARK: 奥义点

    var useChakra: Bool = true
    /// 左方第一颗点的归一化 X。
    /// 实测自 2622×1206 对局截图：四颗点中心 x = 421 / 455 / 489 / 523，y = 139。
    var chakraX: Double = 0.1605
    /// 点的归一化 Y
    var chakraY: Double = 0.1153
    /// 相邻两颗点的水平间距
    var chakraStepX: Double = 0.0130
    /// 右方第一颗点的归一化 X（右侧从右往左排，第一颗最靠右）。
    /// 同一张截图右侧四颗 x = 2196 / 2160 / 2128 / 2094。
    var chakraRightX: Double = 0.8375
    /// 亮度门槛：暗紫空槽的 Y 约 53，亮蓝实点在 Y≈200 以上，70 落得很安全
    var chakraLevel: Double = 70
    /// 一局最多几颗点（普通忍者 4，个别 6）
    var chakraCount: Int = 4

    /// 采集缓冲里画面的旋转：把缓冲转多少度才正过来。
    /// 横屏游戏在 ReplayKit 里给的是竖屏缓冲（实测 884×1920），必须转 90 或 270。
    var screenRotation: Int = 90

    /// 读哪一侧：0 = 左，1 = 右。昵称识别成功后会被自动改写。
    var chakraSide: Int = 0

    // MARK: 身份

    /// 自己的游戏昵称。血条旁会显示玩家名，读到它就知道哪排点是自己。
    var myNickname: String = "妖猫"

    // MARK: - 解码

    private static let defaultConfig = CDConfig()

    private enum CodingKeys: String, CodingKey {
        case cdSeconds, lockSeconds, warmupSeconds
        case useChakra, chakraLevel, chakraSide, myNickname
        case chakraCount = "chakraCount3"
        case screenRotation = "screenRotationV1"
        // 点位换过三代默认值，一律换成新 key，否则手机上存着的旧坐标会盖掉新的。
        case chakraX = "chakraX3"
        case chakraY = "chakraY3"
        case chakraStepX = "chakraStepX3"
        case chakraRightX = "chakraRightX3"
    }

    init() {}

    /// 手写解码：合成版遇到旧 JSON 缺 key 会整份失败，校准一次全丢。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CDConfig.defaultConfig
        cdSeconds = try c.decodeIfPresent(Double.self, forKey: .cdSeconds) ?? d.cdSeconds
        lockSeconds = try c.decodeIfPresent(Double.self, forKey: .lockSeconds) ?? d.lockSeconds
        warmupSeconds = try c.decodeIfPresent(Double.self, forKey: .warmupSeconds) ?? d.warmupSeconds
        useChakra = try c.decodeIfPresent(Bool.self, forKey: .useChakra) ?? d.useChakra
        chakraX = try c.decodeIfPresent(Double.self, forKey: .chakraX) ?? d.chakraX
        chakraY = try c.decodeIfPresent(Double.self, forKey: .chakraY) ?? d.chakraY
        chakraStepX = try c.decodeIfPresent(Double.self, forKey: .chakraStepX) ?? d.chakraStepX
        chakraRightX = try c.decodeIfPresent(Double.self, forKey: .chakraRightX) ?? d.chakraRightX
        chakraLevel = try c.decodeIfPresent(Double.self, forKey: .chakraLevel) ?? d.chakraLevel
        chakraCount = try c.decodeIfPresent(Int.self, forKey: .chakraCount) ?? d.chakraCount
        screenRotation = try c.decodeIfPresent(Int.self, forKey: .screenRotation) ?? d.screenRotation
        chakraSide = try c.decodeIfPresent(Int.self, forKey: .chakraSide) ?? d.chakraSide
        myNickname = try c.decodeIfPresent(String.self, forKey: .myNickname) ?? d.myNickname
    }
}

// MARK: - 计时状态机

/// 唯一判据：对手那排奥义点比上次少 1。
///
/// 少 2 点及以上不认——那是奥义，不是替身。点数回升只更新基准，不开表。
struct SubstituteCDState {

    var config: CDConfig
    private(set) var remaining: Double = 0
    private(set) var triggerCount: Int = 0
    private(set) var lastFireReason: String = ""
    private(set) var chakraPoints: Int = -1
    /// 上一帧的对手点数，-1 表示还没读到过有效值
    private(set) var lastChakra: Int = -1

    private var lockLeft: Double = 0
    private var warmLeft: Double = 0
    /// 去抖：同一读数连续出现几帧。单帧误读一个点就开表，是最常见的假触发来源，
    /// 点那么大一块而判定只看中心 3×3，光标、特效、血条阴影扫过去都会闪一下。
    private var candidateChakra: Int = -1
    private var candidateHits: Int = 0
    /// 连续几帧读到「比基准少 2 点以上」。奥义扣 4 点是合法的，所以攒够 3 帧
    /// 就得承认新基准，不然点被遮住一次之后就再也开不了表。
    private var dropHits: Int = 0

    init(config: CDConfig) {
        self.config = config
    }

    mutating func beginWarmup() {
        warmLeft = config.warmupSeconds
    }

    mutating func reset() {
        remaining = 0
        lastChakra = -1
        chakraPoints = -1
        lockLeft = 0
        candidateChakra = -1
        candidateHits = 0
        dropHits = 0
    }

    /// 每帧调用。chakra 为对手那排的读数，-1 表示没读到。
    mutating func update(chakra: Int, dt: Double = 1.0 / 60.0) -> Double {
        if warmLeft > 0 { warmLeft = max(0, warmLeft - dt) }
        if lockLeft > 0 { lockLeft = max(0, lockLeft - dt) }
        if remaining > 0 { remaining = max(0, remaining - dt) }

        chakraPoints = chakra

        guard config.useChakra, chakra >= 0, chakra <= config.chakraCount else {
            // 读不到就别留着旧基准，否则下次读到会拿一帧脏数据去比
            if chakra < 0 {
                lastChakra = -1
                candidateChakra = -1
                candidateHits = 0
            }
            return remaining
        }

        // 去抖：连续 2 帧读到同一个数才承认它变了
        if chakra == candidateChakra {
            candidateHits += 1
        } else {
            candidateChakra = chakra
            candidateHits = 1
        }
        guard candidateHits >= 2 else { return remaining }

        let prev = lastChakra

        // 这一段的判据是照着那套 PC 工具的思路做的：它不做「数几个亮」，
        // 而是把整排豆的状态拼成一个组合，只有组合落在合法形态上才更新点数，
        // 对不上就整帧丢弃。这里等价实现，顺序如下：
        //   降 1        → 替身，开表
        //   升任意      → 点数回了，跟上基准
        //   降 2 及以上 → 奥义或脏帧，先不动；连续 3 帧都这样才承认（否则点被
        //                 技能特效盖住一次就再也不会开表了）
        if prev < 0 {
            lastChakra = chakra
            dropHits = 0
            return remaining
        }
        if chakra >= prev {
            lastChakra = chakra
            dropHits = 0
            return remaining
        }
        if chakra < prev - 1 {
            dropHits += 1
            if dropHits >= 3 {
                lastChakra = chakra
                dropHits = 0
            }
            return remaining
        }

        // chakra == prev - 1
        dropHits = 0
        guard warmLeft <= 0, lockLeft <= 0 else {
            lastChakra = chakra
            return remaining
        }

        lastChakra = chakra
        remaining = config.cdSeconds
        lockLeft = config.lockSeconds
        triggerCount += 1
        lastFireReason = "C"

        return remaining
    }
}

// MARK: - 跨进程数据

enum SharedStore {

    static let groupID = "group.com.example.subcd"

    /// 没有付费开发者账号就没有 App Group，跨进程全靠 SharedBus。
    static var groupAvailable: Bool { false }
    static var defaults: UserDefaults { .standard }

    private static let remainingKey = "subcd.remaining"
    private static let configKey = "subcd.config"
    private static let activeKey = "subcd.active"

    static func loadConfig() -> CDConfig {
        guard let data = defaults.data(forKey: configKey) else { return CDConfig() }
        return (try? JSONDecoder().decode(CDConfig.self, from: data)) ?? CDConfig()
    }

    /// 只写本地，不发通知。用于接收端回写，避免 cfg 通知两端互相反射。
    static func cacheConfig(_ cfg: CDConfig) {
        guard let data = try? JSONEncoder().encode(cfg) else { return }
        defaults.set(data, forKey: configKey)
    }

    static func saveConfig(_ cfg: CDConfig) {
        cacheConfig(cfg)
        SharedBus.postConfig(cfg)
    }

    static func writeRemaining(_ v: Double) {
        defaults.set(v, forKey: remainingKey)
        defaults.synchronize()
        SharedBus.post("rem", String(format: "%.3f", v))
    }

    static func readRemaining() -> Double {
        defaults.double(forKey: remainingKey)
    }

    static func setActive(_ on: Bool) {
        defaults.set(on, forKey: activeKey)
        SharedBus.post(on ? "on" : "off")
    }

    static func isActive() -> Bool {
        defaults.bool(forKey: activeKey)
    }

    // MARK: 指标

    struct Metrics {
        /// 正在计时那一侧的读数
        var chakra: Int = -1
        /// 左侧那排
        var leftChakra: Int = -1
        /// 右侧那排
        var rightChakra: Int = -1
        /// 自动判定出的「我方在左(0)/在右(1)」，-1 表示还没认出来
        var mySide: Int = -1
        /// 上次触发原因代号，空表示还没触发过
        var reason: String = ""
        /// 采集画面尺寸，用来核对点位是按哪个方向算的
        var bufW: Int = 0
        var bufH: Int = 0
    }

    static func writeMetrics(_ m: Metrics) {
        SharedBus.postMetrics(m)
    }

    static func readMetrics() -> Metrics {
        Metrics()
    }
}
