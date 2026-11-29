import Compression
import Foundation

/// The canonical table travels with the edit, including any import-time color conversion.
struct PhotoEditFilmSnapshot: Codable, Sendable {
    let dimension: Int
    private let bytes: Data
    private let compressed: Bool

    // Leave room for the recipe and property-list overhead in PhotoKit's adjustment record.
    private static let inlineBudget = 512 * 1024

    init?(embedding cube: CubeLUT) {
        guard !cube.data.isEmpty else { return nil }
        dimension = cube.dimension
        var buffer = Data(count: min(Self.inlineBudget, cube.data.count))
        let count = buffer.withUnsafeMutableBytes { destination in
            cube.data.withUnsafeBytes { source in
                compression_encode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, destination.count,
                    source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard count > 0 || cube.data.count <= Self.inlineBudget else { return nil }
        compressed = count > 0
        bytes = compressed ? Data(buffer.prefix(count)) : cube.data
    }

    func cube() throws -> CubeLUT {
        guard (2...CubeLUT.maximumDimension).contains(dimension) else { throw CubeLUT.ParseError.malformed }
        if !compressed { return try CubeLUT.validated(data: bytes, dimension: dimension) }
        let expected = dimension * dimension * dimension * 16
        guard !bytes.isEmpty, bytes.count <= expected else { throw CubeLUT.ParseError.malformed }
        // One extra byte distinguishes a full table from a truncated, oversized payload.
        var table = Data(count: expected + 1)
        let count = table.withUnsafeMutableBytes { destination in
            bytes.withUnsafeBytes { source in
                compression_decode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, destination.count,
                    source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard count == expected else { throw CubeLUT.ParseError.malformed }
        table.removeLast()
        return try CubeLUT.validated(data: table, dimension: dimension)
    }
}
