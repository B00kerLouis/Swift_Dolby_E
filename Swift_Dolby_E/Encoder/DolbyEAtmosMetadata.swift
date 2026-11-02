// Copyright © 2026 B00kerLouis.
// SPDX-License-Identifier: LGPL-3.0-or-later
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Job-local scratch contains metadata only and is rebuilt from verified source
/// dependencies on resume. Fixed records allow bounded random access to any
/// programme time without retaining a multi-hour event array.
final class DolbyEAtmosTimeline {
    private struct Track {
        let url: URL
        var buffer = Data()
        var last: DolbyEAtmosEvent?
        var count: UInt64 = 0
    }
    private struct Extent { let offset: UInt64; let count: UInt64 }
    private struct Window { let end: Bool; let events: [DolbyEAtmosEvent] }
    private let directory: URL
    private var tracks: [String: Track] = [:]
    private var extents: [String: Extent] = [:]
    private var windows: [String: Window] = [:]
    private var file: FileHandle?
    private static let width = 144

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("dolbye-timeline-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    deinit {
        try? file?.close()
        try? FileManager.default.removeItem(at: directory)
    }
    func count(key: String) -> UInt64 { extents[key]?.count ?? tracks[key]?.count ?? 0 }
    func append(_ event: DolbyEAtmosEvent, key: String, compact: Bool = false) throws {
        try Task.checkCancellation()
        try event.validate(channel: -1)
        guard file == nil, tracks[key] != nil || tracks.count < 4096 else { throw DolbyEError.malformed("excessive Atmos timelines") }
        if let last = tracks[key]?.last, event.sample < last.sample { throw DolbyEError.malformed("out-of-order Atmos events") }
        var track = tracks.removeValue(forKey: key) ?? Track(url: directory.appendingPathComponent(String(tracks.count)))
        if let last = track.last {
            guard event.sample >= last.sample else { throw DolbyEError.malformed("out-of-order Atmos events") }
            if event.sample == last.sample { track.last = event; tracks[key] = track; return }
            if compact, last.value == event.value, last.ramp <= event.sample - last.sample { tracks[key] = track; return }
            track.buffer.append(Self.encode(last))
        } else { track.count = 0 }
        track.last = event; track.count += 1
        if track.buffer.count >= 65536 { try flush(&track) }
        tracks[key] = track
    }
    private func flush(_ track: inout Track) throws {
        guard !track.buffer.isEmpty else { return }
        if !FileManager.default.fileExists(atPath: track.url.path) {
            guard FileManager.default.createFile(atPath: track.url.path, contents: nil) else { throw DolbyEError.malformed("cannot create Atmos timeline") }
        }
        let output = try FileHandle(forWritingTo: track.url)
        defer { try? output.close() }
        _ = try output.seekToEnd(); try output.write(contentsOf: track.buffer)
        track.buffer.removeAll(keepingCapacity: true)
    }
    func finish() throws {
        guard file == nil else { return }
        let url = directory.appendingPathComponent("events")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw DolbyEError.malformed("cannot create Atmos event index") }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var offset: UInt64 = 0
        for key in tracks.keys.sorted() {
            try Task.checkCancellation()
            var track = tracks[key]!
            if let last = track.last { track.buffer.append(Self.encode(last)) }
            try flush(&track)
            let input = try FileHandle(forReadingFrom: track.url)
            defer { try? input.close() }
            let bytes = track.count * UInt64(Self.width)
            var copied: UInt64 = 0
            while copied < bytes {
                try Task.checkCancellation()
                try autoreleasepool {
                    let data = try readBytes(input, at: copied, count: Int(min(65536, bytes - copied)))
                    try output.write(contentsOf: data); copied += UInt64(data.count)
                }
            }
            extents[key] = Extent(offset: offset, count: track.count); offset += bytes
            try input.close(); try FileManager.default.removeItem(at: track.url)
            tracks[key] = nil
        }
        try output.synchronize()
        file = try FileHandle(forReadingFrom: url)
    }
    func window(key: String, at sample: UInt64, frames: Int) throws -> [DolbyEAtmosEvent] {
        guard (1...8192).contains(frames), let file else { throw DolbyEError.malformed("unsealed Atmos timeline") }
        guard let extent = extents[key] else { return [] }
        let end = sample > UInt64.max - UInt64(frames) ? UInt64.max : sample + UInt64(frames)
        if let cached = windows[key], let first = cached.events.first, let last = cached.events.last,
           first.sample <= sample, (cached.end || last.sample >= end) { return cached.events }
        var low: UInt64 = 0, high = extent.count
        while low < high {
            let middle = low + (high - low) / 2
            let time = try readBytes(file, at: extent.offset + middle * UInt64(Self.width), count: 8).integer(at: 0, bytes: 8)
            if time <= sample { low = middle + 1 } else { high = middle }
        }
        // Two predecessors retain the exact starting value of an active ramp.
        let first = low > 2 ? low - 2 : 0
        func read(_ count: UInt64) throws -> [DolbyEAtmosEvent] {
            let data = try readBytes(file, at: extent.offset + first * UInt64(Self.width), count: Int(count) * Self.width)
            return try stride(from: 0, to: data.count, by: Self.width).map { try Self.decode(data, at: $0) }
        }
        var amount = min(1024, extent.count - first)
        var events = try read(amount)
        if amount < extent.count - first, events.last!.sample < end {
            amount = min(UInt64(frames) + 4, extent.count - first); events = try read(amount)
        }
        windows[key] = Window(end: first + amount == extent.count, events: events)
        return events
    }
    private static func encode(_ event: DolbyEAtmosEvent) -> Data {
        var data = Data(); data.reserveCapacity(width)
        func word(_ value: UInt64) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        word(event.sample); word(event.ramp)
        let value = event.value
        for number in [value.x, value.y, value.z, value.gain, value.spread, value.decorrelation, value.snapTolerance ?? .nan] + (value.zones ?? Array(repeating: .nan, count: 9)) { word(number.bitPattern) }
        return data
    }
    private static func decode(_ data: Data, at offset: Int) throws -> DolbyEAtmosEvent {
        func number(_ index: Int) throws -> Double { Double(bitPattern: try data.integer(at: offset + 16 + index * 8, bytes: 8)) }
        let snap = try number(6), zones = try (7..<16).map(number)
        let value = try DolbyEAtmosValue(x: number(0), y: number(1), z: number(2), gain: number(3), spread: number(4),
            decorrelation: number(5), snapTolerance: snap.isNaN ? nil : snap, zones: zones[0].isNaN ? nil : zones)
        return try DolbyEAtmosEvent(sample: data.integer(at: offset, bytes: 8), ramp: data.integer(at: offset + 8, bytes: 8), value: value)
    }
}

