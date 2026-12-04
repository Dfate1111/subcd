import Foundation
import CoreVideo

/// 奥义点读数。
///
/// 这是整条链路上唯一一个「确定性」信号：替身固定扣 1 点，奥义扣 4 点。
/// 视觉通道再怎么调都是在猜「这团白是不是烟」，而奥义点是直接数出来的。
///
/// 做法很简单：把用户框出来的那条横带按点数等分，每一格单独算「亮像素占比」。
/// 奥义点是发光的黄橙圆点、背景是暗色的血条框，所以只用亮度判就够了，
/// 不需要做颜色分类——开着的点和空槽的亮度差得非常开。
enum ChakraScanner {

    /// 返回读到的点数；-1 表示这一帧没读出可信值（框太小、锁内存失败、功能没开）。
    static func points(_ pb: CVPixelBuffer, config: CDConfig) -> Int {
        guard config.useChakra else { return -1 }
        let count = max(1, min(config.chakraCount, 8))

        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return -1 }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let width = CVPixelBufferGetWidth(pb)
        let height = CVPixelBufferGetHeight(pb)
        guard width > 0, height > 0 else { return -1 }

        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let isBGRA = (fmt == kCVPixelFormatType_32BGRA)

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

        // 框归一化 → 像素。宽至少要给每个点留 2 像素，否则等分没有意义。
        let fw = Double(width), fh = Double(height)
        var x0 = Int(config.chakraX * fw)
        var y0 = Int(config.chakraY * fh)
        var bw = Int(config.chakraW * fw)
        var bh = Int(config.chakraH * fh)
        x0 = max(0, min(x0, width - 1))
        y0 = max(0, min(y0, height - 1))
        bw = max(1, min(bw, width - x0))
        bh = max(1, min(bh, height - y0))
        guard bw >= count * 2, bh >= 2 else { return -1 }

        let step = 2
        let level = Int(clamping: config.chakraLevel)
        let litRatio = config.chakraLitRatio
        let cellW = Double(bw) / Double(count)
        let bpp = isBGRA ? 4 : 1

        var lit = 0
        for i in 0..<count {
            let cx0 = x0 + Int(Double(i) * cellW)
            let cx1 = x0 + max(Int(Double(i + 1) * cellW), cx0 + 1)
            var bright = 0
            var total = 0
            var y = y0
            while y < y0 + bh {
                let rowOff = y * bpr
                var x = cx0
                while x < cx1 {
                    let off = rowOff + x * bpp
                    let luma: Int
                    if isBGRA {
                        let b = Int(px[off])
                        let g = Int(px[off + 1])
                        let r = Int(px[off + 2])
                        luma = (r * 299 + g * 587 + b * 114) / 1000
                    } else {
                        luma = Int(px[off])
                    }
                    if luma >= level { bright += 1 }
                    total += 1
                    x += step
                }
                y += step
            }
            if total > 0 && Double(bright) / Double(total) >= litRatio { lit += 1 }
        }
        return lit
    }
}
