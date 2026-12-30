import Foundation

/// Fixed-size verbatim FLAC frames keep byte ranges deterministic while EQ
/// settings change. No whole-track cache or predictor search is needed.
struct DLNAFLAC {
    static let blockSize = 4096
    let rate: Int
    let channels: Int
    let totalSamples: Int64

    private var seekStep: Int64 { max(1, (frameCount + 2047) / 2048) }
    private var seekCount: Int64 { (frameCount + seekStep - 1) / seekStep }
    var headerLength: Int64 { totalSamples == 0 ? 42 : 46 + seekCount * 18 }

    var frameCount: Int64 { (totalSamples + Int64(Self.blockSize) - 1) / Int64(Self.blockSize) }

    func streamHeader(live: Bool = false) -> Data {
        var data = Data([0x66, 0x4c, 0x61, 0x43, live ? 0x80 : 0, 0, 0, 34])
        data.append(contentsOf: [0x10, 0, 0x10, 0])
        let first = live ? Int64(7 + 1 + channels + Self.blockSize * channels * 2) : frameLength(index: 0)
        let last = live ? first + 5 : frameLength(index: frameCount - 1)
        let lastFull = live ? last : frameLength(index: max(0, frameCount - 2))
        for value in [min(first, last), max(first, last, lastFull)] {
            data.append(UInt8(truncatingIfNeeded: value >> 16))
            data.append(UInt8(truncatingIfNeeded: value >> 8))
            data.append(UInt8(truncatingIfNeeded: value))
        }
        let packed = UInt64(rate) << 44 | UInt64(channels - 1) << 41
            | UInt64(15) << 36 | UInt64(live ? 0 : totalSamples)
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: packed >> shift))
        }
        data.append(Data(repeating: 0, count: 16)) // Unknown MD5 is permitted for a live encoder.
        if !live {
            let bytes = seekCount * 18
            data.append(contentsOf: [0x83, UInt8(truncatingIfNeeded: bytes >> 16),
                                    UInt8(truncatingIfNeeded: bytes >> 8), UInt8(truncatingIfNeeded: bytes)])
            for index in stride(from: Int64(0), to: frameCount, by: Int(seekStep)) {
                for value in [UInt64(index * Int64(Self.blockSize)), UInt64(offset(of: index) - headerLength)] {
                    for shift in stride(from: 56, through: 0, by: -8) {
                        data.append(UInt8(truncatingIfNeeded: value >> shift))
                    }
                }
                let count = samples(in: index)
                data.append(UInt8(count >> 8))
                data.append(UInt8(truncatingIfNeeded: count))
            }
        }
        return data
    }

    private func number(_ index: Int64) -> [UInt8] {
        let value = UInt64(index)
        if value < 128 { return [UInt8(value)] }
        let count = (2...6).first { value < (UInt64(1) << (5 * $0 + 1)) } ?? 7
        var bytes = [UInt8](repeating: 0, count: count)
        var remainder = value
        for position in stride(from: count - 1, through: 1, by: -1) {
            bytes[position] = 0x80 | UInt8(remainder & 0x3f)
            remainder >>= 6
        }
        bytes[0] = UInt8(truncatingIfNeeded: 0xff << (8 - count)) | UInt8(remainder)
        return bytes
    }

    private func samples(in index: Int64) -> Int {
        Int(min(Int64(Self.blockSize), totalSamples - index * Int64(Self.blockSize)))
    }

    private func frameHeader(index: Int64, samples: Int) -> Data {
        let rateCode: UInt8 = rate == 44_100 ? 9 : (rate == 48_000 ? 10 : 0)
        let blockCode: UInt8 = samples == Self.blockSize ? 0xc0 : 0x70
        var data = Data([0xff, 0xf8, blockCode | rateCode, UInt8((channels - 1) << 4 | 8)])
        data.append(contentsOf: number(index))
        if samples != Self.blockSize {
            data.append(UInt8((samples - 1) >> 8))
            data.append(UInt8(truncatingIfNeeded: samples - 1))
        }
        var crc: UInt8 = 0
        for byte in data {
            crc ^= byte
            for _ in 0..<8 { crc = crc & 0x80 == 0 ? crc &<< 1 : (crc &<< 1) ^ 7 }
        }
        data.append(crc)
        return data
    }

    func frameLength(index: Int64) -> Int64 {
        let count = samples(in: index)
        let overhead = count == Self.blockSize ? 7 : 9
        return Int64(overhead + number(index).count + channels + count * channels * 2)
    }

    func offset(of index: Int64) -> Int64 {
        // There are only seven UTF-8 length bands, even for very long streams.
        var position = headerLength
        let boundaries: [Int64] = [0, 128, 2048, 65536, 2097152, 67108864, 2147483648, Int64.max]
        for band in 0..<7 {
            let count = max(0, min(index, boundaries[band + 1]) - boundaries[band])
            position += count * Int64(7 + band + 1 + channels + Self.blockSize * channels * 2)
        }
        if index == frameCount, totalSamples % Int64(Self.blockSize) != 0 {
            position -= (Int64(Self.blockSize) - totalSamples % Int64(Self.blockSize)) * Int64(channels * 2)
            position += 2 // The final partial block carries an explicit sample count.
        }
        return position
    }

    var length: Int64 { offset(of: frameCount) }

    func frame(atByte offset: Int64) -> Int64 {
        var lower: Int64 = 0
        var upper = frameCount
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if self.offset(of: middle + 1) <= offset { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }

    private static let crc16: [UInt16] = (0..<256).map { value in
        var crc = UInt16(value) << 8
        for _ in 0..<8 { crc = crc & 0x8000 == 0 ? crc &<< 1 : (crc &<< 1) ^ 0x8005 }
        return crc
    }

    /// Input is interleaved big-endian signed PCM16.
    func encode(_ pcm: Data, index: Int64) -> Data {
        let samples = pcm.count / (channels * 2)
        guard samples > 0, samples <= Self.blockSize else { return Data() }
        var data = frameHeader(index: index, samples: samples)
        pcm.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for channel in 0..<channels {
                data.append(2) // VERBATIM subframe, no wasted bits.
                for sample in 0..<samples {
                    let offset = (sample * channels + channel) * 2
                    data.append(bytes[offset])
                    data.append(bytes[offset + 1])
                }
            }
        }
        var crc: UInt16 = 0
        for byte in data {
            crc = (crc &<< 8) ^ Self.crc16[Int(UInt8(truncatingIfNeeded: crc >> 8) ^ byte)]
        }
        data.append(UInt8(crc >> 8))
        data.append(UInt8(truncatingIfNeeded: crc))
        return data
    }
}
