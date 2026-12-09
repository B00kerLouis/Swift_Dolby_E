// Copyright © 2026 B00kerLouis.
// SPDX-License-Identifier: LGPL-3.0-or-later
import Foundation

public struct DolbyEEncodedSpectrum: Sendable {
    public let exponents: [Int]
    public let normalized: [Double]
    public let groups: [Int]
}

/// Audio payload coding. Uses real spectral coefficients and a
/// decoder-reproducible masking allocation and content-selected adaptive mantissas.
public enum DolbyEAudioSegment {
    public static func normalize(_ coefficients: [Double], lfe: Bool, rate: DolbyEFrameRate = .fps25) throws -> DolbyEEncodedSpectrum {
        guard coefficients.count == 1024, coefficients.allSatisfy(\.isFinite) else {
            throw DolbyEError.invalidArgument("spectral buffer requires 1024 finite coefficients")
        }
        let kind = lfe ? 21 : 50
        let bandwidth = lfe || rate.referenceCode <= 3 ? 0 : 1
        let bands = Array(DolbyECodecBands.sizes(kind: kind).prefix(kind - bandwidth))
        return normalize(coefficients, bands: bands, groupCounts: DolbyECodecBands.groups(kind: kind, bandwidth: bandwidth))
    }

    private static func normalize(_ coefficients: [Double], bands: [Int], groupCounts: [Int]) -> DolbyEEncodedSpectrum {
        var exponents: [Int] = []
        var cursor = 0
        for size in bands {
            var magnitude = coefficients[cursor..<(cursor + size)].map(abs).max() ?? 0
            var exponent = 48
            if magnitude != 0 {
                var halvings = 0
                while magnitude < 0.5 && halvings < 24 { magnitude *= 2; halvings += 1 }
                exponent = halvings * 2
                if exponent < 48 && magnitude < 0.70710678116 { exponent += 1 }
            }
            exponents.append(exponent)
            cursor += size
        }
        var groups: [Int] = []
        cursor = 0
        for count in groupCounts {
            let minimum = exponents[cursor..<(cursor + count)].min() ?? 0
            let shift = min(3, minimum / 6)
            groups.append(shift)
            for band in cursor..<(cursor + count) { exponents[band] = min(exponents[band], shift * 6 + 31) }
            cursor += count
        }
        var normalized = coefficients
        cursor = 0
        for (band, size) in bands.enumerated() {
            let exponent = exponents[band]
            let multiplier = (exponent & 1 == 0 ? 1.0 : 1.41421356232) * pow(2, Double(exponent / 2))
            for index in cursor..<(cursor + size) { normalized[index] *= multiplier }
            cursor += size
        }
        return DolbyEEncodedSpectrum(exponents: exponents, normalized: normalized, groups: groups)
    }

    private static func writeExponents(_ spectrum: DolbyEEncodedSpectrum, groupCounts: [Int],
                                       writer: inout DolbyEBitWriter) throws {
        for group in spectrum.groups { try writer.append(UInt32(group), bits: 2) }
        var band = 0
        for (group, count) in zip(spectrum.groups, groupCounts) {
            for _ in 0..<count {
                try writer.append(UInt32(spectrum.exponents[band] - group * 6), bits: 5)
                band += 1
            }
        }
    }

    public static func encode(coefficients: [Double], lfe: Bool, rate: DolbyEFrameRate,
                              capacityWords: Int) throws -> [UInt32] {
        var prepared = try Prepared(coefficients: coefficients, block: lfe ? .lfeLongStart : .longStart, rate: rate)
        try prepared.fit(capacityWords: capacityWords)
        return try prepared.words(capacityWords: capacityWords)
    }

