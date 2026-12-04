//
//  SilentKeeper.swift
//  SubCD
//
//  iOS 的后台执行权是按「你现在在干什么」发的：只有正在播放音频（或导航、
//  通话）的 App 才能越过挂起。SubCD 本身不发声，一进游戏就被系统挂起，
//  画中画的 10fps 定时器随之停摆——表现就是小窗永远冻在 READY 上，
//  数字再也不动。
//
//  这里用 AVAudioEngine 循环灌一段全零 buffer：渲染管线一直在跑，系统据此
//  认定 App 在放音频，于是不给挂起。选 .mixWithOthers 是为了不打断游戏声音，
//  buffer 全零所以玩家也听不到任何东西。
//

import Foundation
import AVFoundation

final class SilentKeeper {
    static let shared = SilentKeeper()

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var started = false
    private let sampleRate: Double = 44100

    private init() {}

    var isRunning: Bool { started }

    func start() {
        guard !started else { return }

        let session = AVAudioSession.sharedInstance()
        do {
            // 与画中画共用同一个会话：播放类目 + 混音，不抢游戏音频的通道
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            return
        }

        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(sampleRate)) else {
            return
        }
        let frames = AVAudioFrameCount(sampleRate)
        buf.frameLength = frames

        // 必须真的把 frameLength 填满并清零：留空会让调度器几毫秒就播完，
        // 循环回到调度器时中间出现空档，系统照样判定「没在放音频」。
        if let ch = buf.floatChannelData {
            for c in 0..<Int(fmt.channelCount) {
                ch[c].update(repeating: 0, count: Int(frames))
            }
        }

        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)

        do {
            try engine.start()
            node.scheduleBuffer(buf, at: nil, options: .loops, completionHandler: nil)
            node.play()
            started = true
        } catch {
            // 引擎起不来时不要留下半个状态，否则下次 start() 会以为已经跑了
            if engine.isRunning { engine.stop() }
            started = false
        }
    }

    func stop() {
        guard started else { return }
        node.stop()
        engine.stop()
        started = false
    }
}
