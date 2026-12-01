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
/// **每 3 分钟换一个文件**：m4a 只有正常关闭时才写文件头（moov），崩溃、强退、没电关机时
/// 正在写的那个文件整个打不开（实测 kill -9 后 AVAudioFile 读不了；换 caf 也只读出 0 秒）。
/// 切成小段后，出事最多丢最后 3 分钟；回放器本来就按多段拼时间轴。
///
/// 关掉「保存录音」时只走时间轴，不写文件。
final class ClassRecorder {

    /// 每段多少个样本（3 分钟）
    static var segmentSamples: Int64 = 16000 * 180

    private let lock = NSLock()
    /// 所有文件操作和网络请求都在这条串行队列上：音频线程只计数、投递
    private let queue = DispatchQueue(label: "aula.recorder", qos: .utility)
    private var offset = 0
    private var samplesSeen: Int64 = 0
    private var sessionId: String?
    private var baseURL = ""
    private var saving = false

    // 以下只在 queue 上读写
    private var file: AVAudioFile?
    private var recordingId: Int?
    private var segmentStartMs = 0
    private var segmentSamples: Int64 = 0
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private(set) var lastPath: String?

    /// 时间轴现在走到哪（毫秒）。任何线程都能读。
    var nowMs: Int {
        lock.lock(); defer { lock.unlock() }
        return offset + Int(samplesSeen / 16)
    }

    var offsetMs: Int {
        lock.lock(); defer { lock.unlock() }
        return offset
    }

    /// 开始一段听课：拿到这节课时间轴的末尾作为起点；要录音就开第一个文件。
    /// 同步请求本机 sidecar（几毫秒），和建课堂在同一处调用。
    func begin(sessionId: String, baseURL: String, save: Bool) {
        finish(wait: true)
        var start = 0
        if let detail = Sidecar.getAny(baseURL + "/api/sessions/\(sessionId)") as? [String: Any] {
            start = detail["timeline_end_ms"] as? Int ?? 0
        }
        lock.lock()
        self.sessionId = sessionId
        self.baseURL = baseURL
        self.saving = save
        offset = start
        samplesSeen = 0
        lock.unlock()
        guard save else { return }
        queue.sync { self.openSegment(atMs: start) }
    }

    /// 音频线程调用：计数 + 投递写盘
    func append(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        samplesSeen += Int64(samples.count)
        let save = saving
        lock.unlock()
        guard save else { return }
        queue.async { self.write(samples) }
    }

    /// 结束：关文件、把时长报给服务端（下一段从这里接着数）。
    /// 退出 app 时传 wait: true，确保文件头写完再退出。
    func finish(wait: Bool = false) {
        lock.lock()
        let wasSaving = saving
        saving = false
        lock.unlock()
        guard wasSaving else { return }
        if wait {
            queue.sync { self.closeSegment() }
        } else {
            queue.async { self.closeSegment() }
        }
    }

    // MARK: - 队列内

    private func write(_ samples: [Int16]) {
        if file == nil, recordingId == nil, sessionId != nil {
            return      // 开文件失败过：只记时间轴
        }
        if segmentSamples + Int64(samples.count) > Self.segmentSamples, file != nil {
            let next = segmentStartMs + Int(segmentSamples / 16)
            closeSegment()
            openSegment(atMs: next)
        }
        guard let file,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.int16ChannelData else { return }
        samples.withUnsafeBufferPointer { source in
            channel[0].update(from: source.baseAddress!, count: samples.count)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        do {
            try file.write(from: buffer)
            segmentSamples += Int64(samples.count)
        } catch {
            AppLog.write("recorder: 写入失败 \(error.localizedDescription)")
        }
    }

    private func openSegment(atMs start: Int) {
        guard let sid = sessionId,
              let info = Sidecar.post(baseURL + "/api/sessions/\(sid)/recordings",
                                      payload: ["ext": "m4a", "offset_ms": start]),
              let path = info["path"] as? String, let id = info["id"] as? Int else {
            AppLog.write("recorder: 服务端没分配录音文件，只记时间轴")
            file = nil
            recordingId = nil
            return
        }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32000,
        ]
        do {
            file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
            recordingId = id
            segmentStartMs = start
            segmentSamples = 0
            lastPath = path
            AppLog.write("recorder: 录音写到 \(url.lastPathComponent)，时间轴从 \(start / 1000)s 起")
        } catch {
            AppLog.write("recorder: 打不开录音文件 \(error.localizedDescription)，只记时间轴")
            file = nil
            recordingId = nil
        }
    }

    private func closeSegment() {
        guard file != nil else { return }
        file = nil          // AVAudioFile 释放时写完文件头
        let duration = Int(segmentSamples / 16)
        if let id = recordingId, let sid = sessionId {
            Sidecar.patch(baseURL + "/api/sessions/\(sid)/recordings/\(id)", payload: ["duration_ms": duration], timeout: 3)
            AppLog.write("recorder: 一段录音收尾，\(duration / 1000)s")
        }
        recordingId = nil
        segmentSamples = 0
    }
}
