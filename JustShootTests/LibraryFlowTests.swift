import XCTest
import SwiftData
import UIKit
import SwiftUI
@testable import JustShoot

@MainActor
final class LibraryFlowTests: XCTestCase {
    func testDeletionCannotOverlapAnActiveCaptureOrAnotherDeletion() {
        let gate = CaptureDeletionGate()
        let id = UUID(), other = UUID()
        XCTAssertFalse(gate.begin([id], active: [id]))
        XCTAssertFalse(gate.contains(id))
        XCTAssertTrue(gate.begin([id], active: []))
        XCTAssertFalse(gate.begin([id, other], active: []))
        XCTAssertFalse(gate.contains(other))
        gate.end([id])
        XCTAssertTrue(gate.begin([id], active: []))
    }

    func testRecoveryIsBlockedUntilDeletionConfirmationEnds() {
        let gate = CaptureDeletionGate()
        let id = UUID(), unrelated = UUID()
        XCTAssertTrue(gate.begin([id], active: []))
        XCTAssertTrue(gate.contains(id))
        XCTAssertFalse(gate.contains(unrelated))
        // On cancellation/failure, recovery may process the retained journal again.
        gate.end([id])
        XCTAssertFalse(gate.contains(id))
    }

    func testFailedDeletionCanRestoreARecoveryMarkerWithoutTouchingOriginalData() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = CaptureJournal(root: root)
        let id = UUID()
        try FileManager.default.createDirectory(at: journal.directory(for: id), withIntermediateDirectories: true)
        let original = Data([1, 2, 3])
        try original.write(to: journal.file("original.image", for: id))
        try journal.markDiscarded(id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.file("discarded", for: id).path))
        try journal.undoDiscard(id)
        try journal.undoDiscard(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.file("discarded", for: id).path))
        XCTAssertEqual(try Data(contentsOf: journal.file("original.image", for: id)), original)
    }

    private func container() throws -> ModelContainer {
        try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }

    func testFailedLUTDeletionKeepsTheFileAndRollsBackTheIndex() throws {
        let store = try container()
        let context = store.mainContext
        let lut = CustomLUT(displayName: "Test", fileName: "test-\(UUID()).cube", iso: 200, dimension: 2)
        context.insert(lut)
        try context.save()
        let id = lut.id
        let url = lut.fileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data("kept LUT".utf8)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try CustomLUTPersistence.delete(lut, in: context, save: { _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }))
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CustomLUT>()).map(\.id), [id])
    }

    func testSuccessfulLUTDeletionCommitsBeforeRemovingTheFile() throws {
        let store = try container()
        let context = store.mainContext
        let lut = CustomLUT(displayName: "Test", fileName: "test-\(UUID()).cube", iso: 200, dimension: 2)
        context.insert(lut)
        try context.save()
        let url = lut.fileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try CustomLUTPersistence.delete(lut, in: context, save: { context in
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            try context.save()
        })
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(try context.fetch(FetchDescriptor<CustomLUT>()).isEmpty)
    }

    func testDeletedLegacyImportCanStillResolveAnExistingPhotoRecipe() throws {
        let store = try container()
        let lut = CustomLUT(displayName: "Previous import", fileName: UUID().uuidString + ".cube", iso: 200, dimension: 2)
        store.mainContext.insert(lut)
        try store.mainContext.save()
        let id = lut.id
        let file = lut.fileURL
        defer {
            try? FileManager.default.removeItem(at: file)
            if let archive = CustomLUTFiles.retainedFile(for: id) { try? FileManager.default.removeItem(at: archive) }
        }
        let text = "LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1"
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
        let saved = try PhotoEditSession.Adjustment(recipe: .init(filmID: id.uuidString), hasCameraOriginal: false).encoded()
        try CustomLUTPersistence.delete(lut, in: store.mainContext)
        let recipe = try XCTUnwrap(PhotoEditSession.Adjustment.decode(saved))
        XCTAssertEqual(try recipe.resolveFilm(in: [])?.data, try CubeLUT.parse(text).data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testDiskStoreKeepsOneLUTAndPhotoAfterFailedDeletionAndReopen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = ModelConfiguration(url: root.appendingPathComponent("library.store"), cloudKitDatabase: .none)
        let id: UUID
        let photoID: UUID
        let bytes = Data((0..<131_072).map { UInt8(truncatingIfNeeded: $0) })
        do {
            let store = try ModelContainer(for: Photo.self, CustomLUT.self, configurations: configuration)
            let context = store.mainContext
            context.autosaveEnabled = false
            let lut = CustomLUT(displayName: "Disk LUT", fileName: "test-\(UUID()).cube", iso: 400, dimension: 65)
            let photo = Photo(assetLocalIdentifier: nil, imageData: bytes)
            id = lut.id
            photoID = photo.id
            context.insert(lut)
            context.insert(photo)
            try context.save()
            let url = lut.fileURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertThrowsError(try CustomLUTPersistence.delete(lut, in: context, save: { _ in
                throw CocoaError(.fileWriteOutOfSpace)
            }))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertEqual(try context.fetch(FetchDescriptor<CustomLUT>()).map(\.id), [id])
            try context.save()
        }
        let reopened = try ModelContainer(for: Photo.self, CustomLUT.self, configurations: configuration)
        let luts = try reopened.mainContext.fetch(FetchDescriptor<CustomLUT>())
        XCTAssertEqual(luts.map(\.id), [id], "Rollback repair must not duplicate a persisted row")
        XCTAssertEqual(luts.first?.displayName, "Disk LUT")
        XCTAssertEqual(luts.first?.dimension, 65)
        let photos = try reopened.mainContext.fetch(FetchDescriptor<Photo>())
        XCTAssertEqual(photos.map(\.id), [photoID])
        XCTAssertEqual(photos.first?.imageData, bytes)
        if let lut = luts.first { try CustomLUTPersistence.delete(lut, in: reopened.mainContext) }
        XCTAssertTrue(try reopened.mainContext.fetch(FetchDescriptor<CustomLUT>()).isEmpty)
        XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<Photo>()).count, 1)
    }

    func testFallbackBecomingLiveAssetRefreshesTheSameGridItem() {
        let id = UUID(), unchanged = UUID(), added = UUID()
        let before = [id: PhotoGridItemRevision(assetID: nil, isLive: false),
                      unchanged: PhotoGridItemRevision(assetID: "old", isLive: false)]
        let after = [id: PhotoGridItemRevision(assetID: "saved", isLive: true),
                     unchanged: PhotoGridItemRevision(assetID: "old", isLive: false),
                     added: PhotoGridItemRevision(assetID: "new", isLive: false)]
        XCTAssertEqual(PhotoGridItemRevision.changedIDs(from: before, to: after), [id])
        XCTAssertTrue(PhotoGridItemRevision.changedIDs(from: after, to: after).isEmpty)
        XCTAssertTrue(PhotoGridItemRevision.changedIDs(from: after, to: [:]).isEmpty)
    }

    func testGridRefreshesLiveAccessibilityWithoutShowingAnIcon() throws {
        let photo = Photo(assetLocalIdentifier: nil, imageData: nil)
        let grid = PhotoGridView(catalog: PhotoGalleryCatalog([photo]), defaultColumns: 3, zoomColumns: .constant(0),
            isSelecting: .constant(false), selectedPhotos: .constant([]), onOpen: { _ in })
        let coordinator = PhotoGridView.Coordinator(grid)
        let collection = UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 600), collectionViewLayout: SquareGridLayout())
        collection.register(PhotoCell.self, forCellWithReuseIdentifier: PhotoCell.reuseID)
        coordinator.makeDataSource(for: collection)
        coordinator.apply(PhotoGalleryCatalog([photo]), animating: false)
        let dataSource = collection.dataSource as? UICollectionViewDiffableDataSource<Int, UUID>
        XCTAssertEqual(dataSource?.snapshot().itemIdentifiers, [photo.id])
        collection.layoutIfNeeded()
        let cell = try XCTUnwrap(collection.cellForItem(at: IndexPath(item: 0, section: 0)))
        XCTAssertNil(cell.accessibilityValue)
        photo.isLivePhoto = true
        coordinator.apply(PhotoGalleryCatalog([photo]), animating: false)
        collection.layoutIfNeeded()
        XCTAssertEqual(cell.accessibilityValue, String(localized: "Live Photo"))
        XCTAssertNil(cell.contentView.subviews.first { $0.accessibilityIdentifier == "photo.liveBadge" })
        XCTAssertTrue(cell === collection.cellForItem(at: IndexPath(item: 0, section: 0)))
    }

    func testShareBatchesCannotDeleteEachOthersFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let exports = ShareExportDirectory(root: root)
        let first = try exports.create().appendingPathComponent("photo.jpg")
        try Data([1]).write(to: first)
        let second = try exports.create().appendingPathComponent("photo.jpg")
        try Data([2]).write(to: second)
        XCTAssertEqual(try Data(contentsOf: first), Data([1]))
        exports.remove(files: [second])
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        exports.remove(files: [first])
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
    }

    func testShareCleanupDoesNotRemoveFilesOutsideItsBatchDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("kept.jpg")
        try Data([1]).write(to: file)
        ShareExportDirectory(root: root.appendingPathComponent("Share")).remove(files: [file])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testRawDataRequestUsesTheSameCancellationGateAsImages() async {
        let state = PhotoRequestState<Data>()
        let bytes = Data([1, 2, 3])
        let result = await withCheckedContinuation { continuation in
            XCTAssertTrue(state.install(continuation))
            XCTAssertFalse(state.register(123))
            XCTAssertTrue(state.finish(bytes))
            XCTAssertFalse(state.cancel().didFinish)
        }
        XCTAssertEqual(result, bytes)
    }
}
