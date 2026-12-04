import Foundation
import AVFoundation
import Accelerate

/// 替身音效的模板匹配。
///
/// 思路：把一段声音压成「16 个频带 × 若干帧」的能量图，实时对最近半秒做同样的
/// 变换，再用归一化互相关找最像的偏移。归一化之后不受音量影响——同一个音效
/// 音量大小不同，形状是一样的。
///
/// 比 RMS 突增强在哪：RMS 只看「有多大」，任何大招都满足；频谱形状看「像不像」，
/// 替身那声「噗」的低频冲击 + 中频散开的形状，跟打斗音效差得很远。
///
/// 模板不用外部素材，直接在对局里录一次：录 4 秒，自动挑能量最高的一段。
/// 这样连设备混音、游戏版本差异都自动匹配掉了。
final class AudioTemplateMatcher {

    struct Template: Codable {
        var bands: Int
        var frames: Int
        var data: [Float]
    }

    static let bands = 16
    static let templateFrames = 15
    private static let ringCapacity = 64
    private static let fftSize = 512
    private static let binCount = 256          // fftSize / 2
    private static let recordSeconds = 4.0

    private var setup: FFTSetup?
    private let log2n = vDSP_Length(9)
    private var window: [Float]
    private var real = [Float](repeating: 0, count: AudioTemplateMatcher.binCount)
    private var imag = [Float](repeating: 0, count: AudioTemplateMatcher.binCount)
    private var mags = [Float](repeating: 0, count: AudioTemplateMatcher.binCount)

    /// 最近的频带能量行（环形）
    private var ring = [Float](repeating: 0, count: AudioTemplateMatcher.ringCapacity * AudioTemplateMatcher.bands)
    private var head = 0
    private var filled = 0

    private var sampleRate: Double = 44100
    private var residual: [Float] = []

    private(set) var template: Template?
    /// 录制中累积的行
    private var taping: [Float] = []
    private var tapingRows = 0
    private var recordLeft = 0

    var isRecording: Bool { recordLeft > 0 }

    init() {
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
        window = [Float](repeating: 0, count: AudioTemplateMatcher.fftSize)
        vDSP_hann_window(&window, vDSP_Length(AudioTemplateMatcher.fftSize), Int32(vDSP_HANN_NORM))
    }

    deinit {
        if let setup { vDSP_destroy_fftsetup(setup) }
    }

    // MARK: 模板存取

    func install(_ t: Template?) {
        template = t
    }

    func startRecording() {
        taping = []
        tapingRows = 0
        recordLeft = Int(AudioTemplateMatcher.recordSeconds * 43)   // 43Hz ≈ 43 行/秒
    }

    /// 录完返回模板；还没攒够行数时返回 nil
    func finishRecording() -> Template? {
        defer { recordLeft = 0; taping = []; tapingRows = 0 }
        let frames = AudioTemplateMatcher.templateFrames
        let bands = AudioTemplateMatcher.bands
        guard tapingRows >= frames * 2 else { return nil }

        // 逐帧总能量，找出最响的那段——替身音效一定比环境音突出
        var energy = [Float](repeating: 0, count: tapingRows)
        for r in 0..<tapingRows {
            var e: Float = 0
            for b in 0..<bands { e += taping[r * bands + b] }
            energy[r] = e
        }
        var bestStart = 0
        var bestSum = -Float.greatestFiniteMagnitude
        for s in 0...(tapingRows - frames) {
            var sum: Float = 0
            for i in 0..<frames { sum += energy[s + i] }
            if sum > bestSum { bestSum = sum; bestStart = s }
        }
        let slice = Array(taping[(bestStart * bands)..<((bestStart + frames) * bands)])
        return Template(bands: bands, frames: frames, data: normalize(slice))
    }

    // MARK: 喂样本

