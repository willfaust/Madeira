// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 thebcd69 (BCD). Ported from BCD 0.1.1024, app/Madeira/BCDScreenshotLive.swift and BCDSessionCore.swift (GPL-3.0-only
// with additional terms under GPL-3.0 section 7, see THIRD-PARTY-NOTICES.md), changed for Madeira's session menu, December 2026.
//
// The session menu's Screenshot button. The picture is the game's own surface (MetalHostView), so the menu, the overlay and the touch
// controls are not in it: at most 2000 pixels on the long side, a JPEG in Documents/Screenshots (Files › Madeira › Screenshots), and in
// Photos too when the player allows it (add-only: Madeira never reads the photo library). It is drawn only when the app has 160 MB to
// spare, so a game close to iOS's limit is never asked for more. Off: env.MADEIRA_SCREENSHOT = 0. Not into Photos:
// env.MADEIRA_SCREENSHOT_PHOTOS = 0.
import Foundation
import Photos
import UIKit
import os

// MARK: - Pure screenshot rules

enum ScreenshotRules {
    static let longEdge: CGFloat = 2000
    static let folder = "Screenshots"
    static let minFreeMB = 160

    /// The scale to draw `size` points at: the screen's, but never over longEdge pixels.
    static func scale(for size: CGSize, screenScale: CGFloat) -> CGFloat {
        let long = max(size.width, size.height)
        guard long > 0 else { return 1 }
        return max(0.25, min(screenScale, longEdge / long))
    }

    /// "Hollow Knight 2026-10-25 21.05.33.jpg".
    static func fileName(game: String, date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = timeZone; f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let banned = CharacterSet(charactersIn: "/\\:*?\"<>|.").union(.controlCharacters).union(.newlines)
        let clean = String(String.UnicodeScalarView(game.unicodeScalars.map { banned.contains($0) ? " " : $0 }))
            .split(separator: " ").joined(separator: " ")
        let name = String(clean.prefix(40)).trimmingCharacters(in: .whitespaces)
        return (name.isEmpty ? "Madeira" : name) + " " + f.string(from: date) + ".jpg"
    }

    /// RGBA pixels that are all (nearly) black: the surface gave nothing to draw.
    static func isBlack(_ rgba: [UInt8]) -> Bool {
        guard rgba.count >= 4 else { return true }
        var sum = 0
        for i in stride(from: 0, to: rgba.count - 3, by: 4) { sum += Int(rgba[i]) + Int(rgba[i + 1]) + Int(rgba[i + 2]) }
        return sum / (rgba.count / 4 * 3) < 3
    }
}

// MARK: - Taking one

@MainActor enum GameScreenshot {
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_SCREENSHOT") }

    static func take() {
        let model = LibraryModel.shared
        guard model.current != nil else { return }
        let host = MetalHostView.shared
        guard let window = host.window, host.bounds.width > 8, host.bounds.height > 8 else {
            say(L("The game has no picture to take yet."))
            return
        }
        let free = Int(os_proc_available_memory() >> 20)
        guard free >= ScreenshotRules.minFreeMB else {
            LogStore.shared.log("[screenshot] not taken: \(free) MB left, \(ScreenshotRules.minFreeMB) needed")
            say(L("Not enough free memory to take a screenshot safely."))
            return
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = ScreenshotRules.scale(for: host.bounds.size, screenScale: window.screen.scale)
        format.opaque = true
        format.preferredRange = .standard
        var drawn = false
        // The surface as the screen shows it, without the update that would wait for the game's next frame.
        let image = UIGraphicsImageRenderer(size: host.bounds.size, format: format).image { _ in
            drawn = host.drawHierarchy(in: host.bounds, afterScreenUpdates: false)
        }
        // A black file helps nobody: say so and keep nothing.
        guard drawn, !isBlack(image) else {
            LogStore.shared.log("[screenshot] black picture, not saved (drawn=\(drawn ? 1 : 0))")
            say(L("The picture came out black, so it was not saved. Use the device's own screenshot buttons."))
            return
        }
        let name = ScreenshotRules.fileName(game: model.activeEntry?.title ?? "", date: Date())
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(ScreenshotRules.folder, isDirectory: true)
        let toPhotos = MadeiraConfig.flag("MADEIRA_SCREENSHOT_PHOTOS")
        // Encoding and writing are not the main thread's work.
        Task.detached(priority: .userInitiated) {
            let url = folder.appendingPathComponent(name)
            do {
                guard let data = image.jpegData(compressionQuality: 0.85) else { throw CocoaError(.fileWriteUnknown) }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                await MainActor.run { LogStore.shared.log("[screenshot] saved \(data.count >> 10) KB photos=\(toPhotos ? 1 : 0)") }
            } catch {
                await MainActor.run {
                    LogStore.shared.log("[screenshot] not saved: \(error.localizedDescription)", level: .error)
                    say(L("The screenshot could not be saved."))
                }
                return
            }
            let added = toPhotos ? await addToPhotos(url) : false
            await MainActor.run {
                say(added ? L("Screenshot saved to Photos and Files › Madeira › Screenshots.") : L("Screenshot saved in Files › Madeira › Screenshots."))
            }
        }
    }

    private static func isBlack(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        let w = 24, h = 14
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ok = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok && ScreenshotRules.isBlack(pixels)
    }

    /// iOS asks the player the first time; a refusal leaves the picture in Files.
    nonisolated private static func addToPhotos(_ url: URL) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
            }
            return true
        } catch { return false }
    }

    /// The session's own message line, for a few seconds.
    private static func say(_ text: String) {
        let model = LibraryModel.shared
        guard model.current != nil else { return }
        model.sessionMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if model.sessionMessage == text { model.sessionMessage = "" }
        }
    }
}
