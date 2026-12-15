import AVFoundation
import Foundation
import SyncCore

public struct FileInfo: Sendable {
    public let url: URL
    public let title: String
    public let sampleRate: Double
    public let channels: Int
    public let frames: Int64
    public let formatName: String
    /// Bits per sample of the original file (0 for compressed formats).
    public let bitDepth: Int
    public let isLossy: Bool
    public let channelMap: ChannelMap
    public var duration: Double { sampleRate > 0 ? Double(frames) / sampleRate : 0 }
}

/// Decodes an audio file (MP3, AAC/M4A, ALAC, FLAC, WAV, AIFF, CAF ...) on a background
/// thread into the engine's ring buffer, at the file's native rate (no resampling here:
/// each output resamples exactly once, to its own clock).
final class FileDecoder {
    let info: FileInfo
    private let file: AVAudioFile
    private var thread: Thread?
    private let lock = NSLock()
    private var _running = false
    private var running: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _running }
        set { lock.lock(); _running = newValue; lock.unlock() }
    }
    private let finished = DispatchSemaphore(value: 0)

    init(url: URL) throws {
        let f = try AVAudioFile(forReading: url)
        file = f
        let fmt = f.processingFormat
        let fileFmt = f.fileFormat.streamDescription.pointee
        let name: String
        switch fileFmt.mFormatID {
        case kAudioFormatMPEGLayer3: name = "MP3"
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: name = "AAC"
        case kAudioFormatAppleLossless: name = "ALAC"
        case kAudioFormatFLAC: name = "FLAC"
        case kAudioFormatLinearPCM: name = "PCM \(fileFmt.mBitsPerChannel)-bit"
        case kAudioFormatOpus: name = "Opus"
        default: name = fourCC(fileFmt.mFormatID)
        }
        let lossy = [kAudioFormatMPEGLayer3, kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatOpus].contains(fileFmt.mFormatID)
        let bits: Int = {
            if fileFmt.mFormatID == kAudioFormatLinearPCM { return Int(fileFmt.mBitsPerChannel) }
            if fileFmt.mFormatID == kAudioFormatAppleLossless || fileFmt.mFormatID == kAudioFormatFLAC {
                // Lossless codecs store bit depth in the format flags (1=16, 2=20, 3=24, 4=32)
                switch fileFmt.mFormatFlags { case 1: return 16; case 2: return 20; case 3: return 24; case 4: return 32; default: return 0 }
            }
            return 0
        }()
        info = FileInfo(url: url, title: url.deletingPathExtension().lastPathComponent, sampleRate: fmt.sampleRate,
                        channels: Int(fmt.channelCount), frames: f.length, formatName: name, bitDepth: bits, isLossy: lossy,
                        channelMap: ChannelMap(format: fmt))
        if bits > 24 && fileFmt.mFormatFlags & kAudioFormatFlagIsFloat == 0 {
            logWarn("decoder", "\(info.title) is \(bits)-bit integer; the 32-bit float pipeline keeps 24 bits of precision (≈ −144 dBFS noise floor)")
        }
    }

    func start(engine: OpaquePointer, from frame: Int64) {
        stop()
        running = true
        let t = Thread { [weak self] in self?.run(engine: engine, from: frame) }
        t.name = "SyncWave decoder"
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
    }

    func stop() {
        guard thread != nil else { return }
        running = false
        finished.wait()
        thread = nil
    }

    private func run(engine: OpaquePointer, from frame: Int64) {
        defer { finished.signal() }
        let chunk: AVAudioFrameCount = 8192
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else { return }
        let guardFrames = Int64(info.sampleRate) // keep 1 s of history for pause/resume
        file.framePosition = max(0, min(frame, info.frames))
        while running {
            let space = sc_engine_writable(engine, guardFrames)
            if space < 2048 { usleep(8000); continue }
            buf.frameLength = 0
            let remaining = file.length - file.framePosition
            if remaining <= 0 { // AVAudioFile throws (instead of returning 0) when reading at the end
                sc_engine_set_end_frame(engine, sc_engine_write_head(engine))
                logDebug("decoder", "End of file at frame \(sc_engine_write_head(engine))")
                return
            }
            do {
                try file.read(into: buf, frameCount: AVAudioFrameCount(min(space, Int64(chunk), remaining)))
            } catch {
                logError("decoder", "Read error in \(info.title): \(error.localizedDescription)")
                sc_engine_set_end_frame(engine, sc_engine_write_head(engine))
                return
            }
            let n = buf.frameLength
            if n == 0 {
                sc_engine_set_end_frame(engine, sc_engine_write_head(engine))
                logDebug("decoder", "End of file at frame \(sc_engine_write_head(engine))")
                return
            }
            guard let ch = buf.floatChannelData else { return }
            let nch = min(Int(buf.format.channelCount), Int(SC_MAX_CH))
            var ptrs = (0..<nch).map { UnsafePointer(ch[$0]) }
            ptrs.withUnsafeMutableBufferPointer { p in sc_engine_write(engine, p.baseAddress!, UInt32(nch), n) }
        }
    }
}
