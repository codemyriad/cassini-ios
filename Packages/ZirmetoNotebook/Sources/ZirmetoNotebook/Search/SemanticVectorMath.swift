import Foundation

/// 256d MRL truncation, symmetric int8 quantization, and exact SIMD cosine scoring (`contract/SEMANTIC-SEARCH.md`).
public enum SemanticVectorMath {
    /// Truncate a 768d float32 embedding to 256d MRL and symmetrically quantize to signed `Int8` in `[-127, 127]`.
    /// Returns `nil` when the length is not 768, any component is nonfinite, or the 256d prefix is all zeros.
    public static func quantize(_ embedding: [Float]) -> [Int8]? {
        guard embedding.count == SemanticSearchContract.fullDimension else { return nil }
        for value in embedding {
            guard value.isFinite else { return nil }
        }
        return quantizePrefix(embedding)
    }

    /// Double overload used by offline conformance vectors.
    public static func quantize(_ embedding: [Double]) -> [Int8]? {
        guard embedding.count == SemanticSearchContract.fullDimension else { return nil }
        for value in embedding {
            guard value.isFinite else { return nil }
        }
        var peak = 0.0
        for i in 0..<SemanticSearchContract.mrlDimension {
            let magnitude = abs(embedding[i])
            if magnitude > peak { peak = magnitude }
        }
        guard peak > 0 else { return nil }

        var codes = [Int8](repeating: 0, count: SemanticSearchContract.mrlDimension)
        for i in 0..<SemanticSearchContract.mrlDimension {
            let value = embedding[i]
            let rounded = Int(floor(127.0 * abs(value) / peak + 0.5))
            let clamped = min(127, max(0, rounded))
            codes[i] = value < 0 ? Int8(-clamped) : Int8(clamped)
        }
        return codes
    }

    private static func quantizePrefix(_ embedding: [Float]) -> [Int8]? {
        var peak = 0.0
        for i in 0..<SemanticSearchContract.mrlDimension {
            let magnitude = abs(Double(embedding[i]))
            if magnitude > peak { peak = magnitude }
        }
        guard peak > 0 else { return nil }

        var codes = [Int8](repeating: 0, count: SemanticSearchContract.mrlDimension)
        for i in 0..<SemanticSearchContract.mrlDimension {
            let value = Double(embedding[i])
            let rounded = Int(floor(127.0 * abs(value) / peak + 0.5))
            let clamped = min(127, max(0, rounded))
            codes[i] = value < 0 ? Int8(-clamped) : Int8(clamped)
        }
        return codes
    }

    /// Exact SIMD cosine similarity over two 256d signed `Int8` vectors.
    /// Accumulates dot and squared norms in `Int32`, then widens to `Double` before multiplying.
    public static func cosine(_ a: [Int8], _ b: [Int8]) -> Double {
        precondition(a.count == SemanticSearchContract.mrlDimension && b.count == SemanticSearchContract.mrlDimension)
        return a.withUnsafeBufferPointer { aBuf in
            b.withUnsafeBufferPointer { bBuf in
                cosine(aBuf.baseAddress!, bBuf.baseAddress!)
            }
        }
    }

    /// Exact SIMD cosine over raw 256-byte signed buffers (zero-copy for contiguous vector scans).
    public static func cosine(_ a: UnsafePointer<Int8>, _ b: UnsafePointer<Int8>) -> Double {
        var dotAcc = SIMD16<Int32>.zero
        var normAAcc = SIMD16<Int32>.zero
        var normBAcc = SIMD16<Int32>.zero

        var offset = 0
        while offset < SemanticSearchContract.mrlDimension {
            let va = SIMD16<Int32>(
                Int32(a[offset + 0]), Int32(a[offset + 1]), Int32(a[offset + 2]), Int32(a[offset + 3]),
                Int32(a[offset + 4]), Int32(a[offset + 5]), Int32(a[offset + 6]), Int32(a[offset + 7]),
                Int32(a[offset + 8]), Int32(a[offset + 9]), Int32(a[offset + 10]), Int32(a[offset + 11]),
                Int32(a[offset + 12]), Int32(a[offset + 13]), Int32(a[offset + 14]), Int32(a[offset + 15])
            )
            let vb = SIMD16<Int32>(
                Int32(b[offset + 0]), Int32(b[offset + 1]), Int32(b[offset + 2]), Int32(b[offset + 3]),
                Int32(b[offset + 4]), Int32(b[offset + 5]), Int32(b[offset + 6]), Int32(b[offset + 7]),
                Int32(b[offset + 8]), Int32(b[offset + 9]), Int32(b[offset + 10]), Int32(b[offset + 11]),
                Int32(b[offset + 12]), Int32(b[offset + 13]), Int32(b[offset + 14]), Int32(b[offset + 15])
            )
            dotAcc &+= va &* vb
            normAAcc &+= va &* va
            normBAcc &+= vb &* vb
            offset += 16
        }

        let dot = dotAcc.wrappedSum()
        let normA = normAAcc.wrappedSum()
        let normB = normBAcc.wrappedSum()
        guard normA > 0 && normB > 0 else { return 0 }
        return Double(dot) / (Double(normA) * Double(normB)).squareRoot()
    }
}
