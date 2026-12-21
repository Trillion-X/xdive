// Adapted from FluidAudio's ANEMemoryUtils (Apache-2.0).
import CoreML
import Darwin
import Foundation

enum AneMemory {
    static let alignment = 64
    static let tileSize = 16

    enum Error: Swift.Error, LocalizedError {
        case allocationFailed
        case unsupportedDataType(MLMultiArrayDataType)

        var errorDescription: String? {
            switch self {
            case .allocationFailed:
                return "Failed to allocate 64-byte ANE-aligned memory."
            case .unsupportedDataType(let dt):
                return "Unsupported MLMultiArray dataType rawValue=\(dt.rawValue)."
            }
        }
    }

    static func elementSize(for dataType: MLMultiArrayDataType) throws -> Int {
        switch dataType {
        case .float16: return 2
        case .float32, .int32: return 4
        case .float64, .double: return 8
        case .int8: return 1
        @unknown default:
            throw Error.unsupportedDataType(dataType)
        }
    }

    static func optimalStrides(for shape: [Int]) -> [Int] {
        var strides = [Int](repeating: 1, count: shape.count)
        var current = 1
        for i in stride(from: shape.count - 1, through: 0, by: -1) {
            strides[i] = current
            let dim = shape[i]
            if i == shape.count - 1 && dim % tileSize != 0 {
                let padded = ((dim + tileSize - 1) / tileSize) * tileSize
                current *= padded
            } else {
                current *= dim
            }
        }
        return strides
    }

    static func createAlignedArray(
        shape: [Int],
        dataType: MLMultiArrayDataType,
        zeroClear: Bool = true
    ) throws -> MLMultiArray {
        let elemSize = try elementSize(for: dataType)
        let strides = optimalStrides(for: shape)
        let totalElements = shape.isEmpty ? 0 : strides[0] * shape[0]
        let bytesNeeded = totalElements * elemSize
        let alignedBytes = max(alignment, ((bytesNeeded + alignment - 1) / alignment) * alignment)

        var rawPtr: UnsafeMutableRawPointer?
        let status = posix_memalign(&rawPtr, alignment, alignedBytes)
        guard status == 0, let ptr = rawPtr else {
            throw Error.allocationFailed
        }
        if zeroClear {
            memset(ptr, 0, alignedBytes)
        }

        return try MLMultiArray(
            dataPointer: ptr,
            shape: shape.map { NSNumber(value: $0) },
            dataType: dataType,
            strides: strides.map { NSNumber(value: $0) },
            deallocator: { bytes in
                Darwin.free(bytes)
            }
        )
    }

    static func zeroFillFloat32(_ array: MLMultiArray) {
        let byteCount = allocatedElementSpan(for: array) * MemoryLayout<Float>.stride
        if byteCount > 0 {
            memset(array.dataPointer, 0, byteCount)
        }
    }

    static func allocatedElementSpan(for array: MLMultiArray) -> Int {
        guard !array.shape.isEmpty else { return 0 }
        return array.shape[0].intValue * array.strides[0].intValue
    }
}
