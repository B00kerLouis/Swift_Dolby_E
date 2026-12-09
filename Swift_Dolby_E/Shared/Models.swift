// Copyright © 2026 B00kerLouis.
// SPDX-License-Identifier: LGPL-3.0-or-later
import Foundation
import Darwin

public enum DolbyEError: Error, LocalizedError, Sendable {
    case invalidArgument(String)
    case malformed(String)
    case unsupported(String)
    case unverified(String)
    case outputUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArgument(let message): "Invalid argument: \(message)"
        case .malformed(let message): "Malformed input: \(message)"
        case .unsupported(let message): "Unsupported input: \(message)"
        case .unverified(let message): "Not yet reference-verified: \(message)"
        case .outputUnavailable(let message): "Audio output unavailable: \(message)"
        }
    }
}

public struct DolbyEStreamBoundaryInfo: Codable, Sendable {
    public var leadingWords: UInt64
    public var truncatedTailWords: UInt64

    public init(leadingWords: UInt64 = 0, truncatedTailWords: UInt64 = 0) {
        self.leadingWords = leadingWords
        self.truncatedTailWords = truncatedTailWords
    }
}

public enum DolbyEProgram: String, CaseIterable, Codable, Sendable {
    case fiveOnePlusTwo = "5.1+2"
    case sevenOneScreen = "7.1-scrn"
    /// Eight independent full-band signals, used by an ED2 substream.
    case eightMono = "8x1"

    public init(argument: String) throws {
        switch argument.lowercased() {
        case "5.1+2": self = .fiveOnePlusTwo
        case "7.1-scrn", "7.1 scrn", "7.1-screen": self = .sevenOneScreen
        case "8x1": self = .eightMono
        default: throw DolbyEError.invalidArgument("program must be 5.1+2, 7.1-scrn or 8x1")
        }
    }

    /// Channel semantics for the corresponding wire configurations.
    public var channels: [String] {
        switch self {
        case .fiveOnePlusTwo: ["L", "R", "C", "LFE", "Ls", "Rs", "L2", "R2"]
        case .sevenOneScreen: ["L", "R", "C", "LFE", "Ls", "Rs", "Le", "Re"]
        case .eightMono: (1...8).map { "Signal \($0)" }
        }
    }

    public var referenceTableIndex: Int {
        switch self { case .fiveOnePlusTwo: 0; case .sevenOneScreen: 23; case .eightMono: 10 }
    }
    public var programChannelCounts: [Int] {
        switch self { case .fiveOnePlusTwo: [6, 2]; case .sevenOneScreen: [8]; case .eightMono: Array(repeating: 1, count: 8) }
    }
    public var lfeChannel: Int? { self == .eightMono ? nil : 3 }
}

public enum DolbyEEncodeVision: String, Codable, Sendable {
    case e, ed2
    public init(argument: String) throws {
        guard let value = Self(rawValue: argument.lowercased()) else { throw DolbyEError.invalidArgument("--encode-vision must be e or ed2") }
        self = value
    }
}

public enum DolbyEDialogueSource: String, Codable, Sendable {
    case none, bedCenter = "bed-c"
}

/// Paired ED2 outputs share a base name and explicit primary/expansion suffixes.
/// Existing suffixes are normalized so selecting an AES1 path is idempotent.
public enum DolbyED2CompanionFile {
    public static func primaryURL(for output: URL) -> URL {
        named(output, suffix: "_AES1")
    }

    public static func url(for primary: URL) -> URL {
        named(primary, suffix: "_AES2")
    }

    /// Read older pairs using their matching spelling before trying a canonical
    /// peer. This avoids mixing old and new pairs that share the same base name.
    public static func existingURL(for primary: URL) -> URL? {
        [legacyURL(for: primary), url(for: primary)].first {
            $0.standardizedFileURL.resolvingSymlinksInPath() != primary.standardizedFileURL.resolvingSymlinksInPath()
                && FileManager.default.fileExists(atPath: $0.path)
        }
    }

