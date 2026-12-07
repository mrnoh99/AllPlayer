import AVFoundation
import CoreMedia
import Foundation

enum AudioFormatReader {
    static func sampleRate(for url: URL) async -> Double? {
        await SampleRateCache.shared.sampleRate(for: url)
    }

    static func readSampleRate(from url: URL) async -> Double? {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.load(.tracks) else { return nil }
        for track in tracks {
            guard let descriptions = try? await track.load(.formatDescriptions) else { continue }
            for description in descriptions {
                guard CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio,
                      let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                      basic.mSampleRate > 0 else { continue }
                return basic.mSampleRate
            }
        }
        return nil
    }

    /// 비트 깊이. FLAC 은 헤더(STREAMINFO)에서, 그 밖의 PCM/ALAC 은 오디오 형식 설명에서 읽는다. 알 수 없으면 nil(MP3·AAC·DSD 등).
    static func readBitDepth(from url: URL) async -> Int? {
        if url.pathExtension.lowercased() == "flac", let depth = flacBitDepth(at: url) { return depth }
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.load(.tracks) else { return nil }
        for track in tracks {
            guard let descriptions = try? await track.load(.formatDescriptions) else { continue }
            for description in descriptions {
                guard CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio,
                      let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { continue }
                if basic.mFormatID == kAudioFormatAppleLossless {
                    switch basic.mFormatFlags {
                    case 1: return 16
                    case 2: return 20
                    case 3: return 24
                    case 4: return 32
                    default: break
                    }
                }
                if basic.mBitsPerChannel > 0 { return Int(basic.mBitsPerChannel) }
            }
        }
        return nil
    }

    /// FLAC 헤더: "fLaC" + 블록 머리 4바이트 뒤 STREAMINFO 의 비트 깊이(5비트, 값 − 1)
    private static func flacBitDepth(at url: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 42), data.count >= 22,
              data[0] == 0x66, data[1] == 0x4C, data[2] == 0x61, data[3] == 0x43 else { return nil }
        let depth = (((Int(data[20]) & 1) << 4) | (Int(data[21]) >> 4)) + 1
        return (4...32).contains(depth) ? depth : nil
    }

    static func duration(for url: URL) async -> Double? {
        await DurationCache.shared.duration(for: url)
    }

    static func readDuration(from url: URL) async -> Double? {
        let asset = AVURLAsset(url: url)
        guard let time = try? await asset.load(.duration) else { return nil }
        let seconds = CMTimeGetSeconds(time)
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    /// "m:ss" duration string (e.g. 3:23).
    static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// 재생 화면의 작은 배지 글자: "FLAC · 96 kHz", "DSD64 · DoP" 등(리모컨에도 같은 문자열을 보낸다).
    static func badgeText(path: String, sampleRate: Double?, bitDepth: Int? = nil, dsdLabel: String?, isDoP: Bool) -> String? {
        if let dsd = dsdLabel, !dsd.isEmpty { return isDoP ? dsd + " · DoP" : dsd }
        let ext = (path as NSString).pathExtension.uppercased()
        let codec = ext == "AIF" ? "AIFF" : ext
        var parts: [String] = []
        if !codec.isEmpty { parts.append(codec) }
        if let bitDepth { parts.append("\(bitDepth)-bit") }
        if let sampleRate { parts.append(formatSampleRate(sampleRate)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func formatSampleRate(_ hz: Double) -> String {
        if hz >= 1000 {
            let khz = hz / 1000
            if khz.rounded() == khz {
                return String(format: "%.0f kHz", khz)
            }
            return String(format: "%.1f kHz", khz)
        }
        return String(format: "%.0f Hz", hz)
    }
}

actor SampleRateCache {
    static let shared = SampleRateCache()

    private var values: [String: Double] = [:]

    func sampleRate(for url: URL) async -> Double? {
        let key = url.path
        if let cached = values[key] { return cached }
        let rate = await AudioFormatReader.readSampleRate(from: url)
        if let rate { values[key] = rate }
        return rate
    }
}

actor DurationCache {
    static let shared = DurationCache()

    private var values: [String: Double] = [:]

    func duration(for url: URL) async -> Double? {
        let key = url.path
        if let cached = values[key] { return cached }
        let seconds = await AudioFormatReader.readDuration(from: url)
        if let seconds { values[key] = seconds }
        return seconds
    }
}