enum DolbyEAtmosMetadata {
    static func text(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let count = try file.seekToEnd()
        guard count <= 16 * 1024 * 1024 else { throw DolbyEError.malformed("Atmos metadata exceeds 16 MiB") }
        let data = try readBytes(file, at: 0, count: Int(count))
        guard let text = String(data: data, encoding: .utf8) else { throw DolbyEError.malformed("Atmos metadata is not UTF-8") }
        return text
    }
    static func scalar(_ line: String) -> (String, String)? {
        let stripped = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = stripped.hasPrefix("- ") ? String(stripped.dropFirst(2)) : stripped
        guard let separator = value.firstIndex(of: ":") else { return nil }
        let key = String(value[..<separator]).trimmingCharacters(in: .whitespaces)
        var text = String(value[value.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
        if (text.hasPrefix("\"") && text.hasSuffix("\"")) || (text.hasPrefix("'") && text.hasSuffix("'")) { text = String(text.dropFirst().dropLast()) }
        return (key, text)
    }
    static func descriptor(_ text: String) throws -> (audio: String, metadata: String, beds: [Int: DolbyEAtmosBed], objects: Set<Int>, channelOrder: [Int]) {
        var audio: String?, metadata: String?, pendingBed: DolbyEAtmosBed?
        var beds: [Int: DolbyEAtmosBed] = [:], objects: Set<Int> = []
        var order: [Int] = []
        var section = "", presentations = 0
        for line in text.split(whereSeparator: \.isNewline) {
            guard let (key, value) = scalar(String(line)) else { continue }
            if key == "type" { presentations += 1; if presentations > 1 { break } }
            switch key {
            case "audio": audio = value
            case "metadata": metadata = value
            case "bedInstances": section = "bed"
            case "objects": section = "objects"; pendingBed = nil
            case "channel" where section == "bed":
                guard let bed = DolbyEAtmosBed(label: value) else { throw DolbyEError.unsupported("DAMF bed channel \(value)") }
                pendingBed = bed
            case "ID":
                guard let id = Int(value), (0..<256).contains(id) else { throw DolbyEError.malformed("invalid DAMF channel ID") }
                if section == "bed", let bed = pendingBed {
                    guard beds.updateValue(bed, forKey: id) == nil else { throw DolbyEError.malformed("duplicate DAMF bed ID") }
                    pendingBed = nil
                    order.append(id)
                } else if section == "objects" {
                    guard objects.insert(id).inserted else { throw DolbyEError.malformed("duplicate DAMF object ID") }
                    order.append(id)
                }
            default: break
            }
        }
        guard let audio, let metadata, !audio.isEmpty, !metadata.isEmpty, !beds.isEmpty || !objects.isEmpty,
              Set(beds.keys).isDisjoint(with: objects) else { throw DolbyEError.malformed("DAMF descriptor has no unambiguous audio, metadata and channel map") }
        return (audio, metadata, beds, objects, order)
    }
    static func damf(_ text: String, beds: [Int: DolbyEAtmosBed], objects: Set<Int>, channels: Int, channelOrder: [Int]? = nil) throws -> DolbyEAtmosScene {
        try damf(beds: beds, objects: objects, channels: channels, channelOrder: channelOrder, timeline: nil) { body in
            for line in text.split(whereSeparator: \.isNewline) { try body(String(line)) }
        }
    }
    static func damf(url: URL, beds: [Int: DolbyEAtmosBed], objects: Set<Int>, channels: Int, channelOrder: [Int]? = nil) throws -> DolbyEAtmosScene {
        let timeline = try DolbyEAtmosTimeline()
        return try damf(beds: beds, objects: objects, channels: channels, channelOrder: channelOrder, timeline: timeline) { body in
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var pending = Data()
            while true {
                let more = try autoreleasepool {
                    try Task.checkCancellation()
                    guard let bytes = try file.read(upToCount: 65536), !bytes.isEmpty else { return false }
                    pending.append(bytes)
                    var start = pending.startIndex
                    while let newline = pending[start...].firstIndex(of: 10) {
                        guard newline - start <= 1024 * 1024,
                              let line = String(data: pending[start..<newline], encoding: .utf8) else { throw DolbyEError.malformed("invalid or excessive DAMF metadata line") }
                        try body(line); start = pending.index(after: newline)
                    }
                    pending = Data(pending[start...])
                    guard pending.count <= 1024 * 1024 else { throw DolbyEError.malformed("excessive DAMF metadata line") }
                    return true
                }
                if !more { break }
            }
            if !pending.isEmpty {
                guard let line = String(data: pending, encoding: .utf8) else { throw DolbyEError.malformed("Atmos metadata is not UTF-8") }
                try body(line)
            }
        }
    }
    private struct DAMFState {
        var value = DolbyEAtmosValue()
        var level = 1.0
        var active = true
        var positioned: Bool
        var events: [DolbyEAtmosEvent] = []
    }
    private static func damf(beds: [Int: DolbyEAtmosBed], objects: Set<Int>, channels: Int, channelOrder: [Int]?,
                             timeline: DolbyEAtmosTimeline?, lines: (_ body: (String) throws -> Void) throws -> Void) throws -> DolbyEAtmosScene {
        let mapping: [Int: Int]
        if let channelOrder {
            guard channelOrder.count == channels, Set(channelOrder).count == channels else { throw DolbyEError.malformed("DAMF descriptor order differs from CAF channel inventory") }
            mapping = Dictionary(uniqueKeysWithValues: channelOrder.enumerated().map { ($0.element, $0.offset) })
        } else { mapping = Dictionary(uniqueKeysWithValues: (0..<channels).map { ($0, $0) }) }
        let inventory = Set(beds.keys).union(objects)
        var states = Dictionary(uniqueKeysWithValues: inventory.map { ($0, DAMFState(positioned: beds[$0] != nil)) })
        var id: Int?, record: [String: String] = [:], inherited = "0"
        func flush() throws {
            guard let channel = id, var state = states[channel] else { return }
            var value = state.value, level = state.level, active = state.active, positioned = state.positioned
                guard let sample = UInt64(record["samplePos"] ?? "0"), let ramp = UInt64(record["rampLength"] ?? "0") else {
                    throw DolbyEError.malformed("invalid DAMF event time")
                }
                if let position = record["pos"] {
                    let fields = position.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                    guard fields.count == 3 else { throw DolbyEError.malformed("invalid DAMF object position") }
                    value.x = fields[0]; value.y = fields[1]; value.z = fields[2]; positioned = true
                }
                if let gain = record["gain"] {
                    guard let number = Double(gain), number.isFinite || number == -.infinity else { throw DolbyEError.malformed("invalid DAMF gain") }
                    level = pow(10, number / 20)
                }
                if let enabled = record["active"] {
                    guard ["true", "false", "1", "0"].contains(enabled.lowercased()) else { throw DolbyEError.malformed("invalid DAMF activation flag") }
                    active = enabled == "1" || enabled.lowercased() == "true"
                }
                if let size = record["size"] {
                    guard let number = Double(size), (0...1).contains(number) else { throw DolbyEError.malformed("invalid DAMF object size") }
                    value.spread = number
                }
                if let decorrelation = record["decorr"] {
                    guard let number = Double(decorrelation), (0...1).contains(number) else { throw DolbyEError.malformed("invalid DAMF decorrelation") }
                    value.decorrelation = number
                }
                if let snap = record["snap"] { value.snapTolerance = snap == "true" || snap == "1" ? 1 : nil }
                if let zones = record["zones"], zones != "all" { throw DolbyEError.unsupported("DAMF selected object zones: \(zones)") }
                guard positioned || !active else { throw DolbyEError.malformed("active DAMF object \(channel) has no position") }
                value.gain = active ? level : 0
                let event = DolbyEAtmosEvent(sample: sample, ramp: ramp, value: value)
                try event.validate(channel: channel)
                if let timeline { try timeline.append(event, key: "damf:\(channel)") }
                else if state.events.last?.sample == sample { state.events[state.events.count - 1] = event }
                else {
                    guard state.events.last == nil || state.events.last!.sample < sample else { throw DolbyEError.malformed("DAMF events are out of order") }
                    state.events.append(event)
                }
            state.value = value; state.level = level; state.active = active; state.positioned = positioned
            states[channel] = state
        }
        try lines { line in
            guard let (key, value) = scalar(line) else { return }
            if key == "ID" {
                try flush()
                guard let parsed = Int(value), (0..<256).contains(parsed) else { throw DolbyEError.malformed("invalid DAMF event ID") }
                id = parsed; record = ["samplePos": inherited]
            } else if key == "samplePos" {
                inherited = value
                if id != nil { record[key] = value }
            } else if id != nil {
                guard record[key] != nil || record.count < 256 else { throw DolbyEError.malformed("excessive DAMF event fields") }
                record[key] = value
            }
        }
        try flush()
        try timeline?.finish()
        var tracks: [DolbyEAtmosTrack] = []
        for channel in inventory.sorted() {
            let events = states[channel]!.events
            let key = timeline == nil ? nil : "damf:\(channel)"
            guard beds[channel] != nil || !events.isEmpty || (timeline?.count(key: key!) ?? 0) > 0 else { throw DolbyEError.malformed("DAMF object \(channel) has no timeline") }
            guard let physical = mapping[channel] else { throw DolbyEError.malformed("DAMF element \(channel) has no CAF channel assignment") }
            tracks.append(DolbyEAtmosTrack(channel: physical, bed: beds[channel], start: 0, end: .max, gain: 1, events: events, eventKey: key))
        }
        let scene = DolbyEAtmosScene(channels: channels, tracks: tracks, ignoredChannels: [], timeline: timeline)
        try scene.validate(); return scene
    }

    static func adm(_ data: Data, chna: Data?, channels: Int) throws -> DolbyEAtmosScene {
        try adm(parser: XMLParser(data: data), chna: chna, channels: channels)
    }
    static func adm(stream: InputStream, chna: Data?, channels: Int, timeline: DolbyEAtmosTimeline? = nil) throws -> DolbyEAtmosScene {
        guard let timeline else { return try adm(parser: XMLParser(stream: stream), chna: chna, channels: channels) }
        let document = DolbyEADMDocument(timeline: timeline)
        try DolbyEADMXML.read(stream, document: document)
        return try adm(document: document, chna: chna, channels: channels, timeline: timeline)
    }
    private static func adm(parser: XMLParser, chna: Data?, channels: Int, timeline: DolbyEAtmosTimeline? = nil) throws -> DolbyEAtmosScene {
        let document = DolbyEADMDocument(timeline: timeline)
        parser.shouldResolveExternalEntities = false; parser.delegate = document
        let parsed = parser.parse()
        if let failure = document.failure { throw failure }
        guard parsed, !document.invalid else { throw DolbyEError.malformed("ADM XML: \(parser.parserError?.localizedDescription ?? "invalid or excessive XML structure")") }
        return try adm(document: document, chna: chna, channels: channels, timeline: timeline)
    }
    private static func adm(document: DolbyEADMDocument, chna: Data?, channels: Int, timeline: DolbyEAtmosTimeline?) throws -> DolbyEAtmosScene {
        let nodes = document.nodes
        var indexed: [String: DolbyEADMNode] = [:]
        for node in nodes {
            for (key, value) in node.attributes where key.hasSuffix("ID") || key == "UID" {
                if indexed[value] != nil { throw DolbyEError.malformed("duplicate ADM identifier \(value)") }
                indexed[value] = node
            }
        }
        var assignments: [(Int, String, String)] = []
        if let chna {
            guard chna.count >= 4, try chna.integer(at: 0, bytes: 2) == UInt64(channels) else { throw DolbyEError.malformed("ADM chna channel count") }
            let count = Int(try chna.integer(at: 2, bytes: 2))
            guard count <= (chna.count - 4) / 40 else { throw DolbyEError.malformed("truncated ADM chna") }
            func ascii(_ range: Range<Int>) -> String { String(decoding: chna[range].prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces) }
            for index in 0..<count {
                let offset = 4 + index * 40
                let track = Int(try chna.integer(at: offset, bytes: 2)) - 1
                if track < 0 { continue } // Standard unused chna entry.
                guard track < channels else { throw DolbyEError.malformed("ADM chna track exceeds PCM channel count") }
                assignments.append((track, ascii((offset + 2)..<(offset + 14)), ascii((offset + 14)..<(offset + 28))))
            }
        } else {
            for node in nodes where node.name == "audioTrackUID" {
                guard let index = Int(node.attributes["trackIndex"] ?? ""), let uid = node.attributes["UID"], (1...channels).contains(index) else {
                    throw DolbyEError.malformed("ADM without chna needs explicit audioTrackUID trackIndex assignments")
                }
                assignments.append((index - 1, uid, ""))
            }
        }
        guard !assignments.isEmpty else { throw DolbyEError.malformed("ADM has no PCM channel assignments") }
        func resolve(_ id: String, path: Set<String> = []) throws -> DolbyEADMNode? {
            guard !path.contains(id), path.count < 16 else { throw DolbyEError.malformed("cyclic ADM format references") }
            guard let node = indexed[id] else {
                if id.hasPrefix("AT_"), id.count > 6 { return indexed["AC_" + id.dropFirst(3).dropLast(3)] }
                return nil
            }
            if node.name == "audioChannelFormat" { return node }
            for child in node.children where ["audioChannelFormatIDRef", "audioTrackFormatIDRef", "audioStreamFormatIDRef"].contains(child.name) {
                if let format = try resolve(child.text, path: path.union([id])) { return format }
            }
            return nil
        }
        struct Usage { let uid: String; let start: UInt64; let end: UInt64; let gain: Double }
        var usages: [Usage] = []
        func visit(_ node: DolbyEADMNode, start: UInt64 = 0, end: UInt64 = .max, gain: Double = 1, path: Set<String> = []) throws {
            let id = node.attributes["audioObjectID"] ?? node.attributes["audioContentID"] ?? node.attributes["audioProgrammeID"] ?? ""
            guard !path.contains(id), path.count < 32 else { throw DolbyEError.malformed("cyclic ADM programme graph") }
            let localStart = try time(node.attributes["start"])
            guard start <= UInt64.max - localStart else { throw DolbyEError.malformed("ADM object start overflow") }
            let origin = start + localStart
            let duration = try node.attributes["duration"].map { try time($0) }
            guard duration == nil || origin <= UInt64.max - duration! else { throw DolbyEError.malformed("ADM object duration overflow") }
            let limit = min(end, duration.map { origin + $0 } ?? end)
            var level = gain
            if let node = node.children.first(where: { $0.name == "gain" }) { level *= try gainValue(node) }
            if node.children.contains(where: { $0.name == "mute" && $0.text == "1" }) { level = 0 }
            for child in node.children {
                if child.name == "audioTrackUIDRef", child.text != "ATU_00000000" { usages.append(Usage(uid: child.text, start: origin, end: limit, gain: level)) }
                else if ["audioContentIDRef", "audioObjectIDRef"].contains(child.name) {
                    guard let referenced = indexed[child.text] else { throw DolbyEError.malformed("missing ADM reference \(child.text)") }
                    try visit(referenced, start: origin, end: limit, gain: level, path: path.union([id]))
                }
            }
        }
        if let programme = nodes.first(where: { $0.name == "audioProgramme" }) { try visit(programme) }
        if usages.isEmpty { usages = assignments.map { Usage(uid: $0.1, start: 0, end: .max, gain: 1) } }
        let selected = Set(usages.map(\.uid))
        var tracks: [DolbyEAtmosTrack] = [], ignored = Set<Int>(), seen = Set<String>()
        for (channel, uid, reference) in assignments {
            guard seen.insert("\(channel)|\(uid)").inserted else { continue }
            if !selected.contains(uid) { ignored.insert(channel); continue }
            guard let format = try resolve(uid) ?? resolve(reference) else { throw DolbyEError.malformed("unresolved ADM channel format for \(uid)") }
            let isObject = format.attributes["typeLabel"] == "0003" || format.attributes["typeDefinition"]?.lowercased() == "objects"
            let speaker = format.speakerLabel
            let bed = isObject ? nil : DolbyEAtmosBed(label: speaker ?? format.attributes["audioChannelFormatName"] ?? "")
            guard isObject || bed != nil else { throw DolbyEError.unsupported("ADM direct speaker \(speaker ?? format.attributes["audioChannelFormatName"] ?? "unknown")") }
            let events = format.blocks
            for usage in usages where usage.uid == uid {
                tracks.append(DolbyEAtmosTrack(channel: channel, bed: bed, start: usage.start, end: usage.end, gain: usage.gain, events: events, eventKey: format.eventKey))
            }
        }
        try timeline?.finish()
        let scene = DolbyEAtmosScene(channels: channels, tracks: tracks, ignoredChannels: ignored, timeline: timeline)
        try scene.validate(); return scene
    }

    fileprivate static func admBlock(_ block: DolbyEADMNode, isObject: Bool, initial: Bool) throws -> DolbyEAtmosEvent {
        var value = DolbyEAtmosValue()
        let positions = block.children.filter { $0.name == "position" && $0.attributes["bound"] == nil }
        var coordinates: [String: Double] = [:]
        for coordinate in positions {
            guard let axis = coordinate.attributes["coordinate"], let number = Double(coordinate.text), number.isFinite else { throw DolbyEError.malformed("invalid ADM position") }
            coordinates[axis.lowercased()] = number
        }
        let cartesian = block.children.first(where: { $0.name == "cartesian" })?.text == "1" || coordinates["x"] != nil
        if isObject {
            guard !positions.isEmpty else { throw DolbyEError.malformed("ADM object block has no position") }
            if cartesian { value.x = coordinates["x"] ?? 0; value.y = coordinates["y"] ?? 0; value.z = coordinates["z"] ?? 0 }
            else {
                let azimuth = (coordinates["azimuth"] ?? 0) * .pi / 180, elevation = (coordinates["elevation"] ?? 0) * .pi / 180
                let distance = coordinates["distance"] ?? 1
                value.x = -sin(azimuth) * cos(elevation) * distance; value.y = cos(azimuth) * cos(elevation) * distance; value.z = sin(elevation) * distance
            }
        }
        if let gain = block.children.first(where: { $0.name == "gain" }) { value.gain = try gainValue(gain) }
        let extents = try ["width", "height", "depth"].map { key -> Double in
            guard let node = block.children.first(where: { $0.name == key }) else { return 0 }
            guard let number = Double(node.text), number.isFinite, number >= 0 else { throw DolbyEError.malformed("invalid ADM \(key)") }
            return number
        }
        value.spread = min(1, max(extents[0] / (cartesian ? 1 : 360), extents[1] / (cartesian ? 1 : 180), extents[2]))
        if let diffuse = block.children.first(where: { $0.name == "diffuse" }) {
            guard let number = Double(diffuse.text), (0...1).contains(number) else { throw DolbyEError.malformed("invalid ADM diffuse amount") }
            value.decorrelation = number
        }
        if let lock = block.children.first(where: { $0.name == "channelLock" }), lock.text == "1" {
            value.snapTolerance = lock.attributes["maxDistance"].flatMap(Double.init).map { min(1, max(0, $0 / 2)) } ?? 1
        }
        if let exclusion = block.children.first(where: { $0.name == "zoneExclusion" }) {
            let anchors: [[Double]] = [[-1, 1, 0], [0, 1, 0], [1, 1, 0], [-1, 0, 0], [1, 0, 0], [-1, -1, 0], [1, -1, 0], [0, 1, 1], [0, -1, 1]]
            var zones = [Double](repeating: 1, count: 9)
            for zone in exclusion.children where zone.name == "zone" {
                guard ["minX", "maxX", "minY", "maxY", "minZ", "maxZ"].contains(where: { zone.attributes[$0] != nil }) else {
                    throw DolbyEError.unsupported("ADM zone exclusion requires Cartesian bounds")
                }
                for (index, point) in anchors.enumerated() {
                    var inside = true
                    for (axis, name) in ["X", "Y", "Z"].enumerated() {
                        let low = zone.attributes["min" + name].flatMap(Double.init) ?? -1
                        let high = zone.attributes["max" + name].flatMap(Double.init) ?? 1
                        guard low.isFinite, high.isFinite, low <= high else { throw DolbyEError.malformed("invalid ADM zone bounds") }
                        inside = inside && point[axis] >= low && point[axis] <= high
                    }
                    if inside { zones[index] = 0 }
                }
            }
            value.zones = zones
        }
        if let divergence = block.children.first(where: { $0.name == "objectDivergence" }), Double(divergence.text) != 0 {
            throw DolbyEError.unsupported("ADM object divergence")
        }
        let start = try time(block.attributes["rtime"])
        let jump = block.children.first(where: { $0.name == "jumpPosition" })
        let ramp = try jump?.text == "1" ? time(jump?.attributes["interpolationLength"]) : time(block.attributes["duration"])
        return DolbyEAtmosEvent(sample: start, ramp: initial ? 0 : ramp, value: value)
    }

    private static func time(_ text: String?) throws -> UInt64 {
        guard let text else { return 0 }
        let fields = text.split(separator: ":")
        var seconds: Double
        if fields.count == 3, let hours = Double(fields[0]), let minutes = Double(fields[1]), let tail = Double(fields[2]) { seconds = hours * 3600 + minutes * 60 + tail }
        else if let number = Double(text) { seconds = number }
        else { throw DolbyEError.malformed("invalid ADM time \(text)") }
        seconds *= 48000
        guard seconds.isFinite, seconds >= 0, seconds < Double(UInt64.max) else { throw DolbyEError.malformed("ADM time exceeds sample clock") }
        return UInt64(seconds.rounded(.toNearestOrEven))
    }
    private static func gainValue(_ node: DolbyEADMNode) throws -> Double {
        guard let number = Double(node.text), number.isFinite || number == -.infinity else { throw DolbyEError.malformed("invalid ADM gain") }
        let value = node.attributes["gainUnit"] == "dB" ? pow(10, number / 20) : number
        guard value.isFinite, value >= 0 else { throw DolbyEError.malformed("invalid ADM linear gain") }
        return value
    }
}

/// A bounded SAX reader for ADM. A whole-document XMLParser can intern unique
/// block IDs and timestamps for the lifetime of a multi-gigabyte document.
/// Here only the current token, element stack and semantic graph survive a read.
private enum DolbyEADMXML {
    private static let bound = 1024 * 1024
    private static let comment = Array("<!--".utf8)
    private static let commentEnd = Array("-->".utf8)
    private static let cdata = Array("<![CDATA[".utf8)
    private static let cdataEnd = Array("]]>".utf8)
    static func read(_ stream: InputStream, document: DolbyEADMDocument) throws {
        let parser = XMLParser(data: Data())
        var pending: [UInt8] = [], names: [String] = []
        var roots = 0, first = true
        var encoding = String.Encoding.utf8, unit = 1
        var encoded: [UInt8] = []
        var input = [UInt8](repeating: 0, count: 65536)
        stream.open(); defer { stream.close() }
        func check() throws {
            if let failure = document.failure { throw failure }
            guard !document.invalid else { throw DolbyEError.malformed("ADM XML: invalid or excessive XML structure") }
        }
        while true {
            try Task.checkCancellation()
            let count = stream.read(&input, maxLength: input.count)
            guard count >= 0 else { throw stream.streamError ?? DolbyEError.malformed("ADM XML stream read failed") }
            if count == 0 { break }
            try autoreleasepool {
                encoded.append(contentsOf: input.prefix(count))
                if first {
                    if encoded.count < 4 { return }
                    first = false
                    if encoded.starts(with: [0xff, 0xfe, 0, 0]) { encoding = .utf32LittleEndian; unit = 4; encoded.removeFirst(4) }
                    else if encoded.starts(with: [0, 0, 0xfe, 0xff]) { encoding = .utf32BigEndian; unit = 4; encoded.removeFirst(4) }
                    else if encoded.starts(with: [0xff, 0xfe]) { encoding = .utf16LittleEndian; unit = 2; encoded.removeFirst(2) }
                    else if encoded.starts(with: [0xfe, 0xff]) { encoding = .utf16BigEndian; unit = 2; encoded.removeFirst(2) }
                    else if encoded.starts(with: [0, 0, 0, 60]) { encoding = .utf32BigEndian; unit = 4 }
                    else if encoded.starts(with: [60, 0, 0, 0]) { encoding = .utf32LittleEndian; unit = 4 }
                    else if encoded.starts(with: [0, 60, 0, 63]) { encoding = .utf16BigEndian; unit = 2 }
                    else if encoded.starts(with: [60, 0, 63, 0]) { encoding = .utf16LittleEndian; unit = 2 }
                    else if encoded.starts(with: [0xef, 0xbb, 0xbf]) { encoded.removeFirst(3) }
                }
                if unit == 1 { pending.append(contentsOf: encoded); encoded.removeAll(keepingCapacity: true) }
                else {
                    var length = encoded.count - encoded.count % unit
                    if unit == 2, length >= 2 {
                        let low = encoding == .utf16LittleEndian ? length - 2 : length - 1
                        let high = encoding == .utf16LittleEndian ? length - 1 : length - 2
                        let word = UInt16(encoded[low]) | UInt16(encoded[high]) << 8
                        if (0xd800...0xdbff).contains(word) { length -= 2 }
                    }
                    guard let text = String(data: Data(encoded.prefix(length)), encoding: encoding) else { throw DolbyEError.malformed("ADM XML invalid Unicode encoding") }
                    pending.append(contentsOf: text.utf8); encoded.removeFirst(length)
                }
                var cursor = 0
                while cursor < pending.count {
                    let start = cursor
                    if pending[cursor] != 60 {
                        guard let end = pending[cursor...].firstIndex(of: 60) else { break }
                        let text = try decode(pending[start..<end])
                        guard !names.isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DolbyEError.malformed("ADM XML text outside root") }
                        document.parser(parser, foundCharacters: text); cursor = end
                    } else if pending[cursor...].starts(with: comment) {
                        guard let end = terminator(commentEnd, in: pending, at: cursor + 4) else { break }
                        guard let text = String(bytes: pending[(cursor + 4)..<end], encoding: .utf8), !text.contains("--") else { throw DolbyEError.malformed("ADM XML invalid comment") }
                        cursor = end + 3
                    } else if pending[cursor...].starts(with: cdata) {
                        guard let end = terminator(cdataEnd, in: pending, at: cursor + 9) else { break }
                        guard !names.isEmpty, let text = String(bytes: pending[(cursor + 9)..<end], encoding: .utf8) else { throw DolbyEError.malformed("ADM XML invalid CDATA") }
                        document.parser(parser, foundCharacters: text); cursor = end + 3
                    } else if pending[cursor...].starts(with: [60, 63]) {
                        guard let end = terminator([63, 62], in: pending, at: cursor + 2) else { break }
                        cursor = end + 2
                    } else {
                        var end = cursor + 1, quote: UInt8 = 0
                        while end < pending.count {
                            let byte = pending[end]
                            if quote != 0 { if byte == quote { quote = 0 } }
                            else if byte == 34 || byte == 39 { quote = byte }
                            else if byte == 62 { break }
                            end += 1
                        }
                        guard end < pending.count else { break }
                        guard end - start <= bound else { throw DolbyEError.malformed("ADM XML excessive token") }
                        let tag = try tag(pending[(cursor + 1)..<end])
                        if tag.closing {
                            guard names.last == tag.name else { throw DolbyEError.malformed("ADM XML mismatched closing element \(tag.name)") }
                            names.removeLast()
                            document.parser(parser, didEndElement: tag.name, namespaceURI: nil, qualifiedName: nil)
                        } else {
                            if names.isEmpty { roots += 1 }
                            guard roots == 1, names.count < 64 else { throw DolbyEError.malformed("ADM XML invalid root or depth") }
                            document.parser(parser, didStartElement: tag.name, namespaceURI: nil, qualifiedName: nil, attributes: tag.attributes)
                            if tag.empty { document.parser(parser, didEndElement: tag.name, namespaceURI: nil, qualifiedName: nil) }
                            else { names.append(tag.name) }
                        }
                        cursor = end + 1
                    }
                    guard cursor - start <= bound else { throw DolbyEError.malformed("ADM XML excessive token") }
                    try check()
                }
                if cursor > 0 { pending.removeFirst(cursor) }
                guard pending.count <= bound else { throw DolbyEError.malformed("ADM XML excessive token") }
            }
        }
        guard roots == 1, names.isEmpty, encoded.isEmpty,
              let tail = String(bytes: pending, encoding: .utf8), tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DolbyEError.malformed("ADM XML truncated document")
        }
        try check()
    }
    private static func terminator(_ marker: [UInt8], in bytes: [UInt8], at start: Int) -> Int? {
        guard bytes.count >= marker.count, start <= bytes.count - marker.count else { return nil }
        for index in start...(bytes.count - marker.count) where bytes[index] == marker[0] {
            if bytes[index..<(index + marker.count)].elementsEqual(marker) { return index }
        }
        return nil
    }
    private static func tag(_ bytes: ArraySlice<UInt8>) throws -> (name: String, attributes: [String: String], closing: Bool, empty: Bool) {
        func space(_ byte: UInt8) -> Bool { byte == 32 || byte == 10 || byte == 13 || byte == 9 }
        func firstNameByte(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 || byte == 58 }
        var cursor = bytes.startIndex
        let closing = bytes.first == 47
        if closing { cursor += 1 }
        func name() throws -> String {
            let start = cursor
            while cursor < bytes.endIndex, !space(bytes[cursor]), bytes[cursor] != 47, bytes[cursor] != 61 { cursor += 1 }
            let token = bytes[start..<cursor]
            if let first = token.first, firstNameByte(first), token.allSatisfy({ firstNameByte($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }) {
                return String(decoding: token, as: UTF8.self)
            }
            guard start < cursor, let name = String(bytes: token, encoding: .utf8),
                  let first = name.unicodeScalars.first, CharacterSet.letters.contains(first) || first == "_" || first == ":",
                  name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "_:.-".unicodeScalars.contains($0) }) else {
                throw DolbyEError.malformed("ADM XML invalid element or attribute name")
            }
            return name
        }
        let element = try name()
        var attributes: [String: String] = [:]
        var empty = false
        while cursor < bytes.endIndex {
            let separated = space(bytes[cursor])
            while cursor < bytes.endIndex, space(bytes[cursor]) { cursor += 1 }
            if cursor == bytes.endIndex { break }
            if bytes[cursor] == 47, !closing, cursor == bytes.endIndex - 1 { empty = true; cursor += 1; break }
            guard separated, !closing, attributes.count < 256 else { throw DolbyEError.malformed("ADM XML malformed attributes") }
            let key = try name()
            while cursor < bytes.endIndex, space(bytes[cursor]) { cursor += 1 }
            guard cursor < bytes.endIndex, bytes[cursor] == 61 else { throw DolbyEError.malformed("ADM XML missing attribute equals") }
            cursor += 1
            while cursor < bytes.endIndex, space(bytes[cursor]) { cursor += 1 }
            guard cursor < bytes.endIndex, bytes[cursor] == 34 || bytes[cursor] == 39 else { throw DolbyEError.malformed("ADM XML unquoted attribute") }
            let quote = bytes[cursor]; cursor += 1
            let start = cursor
            while cursor < bytes.endIndex, bytes[cursor] != quote { cursor += 1 }
            guard cursor < bytes.endIndex, !bytes[start..<cursor].contains(60), attributes[key] == nil else { throw DolbyEError.malformed("ADM XML invalid or duplicate attribute") }
            attributes[key] = try decode(bytes[start..<cursor], attribute: true); cursor += 1
        }
        return (element, attributes, closing, empty)
    }
    private static func decode(_ bytes: ArraySlice<UInt8>, attribute: Bool = false) throws -> String {
        // Numeric ADM fields and indentation are normally ASCII without
        // entities. Validate those bytes directly and avoid NSString bridging.
        if bytes.allSatisfy({ ($0 >= 32 && $0 < 127 && $0 != 38 && $0 != 93) || $0 == 10 || $0 == 9 }) {
            let text = String(decoding: bytes, as: UTF8.self)
            if attribute, bytes.contains(10) || bytes.contains(9) {
                return String(decoding: bytes.map { $0 == 10 || $0 == 9 ? 32 : $0 }, as: UTF8.self)
            }
            return text
        }
        guard var text = String(bytes: bytes, encoding: .utf8), !text.contains("]]>") else { throw DolbyEError.malformed("ADM XML invalid UTF-8 or text") }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if attribute { text = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ") }
        var output = "", cursor = text.startIndex
        while cursor < text.endIndex {
            if text[cursor] != "&" { output.append(text[cursor]); cursor = text.index(after: cursor); continue }
            guard let end = text[cursor...].firstIndex(of: ";"), text.distance(from: cursor, to: end) <= 32 else { throw DolbyEError.malformed("ADM XML invalid entity") }
            let entity = String(text[text.index(after: cursor)..<end])
            if let value = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'"][entity] { output += value }
            else {
                let hex = entity.hasPrefix("#x"), decimal = entity.hasPrefix("#")
                guard decimal, let number = UInt32(entity.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10), let scalar = UnicodeScalar(number) else { throw DolbyEError.malformed("ADM XML undeclared entity") }
                output.unicodeScalars.append(scalar)
            }
            cursor = text.index(after: end)
        }
        guard output.unicodeScalars.allSatisfy({ $0.value == 9 || $0.value == 10 || $0.value == 13 || (0x20...0xd7ff).contains($0.value) || (0xe000...0xfffd).contains($0.value) || (0x10000...0x10ffff).contains($0.value) }) else { throw DolbyEError.malformed("ADM XML invalid character") }
        return output
    }
}

