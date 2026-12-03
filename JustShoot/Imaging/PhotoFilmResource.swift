import Foundation

/// Identifies the unadjusted film, before applying the photographer's curve or white balance.
struct PhotoFilmResource: Codable, Equatable, Sendable {
    let digest: String
    let isMaterial: Bool

    fileprivate init(bytes: Data, isMaterial: Bool) {
        digest = FilmMaterial.digest(bytes)
        self.isMaterial = isMaterial
    }

    var isValid: Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// One immutable copy per film revision. Photos carry only the digest, so a large
/// material or imported cube is never copied per exposure or into a SwiftData row.
actor PhotoFilmResources {
    static let shared = PhotoFilmResources()
    private static let directory = URL.applicationSupportDirectory.appending(path: "CapturedFilmResources", directoryHint: .isDirectory)
    private var known: [String: PhotoFilmResource] = [:]

    private static func bytes(of cube: CubeLUT) throws -> Data {
        if let material = cube.material { return try material.encoded() }
        return FilmProcessor.encodeCompiledLUT(cube)
    }

    func retain(_ source: FilmSource) throws -> PhotoFilmResource {
        if let cached = known[source.lutCacheKey] { return cached }
        let cube = try FilmProcessor.shared.loadLUT(source: source)
        let resource = try Self.retain(cube)
        known[source.lutCacheKey] = resource
        return resource
    }

    nonisolated static func retain(_ cube: CubeLUT) throws -> PhotoFilmResource {
        let data = try bytes(of: cube)
        let resource = PhotoFilmResource(bytes: data, isMaterial: cube.material != nil)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: resource.digest)
        if !FileManager.default.fileExists(atPath: file.path) {
            try data.write(to: file, options: .atomic)
        }
        return resource
    }

    func load(_ resource: PhotoFilmResource, source: FilmSource?) throws -> CubeLUT {
        guard resource.isValid else { throw PhotoEditError.render }
        let file = Self.directory.appending(path: resource.digest)
        if let data = try? Data(contentsOf: file, options: .mappedIfSafe),
           FilmMaterial.digest(data) == resource.digest {
            if resource.isMaterial {
                var cube = FilmMaterial.identity().cube
                cube.material = try FilmMaterial.decode(data)
                return cube
            }
            return try FilmProcessor.decodeCompiledLUT(data)
        }
        // Another device may have the same bundled film or immutable import.
        guard let source else { throw PhotoEditError.unavailableFilm }
        let cube = try FilmProcessor.shared.loadLUT(source: source)
        guard PhotoFilmResource(bytes: try Self.bytes(of: cube), isMaterial: cube.material != nil) == resource else {
            throw PhotoEditError.unavailableFilm
        }
        return cube
    }
}
