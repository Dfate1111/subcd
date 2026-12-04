import Foundation
import CoreVideo

/// 奥义点（"豆"）读数。
///
/// 判据完全照搬 PC 端同类工具的做法：**每个点读一个像素的 RGB，按三条颜色区间
/// 分成暗青 / 亮蓝 / 赤金三种状态，非暗青的个数就是点数**。不做区域统计、
/// 不做亮度直方图——那些会被背景花纹和血条渐变带偏。
///
/// 三条区间来自那套工具里实测过的值（RGB 顺序，每通道独立取区间）：
///   暗青（空槽）  13,3,1   ~ 60,55,103
///   亮蓝（普点）  0,120,170 ~ 225,255,255
///   赤金（金点）  179,19,1 ~ 255,255,206
///
/// ReplayKit 在 iOS 26 给的是 420f 双平面 YUV，没有 RGB 只有 Y。好在两者亮度
/// 分得很开：暗青的 Y 上界约 60，亮蓝下界约 89，所以 YUV 路径用 Y >= 70 判亮，
/// 判不出蓝金之分——但点数只数"亮几个"，蓝金之分对点数没有影响。
enum ChakraScanner {

    // 三条颜色区间（RGB）。顺序是 R、G、B。
    private static let darkMin: (Int, Int, Int) = (13, 3, 1)
    private static let darkMax: (Int, Int, Int) = (60, 55, 103)
    private static let blueMin: (Int, Int, Int) = (0, 120, 170)
    private static let blueMax: (Int, Int, Int) = (225, 255, 255)
    private static let goldMin: (Int, Int, Int) = (179, 19, 1)
    private static let goldMax: (Int, Int, Int) = (255, 255, 206)

    /// YUV 路径的亮度门槛（保留常量，实际判据统一走 config.chakraLevel）
    private static let yuvLevel = 100

    /// 单点采样半径（像素）。
    /// 注意 ReplayKit 的缓冲只有 884 宽，一颗点在里面只剩 7 个像素左右，
    /// 半径取 3（7×7）会把整个点连同周边暗边一起平均进去，平均亮度被拉到
    /// 门槛以下就漏检——实测表现为「4 颗只报 3 颗」。取 1（3×3）刚好落在
    /// 点芯上，既压噪点又不吃进边缘。
    private static let sampleRadius = 1

    /// 返回非暗青的点数；-1 表示这一帧没读出可信值。
    /// - Parameter side: 0 = 左侧（我方），1 = 右侧（对方）。
    static func points(_ pb: CVPixelBuffer, side: Int, config: CDConfig) -> Int {
        guard config.useChakra else { return -1 }
        let count = max(1, min(config.chakraCount, 6))

        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return -1 }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let width = CVPixelBufferGetWidth(pb)
        let height = CVPixelBufferGetHeight(pb)
        guard width > 64, height > 64 else { return -1 }

        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let isBGRA = (fmt == kCVPixelFormatType_32BGRA)
        let isPlane0 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                        || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        guard isBGRA || isPlane0 else { return -1 }