    func feed(_ sampleBuffer: CMSampleBuffer) {
        defer { if recordLeft > 0 { recordLeft -= 1 } }

        var blockBuffer: CMBlockBuffer?
        var abl = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 0, mDataByteSize: 0, mData: nil))
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: &abl,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &blockBuffer)
        guard status == noErr, abl.mNumberBuffers > 0 else { return }

        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return }
        if asbd.mSampleRate > 1000 { sampleRate = asbd.mSampleRate }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        guard let ptr = abl.mBuffers.mData else { return }
        let byteCount = Int(abl.mBuffers.mDataByteSize)

        var samples: [Float] = []
        if isFloat {
            let n = byteCount / MemoryLayout<Float>.size
            let p = ptr.assumingMemoryBound(to: Float.self)
            let stride = isNonInterleaved ? 1 : channels
            samples.reserveCapacity(n / stride + 1)
            var i = 0
            while i < n { samples.append(p[i]); i += stride }
        } else if asbd.mBitsPerChannel == 16 {
            let n = byteCount / MemoryLayout<Int16>.size
            let p = ptr.assumingMemoryBound(to: Int16.self)
            let stride = isNonInterleaved ? 1 : channels
            samples.reserveCapacity(n / stride + 1)
            var i = 0
            while i < n { samples.append(Float(p[i]) / 32768.0); i += stride }
        } else {
            return
        }
        guard !samples.isEmpty else { return }

        residual.append(contentsOf: samples)
        let size = AudioTemplateMatcher.fftSize
        var offset = 0
        while residual.count - offset >= size {
            pushRow(Array(residual[offset..<(offset + size)]))
            offset += size
        }
        if offset > 0 { residual.removeFirst(min(offset, residual.count)) }
        if residual.count > size * 2 { residual.removeFirst(residual.count - size) }
    }

    // MARK: 内部

    private func pushRow(_ chunk: [Float]) {
        guard let setup else { return }
        let n = AudioTemplateMatcher.fftSize
        let half = AudioTemplateMatcher.binCount

        var windowed = [Float](repeating: 0, count: n)
        vDSP_vmul(chunk, 1, window, 1, &windowed, 1, vDSP_Length(n))

        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                windowed.withUnsafeBytes { raw in
                    let cp = raw.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(cp.baseAddress!, 2, &split, 1, vDSP_Length(half))
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(half))
            }
        }

        var row = [Float](repeating: 0, count: AudioTemplateMatcher.bands)
        let nyquist = sampleRate / 2
        let fMin = 200.0, fMax = 8000.0
        for b in 0..<AudioTemplateMatcher.bands {
            let lo = fMin * pow(fMax / fMin, Double(b) / Double(AudioTemplateMatcher.bands))
            let hi = fMin * pow(fMax / fMin, Double(b + 1) / Double(AudioTemplateMatcher.bands))
            var i0 = Int(lo / nyquist * Double(half))
            var i1 = Int(hi / nyquist * Double(half))
            i0 = max(1, min(i0, half - 1))
            i1 = max(i0 + 1, min(i1, half))
            var sum: Float = 0
            for i in i0..<i1 { sum += mags[i] }
            let avg = sum / Float(i1 - i0)
            let db = 20 * log10(max(avg, 1e-6))
            row[b] = max(0, min(1, (db + 60) / 60))     // -60dB..0dB 映射到 0..1
        }

        for b in 0..<AudioTemplateMatcher.bands { ring[head * AudioTemplateMatcher.bands + b] = row[b] }
        head = (head + 1) % AudioTemplateMatcher.ringCapacity
        if filled < AudioTemplateMatcher.ringCapacity { filled += 1 }

        if recordLeft > 0 {
            taping.append(contentsOf: row)
            tapingRows += 1
        }
    }

    /// 最近一屏与模板的最大相似度（0..1）。0 表示读不出（没模板/帧不够）。
    func similarity() -> Double {
        guard let t = template,
              t.bands == AudioTemplateMatcher.bands,
              t.frames >= 3,
              filled >= t.frames else { return 0 }
        let maxSlide = min(filled - t.frames, 12)
        guard maxSlide >= 0 else { return 0 }
        var best: Double = 0
        for slide in 0...maxSlide {
            let s = score(template: t, slide: slide)
            if s > best { best = s }
        }
        return best
    }

    private func score(template t: Template, slide: Int) -> Double {
        let bands = AudioTemplateMatcher.bands
        let frames = t.frames
        var cur = [Float](repeating: 0, count: frames * bands)
        // slide=0 表示模板贴着最新一帧；越大越往过去挪
        for f in 0..<frames {
            let age = frames - 1 - f + slide
            guard age < filled else { return 0 }
            let idx = ((head - 1 - age) % AudioTemplateMatcher.ringCapacity
                       + AudioTemplateMatcher.ringCapacity) % AudioTemplateMatcher.ringCapacity
            for b in 0..<AudioTemplateMatcher.bands { cur[f * bands + b] = ring[idx * bands + b] }
        }
        let a = normalize(cur)
        var dot: Double = 0
        for i in 0..<a.count { dot += Double(a[i] * t.data[i]) }
        return max(0, min(1, dot))
    }

    /// 零均值单位方差。归一化之后比的是「形状」，音量大小不影响。
    private func normalize(_ src: [Float]) -> [Float] {
        guard !src.isEmpty else { return src }
        var mean: Float = 0
        for v in src { mean += v }
        mean /= Float(src.count)
        var variance: Float = 0
        for v in src { let d = v - mean; variance += d * d }
        variance /= Float(src.count)
        let inv = variance > 1e-9 ? 1 / sqrt(variance) : 0
        return src.map { ($0 - mean) * inv }
    }
}

// MARK: - 模板持久化

extension SharedStore {
    static let templateKey = "subcd.audioTemplate"

    static func loadTemplate() -> AudioTemplateMatcher.Template? {
        guard let data = defaults.data(forKey: templateKey) else { return nil }
        return try? JSONDecoder().decode(AudioTemplateMatcher.Template.self, from: data)
    }

    static func saveTemplate(_ t: AudioTemplateMatcher.Template) {
        guard let data = try? JSONEncoder().encode(t) else { return }
        defaults.set(data, forKey: templateKey)
    }

    static func hasTemplate() -> Bool {
        defaults.data(forKey: templateKey) != nil
    }

    static func clearTemplate() {
        defaults.removeObject(forKey: templateKey)
    }
}
