//
//  NickReader.swift
//  SubCD（广播扩展）
//
//  靠血条旁边的玩家昵称，判断「我」在这局里到底站哪一侧。
//
//  为什么需要这个：决斗场里两条血条、两排奥义点在视觉上完全对称，
//  画面本身没有任何「我是谁」的标记，所以只靠图像统计永远猜不出阵营。
//  但血条旁边那行玩家昵称是唯一的身份锚点——读到自己的名字，
//  另一侧就是对手，也就知道该读哪一排奥义点了。
//

import Foundation
import Vision
import CoreVideo
import CoreGraphics

/// 用系统自带的 Vision 做一次文字识别，找出昵称落在左半还是右半。
final class NickReader {

    /// 两次识别的最小间隔。识别本身要几百毫秒，只在还没判出阵营时调，
    /// 判出来之后整局都不再跑。
    private let interval: TimeInterval = 2.5
    private var lastAttempt = Date.distantPast

    /// 昵称被 OCR 拆字、加空格、带符号都很常见，统一压成纯字母数字再比。
    private func normalize(_ s: String) -> String {
        let junk: Set<Character> = [
            " ", "\u{3000}", "\t", "\n",
            "[", "]", "(", ")", "（", "）", "【", "】", "〔", "〕",
            "·", ".", ",", "、", "|", "/", "\\", "-", "_", "~",
            "!", "！", "?", "？", ":", "：", "'", "\"", "“", "”", "‘", "’", "《", "》"
        ]
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s where !junk.contains(ch) {
            out.append(ch)
        }
        return out.lowercased()
    }

    /// 返回 0 表示昵称在左侧（我方在左），1 表示在右侧，nil 表示这帧没认出来。
    func side(of nickname: String, in pixelBuffer: CVPixelBuffer) -> Int? {
        let target = normalize(nickname)
        guard target.count >= 2 else { return nil }

        let now = Date()
        guard now.timeIntervalSince(lastAttempt) >= interval else { return nil }
        lastAttempt = now

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let results = request.results else { return nil }

        for ob in results {
            guard let top = ob.topCandidates(1).first else { continue }
            let text = normalize(top.string)
            guard text.count >= 2 else { continue }

            // 昵称常常和「宇智波佐助[疾风传咒印]」连成一行，双向包含都能命中
            let hit = text.contains(target) || (target.count >= 3 && target.contains(text))
            guard hit else { continue }

            // Vision 的 boundingBox 原点在左下角，血条那一行在上方
            let box = ob.boundingBox
            guard box.midY > 0.60 else { continue }

            return box.midX < 0.5 ? 0 : 1
        }

        return nil
    }
}