    struct Prepared: Sendable {
        let spectra: [DolbyEEncodedSpectrum]
        let groupCounts: [[Int]]
        let kinds: [Int]
        let family: UInt32?
        let bandwidth: Int
        let rate: DolbyEFrameRate
        let prefixBits: Int
        var planners: [DolbyEAdaptiveMantissa.Planner]
        var selection: DolbyEAdaptiveMantissa.Selection?
        private var fittedCapacity: Int?
        init(coefficients: [Double], block: DolbyEAnalysisBlock, rate: DolbyEFrameRate) throws {
            guard coefficients.count == 1024, coefficients.allSatisfy(\.isFinite) else {
                throw DolbyEError.invalidArgument("spectral buffer requires 1024 finite coefficients")
            }
            let family: UInt32? = switch block {
            case .lfeLongStart, .lfeLongContinue: nil
            case .longStart, .longContinue: 0
            case .shortStart, .shortContinue: 1
            case .shortToLongStart, .longToShort: 2
            }
            let bandwidth = family == nil || rate.referenceCode <= 3 ? 0 : 1
            let kinds = DolbyECodecBands.kinds(blockType: block.rawValue)
            var spectra: [DolbyEEncodedSpectrum] = [], groups: [[Int]] = []
            var planners: [DolbyEAdaptiveMantissa.Planner] = []
            var bits = family == nil ? 0 : 5
            var offset = 0
            for kind in kinds {
                let length = kind == 38 ? 128 : (kind == 44 ? 256 : 1024)
                let values = Array(coefficients[offset..<(offset + length)])
                let bands = Array(DolbyECodecBands.sizes(kind: kind).prefix(kind - bandwidth))
                let counts = DolbyECodecBands.groups(kind: kind, bandwidth: bandwidth)
                let spectrum = normalize(values, bands: bands, groupCounts: counts)
                let matchingSize = spectra.last?.exponents.count == spectrum.exponents.count
                if matchingSize { bits += 1 }
                if !matchingSize || spectra.last?.exponents != spectrum.exponents {
                    bits += 2 * counts.count + 5 * bands.count
                }
                spectra.append(spectrum); groups.append(counts)
                planners.append(.init(coefficients: values, spectrum: spectrum, sizes: bands))
                offset += length
            }
            self.family = family; self.bandwidth = bandwidth; self.rate = rate
            self.kinds = kinds; self.spectra = spectra; self.groupCounts = groups
            self.prefixBits = bits; self.planners = planners
        }
        mutating func fit(capacityWords: Int) throws {
            if fittedCapacity == capacityWords,selection != nil { return }
            let budget = capacityWords * 20 - prefixBits
            if kinds.count == 1 {
                selection = try planners[0].choose(rate: rate, kind: kinds[0], budget: budget, preserving: selection)
            } else {
                selection = try DolbyEAdaptiveMantissa.chooseTransient(&planners, kinds: kinds, rate: rate,
                    budget: budget, preserving: selection)
            }
            fittedCapacity = capacityWords
        }
        var usedWords: Int { (prefixBits + (selection?.bits ?? 0) + 19) / 20 }
        func words(capacityWords: Int) throws -> [UInt32] {
            guard let selection else { throw DolbyEError.malformed("unallocated audio spectrum") }
            var writer = try DolbyEBitWriter(capacityWords: capacityWords)
            if let family { try writer.append(family, bits: 2); try writer.append(UInt32(bandwidth), bits: 3) }
            for (index, spectrum) in spectra.enumerated() {
                if index > 0, spectrum.exponents.count == spectra[index - 1].exponents.count {
                    let reuse = spectrum.exponents == spectra[index - 1].exponents
                    try writer.append(reuse ? 0 : 1, bits: 1)
                    if reuse { continue }
                }
                try writeExponents(spectrum, groupCounts: groupCounts[index], writer: &writer)
            }
            try writer.append(UInt32(selection.spectrum), bits: 2)
            try writer.append(UInt32(selection.offset), bits: 3)
            try writer.append(UInt32(selection.model), bits: 1)
            // All transient subblocks share these masking parameters.
            for _ in spectra.dropFirst() { try writer.append(0, bits: 1) }
            try writer.append(0, bits: 1)
            try writer.append(UInt32(selection.threshold), bits: 8)
            if let start = selection.refinementStart {
                try writer.append(1, bits: 1); try writer.append(UInt32(start), bits: 6)
                for band in selection.bands.dropFirst(start) { try writer.append(UInt32(band.precision), bits: 2) }
            } else {
                for _ in spectra { try writer.append(0, bits: 1) }
            }
            for band in selection.bands where band.width > 0 {
                for token in band.tokens { try writer.append(token.primary, bits: band.width) }
                for token in band.tokens { if let escape = token.escape { try writer.append(escape, bits: band.escapeWidth) } }
            }
            return writer.finalizedWords()
        }
    }
}
