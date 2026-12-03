import SwiftUI
import UIKit
import ImageIO
import UniformTypeIdentifiers
import os

// PhotoKit supplies the current full-resolution still and its display orientation.
// Every activity receives a JPEG. Declaring only public.jpeg keeps multi-image
// sharing available in WeChat. A bare NSItemProvider can deliver an empty item.
// AirDrop and Files receive a named URL; other extensions receive mapped data.
// Live Photos share their current still frame.

// MARK: - 导出临时文件

struct ShareExportDirectory {
    let root: URL
    static var application: Self {
        Self(root: FileManager.default.temporaryDirectory.appendingPathComponent("Share", isDirectory: true))
    }

    func create() throws -> URL {
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func remove(files: [URL]) {
        let directories = Set(files.map { $0.deletingLastPathComponent().standardizedFileURL })
        for directory in directories where directory.deletingLastPathComponent() == root.standardizedFileURL
            && UUID(uuidString: directory.lastPathComponent) != nil {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

enum PhotoShareExporter {
    static func shareStem(filename: String?, captureDate: Date, photoID: UUID) -> String {
        if let filename, (filename as NSString).lastPathComponent == filename {
            let stem = (filename as NSString).deletingPathExtension
            if !stem.isEmpty, !stem.hasPrefix("."), stem.utf8.count <= 220,
               stem.rangeOfCharacter(from: .controlCharacters) == nil,
               !stem.contains(":"), !stem.contains("\\") { return stem }
        }
        let stamp = captureDate.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        return "OOO-\(stamp)-\(photoID.uuidString.prefix(8))"
    }

    /// A cancelled caller may return while ImageIO is still writing. The worker
    /// retains the file until it finishes; dropping an unpublished file removes it.
    private final class PreparedJPEG: Sendable {
        let url: URL

        init(in directory: URL) {
            url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("tmp")
        }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    /// Different devices can legitimately contribute the same camera filename.
    static func moveJPEG(_ file: URL, stem: String, into directory: URL) throws -> URL {
        var copy = 1
        while true {
            let name = copy == 1 ? stem : "\(stem) (\(copy))"
            let url = directory.appendingPathComponent(name).appendingPathExtension("JPG")
            do {
                try FileManager.default.moveItem(at: file, to: url)
                return url
            } catch CocoaError.fileWriteFileExists {
                copy += 1
            }
        }
    }

    /// 导出一组照片为临时文件 URL（全分辨率 JPEG）。失败的单张跳过，不阻断其余。
    @MainActor
    static func export(_ photos: [Photo]) async -> [URL] {
        guard let dir = try? ShareExportDirectory.application.create() else { return [] }
        var urls: [URL] = []
        for photo in photos where !photo.isDeleted {
            if Task.isCancelled { break }
            if let url = await exportFile(photo, into: dir) { urls.append(url) }
        }
        if urls.isEmpty { try? FileManager.default.removeItem(at: dir) }
        return urls
    }

    /// 导出单张照片为临时 JPEG 文件 URL（全分辨率，保留 EXIF/GPS/朝向）。失败返回 nil。
    @MainActor
    static func export(_ photo: Photo, journal: CaptureJournal? = nil) async -> URL? {
        guard let dir = try? ShareExportDirectory.application.create() else { return nil }
        let result = await exportFile(photo, into: dir, journal: journal)
        if result == nil { try? FileManager.default.removeItem(at: dir) }
        return result
    }

    @MainActor
    private static func exportFile(_ photo: Photo, into dir: URL, journal: CaptureJournal? = nil) async -> URL? {
        guard !photo.isDeleted, !Task.isCancelled else { return nil }
        // The model may be deleted by reconciliation while PhotoKit or encoding is suspended.
        let photoID = photo.id
        let captureDate = photo.timestamp
        let file = PhotoFileReference(photo)
        // Capture the local number before migration can retire its journal during JPEG encoding.
        let localName: String?
        if file.assetID == nil {
            localName = await Task.detached(priority: .userInitiated) { file.filename(localExtension: "JPG", journal: journal) }.value
        } else {
            localName = nil
        }
        let data: Data?
        let orientation: Int32?
        if let id = file.assetID {
            let still = try? await PhotoLibrary.currentStill(id: id)
            data = still?.data
            orientation = still?.orientation
        } else {
            data = await PhotoImage.exifData(for: photo)
            orientation = nil
        }
        guard let data else {
            Log.gallery.error("share_export_no_data id=\(photoID.uuidString, privacy: .public)")
            return nil
        }
        guard !Task.isCancelled else { return nil }
        let jpeg = PreparedJPEG(in: dir)
        // The HEIC decoder runs at default QoS. Match it for full-size exports.
        let written = await BlockingImageWork.shared.run({
            writeJPEG(from: data, orientation: orientation, to: jpeg.url)
        }, qualityOfService: .default)
        guard !Task.isCancelled else { return nil }
        guard written == true else {
            Log.gallery.error("share_export_transcode_failed id=\(photoID.uuidString, privacy: .public)")
            return nil
        }
        guard !photo.isDeleted else { return nil }
        let currentFile = PhotoFileReference(photo)
        do {
            return try await Task.detached(priority: .userInitiated) {
                let name = currentFile.assetID == nil ? localName : currentFile.filename() ?? localName
                let stem = shareStem(filename: name, captureDate: captureDate, photoID: photoID)
                return try moveJPEG(jpeg.url, stem: stem, into: dir)
            }.value
        } catch {
            Log.gallery.error("share_export_write_failed id=\(photoID.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// The destination is a private, unpublished scratch file owned by this export.
    nonisolated static func writeJPEG(from data: Data, orientation: Int32?, to url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let fileOrientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
        let displayOrientation = orientation.flatMap { (1...8).contains($0) ? $0 : nil } ?? fileOrientation
        let jpeg = UTType.jpeg.identifier as CFString
        if CGImageSourceGetType(source) == jpeg {
            if fileOrientation == displayOrientation {
                do {
                    try data.write(to: url)
                    return true
                } catch {
                    return false
                }
            }
            // Update EXIF without recompressing the JPEG's image data.
            if let destination = CGImageDestinationCreateWithURL(url as CFURL, jpeg, 1, nil),
               CGImageDestinationCopyImageSource(destination, source,
                    [kCGImageDestinationOrientation: displayOrientation] as CFDictionary, nil) {
                return true
            }
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, jpeg, 1, nil) else { return false }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92,
                                        kCGImagePropertyOrientation: displayOrientation]
        CGImageDestinationAddImageFromSource(destination, source, 0, options as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }
}

// MARK: - 分享条目（UIActivityItemSource）

/// 单张照片的分享条目——UIActivityViewController 自定义条目的**官方契约**（裸 NSItemProvider
/// 不受支持，真机交付为空，见文件头注释）。
///   - placeholder = UIImage()：让系统按「图片」推断可用活动，零解码成本
///   - dataTypeIdentifier = public.jpeg：share extension 激活规则看到的 UTI——微信据此把条目
///     计入「图片」桶（≤9 张），不是「文件」桶（≤1 个）
///   - item：AirDrop / 存储到文件给 URL（接收方期待文件、保留可读文件名）；其余给 mappedIfSafe
///     的文件 Data（页按需换入，多张大图不顶高水位；字节即文件原文，EXIF/GPS 原样保留）
final class SharePhotoItem: NSObject, UIActivityItemSource {
    private let fileURL: URL
    init(fileURL: URL) { self.fileURL = fileURL }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        UIImage()
    }

    func activityViewController(_ activityViewController: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        if activityType == .airDrop || activityType?.rawValue == "com.apple.DocumentManagerUICore.SaveToFiles" {
            return fileURL
        }
        return try? Data(contentsOf: fileURL, options: .mappedIfSafe)
    }

    func activityViewController(_ activityViewController: UIActivityViewController,
                                dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?) -> String {
        UTType.jpeg.identifier
    }
}

// MARK: - 呈现系统分享面板

@MainActor
enum SharePresenter {
    /// 从最顶层已呈现的 VC present 系统分享面板。入参是 PhotoShareExporter 导出的图片临时文件 URL；
    /// 每个 URL 包成 SharePhotoItem（UIActivityItemSource），让接收方当**照片**而非文件处理。
    static func present(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard let top = topViewController() else {
            ShareExportDirectory.application.remove(files: urls)
            return
        }
        let items = urls.map { SharePhotoItem(fileURL: $0) }
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in
            ShareExportDirectory.application.remove(files: urls)
        }
        // iPad / 弹出场景需要锚点（本 app 锁竖屏 iPhone，但 popover 控制器存在时不设会崩）。
        if let pop = vc.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 40, width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
        top.present(vc, animated: true)
    }

    /// Diagnostic text is shared as an ordinary file, without the photo-specific item source.
    static func presentDiagnosticLog(_ url: URL) {
        guard let top = topViewController() else { return }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 40, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        top.present(controller, animated: true)
    }

    /// 当前前台 window 场景里最顶层的 VC（穿透所有已 present 的层，含 fullScreenCover / sheet）。
    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let window = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first,
              var top = window.rootViewController else { return nil }
        while let presented = top.presentedViewController { top = presented }
        return top
    }
}
