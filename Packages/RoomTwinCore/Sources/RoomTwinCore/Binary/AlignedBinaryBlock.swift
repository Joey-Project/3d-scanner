import CryptoKit
import Foundation

public enum BinaryBlockError: Error, LocalizedError, Sendable {
    case truncatedHeader
    case invalidMagic
    case unsupportedVersion(UInt16)
    case unsupportedDType(UInt16)
    case payloadLengthMismatch(expected: UInt64, actual: Int)
    case checksumMismatch

    public var errorDescription: String? {
        switch self {
        case .truncatedHeader: return "Binary block shorter than 64-byte header"
        case .invalidMagic: return "Binary block magic mismatch (expected RTBIN001)"
        case .unsupportedVersion(let v): return "Unsupported binary block version: \(v)"
        case .unsupportedDType(let d): return "Unsupported binary block dtype: \(d)"
        case .payloadLengthMismatch(let e, let a): return "Binary block payload mismatch: header=\(e), actual=\(a)"
        case .checksumMismatch: return "Binary block SHA-256 verification failed"
        }
    }
}

public enum BinaryDType: UInt16, Sendable, Equatable {
    case uint8 = 1
    case float16 = 2
    case float32 = 3
    case float64 = 4
    case imuSampleV1 = 100  // Packed 44-byte record: Double timestamp + 9x Float32
}

/// Fixed 64-byte aligned binary header for zero-copy mmap into C++ / Metal buffers.
/// Layout (little-endian):
///  0..7   : Magic "RTBIN001" (8B)
///  8..9   : formatVersion (UInt16)
/// 10..11  : dtype (UInt16)
/// 12..15  : rank (UInt32)
/// 16..31  : shape[0..3] (4 x UInt32)
/// 32..35  : rowStrideBytes (UInt32)
/// 36..39  : reserved (UInt32 = 0)
/// 40..47  : payloadByteCount (UInt64)
/// 48..63  : first 16 bytes of payload SHA-256 (full SHA-256 also stored in manifest BlobRef)
public struct AlignedBinaryHeader: Sendable, Equatable {
    public static let headerSize = 64
    public static let magicBytes: [UInt8] = Array("RTBIN001".utf8)

    public var formatVersion: UInt16
    public var dtype: BinaryDType
    public var rank: UInt32
    public var shape: [UInt32]
    public var rowStrideBytes: UInt32
    public var payloadByteCount: UInt64
    public var sha256Prefix16: Data

    public init(
        formatVersion: UInt16 = RoomTwinSchema.binaryBlockVersion,
        dtype: BinaryDType,
        shape: [UInt32],
        rowStrideBytes: UInt32,
        payloadByteCount: UInt64,
        sha256Prefix16: Data
    ) {
        self.formatVersion = formatVersion
        self.dtype = dtype
        self.rank = UInt32(min(shape.count, 4))
        var padded = Array(shape.prefix(4))
        while padded.count < 4 { padded.append(0) }
        self.shape = padded
        self.rowStrideBytes = rowStrideBytes
        self.payloadByteCount = payloadByteCount
        self.sha256Prefix16 = sha256Prefix16
    }
}

public enum AlignedBinaryBlock {
    public static func encode(
        dtype: BinaryDType,
        shape: [UInt32],
        rowStrideBytes: UInt32,
        payload: Data
    ) -> Data {
        let digest = Data(SHA256.hash(data: payload))
        var out = Data()
        out.reserveCapacity(AlignedBinaryHeader.headerSize + payload.count)

        out.append(contentsOf: AlignedBinaryHeader.magicBytes)
        appendLE(RoomTwinSchema.binaryBlockVersion, to: &out)
        appendLE(dtype.rawValue, to: &out)
        appendLE(UInt32(min(shape.count, 4)), to: &out)
        for i in 0..<4 {
            let dim = i < shape.count ? shape[i] : 0
            appendLE(dim, to: &out)
        }
        appendLE(rowStrideBytes, to: &out)
        appendLE(UInt32(0), to: &out)
        appendLE(UInt64(payload.count), to: &out)
        out.append(digest.prefix(16))
        precondition(out.count == AlignedBinaryHeader.headerSize)
        out.append(payload)
        return out
    }

    public static func decode(_ data: Data, verifyChecksum: Bool = true) throws -> (header: AlignedBinaryHeader, payload: Data) {
        guard data.count >= AlignedBinaryHeader.headerSize else {
            throw BinaryBlockError.truncatedHeader
        }
        let magic = Array(data.prefix(8))
        guard magic == AlignedBinaryHeader.magicBytes else {
            throw BinaryBlockError.invalidMagic
        }
        let version: UInt16 = readLE(from: data, offset: 8)
        guard version == RoomTwinSchema.binaryBlockVersion else {
            throw BinaryBlockError.unsupportedVersion(version)
        }
        let rawDType: UInt16 = readLE(from: data, offset: 10)
        guard let dtype = BinaryDType(rawValue: rawDType) else {
            throw BinaryBlockError.unsupportedDType(rawDType)
        }
        let rank: UInt32 = readLE(from: data, offset: 12)
        let s0: UInt32 = readLE(from: data, offset: 16)
        let s1: UInt32 = readLE(from: data, offset: 20)
        let s2: UInt32 = readLE(from: data, offset: 24)
        let s3: UInt32 = readLE(from: data, offset: 28)
        let strideBytes: UInt32 = readLE(from: data, offset: 32)
        let payloadLen: UInt64 = readLE(from: data, offset: 40)
        let prefix16 = data.subdata(in: (data.startIndex + 48)..<(data.startIndex + 64))

        let payload = data.subdata(in: (data.startIndex + AlignedBinaryHeader.headerSize)..<data.endIndex)
        guard UInt64(payload.count) == payloadLen else {
            throw BinaryBlockError.payloadLengthMismatch(expected: payloadLen, actual: payload.count)
        }
        if verifyChecksum {
            let actualPrefix = Data(SHA256.hash(data: payload)).prefix(16)
            guard actualPrefix == prefix16 else {
                throw BinaryBlockError.checksumMismatch
            }
        }
        let header = AlignedBinaryHeader(
            formatVersion: version,
            dtype: dtype,
            shape: Array([s0, s1, s2, s3].prefix(Int(min(rank, 4)))),
            rowStrideBytes: strideBytes,
            payloadByteCount: payloadLen,
            sha256Prefix16: prefix16
        )
        return (header, payload)
    }