fileprivate final class DolbyEADMNode {
    let name: String
    let attributes: [String: String]
    var text = ""
    var children: [DolbyEADMNode] = []
    var blocks: [DolbyEAtmosEvent] = []
    var speakerLabel: String?
    var eventKey: String?
    init(_ name: String, attributes: [String: String]) { self.name = name; self.attributes = attributes }
}

private final class DolbyEADMDocument: NSObject, XMLParserDelegate {
    var nodes: [DolbyEADMNode] = []
    var stack: [DolbyEADMNode] = []
    var invalid = false
    var failure: (any Error)?
    private var retainedBlocks = 0
    private let timeline: DolbyEAtmosTimeline?
    init(timeline: DolbyEAtmosTimeline?) { self.timeline = timeline }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        autoreleasepool { start(parser, name: name, attributes: attributes) }
    }
    private func start(_ parser: XMLParser, name: String, attributes: [String: String]) {
        guard stack.count < 64, nodes.count < 200000 else { invalid = true; parser.abortParsing(); return }
        let local = name.utf8.contains(58) ? (name.split(separator: ":").last.map(String.init) ?? name) : name
        let node = DolbyEADMNode(local, attributes: attributes)
        if node.name == "audioChannelFormat", timeline != nil { node.eventKey = "adm:\(nodes.count)" }
        stack.last?.children.append(node); stack.append(node)
        if ["audioProgramme", "audioContent", "audioObject", "audioChannelFormat", "audioTrackUID", "audioTrackFormat", "audioStreamFormat", "audioPackFormat"].contains(node.name) { nodes.append(node) }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        autoreleasepool { characters(parser, string: string) }
    }
    private func characters(_ parser: XMLParser, string: String) {
        // Container indentation is not semantic text and can span gigabytes.
        guard let node = stack.last, !node.text.isEmpty || !string.utf8.allSatisfy({ $0 == 32 || $0 == 10 || $0 == 9 || $0 == 13 }) else { return }
        guard node.text.utf8.count + string.utf8.count <= 1024 * 1024 else { invalid = true; parser.abortParsing(); return }
        node.text += string
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        autoreleasepool { end(parser) }
    }
    private func end(_ parser: XMLParser) {
        guard let node = stack.last else { return }
        if node.text.first?.isWhitespace == true || node.text.last?.isWhitespace == true {
            node.text = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if node.name == "audioBlockFormat", stack.count >= 2 {
            let format = stack[stack.count - 2]
            do {
                if let speaker = node.children.first(where: { $0.name == "speakerLabel" })?.text { format.speakerLabel = speaker }
                let object = format.attributes["typeLabel"] == "0003" || format.attributes["typeDefinition"]?.lowercased() == "objects"
                let initial = format.eventKey.map { timeline?.count(key: $0) == 0 } ?? format.blocks.isEmpty
                let event = try DolbyEAtmosMetadata.admBlock(node, isObject: object, initial: initial)
                if let timeline, let key = format.eventKey { try timeline.append(event, key: key, compact: true) }
                else if let last = format.blocks.last, last.sample == event.sample { format.blocks[format.blocks.count - 1] = event }
                else if let last = format.blocks.last, last.value == event.value,
                        event.sample > last.sample, last.ramp <= event.sample - last.sample { }
                else {
                    guard retainedBlocks < 262144, format.blocks.last == nil || format.blocks.last!.sample < event.sample else { throw DolbyEError.malformed("excessive or out-of-order ADM events") }
                    format.blocks.append(event); retainedBlocks += 1
                }
            } catch { failure = error; parser.abortParsing() }
            if format.children.last === node { format.children.removeLast() }
        }
        stack.removeLast()
    }
    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { invalid = true; parser.abortParsing() }
    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { invalid = true; parser.abortParsing() }
}
