//
//  AudioSpikeDetector.swift
//  Broadcast Extension — 音频瞬态检测（视觉通道的加速器/兜底）
//
//  替身术释放有一记很短的「噗」烟雾声：宽带噪声、中高频为主、比 BGM 高 8~12dB。
//  这里用 512 点实数 FFT 做三件事：
//    1) 时域 RMS → dBFS，与慢速滑动的背景基线比较，找 dB 突增
//    2) 频带能量比 → 中高频（300Hz–6kHz 加权）占比，把低频重击/BGM 鼓点排除
//    3) 绝对响度下限 → 安静段落里底噪自身抖动不参与判定
//
//  只有「突增 ∧ 够响 ∧ 偏中高频」三条同时成立才算一次 spike。
//  内存占用固定（几个 512 float 的缓冲），不会碰到 Extension 的内存上限。
//

import Foundation
import CoreMedia
import Accelerate

final class AudioSpikeDetector {

    struct Result {
        var db: Float = -120
        var bandRatio: Float = 0
        var spike: Bool = false
    }

    private let n: Int
    private let halfN: Int
    private let log2n: vDSP_Length
    private var fftSetup: FFTSetup?

    // 裸指针：避免每帧进出 Swift 数组的边界检查与 COW
    private let hann: UnsafeMutablePointer<Float>
    private let xBuf: UnsafeMutablePointer<Float>
    private let realBuf: UnsafeMutablePointer<Float>
    private let imagBuf: UnsafeMutablePointer<Float>
    private let magBuf: UnsafeMutablePointer<Float>

    /// 环形缓冲当前填充量（累积到 n 就做一次 FFT）
    private var fill = 0

    /// 背景噪声基线（dBFS），只在「非 spike」帧上更新
    private var baselineDb: Float = -60
    private var primed = false

    private(set) var last = Result()