    private static func named(_ output: URL, suffix: String) -> URL {
        let stem = output.deletingPathExtension().lastPathComponent
        let lower = stem.lowercased()
        let markers = ["_aes1", "_aes2", ".aes1", ".aes2", "-aes1", "-aes2"]
        let marker = markers.first { lower.hasSuffix($0) && stem.count > $0.count }
        let name = marker.map { String(stem.dropLast($0.count)) } ?? stem
        let base = output.deletingLastPathComponent().appendingPathComponent(name + suffix)
        return output.pathExtension.isEmpty ? base : base.appendingPathExtension(output.pathExtension)
    }

    static func legacyURL(for primary: URL) -> URL {
        let stem = primary.deletingPathExtension().lastPathComponent
        let lower = stem.lowercased()
        let marked = [".aes1", "_aes1", "-aes1"].contains { lower.hasSuffix($0) } || lower == "aes1"
        let name = marked ? String(stem.dropLast(4)) + "AES2" : stem + ".AES2"
        let base = primary.deletingLastPathComponent().appendingPathComponent(name)
        return primary.pathExtension.isEmpty ? base : base.appendingPathExtension(primary.pathExtension)
    }
}

public enum DolbyEInputLayout: String, Codable, Sendable {
    case automatic = "auto"
    case fiveOne = "5.1"
    case fiveOneTwo = "5.1.2"
    case sevenOneHome = "7.1"
    case sevenOneScreen = "7.1-scrn"
    case fiveOnePlusTwo = "5.1+2"

    public init(argument: String) throws {
        switch argument.lowercased() {
        case "auto": self = .automatic
        case "5.1": self = .fiveOne
        case "5.1.2": self = .fiveOneTwo
        case "7.1", "7.1-home": self = .sevenOneHome
        case "7.1-scrn", "7.1-screen": self = .sevenOneScreen
        case "5.1+2": self = .fiveOnePlusTwo
        default: throw DolbyEError.invalidArgument("input layout must be auto, 5.1, 5.1.2, 7.1, 7.1-scrn or 5.1+2")
        }
    }
}

public enum DolbyEOutputFormat: String, Codable, Sendable {
    /// 48 kHz two-channel, packed 24-bit WAVE carrier; Dolby E occupies 20 significant bits.
    case pcm
    case mxfOP1A = "mxf-op1a"
    case mxfOPAtom = "mxf-opatom"

    public init(argument: String) throws {
        switch argument.lowercased() {
        case "pcm", "wav", "wave": self = .pcm
        case "mxf", "mxf-op1a", "op-1a": self = .mxfOP1A
        case "mxf-opatom", "op-atom": self = .mxfOPAtom
        default: throw DolbyEError.invalidArgument("format must be pcm, mxf-op1a or mxf-opatom")
        }
    }
}

public enum DolbyEDecodeSelection: String, Codable, Sendable {
    case all, main, stereo
}

public enum DolbyEDownmixMode: String, Codable, Sendable {
    case ltrt, loro
}

public enum DolbyEFrameRate: String, CaseIterable, Codable, Sendable {
    case fps23976 = "24000/1001"
    case fps24 = "24"
    case fps25 = "25"
    case fps2997 = "30000/1001"
    case fps30 = "30"

    public init(argument: String) throws {
        switch argument {
        case "23.98", "23.976", "24000/1001": self = .fps23976
        case "24": self = .fps24
        case "25": self = .fps25
        case "29.97", "30000/1001": self = .fps2997
        case "30": self = .fps30
        default: throw DolbyEError.invalidArgument("frame rate must be 24000/1001, 24, 25, 30000/1001 or 30")
        }
    }

    public var referenceCode: Int {
        switch self {
        case .fps23976: 1
        case .fps24: 2
        case .fps25: 3
        case .fps2997: 4
        case .fps30: 5
        }
    }

    public var numerator: Int64 {
        switch self {
        case .fps23976: 24000
        case .fps24: 24
        case .fps25: 25
        case .fps2997: 30000
        case .fps30: 30
        }
    }

    public var denominator: Int64 {
        switch self {
        case .fps23976, .fps2997: 1001
        default: 1
        }
    }
}

