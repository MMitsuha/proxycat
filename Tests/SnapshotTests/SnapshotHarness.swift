import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers

/// Offscreen golden-image rendering for SwiftUI views.
///
/// # How locales work here
///
/// The suite runs hosted inside the app (`TEST_HOST`), so `Bundle.main`
/// carries the compiled string catalog. Localized string resolution —
/// both `String(localized:bundle:.main)` and SwiftUI's
/// `Text(LocalizedStringKey)` — is locked to the language the host
/// process launched with; runtime `AppleLanguages` writes and
/// `.environment(\.locale, …)` do not move it. The launch language
/// comes from the app's own defaults domain, so snapshots run **once
/// per language**: `tools/snapshots.sh` presets that domain and invokes
/// `xcodebuild` per locale, and every test skips locales that do not
/// match the launch language.
///
/// Goldens live under `Tests/SnapshotTests/Goldens` and are committed
/// like any other test fixture. Set `PROXYCAT_UPDATE_SNAPSHOTS=1` to
/// rewrite them instead of comparing — for example after an intentional
/// layout change, or when a simulator-runtime update shifts font
/// rendering.
@MainActor
enum Snapshot {
    /// Per-channel tolerance and the maximum fraction of differing pixels
    /// a snapshot may show before it fails. The tolerance absorbs
    /// anti-aliasing drift between closely related OS builds; anything
    /// structural (truncation, overlap, reflow) moves far more pixels.
    nonisolated static let channelTolerance = 8
    nonisolated static let maxDiffFraction = 0.01

    nonisolated static var isUpdating: Bool {
        if ProcessInfo.processInfo.environment["PROXYCAT_UPDATE_SNAPSHOTS"] == "1" {
            return true
        }
        // Simulator test processes do not inherit the calling shell's
        // environment, so tools/snapshots.sh drops this marker file next
        // to the sources instead.
        let marker = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent(".update-goldens")
        return FileManager.default.fileExists(atPath: marker.path)
    }

    /// The languages the app ships. Each snapshot run processes exactly
    /// the one language the host launched with; `tools/snapshots.sh`
    /// loops the rest.
    nonisolated static let locales = ["en", "zh-Hans", "ja", "ru", "ar"]

    /// The language the host app launched with. Every snapshot run only
    /// processes the locale matching this value.
    nonisolated static let launchLanguage: String = {
        let preferred = Bundle.main.preferredLocalizations.first ?? "en"
        // Device languages can carry a region tag ("zh-Hans-CN"); match
        // the shipped locale by longest-prefix on the script subtag.
        for locale in locales where preferred == locale || preferred.hasPrefix(locale + "-") {
            return locale
        }
        return preferred
    }()

    /// True when the current run should compare/record `locale`.
    nonisolated static func isActive(locale: String) -> Bool {
        locale == launchLanguage
    }

    // MARK: - Rendering

    /// Renders `content` at a fixed size for the given locale, with
    /// right-to-left layout for Arabic. The locale drives layout direction
    /// and any environment-locale-sensitive formatting; the actual string
    /// resolution follows the launch language (see the type documentation).
    static func render<V: View>(
        locale: String = "en",
        size: CGSize = CGSize(width: 390, height: 720),
        scale: CGFloat = 2,
        @ViewBuilder content: () -> V
    ) -> CGImage {
        let view = content()
            .frame(width: size.width, height: size.height)
            .environment(\.locale, Locale(identifier: locale))
            .environment(\.layoutDirection, locale == "ar" ? .rightToLeft : .leftToRight)
            // Pin the appearance and dynamic type so goldens do not depend
            // on the simulator's theme or text-size settings.
            .environment(\.colorScheme, .light)
            .environment(\.sizeCategory, .medium)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        guard let image = renderer.cgImage else {
            fatalError("ImageRenderer produced no CGImage for locale \(locale)")
        }
        return image
    }

    // MARK: - Golden comparison

    struct Comparison: Equatable {
        var passed: Bool
        var diffFraction: Double
        var sizeMismatch: Bool
    }