    init() {
        n = CDMath.fftSize
        halfN = n / 2
        log2n = vDSP_Length(round(log2(Double(n))))

        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))

        hann    = .allocate(capacity: n)
        xBuf    = .allocate(capacity: n)
        realBuf = .allocate(capacity: halfN)
        imagBuf = .allocate(capacity: halfN)
        magBuf  = .allocate(capacity: halfN)

        hann.initialize(repeating: 0, count: n)
        xBuf.initialize(repeating: 0, count: n)
        realBuf.initialize(repeating: 0, count: halfN)
        imagBuf.initialize(repeating: 0, count: halfN)
        magBuf.initialize(repeating: 0, count: halfN)

        vDSP_hann_window(hann, vDSP_Length(n), Int32(vDSP_HANN_NORM))
    }

    deinit {
        if let s = fftSetup { vDSP_destroy_fftsetup(s) }
        hann.deallocate(); xBuf.deallocate()
        realBuf.deallocate(); imagBuf.deallocate(); magBuf.deallocate()
    }

    func reset() {
        fill = 0
        primed = false
        baselineDb = -60
        last = Result()
    }

    // MARK: - 入口

    /// 喂一块 ReplayKit 音频样本，返回块内最后一次 FFT 的分析结果。
    /// 块内不足一个 FFT 窗时返回上一次结果（保证 UI 读数不闪）。
    func feed(_ sampleBuffer: CMSampleBuffer, config: CDConfig) -> Result {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdRef = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else {
            return last
        }
        let asbd = asbdRef.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return last }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bits = Int(asbd.mBitsPerChannel)
        let rate = asbd.mSampleRate > 0 ? Double(asbd.mSampleRate) : 48000

        // ReplayKit 的 AudioBufferList 声道数不定（1/2），先给足空间再让系统填
        let listSize = MemoryLayout<AudioBufferList>.size + 8 * MemoryLayout<AudioBuffer>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: 16)
        defer { raw.deallocate() }
        let ablPtr = raw.assumingMemoryBound(to: AudioBufferList.self)

        var blockBuffer: CMBlockBuffer?
        var needed = 0
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &needed,
            bufferListOut: ablPtr,
            bufferListSize: listSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &blockBuffer)
        guard st == noErr else { return last }
        _ = blockBuffer   // 由 ARC 在作用域结束时释放

        // 只分析第一个声道：瞬态检测不需要立体声信息
        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard let first = abl.first,
              let data = first.mData,
              first.mDataByteSize > 0 else { return last }

        let channels = max(1, Int(first.mNumberChannels))
        var produced = 0
        var best = last

        func push(_ s: Float) {
            xBuf[fill] = s
            fill += 1
            if fill == n {
                best = analyzeFrame(sampleRate: rate, config: config)
                produced += 1
                fill = 0
            }
        }

        if isFloat {
            let p = data.assumingMemoryBound(to: Float.self)
            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size / channels
            var i = 0
            while i < frames && produced < 8 {
                push(p[i * channels])
                i += 1
            }
        } else if bits == 16 {
            let p = data.assumingMemoryBound(to: Int16.self)
            let frames = Int(first.mDataByteSize) / MemoryLayout<Int16>.size / channels
            var i = 0
            while i < frames && produced < 8 {
                push(Float(p[i * channels]) / 32768.0)
                i += 1
            }
        } else if bits == 32 {
            let p = data.assumingMemoryBound(to: Int32.self)
            let frames = Int(first.mDataByteSize) / MemoryLayout<Int32>.size / channels
            var i = 0
            while i < frames && produced < 8 {
                push(Float(p[i * channels]) / 2147483648.0)
                i += 1
            }
        }

        // 音量归零导致长时间没数据时，别让 UI 一直显示旧的高值
        if produced == 0 && fill == 0 {
            last = Result(db: -120, bandRatio: 0, spike: false)
        }
        return best
    }

    // MARK: - 单窗分析

    private func analyzeFrame(sampleRate: Double, config: CDConfig) -> Result {
        guard let setup = fftSetup else { return Result() }

        // 1) 时域 RMS → dBFS（在加窗之前算，窗函数会把响度压低）
        var sumSq: Float = 0
        vDSP_svesq(xBuf, 1, &sumSq, vDSP_Length(n))
        let rms = sqrtf(sumSq / Float(n))
        let db = 20 * log10f(rms + 1e-7)

        // 2) 加窗 + 实数打包 FFT
        vDSP_vmul(xBuf, 1, hann, 1, xBuf, 1, vDSP_Length(n))

        var split = DSPSplitComplex(realp: realBuf, imagp: imagBuf)
        xBuf.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cptr in
            vDSP_ctoz(cptr, 2, &split, 1, vDSP_Length(halfN))
        }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        vDSP_zvmags(&split, 1, magBuf, 1, vDSP_Length(halfN))

        // 3) 频带能量比
        let binHz = sampleRate / Double(n)
        func binIndex(_ hz: Double) -> Int {
            max(1, min(halfN - 1, Int(hz / binHz)))
        }
        var b1 = binIndex(300)
        var b2 = max(binIndex(1500), b1 + 1)
        var b3 = max(binIndex(6000), b2 + 1)
        b3 = min(b3, halfN)
        b1 = min(b1, b2 - 1)

        var low: Float = 0, mid: Float = 0, high: Float = 0
        for i in 1..<b1 { low += magBuf[i] }
        for i in b1..<b2 { mid += magBuf[i] }
        for i in b2..<b3 { high += magBuf[i] }

        let total = low + mid + high + 1e-9
        let bandRatio = (high + 0.5 * mid) / total

        // 4) 与背景基线比较
        let over = db - baselineDb
        let spike = primed
            && over >= Float(config.audioSpikeDb)
            && db >= Float(config.audioFloorDb)
            && bandRatio >= Float(config.audioBandRatioMin)

        if !spike {
            // 基线只跟随"非瞬态"，否则每次尖峰都会被自己吸收掉
            let clamped = min(0, max(-60, db))
            if !primed {
                baselineDb = clamped
                primed = true
            } else {
                baselineDb = baselineDb * 0.97 + clamped * 0.03
            }
        }

        let r = Result(db: db, bandRatio: bandRatio, spike: spike)
        last = r
        return r
    }
}
