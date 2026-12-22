// SPDX-License-Identifier: GPL-3.0-only
//
//  HalfPrecision.swift
//  RecognizeMe
//
//  Architecture-portable IEEE 754 binary16 (half-precision) conversions.
//  Swift's `Float16` type is unavailable on macOS x86_64, so this single code path is used on
//  every architecture (`arm64` and `x86_64`). It is bit-identical to IEEE 754 binary16 / `Float16`
//  for every non-NaN input.
//

import Accelerate

nonisolated enum HalfPrecision {
    /// Exact IEEE 754 binary16 bit patterns for integers `0...255` (all integers `<= 2048` are
    /// represented without rounding in binary16).
    static let uint8ToHalfBits: [UInt16] = (0...255).map { n in
        if n == 0 {
            return 0
        }
        let exponent = (Int.bitWidth - 1) - n.leadingZeroBitCount
        let biasedExponent = UInt16(exponent + 15) << 10
        let mantissa = UInt16((n << (10 - exponent)) & 0x03FF)
        return biasedExponent | mantissa
    }

    /// Decodes an IEEE 754 binary16 bit pattern to `Float` with bit-exact handling of
    /// signed zero, subnormals, normals, infinities, and NaN payloads.
    @inline(__always)
    static func float(fromHalfBits h: UInt16) -> Float {
        let sign = UInt32(h & 0x8000) << 16
        let exponent = UInt32((h >> 10) & 0x001F)
        let mantissa = UInt32(h & 0x03FF)

        if exponent == 0 {
            if mantissa == 0 {
                return Float(bitPattern: sign)
            }
            let magnitude = Float(mantissa) * 0x1p-24
            return sign != 0 ? -magnitude : magnitude
        }
        if exponent == 0x001F {
            return Float(bitPattern: sign | 0x7F80_0000 | (mantissa << 13))
        }
        return Float(bitPattern: sign | ((exponent + 112) << 23) | (mantissa << 13))
    }

    /// Vectorized binary16-to-Float32 decode via Accelerate `vImageConvert_Planar16FtoPlanarF`,
    /// falling back to `float(fromHalfBits:)` if `vImage` returns an error.
    static func decode(
        _ src: UnsafeBufferPointer<UInt16>,
        into dst: UnsafeMutableBufferPointer<Float>
    ) {
        let count = min(src.count, dst.count)
        guard count > 0, let srcBase = src.baseAddress, let dstBase = dst.baseAddress else {
            return
        }

        var srcBuffer = vImage_Buffer(
            data: UnsafeMutableRawPointer(mutating: srcBase),
            height: 1,
            width: vImagePixelCount(count),
            rowBytes: count * MemoryLayout<UInt16>.stride
        )
        var dstBuffer = vImage_Buffer(
            data: dstBase,
            height: 1,
            width: vImagePixelCount(count),
            rowBytes: count * MemoryLayout<Float>.stride
        )
        let err = vImageConvert_Planar16FtoPlanarF(&srcBuffer, &dstBuffer, vImage_Flags(kvImageNoFlags))
        if err != kvImageNoError {
            for i in 0..<count {
                dstBase.advanced(by: i).initialize(to: float(fromHalfBits: srcBase[i]))
            }
        }
    }
}
