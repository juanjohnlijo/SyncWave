import AVFoundation
import AudioToolbox
import Foundation
import SyncCore

/// Describes the source's channels and builds the stereo downmix matrix that is used
/// ONLY for devices with fewer channels than the source (ITU-R BS.775: centre and
/// surrounds at −3 dB, LFE omitted). Devices with enough channels get every
/// channel unmodified.
public struct ChannelMap: Sendable {
    public let count: Int
    public let labels: [AudioChannelLabel]
    public let layoutName: String

    init(format: AVAudioFormat) {
        count = min(Int(format.channelCount), Int(SC_MAX_CH))
        var labels: [AudioChannelLabel] = []
        if let layout = format.channelLayout { labels = Self.labels(of: layout.layout) }
        if labels.count != Int(format.channelCount) { labels = Self.defaultLabels(Int(format.channelCount)) }
        self.labels = Array(labels.prefix(count))
        layoutName = Self.name(count)
        if format.channelCount > UInt32(SC_MAX_CH) {
            logWarn("decoder", "Source has \(format.channelCount) channels; SyncWave carries the first \(SC_MAX_CH)")
        }
    }

    public static func name(_ n: Int) -> String {
        switch n {
        case 1: "mono"
        case 2: "stereo"
        case 3: "3.0"
        case 4: "quad"
        case 6: "5.1"
        case 8: "7.1"
        default: "\(n) ch"
        }
    }

    /// 2 x SC_MAX_CH, row-major (left row, right row).
    public var downmixMatrix: [Float] {
        var m = [Float](repeating: 0, count: 2 * Int(SC_MAX_CH))
        let h: Float = 0.70710678
        for (i, label) in labels.enumerated() {
            let (l, r): (Float, Float)
            switch label {
            case kAudioChannelLabel_Left, kAudioChannelLabel_LeftWide: (l, r) = (1, 0)
            case kAudioChannelLabel_Right, kAudioChannelLabel_RightWide: (l, r) = (0, 1)
            case kAudioChannelLabel_Center, kAudioChannelLabel_Mono: (l, r) = (h, h)
            case kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LFE2: (l, r) = (0, 0)
            case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_LeftCenter:
                (l, r) = (h, 0)
            case kAudioChannelLabel_RightSurround, kAudioChannelLabel_RightSurroundDirect, kAudioChannelLabel_RearSurroundRight, kAudioChannelLabel_RightCenter:
                (l, r) = (0, h)
            case kAudioChannelLabel_CenterSurround: (l, r) = (0.5, 0.5)
            default: (l, r) = (i % 2 == 0 ? h : 0, i % 2 == 0 ? 0 : h)
            }
            m[i] = l
            m[Int(SC_MAX_CH) + i] = r
        }
        return m
    }

    /// WAV/SMPTE order when the file carries no layout: L R C LFE Ls Rs Lb Rb.
    static func defaultLabels(_ n: Int) -> [AudioChannelLabel] {
        let order: [AudioChannelLabel] = [kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
                                          kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround, kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight]
        if n == 1 { return [kAudioChannelLabel_Mono] }
        return (0..<n).map { $0 < order.count ? order[$0] : kAudioChannelLabel_Unknown }
    }

    static func labels(of layout: UnsafePointer<AudioChannelLayout>) -> [AudioChannelLabel] {
        let tag = layout.pointee.mChannelLayoutTag
        if tag == kAudioChannelLayoutTag_UseChannelDescriptions {
            let n = Int(layout.pointee.mNumberChannelDescriptions)
            return withUnsafePointer(to: layout.pointee.mChannelDescriptions) { p in
                (0..<n).map { p.advanced(by: $0).pointee.mChannelLabel }
            }
        }
        // Expand a layout tag into per-channel labels.
        var t = tag
        var size: UInt32 = 0
        guard AudioFormatGetPropertyInfo(kAudioFormatProperty_ChannelLayoutForTag, UInt32(MemoryLayout<AudioChannelLayoutTag>.size), &t, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutForTag, UInt32(MemoryLayout<AudioChannelLayoutTag>.size), &t, &size, raw) == noErr else { return [] }
        let l = raw.assumingMemoryBound(to: AudioChannelLayout.self)
        let n = Int(l.pointee.mNumberChannelDescriptions)
        return withUnsafePointer(to: &l.pointee.mChannelDescriptions) { p in (0..<n).map { p.advanced(by: $0).pointee.mChannelLabel } }
    }
}
