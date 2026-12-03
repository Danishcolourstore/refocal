// SPDX-License-Identifier: Apache-2.0
import Flutter
import UIKit
import Photos
import PhotosUI
import UniformTypeIdentifiers

// Grains iOS photo and file integration. Requires device validation.
public class RefocalPlatformPlugin: NSObject, FlutterPlugin, RefocalPlatformApi, PHPickerViewControllerDelegate, UIDocumentPickerDelegate {
  private var photoCompletion: CheckedContinuation<[PHPickerResult], Error>?
  private var documentCompletion: CheckedContinuation<URL?, Error>?

  @MainActor private func presenter() throws -> UIViewController {
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
    guard var vc = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
      throw PigeonError(code: "no_window", message: "Open Grains before importing or exporting", details: nil)
    }
    while let next = vc.presentedViewController { vc = next }
    return vc
  }

  @MainActor private func choosePhotos(_ count: Int) async throws -> [PHPickerResult] {
    guard photoCompletion == nil && documentCompletion == nil else { throw PigeonError(code: "busy", message: "A picker is already open", details: nil) }
    let vc = try presenter()
    var config = PHPickerConfiguration(photoLibrary: .shared())
    config.filter = .images
    config.selectionLimit = max(1, min(count, 100))
    config.preferredAssetRepresentationMode = .current
    let picker = PHPickerViewController(configuration: config)
    picker.delegate = self
    return try await withCheckedThrowingContinuation { c in
      photoCompletion = c
      vc.present(picker, animated: true)
    }
  }

  public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    let c = photoCompletion; photoCompletion = nil; c?.resume(returning: results)
  }

  @MainActor private func chooseDocument(_ picker: UIDocumentPickerViewController) async throws -> URL? {
    guard photoCompletion == nil && documentCompletion == nil else { throw PigeonError(code: "busy", message: "A picker is already open", details: nil) }
    let vc = try presenter()
    picker.delegate = self
    return try await withCheckedThrowingContinuation { c in
      documentCompletion = c
      vc.present(picker, animated: true)
    }
  }

  public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let c = documentCompletion; documentCompletion = nil; c?.resume(returning: urls.first)
  }
  public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let c = documentCompletion; documentCompletion = nil; c?.resume(returning: nil)
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    RefocalPlatformApiSetup.setUp(binaryMessenger: registrar.messenger(), api: RefocalPlatformPlugin())
  }

  /// PRIV-DATA-005: Application Support is backed up and holds prefs.sqlite; everything else
  /// (models, jobs, inbox, db.sqlite) lives in its "local" subdirectory, excluded from backup.
  func getDirs() throws -> AppDirs {
    let fm = FileManager.default
    let backedUp = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                              appropriateFor: nil, create: true)
    var support = backedUp.appendingPathComponent("local", isDirectory: true)
    try fm.createDirectory(at: support, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try support.setResourceValues(values)
    let cache = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    return AppDirs(support: support.path, backedUp: backedUp.path, cache: cache.path)
  }

  func lastExitReason() throws -> String? { nil }  // iOS has no exit reason API: unknown

  func pickImages(inboxDir: String, maxCount: Int64) async throws -> PickedImages {
    let results = try await choosePhotos(Int(maxCount))
    let dir = URL(fileURLWithPath: inboxDir, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var images: [PickedImage] = []
    var failed: Int64 = 0
    for result in results {
      let provider = result.itemProvider
      guard let type = provider.registeredTypeIdentifiers.first(where: {
        UTType($0)?.conforms(to: .image) == true
      }) else { failed += 1; continue }
      do {
        let photo: PickedImage = try await withCheckedThrowingContinuation { c in
          provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
            do {
              guard let url = url else { throw error ?? CocoaError(.fileReadUnknown) }
              let fm = FileManager.default
              let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
              guard bytes > 0 && bytes <= 200 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
              let ext = url.pathExtension.isEmpty ? (UTType(type)?.preferredFilenameExtension ?? "img") : url.pathExtension
              let dst = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
              try fm.copyItem(at: url, to: dst)
              c.resume(returning: PickedImage(path: dst.path, sizeBytes: Int64(bytes),
                displayName: provider.suggestedName ?? url.lastPathComponent, mimeType: UTType(type)?.preferredMIMEType))
            } catch { c.resume(throwing: error) }
          }
        }
        images.append(photo)
      } catch { failed += 1 }
    }
    return PickedImages(images: images, failed: failed, failure: failed > 0 ? "limit" : nil)
  }

  func pickFile(dstDir: String, maxBytes: Int64) async throws -> String? {
    let url = try await chooseDocument(UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true))
    guard let url = url else { return nil }
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard bytes > 0 && Int64(bytes) <= maxBytes else { throw CocoaError(.fileReadTooLarge) }
    let dir = URL(fileURLWithPath: dstDir, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let dst = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
    try FileManager.default.copyItem(at: url, to: dst)
    return dst.path
  }

  func saveToGallery(path: String, displayName: String, mimeType: String) async throws -> String {
    let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    guard status == .authorized || status == .limited else {
      throw PigeonError(code: "permission", message: "Allow Grains to add photos in Settings", details: nil)
    }
    try await PHPhotoLibrary.shared().performChanges {
      let request = PHAssetCreationRequest.forAsset()
      let options = PHAssetResourceCreationOptions()
      options.originalFilename = displayName
      request.addResource(with: .photo, fileURL: URL(fileURLWithPath: path), options: options)
    }
    return "photos:\(displayName)"
  }

  func saveToFile(path: String, displayName: String, mimeType: String) async throws -> String? {
    let picker = UIDocumentPickerViewController(forExporting: [URL(fileURLWithPath: path)], asCopy: true)
    return try await chooseDocument(picker)?.absoluteString
  }

  func heicSupported() throws -> Bool {
    return false  // CGImageDestination comes with the iOS build (FR-EXP-002)
  }

  func encodeHeic(
    rgbaPath: String, width: Int64, height: Int64, quality: Int64, dstPath: String
  ) async throws {
    throw PigeonError(code: "unimplemented", message: "encodeHeic is not implemented on iOS yet", details: nil)
  }

  func openUrl(url: String) throws {
    guard let link = URL(string: url), ["https", "http"].contains(link.scheme ?? "") else {
      throw PigeonError(code: "invalid_url", message: "Invalid web address", details: nil)
    }
    DispatchQueue.main.async { UIApplication.shared.open(link) }
  }

  func shareFile(path: String, mimeType: String, chooserTitle: String) throws {
    Task { @MainActor in
      guard let vc = try? presenter() else { return }
      let sheet = UIActivityViewController(activityItems: [URL(fileURLWithPath: path)], applicationActivities: nil)
      sheet.popoverPresentationController?.sourceView = vc.view
      sheet.popoverPresentationController?.sourceRect = CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.midY, width: 1, height: 1)
      vc.present(sheet, animated: true)
    }
  }

  // FR-SHARE-003: the Share Extension (App Group inbox) comes with the iOS build.
  func takeSharedImages(inboxDir: String) async throws -> PickedImages {
    PickedImages(images: [], failed: 0, failure: nil)
  }

  // ADR-0019: iOS pauses on willResignActive instead of a background service (TODO with S5).
  func requestNotificationPermission() async throws -> Bool { true }

  func deviceInfo() throws -> DeviceInfo {
    var u = utsname()
    uname(&u)
    let machine = withUnsafeBytes(of: &u.machine) { raw in
      String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
    let p = ProcessInfo.processInfo
    return DeviceInfo(totalRamBytes: Int64(p.physicalMemory), osBuild: p.operatingSystemVersionString, soc: machine)
  }

  /// NFR-THERM-002: ProcessInfo.thermalState as enh_set_thermal levels. Change notifications
  /// (thermalStateDidChangeNotification -> onThermalLevel) come with the iOS build.
  func thermalLevel() throws -> Int64 {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: return 0
    case .fair: return 2
    case .serious: return 3
    case .critical: return 4
    @unknown default: return 0
    }
  }
  func startProcessing(texts: ProcessingTexts) throws {}
  func updateProcessing(text: String, percent: Int64) throws {}
  func stopProcessing(finishedText: String?) throws {}
}