    nonisolated static func compare(_ candidate: CGImage, _ reference: CGImage) -> Comparison {
        guard candidate.width == reference.width, candidate.height == reference.height else {
            return Comparison(passed: false, diffFraction: 1, sizeMismatch: true)
        }
        let left = rgbaBuffer(candidate)
        let right = rgbaBuffer(reference)
        var different = 0
        var index = 0
        while index < left.count {
            var differs = false
            for channel in 0..<3
            where abs(Int(left[index + channel]) - Int(right[index + channel])) > channelTolerance {
                differs = true
                break
            }
            if differs { different += 1 }
            index += 4
        }
        let fraction = Double(different) / Double(candidate.width * candidate.height)
        return Comparison(passed: fraction <= maxDiffFraction, diffFraction: fraction, sizeMismatch: false)
    }

    /// Flattens onto white and returns raw RGBA bytes so the comparison is
    /// independent of how the renderer blended transparency.
    nonisolated private static func rgbaBuffer(_ image: CGImage) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(
            data: &data,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let rectangle = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(rectangle)
        context.draw(image, in: rectangle)
        return data
    }

    /// Writes `image` flattened onto white. Goldens stay opaque so they
    /// read correctly outside the test process and never depend on how a
    /// viewer blends transparency.
    static func writePNG(_ image: CGImage, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else {
            throw SnapshotError.unwritable(url)
        }
        CGImageDestinationAddImage(destination, flattenedOnWhite(image), nil)
        guard CGImageDestinationFinalize(destination) else {
            throw SnapshotError.unwritable(url)
        }
    }

    /// Flattens `image` onto an opaque white background so the PNG does not
    /// depend on how a viewer blends transparency.
    nonisolated static func flattenedOnWhite(_ image: CGImage) -> CGImage {
        var data = [UInt8](repeating: 255, count: image.width * image.height * 4)
        let context = CGContext(
            data: &data,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let rectangle = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(rectangle)
        context.draw(image, in: rectangle)
        return context.makeImage() ?? image
    }

    static func loadPNG(_ url: URL) throws -> CGImage? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard
            let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw SnapshotError.unreadable(url)
        }
        return image
    }

    enum SnapshotError: Error {
        case unwritable(URL)
        case unreadable(URL)
    }

    // MARK: - Snapshot assertions

    /// Renders `content`, compares against the golden for `name`/`locale`,
    /// and records a new golden when none exists or when updating. Locales
    /// other than the launch language are skipped: this run cannot render
    /// them (see the type documentation), and `tools/snapshots.sh` runs
    /// one launch per locale.
    static func assertSnapshot<V: View>(
        named name: String,
        locale: String = "en",
        size: CGSize = CGSize(width: 390, height: 720),
        file: StaticString = #filePath,
        @ViewBuilder content: () -> V
    ) throws {
        guard isActive(locale: locale) else { return }
        let image = render(locale: locale, size: size, content: content)
        let golden = goldenURL(named: name, locale: locale, file: file)
        if isUpdating {
            try writePNG(image, to: golden)
            return
        }
        guard let reference = try loadPNG(golden) else {
            try writePNG(image, to: golden)
            Issue.record(
                """
                Missing golden \(golden.lastPathComponent); recorded the current render. \
                Review the image and commit it, or re-record via tools/snapshots.sh with \
                PROXYCAT_UPDATE_SNAPSHOTS=1.
                """
            )
            return
        }
        // A view that renders differently on two passes would make the
        // golden meaningless; surface that instead of a mystery mismatch.
        let second = render(locale: locale, size: size, content: content)
        let stability = compare(image, second)
        guard stability.passed else {
            Issue.record(
                """
                Snapshot \(name) (\(locale)) is not deterministic: two identical renders \
                differ by \(String(format: "%.2f", stability.diffFraction * 100))% of pixels.
                """
            )
            return
        }
        let comparison = compare(image, reference)
        #expect(
            comparison.passed,
            """
            Snapshot \(name) (\(locale)) differs from the golden by \
            \(String(format: "%.2f", comparison.diffFraction * 100))% of pixels\
            \(comparison.sizeMismatch ? " (size mismatch)" : ""). \
            Review Tests/SnapshotTests/Goldens; re-record via tools/snapshots.sh with \
            PROXYCAT_UPDATE_SNAPSHOTS=1 if the change is intentional.
            """
        )
    }

    static func goldenURL(named name: String, locale: String, file: StaticString) -> URL {
        URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()
            .appendingPathComponent("Goldens", isDirectory: true)
            .appendingPathComponent("\(name).\(locale).png")
    }
}