    public static func encodeFloat32Depth(width: Int, height: Int, values: [Float]) -> Data {
        precondition(values.count == width * height)
        let payload = values.withUnsafeBytes { Data($0) }
        return encode(
            dtype: .float32,
            shape: [UInt32(height), UInt32(width)],
            rowStrideBytes: UInt32(width * MemoryLayout<Float>.stride),
            payload: payload
        )
    }

    public static func decodeFloat32Depth(_ data: Data) throws -> (width: Int, height: Int, values: [Float]) {
        let (header, payload) = try decode(data)
        guard header.dtype == .float32, header.rank >= 2 else {
            throw BinaryBlockError.unsupportedDType(header.dtype.rawValue)
        }
        let height = Int(header.shape[0])
        let width = Int(header.shape[1])
        let (pixelCount, overflow1) = width.multipliedReportingOverflow(by: height)
        let (expectedBytes, overflow2) = pixelCount.multipliedReportingOverflow(by: MemoryLayout<Float>.stride)
        guard !overflow1, !overflow2, payload.count == expectedBytes else {
            throw BinaryBlockError.payloadLengthMismatch(expected: UInt64(max(0, expectedBytes)), actual: payload.count)
        }
        var out = Array(repeating: Float.zero, count: pixelCount)
        _ = out.withUnsafeMutableBytes { payload.copyBytes(to: $0) }
        return (width, height, out)
    }

    public static func encodeIMUSamples(_ samples: [IMUSampleRecord]) -> Data {
        let recordBytes = 44  // 8 + 9*4
        var payload = Data()
        payload.reserveCapacity(samples.count * recordBytes)
        for s in samples {
            appendLE(s.timestampSeconds.bitPattern, to: &payload)
            appendLE(s.accelX.bitPattern, to: &payload)
            appendLE(s.accelY.bitPattern, to: &payload)
            appendLE(s.accelZ.bitPattern, to: &payload)
            appendLE(s.gyroX.bitPattern, to: &payload)
            appendLE(s.gyroY.bitPattern, to: &payload)
            appendLE(s.gyroZ.bitPattern, to: &payload)
            appendLE(s.gravityX.bitPattern, to: &payload)
            appendLE(s.gravityY.bitPattern, to: &payload)
            appendLE(s.gravityZ.bitPattern, to: &payload)
        }
        return encode(
            dtype: .imuSampleV1,
            shape: [UInt32(samples.count)],
            rowStrideBytes: UInt32(recordBytes),
            payload: payload
        )
    }

    public static func decodeIMUSamples(_ data: Data) throws -> [IMUSampleRecord] {
        let (header, payload) = try decode(data)
        let recordBytes = 44
        guard header.dtype == .imuSampleV1, header.rank >= 1, header.rowStrideBytes == UInt32(recordBytes) else {
            throw BinaryBlockError.unsupportedDType(header.dtype.rawValue)
        }
        let count = Int(header.shape[0])
        let (expectedBytes, overflow) = count.multipliedReportingOverflow(by: recordBytes)
        guard !overflow, payload.count == expectedBytes else {
            throw BinaryBlockError.payloadLengthMismatch(expected: UInt64(max(0, expectedBytes)), actual: payload.count)
        }
        var result: [IMUSampleRecord] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            let base = i * recordBytes
            let tsBits: UInt64 = readLE(from: payload, offset: base)
            let ax: UInt32 = readLE(from: payload, offset: base + 8)
            let ay: UInt32 = readLE(from: payload, offset: base + 12)
            let az: UInt32 = readLE(from: payload, offset: base + 16)
            let gx: UInt32 = readLE(from: payload, offset: base + 20)
            let gy: UInt32 = readLE(from: payload, offset: base + 24)
            let gz: UInt32 = readLE(from: payload, offset: base + 28)
            let grx: UInt32 = readLE(from: payload, offset: base + 32)
            let gry: UInt32 = readLE(from: payload, offset: base + 36)
            let grz: UInt32 = readLE(from: payload, offset: base + 40)
            result.append(
                IMUSampleRecord(
                    timestampSeconds: Double(bitPattern: tsBits),
                    accelX: Float(bitPattern: ax),
                    accelY: Float(bitPattern: ay),
                    accelZ: Float(bitPattern: az),
                    gyroX: Float(bitPattern: gx),
                    gyroY: Float(bitPattern: gy),
                    gyroZ: Float(bitPattern: gz),
                    gravityX: Float(bitPattern: grx),
                    gravityY: Float(bitPattern: gry),
                    gravityZ: Float(bitPattern: grz)
                ))
        }
        return result
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readLE<T: FixedWidthInteger>(from data: Data, offset: Int) -> T {
        var val: T = 0
        let size = MemoryLayout<T>.size
        _ = withUnsafeMutableBytes(of: &val) { dest in
            data.copyBytes(to: dest, from: (data.startIndex + offset)..<(data.startIndex + offset + size))
        }
        return T(littleEndian: val)
    }
}
