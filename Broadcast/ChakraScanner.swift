import Foundation
import CoreVideo

/// 奥义点读数。
///
/// 这是整条链路上唯一一个「确定性」信号：替身固定扣 1 点，奥义扣 4 点。
/// 视觉通道再怎么调都是在猜「这团白是不是烟」，而奥义点是直接数出来的。
///
/// 做法参考了 PC 端同类工具的思路：不去统计一大片区域的像素分布，
/// 而是**直接读几颗点的中心颜色**。一排奥义点在血条正下方等距排列，
/// 位置固定、颜色固定（点亮是亮蓝或赤金，空槽是暗青底），
/// 所以每个点只要取中心一个几十像素的小方块算平均亮度就够了。
///
/// 一帧只读 4 个小方块，比整屏扫描便宜两个数量级，也几乎不会被画面
/// 里其他东西干扰——例外是「第 N 回合」横幅正好压在血条上，所以点位
/// 定在 y=0.07 这一行（横幅中心在 0.45 附近，够不到）。
enum ChakraScanner {

    /// 采样半径的下限（像素）。太小会因为压缩噪点抖，太大又会把旁边的框读进来。
    private static let minRadius = 2
    private static let maxRadius = 24

    /// 返回读到的点数；-1 表示这一帧没读出可信值（锁内存失败、尺寸异常、功能没开）。
    /// - Parameter side: 0 = 左侧（我方），1 = 右侧（对方）。显式传入是为了让校准
    ///   流程能同时读两侧做对比，不依赖 config 里的当前选择。
    static func points(_ pb: CVPixelBuffer, side: Int, config: CDConfig) -> Int {
        guard config.useChakra else { return -1 }
        let count = max(1, min(config.chakraCount, 8))

        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return -1 }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let width = CVPixelBufferGetWidth(pb)
        let height = CVPixelBufferGetHeight(pb)
        guard width > 32, height > 32 else { return -1 }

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

        let fw = Double(width), fh = Double(height)
        let firstX = (side == 1) ? config.chakraRightX : config.chakraX
        let cy = Int(config.chakraY * fh)
        let stepPx = config.chakraStepX * fw
        let radius = Int((config.chakraRadius * fw).rounded())
        let r = max(minRadius, min(maxRadius, radius))
        let level = Int(clamping: config.chakraLevel)
        let bpp = isBGRA ? 4 : 1

        // 这一排点如果整体跑到画面外，说明点位没校准好，直接报读不出。
        let lastX = firstX * fw + stepPx * Double(count - 1)
        guard cy > r, cy < height - r, firstX * fw > Double(r), lastX < fw - Double(r) else { return -1 }

        var lit = 0
        for i in 0..<count {
            let cx = Int(firstX * fw + stepPx * Double(i))
            guard cx > r, cx < width - r else { continue }

            var sum = 0
            var n = 0
            var y = cy - r
            while y <= cy + r {
                let rowOff = y * bpr
                var x = cx - r
                while x <= cx + r {
                    let off = rowOff + x * bpp
                    let luma: Int
                    if isBGRA {
                        // BGRA：读到的顺序是 B,G,R
                        let b = Int(px[off])
                        let g = Int(px[off + 1])
                        let rch = Int(px[off + 2])
                        luma = (rch * 299 + g * 587 + b * 114) / 1000
                    } else {
                        luma = Int(px[off])
                    }
                    sum += luma
                    n += 1
                    x += 1
                }
                y += 1
            }
            if n > 0 && (sum / n) >= level { lit += 1 }
        }
        return lit
    }

    /// 调试用：把每颗点读到的平均亮度吐出来，方便对着实际画面定点位和门槛。
    static func probe(_ pb: CVPixelBuffer, side: Int, config: CDConfig) -> [Int] {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let width = CVPixelBufferGetWidth(pb)
        let height = CVPixelBufferGetHeight(pb)
        guard width > 32, height > 32 else { return [] }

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

        let fw = Double(width), fh = Double(height)
        let firstX = (side == 1) ? config.chakraRightX : config.chakraX
        let cy = Int(config.chakraY * fh)
        let stepPx = config.chakraStepX * fw
        let r = max(minRadius, min(maxRadius, Int((config.chakraRadius * fw).rounded())))
        let bpp = isBGRA ? 4 : 1
        let count = max(1, min(config.chakraCount, 8))

        var out: [Int] = []
        for i in 0..<count {
            let cx = Int(firstX * fw + stepPx * Double(i))
            guard cx > r, cx < width - r, cy > r, cy < height - r else { out.append(-1); continue }
            var sum = 0
            var n = 0
            var y = cy - r
            while y <= cy + r {
                let rowOff = y * bpr
                var x = cx - r
                while x <= cx + r {
                    let off = rowOff + x * bpp
                    let luma: Int
                    if isBGRA {
                        let b = Int(px[off])
                        let g = Int(px[off + 1])
                        let rch = Int(px[off + 2])
                        luma = (rch * 299 + g * 587 + b * 114) / 1000
                    } else {
                        luma = Int(px[off])
                    }
                    sum += luma
                    n += 1
                    x += 1
                }
                y += 1
            }
            out.append(n > 0 ? sum / n : -1)
        }
        return out
    }
}