        let base: UnsafeMutableRawPointer?
        let bpr: Int
        if isBGRA {
            base = CVPixelBufferGetBaseAddress(pb)
            bpr = CVPixelBufferGetBytesPerRow(pb)
        } else {
            base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)
            bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        }
        guard let raw = base else { return -1 }
        let px = raw.assumingMemoryBound(to: UInt8.self)

        let coords = dotCenters(side: side, count: count, config: config,
                                width: width, height: height)
        guard coords.count == count else { return -1 }

        let bpp = isBGRA ? 4 : 1
        var lit = 0
        for (cx, cy) in coords {
            var rSum = 0, gSum = 0, bSum = 0, n = 0
            for dy in -sampleRadius...sampleRadius {
                let y = cy + dy
                guard y >= 0, y < height else { continue }
                let rowOff = y * bpr
                for dx in -sampleRadius...sampleRadius {
                    let x = cx + dx
                    guard x >= 0, x < width else { continue }
                    let off = rowOff + x * bpp
                    if isBGRA {
                        bSum += Int(px[off])
                        gSum += Int(px[off + 1])
                        rSum += Int(px[off + 2])
                    } else {
                        let yv = Int(px[off])
                        rSum += yv; gSum += yv; bSum += yv
                    }
                    n += 1
                }
            }
            guard n > 0 else { continue }
            let r = rSum / n, g = gSum / n, b = bSum / n

            if isBGRA {
                // 亮度判据就够了：实测空槽 Y≈45（暗紫），实点 Y≈180~240，
                // 中间隔着一百多，阈值放 100 稳得很。
                // 之前那套「逐通道落在亮蓝/赤金区间」在缩放后的缓冲里反而更脆：
                // 884 宽的缓冲里一颗点只有 7 个像素，3×3 平均下来边缘一混色，
                // R 就飘出区间，报 0。整数亮度不受单一通道漂移影响。
                let yy = (r * 299 + g * 587 + b * 114) / 1000
                if Double(yy) >= config.chakraLevel { lit += 1 }
            } else {
                if Double(r) >= config.chakraLevel { lit += 1 }
            }
        }
        return lit
    }

    /// 计算每个点中心的像素坐标。右侧的点是**从右往左**排的（第一颗最靠右），
    /// 这点和 PC 端工具一致：右方第一豆 1708、第六豆 1555，横坐标递减。
    ///
    /// 关键：ReplayKit 在横屏游戏里给的缓冲其实是**竖屏的**（实测 884×1920），
    /// 游戏画面在里面旋转了 90°。所以屏幕归一化坐标不能直接乘宽高，
    /// 必须先按 rotation 做一次转置映射，否则读到的完全不是那一排点。
    private static func dotCenters(side: Int, count: Int, config: CDConfig,
                                   width: Int, height: Int) -> [(Int, Int)] {
        // 缓冲本身就是横的（宽 > 高）就不存在旋转
        let rot = (width > height) ? 0 : config.screenRotation
        let step = config.chakraStepX
        let firstNorm = (side == 1) ? config.chakraRightX : config.chakraX
        let dir: Double = (side == 1) ? -1 : 1

        var out: [(Int, Int)] = []
        for i in 0..<count {
            let nx = firstNorm + dir * step * Double(i)
            let (cx, cy) = bufferXY(nx: nx, ny: config.chakraY, rotation: rot,
                                    width: width, height: height)
            guard cx >= 0, cx < width, cy >= 0, cy < height else { return [] }
            out.append((cx, cy))
        }
        return out
    }

    /// 屏幕归一化坐标 → 缓冲像素坐标。
    /// 屏幕左上为 (0,0)；rotation 表示「缓冲里那幅图要转多少度才正过来」。
    private static func bufferXY(nx: Double, ny: Double, rotation: Int,
                                 width: Int, height: Int) -> (Int, Int) {
        let w = Double(width), h = Double(height)
        let x: Double
        let y: Double
        switch rotation {
        case 90:
            x = ny * w
            y = (1 - nx) * h
        case 180:
            x = (1 - nx) * w
            y = (1 - ny) * h
        case 270:
            x = (1 - ny) * w
            y = nx * h
        default:
            x = nx * w
            y = ny * h
        }
        return (Int(x.rounded()), Int(y.rounded()))
    }

    /// 每通道独立判区间——参考实现就是这么判的（不是欧氏距离），
    /// 因为游戏 UI 的压缩噪点会把单一通道拉偏，逐通道区间反而更宽容。
    private static func inRange(_ r: Int, _ g: Int, _ b: Int,
                                _ lo: (Int, Int, Int), _ hi: (Int, Int, Int)) -> Bool {
        return r >= lo.0 && r <= hi.0
            && g >= lo.1 && g <= hi.1
            && b >= lo.2 && b <= hi.2
    }

    /// 调试用：把每颗点读到的平均 RGB 吐出来，方便对着实际画面确认点位和颜色。
    static func probe(_ pb: CVPixelBuffer, side: Int, config: CDConfig) -> [String] {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let width = CVPixelBufferGetWidth(pb)
        let height = CVPixelBufferGetHeight(pb)
        guard width > 64, height > 64 else { return [] }

        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let isBGRA = (fmt == kCVPixelFormatType_32BGRA)
        let isPlane0 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                        || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        guard isBGRA || isPlane0 else { return [] }

        let base: UnsafeMutableRawPointer?
        let bpr: Int
        if isBGRA {
            base = CVPixelBufferGetBaseAddress(pb)
            bpr = CVPixelBufferGetBytesPerRow(pb)
        } else {
            base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)
            bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        }
        guard let raw = base else { return [] }
        let px = raw.assumingMemoryBound(to: UInt8.self)

        let count = max(1, min(config.chakraCount, 6))
        let coords = dotCenters(side: side, count: count, config: config,
                                width: width, height: height)
        guard coords.count == count else { return [] }

        let bpp = isBGRA ? 4 : 1
        var out: [String] = []
        for (cx, cy) in coords {
            let off = cy * bpr + cx * bpp
            if isBGRA {
                out.append("\(Int(px[off + 2])),\(Int(px[off + 1])),\(Int(px[off]))")
            } else {
                let yv = Int(px[off])
                out.append("y\(yv)")
            }
        }
        return out
    }
}
