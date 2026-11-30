import Foundation
import AVFoundation

/// 课堂录音 + 时间轴。
///
/// 两件事放在一起，因为它们必须用**同一个钟**：
///  - 时间轴：一节课从 0 开始数毫秒，继续上次课堂时接着上次的末尾往后数（服务端给起点）。
///    每句话的 start_ms、每条标记的 at_ms 都记在这条轴上。
///  - 录音：同一批 16kHz 样本写进 m4a。时间轴位置 = 起点 + 已收到的样本数 / 16，
///    所以"点这句 → 从 start_ms 播"必然对得上录音，不会因为墙上时钟和音频时钟漂移而错位。
///
/// 关掉「保存录音」时只走时间轴，不写文件。
final class ClassRecorder {

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "aula.recorder", qos: .utility)
    private var file: AVAudioFile?
    private var format: AVAudioFormat?
    private var samplesSeen: Int64 = 0
    private var offset = 0
    private var recordingId: Int?
    private var sessionId: String?
    private var baseURL = ""
    private(set) var path: String?

    /// 时间轴现在走到哪（毫秒）。任何线程都能读。
    var nowMs: Int {
        lock.lock(); defer { lock.unlock() }
        return offset + Int(samplesSeen / 16)
    }

    var offsetMs: Int {
        lock.lock(); defer { lock.unlock() }
        return offset
    }

    /// 开始一段：拿到这段在时间轴上的起点；要录音就让服务端分配文件。
    /// 同步请求本机 sidecar（几毫秒），和建课堂在同一处调用。
    func begin(sessionId: String, baseURL: String, save: Bool) {
        finish()
        self.sessionId = sessionId
        self.baseURL = baseURL
        var start = 0
        var newPath: String?
        var newId: Int?
        if save, let info = Sidecar.post(baseURL + "/api/sessions/\(sessionId)/recordings", payload: ["ext": "m4a"]) {
            start = info["offset_ms"] as? Int ?? 0
            newPath = info["path"] as? String
            newId = info["id"] as? Int
        } else if let detail = Sidecar.getAny(baseURL + "/api/sessions/\(sessionId)") as? [String: Any] {
            start = detail["timeline_end_ms"] as? Int ?? 0
        }
        var opened: AVAudioFile?
        var pcm: AVAudioFormat?
        if let newPath {
            let url = URL(fileURLWithPath: newPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32000,
            ]
            do {
                opened = try AVAudioFile(forWriting: url, settings: settings,
                                         commonFormat: .pcmFormatInt16, interleaved: true)
                pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)
                AppLog.write("recorder: 录音写到 \(url.lastPathComponent)，时间轴从 \(start / 1000)s 起")
            } catch {
                AppLog.write("recorder: 打不开录音文件 \(error.localizedDescription)，只记时间轴")
            }
        }
        lock.lock()
        offset = start
        samplesSeen = 0
        file = opened
        format = pcm
        recordingId = opened == nil ? nil : newId
        path = opened == nil ? nil : newPath
        lock.unlock()
    }

    /// 音频线程调用：计数 + 异步写盘
    func append(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        samplesSeen += Int64(samples.count)
        let file = self.file
        let format = self.format
        lock.unlock()
        guard let file, let format else { return }
        queue.async {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                  let channel = buffer.int16ChannelData else { return }
            samples.withUnsafeBufferPointer { source in
                channel[0].update(from: source.baseAddress!, count: samples.count)
            }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            do { try file.write(from: buffer) } catch {
                AppLog.write("recorder: 写入失败 \(error.localizedDescription)")
            }
        }
    }

    /// 结束这段：关文件、把时长报给服务端（下一段从这里接着数）
    func finish() {
        lock.lock()
        let id = recordingId
        let sid = sessionId
        let duration = Int(samplesSeen / 16)
        let hadFile = file != nil
        recordingId = nil
        lock.unlock()
        guard hadFile else { return }
        let base = baseURL
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.file = nil          // AVAudioFile 释放时写完尾部
            self.format = nil
            self.lock.unlock()
            if let id, let sid {
                Sidecar.patch(base + "/api/sessions/\(sid)/recordings/\(id)", payload: ["duration_ms": duration])
                AppLog.write("recorder: 一段录音结束，\(duration / 1000)s")
            }
        }
    }
}
