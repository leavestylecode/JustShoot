import Foundation

/// File locations are independent of SwiftData model instances.
enum CustomLUTFiles {
    // Pre-v8 imports may already be referenced by a photo on disk. New edits
    // protect tables when saving, so deletion need only retain older imports.
    static func importFilename(for id: UUID) -> String { "\(id.uuidString).v8.jslut" }

    private static var editTables: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhotoEditLUTs", isDirectory: true)
    }

    static func retainedFile(for id: UUID) -> URL? {
        for ext in ["jslut", "cube"] {
            let file = editTables.appendingPathComponent(id.uuidString).appendingPathExtension(ext)
            if FileManager.default.fileExists(atPath: file.path) { return file }
        }
        return nil
    }

    /// A large custom table is shared by all edits using the immutable import UUID.
    static func retainTable(_ cube: CubeLUT, id: UUID) throws {
        guard retainedFile(for: id) == nil else { return }
        try FileManager.default.createDirectory(at: editTables, withIntermediateDirectories: true)
        let target = editTables.appendingPathComponent(id.uuidString).appendingPathExtension("jslut")
        try FilmProcessor.encodeCompiledLUT(cube).write(to: target, options: .atomic)
    }

    static func retainLegacyFile(_ file: URL, id: UUID) throws {
        guard file.lastPathComponent != importFilename(for: id),
              FileManager.default.fileExists(atPath: file.path), retainedFile(for: id) == nil else { return }
        let ext = file.pathExtension.lowercased() == "jslut" ? "jslut" : "cube"
        let target = editTables.appendingPathComponent(id.uuidString).appendingPathExtension(ext)
        try FileManager.default.createDirectory(at: editTables, withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: file, to: target)
    }

    static var directory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("CustomLUTs", isDirectory: true)
    }
}

extension CustomLUT {
    static var storageDirectory: URL { CustomLUTFiles.directory }
    var fileURL: URL { CustomLUTFiles.directory.appendingPathComponent(fileName) }
}