/// 48 kHz carrier placement relative to the associated video-frame boundary.
/// Physical output hosts must preserve the edit-unit video epoch;
/// packed carrier words do not include AES3 channel-status or parity bits.
public struct DolbyECarrierTiming: Sendable {
    public let frameRate: DolbyEFrameRate
    public var referenceOffsetFrames: Int {
        switch frameRate { case .fps23976, .fps24: 47; case .fps25: 35; case .fps2997, .fps30: 33 }
    }
    /// Minimum null interval outside Pa through the payload.
    public var guardBandFrames: Int {
        switch frameRate { case .fps23976, .fps24: 100; case .fps25: 96; case .fps2997, .fps30: 80 }
    }
    /// Fixed payload for each cadence, sized for its shortest edit unit.
    public var nominalPayloadWords: Int {
        switch frameRate { case .fps23976, .fps25: 3644; case .fps24: 3640; case .fps2997: 3038; case .fps30: 3036 }
    }
    public init(frameRate: DolbyEFrameRate) { self.frameRate = frameRate }

    /// Capacity excludes all four preamble words. Fractional cadence uses the
    /// actual edit-unit length, rather than rounding every frame to 1602.
    public func maximumPayloadWords(carrierFrames: Int) throws -> Int {
        let minimum = Int(48000 * frameRate.denominator / frameRate.numerator)
        let maximum = Int((48000 * frameRate.denominator + frameRate.numerator - 1) / frameRate.numerator)
        guard (minimum...maximum).contains(carrierFrames) else {
            throw DolbyEError.invalidArgument("carrier length does not match its video cadence")
        }
        return (carrierFrames - guardBandFrames) * 2 - 4
    }
}

/// Exact rational PCM cadence, with bounded state and no floating-point drift.
/// Burst placement and guard-band length are separate codec operations.
public struct DolbyEFrameClock: Sendable {
    public let rate: DolbyEFrameRate
    public private(set) var frameIndex: Int64 = 0
    public private(set) var samplePosition: Int64 = 0
    private var remainder: Int64 = 0

    public init(rate: DolbyEFrameRate) { self.rate = rate }

    public mutating func nextSampleCount() throws -> Int {
        let scaledSamples = 48000 * rate.denominator
        let accumulated = scaledSamples + remainder
        let count = accumulated / rate.numerator
        let next = samplePosition.addingReportingOverflow(count)
        guard !next.overflow, frameIndex < Int64.max else {
            throw DolbyEError.invalidArgument("frame clock overflow")
        }
        remainder = accumulated % rate.numerator
        samplePosition = next.partialValue
        frameIndex += 1
        return Int(count)
    }
}

/// SMPTE time address carried independently of the 16-bit continuity counter.
public enum DolbyETimecodeClock: Codable, Sendable {
    case absent
    case smpte(startFrames: Int64, dropFrame: Bool)

    private static func framesPerDay(rate: DolbyEFrameRate, dropFrame: Bool) -> Int64 {
        dropFrame ? 2_589_408 : nominalFPS(rate) * 86_400
    }

    private static func nominalFPS(_ rate: DolbyEFrameRate) -> Int64 {
        (rate.numerator + rate.denominator - 1) / rate.denominator
    }

    private static func frameCount(_ h: Int64, _ m: Int64, _ s: Int64, _ f: Int64,
                                   rate: DolbyEFrameRate, dropFrame: Bool) -> Int64? {
        let fps = nominalFPS(rate)
        guard (0..<24).contains(h), (0..<60).contains(m), (0..<60).contains(s), (0..<fps).contains(f) else { return nil }
        let minutes = h * 60 + m
        if dropFrame {
            guard rate == .fps2997, m % 10 == 0 || s != 0 || f >= 2 else { return nil }
            return (minutes * 60 + s) * fps + f - 2 * (minutes - minutes / 10)
        }
        return (minutes * 60 + s) * fps + f
    }

