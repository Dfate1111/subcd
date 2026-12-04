import Foundation

/// 替身音效模板的持久化形态。
///
/// 放在 Shared 里，是因为主 App（负责录/清模板的界面）和广播扩展（负责匹配）
/// 都要用它。原来这个结构体定义在 Broadcast/AudioTemplate.swift 的
/// AudioTemplateMatcher 内部，App target 根本看不到，`SharedStore.hasTemplate()`
/// 一调用就报 has no member。
struct AudioTemplateData: Codable, Equatable {
    var bands: Int
    var frames: Int
    var data: [Float]
}

extension SharedStore {
    static let templateKey = "subcd.audioTemplate"

    static func loadTemplate() -> AudioTemplateData? {
        guard let raw = defaults.data(forKey: templateKey) else { return nil }
        return try? JSONDecoder().decode(AudioTemplateData.self, from: raw)
    }

    static func saveTemplate(_ t: AudioTemplateData) {
        guard let raw = try? JSONEncoder().encode(t) else { return }
        defaults.set(raw, forKey: templateKey)
    }

    static func hasTemplate() -> Bool {
        defaults.data(forKey: templateKey) != nil
    }

    static func clearTemplate() {
        defaults.removeObject(forKey: templateKey)
    }
}