    public init(_ label: String, rate: DolbyEFrameRate) throws {
        let bytes = Array(label.utf8)
        let offsets = [0, 3, 6, 9]
        guard bytes.count == 11, bytes[2] == 58, bytes[5] == 58, [58, 59].contains(bytes[8]),
              offsets.allSatisfy({ (48...57).contains(bytes[$0]) && (48...57).contains(bytes[$0 + 1]) }) else {
            throw DolbyEError.invalidArgument("start timecode must use HH:MM:SS:FF or HH:MM:SS;FF")
        }
        let values = offsets.map { Int64(bytes[$0] - 48) * 10 + Int64(bytes[$0 + 1] - 48) }
        let drop = bytes[8] == 59
        guard let frames = Self.frameCount(values[0], values[1], values[2], values[3], rate: rate, dropFrame: drop) else {
            throw DolbyEError.invalidArgument("start timecode is invalid at \(rate.rawValue) fps")
        }
        self = .smpte(startFrames: frames, dropFrame: drop)
    }

    init(explicit: String?, waveTimeReference: UInt64?, rate: DolbyEFrameRate) throws {
        if let explicit { try self.init(explicit, rate: rate); return }
        guard let waveTimeReference else { self = .absent; return }
        let drop = rate == .fps2997
        // Find the edit unit containing the BWF sample. The carrier cadence
        // floors edit-unit boundaries, including the 1601-sample NTSC units.
        let position = Int64(waveTimeReference % (48_000 * 86_400))
        let frames = ((position + 1) * rate.numerator - 1) / (48_000 * rate.denominator)
        self = .smpte(startFrames: frames, dropFrame: drop)
    }

    mutating func nextWords(frameNumber: UInt16, rate: DolbyEFrameRate) throws -> [UInt16] {
        guard case .smpte(let frames, let drop) = self else { return [frameNumber, 0x3f, 0, 0, 0] }
        guard frames >= 0, !drop || rate == .fps2997 else { throw DolbyEError.invalidArgument("invalid SMPTE timecode clock") }
        let day = Self.framesPerDay(rate: rate, dropFrame: drop)
        let current = frames % day
        self = .smpte(startFrames: (current + 1) % day, dropFrame: drop)
        var labelled = current
        if drop {
            let remainder = current % 17_982
            labelled += 18 * (current / 17_982) + 2 * (max(0, remainder - 2) / 1_798)
        }
        let fps = Self.nominalFPS(rate)
        func bcd(_ value: Int64) -> UInt16 { UInt16((value / 10) * 16 + value % 10) }
        return [frameNumber, bcd(labelled / (fps * 3600)), bcd((labelled / (fps * 60)) % 60),
                bcd((labelled / fps) % 60), bcd(labelled % fps) | (drop ? 0x40 : 0)]
    }

    static func label(words: [UInt16], rate: DolbyEFrameRate) -> String? {
        guard words.count == 5, words[1] & 0x3f != 0x3f else { return nil }
        let bcd = [words[1] & 0x3f, words[2] & 0x7f, words[3] & 0x7f, words[4] & 0x3f]
        guard bcd.allSatisfy({ $0 & 15 < 10 }) else { return nil }
        let values = bcd.map { Int64(($0 >> 4) * 10 + ($0 & 15)) }
        let drop = words[4] & 0x40 != 0
        guard frameCount(values[0], values[1], values[2], values[3], rate: rate, dropFrame: drop) != nil else { return nil }
        return String(format: "%02d:%02d:%02d%@%02d", Int(values[0]), Int(values[1]), Int(values[2]), drop ? ";" : ":", Int(values[3]))
    }
}

public struct DolbyERequest: Sendable {
    public var inputURL: URL
    public var outputURL: URL
    public var format: DolbyEOutputFormat
    public var program: DolbyEProgram
    public var frameRate: DolbyEFrameRate?
    public var inputLayout: DolbyEInputLayout
    public var ac3Metadata: [DolbyEAC3Metadata]?
    public var decodeSelection: DolbyEDecodeSelection
    public var downmixMode: DolbyEDownmixMode
    public var encodeVision: DolbyEEncodeVision
    public var dialogueSource: DolbyEDialogueSource
    public var secondaryInputURL: URL?
    /// Performance policy only:0 chooses a bounded automatic budget;1 is serial.
    /// It is deliberately excluded from the encoded format/recovery signature.
    public var maximumParallelism: Int
    /// Optional explicit programme measurement/normalization. Nil preserves the
    /// existing PCM and recovery profile; normalization is never implicit.
    /// Encoder-only. Decoder requests reject this option explicitly.
    public var loudness: DolbyEOfflineLoudnessConfiguration?
    /// Explicit speaker rendering for ED2 file exports. Nil retains the
    /// established Main5.1.2, Stereo2 or raw sixteen-signal export contract.
    public var decodeLayout: DolbyEPlaybackLayout?
    /// Explicit start label for the encoder. Nil derives it from BWF when present.
    public var startTimecode: String?

    public init(inputURL: URL, outputURL: URL, format: DolbyEOutputFormat = .pcm,
                program: DolbyEProgram = .fiveOnePlusTwo, frameRate: DolbyEFrameRate? = nil,
                inputLayout: DolbyEInputLayout = .automatic, ac3Metadata: [DolbyEAC3Metadata]? = nil,
                decodeSelection: DolbyEDecodeSelection = .all, downmixMode: DolbyEDownmixMode = .ltrt,
                encodeVision: DolbyEEncodeVision = .e, dialogueSource: DolbyEDialogueSource = .none,
                secondaryInputURL: URL? = nil, decodeLayout: DolbyEPlaybackLayout? = nil,maximumParallelism: Int = 0,
                loudness: DolbyEOfflineLoudnessConfiguration? = nil) {
        self.init(inputURL: inputURL, outputURL: outputURL, format: format, program: program, frameRate: frameRate,
            inputLayout: inputLayout, ac3Metadata: ac3Metadata, decodeSelection: decodeSelection, downmixMode: downmixMode,
            encodeVision: encodeVision, dialogueSource: dialogueSource, secondaryInputURL: secondaryInputURL,
            decodeLayout: decodeLayout, maximumParallelism: maximumParallelism, loudness: loudness, startTimecode: nil)
    }

    public init(inputURL: URL, outputURL: URL, format: DolbyEOutputFormat = .pcm,
                program: DolbyEProgram = .fiveOnePlusTwo, frameRate: DolbyEFrameRate? = nil,
                inputLayout: DolbyEInputLayout = .automatic, ac3Metadata: [DolbyEAC3Metadata]? = nil,
                decodeSelection: DolbyEDecodeSelection = .all, downmixMode: DolbyEDownmixMode = .ltrt,
                encodeVision: DolbyEEncodeVision = .e, dialogueSource: DolbyEDialogueSource = .none,
                secondaryInputURL: URL? = nil, decodeLayout: DolbyEPlaybackLayout? = nil, maximumParallelism: Int = 0,
                loudness: DolbyEOfflineLoudnessConfiguration? = nil, startTimecode: String?) {
        self.inputURL = inputURL
        self.outputURL = outputURL
        self.format = format
        self.program = program
        self.frameRate = frameRate
        self.inputLayout = inputLayout
        self.ac3Metadata = ac3Metadata
        self.decodeSelection = decodeSelection
        self.downmixMode = downmixMode
        self.encodeVision = encodeVision
        self.dialogueSource = dialogueSource
        self.secondaryInputURL = secondaryInputURL
        self.decodeLayout = decodeLayout
        self.maximumParallelism = maximumParallelism
        self.loudness = loudness
        self.startTimecode = startTimecode
    }
}

/// A continuous monotonic nanosecond clock available on the deployment floor.
/// Wall-clock adjustments never change codec scheduling or playback watchdogs.
enum DolbyEMonotonicTime {
    static var now: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
    static func sleep(until deadline: UInt64) async throws {
        while true {
            try Task.checkCancellation()
            let current = now
            if current >= deadline { return }
            try await Task.sleep(nanoseconds: deadline - current)
        }
    }
}
