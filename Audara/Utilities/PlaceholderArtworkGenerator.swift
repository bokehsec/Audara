//
//  PlaceholderArtworkGenerator.swift
//  Audara
//
//  Generates deterministic, visually distinct placeholder artwork for
//  audiobooks that have no embedded cover art. The gradient and tint
//  are derived from a stable hash of the book's title + author, so
//  the same book always produces the same placeholder.
//
//  The output is a PNG Data blob that flows through the existing
//  ArtworkCache → PlayerViewModel → MediaPlayerManager pipeline
//  without any view-level branching.
//

import UIKit
import CoreData

enum PlaceholderArtworkGenerator {

    // MARK: - Public API

    /// Generates a 600×600 placeholder image as PNG data.
    /// Returns `nil` only if title and author are both empty/nil.
    static func generate(title: String?, author: String?) -> Data? {
        let seed = stableHash(title: title, author: author)
        let size = CGSize(width: 600, height: 600)
        let renderer = UIGraphicsImageRenderer(size: size)

        let image = renderer.image { context in
            drawGradient(in: context, size: size, seed: seed)
            drawBookIcon(in: context, size: size)
            drawTitleInitial(in: context, size: size, title: title)
        }

        return image.pngData()
    }

    /// Returns the two accent colors derived from the book's identity.
    /// Useful for previewing or matching UI tint without generating the full image.
    static func gradientColors(title: String?, author: String?) -> (UIColor, UIColor) {
        let seed = stableHash(title: title, author: author)
        return colorsFromSeed(seed)
    }

    /// Whether stored artwork is this generator's output. Byte equality covers the usual case;
    /// a PNG of the generator's exact pixel size covers placeholders drawn on another OS version.
    static func isPlaceholder(_ data: Data, title: String?, author: String?) -> Bool {
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
        guard data.prefix(4).elementsEqual(png) else { return false }
        if data == generate(title: title, author: author) { return true }
        guard let image = UIImage(data: data) else { return false }
        let side = 600 * UIGraphicsImageRendererFormat.preferred().scale
        return image.size.width * image.scale == side && image.size.height * image.scale == side
    }

    // MARK: - Migration (backfill existing nil-artwork books)

    /// One-time backfill: finds all audiobooks with nil artwork and generates
    /// a placeholder for each. Called from deferred startup so it doesn't
    /// block first-frame rendering. Returns the number of books updated.
    @MainActor
    static func backfillPlaceholderArtwork(in context: NSManagedObjectContext) -> Int {
        let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        request.predicate = NSPredicate(format: "artwork == nil")

        do {
            let books = try context.fetch(request)
            guard !books.isEmpty else { return 0 }

            var updated = 0
            for book in books {
                guard let placeholderData = generate(title: book.title, author: book.author) else { continue }
                book.artwork = placeholderData
                updated += 1
            }

            if updated > 0 {
                try context.save()
            }
            return updated
        } catch {
            #if DEBUG
            print("⚠️ PlaceholderArtworkGenerator.backfill failed: \(error)")
            #endif
            return 0
        }
    }

    // MARK: - Stable Hash (djb2)

    /// djb2 hash — deterministic across process launches, unlike `String.hashValue`.
    private static func stableHash(title: String?, author: String?) -> UInt64 {
        let combined = "\(title ?? "")|\(author ?? "")"
        var hash: UInt64 = 5381
        for byte in combined.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        return hash
    }

    // MARK: - Color Derivation

    private static func colorsFromSeed(_ seed: UInt64) -> (UIColor, UIColor) {
        // Derive two hues from the seed, ensuring they're at least 60° apart
        let hue1 = CGFloat(seed % 360) / 360.0
        let hue2 = CGFloat((seed / 360) % 360) / 360.0

        var adjustedHue2: CGFloat = hue2
        let minDistance: CGFloat = 60.0 / 360.0
        if abs(hue2 - hue1) < minDistance {
            adjustedHue2 = hue2 + minDistance
            if adjustedHue2 > 1.0 { adjustedHue2 -= 1.0 }
        }

        // Moderate saturation, deep brightness — rich but not garish
        let color1 = UIColor(hue: hue1, saturation: 0.55, brightness: 0.65, alpha: 1.0)
        let color2 = UIColor(hue: adjustedHue2, saturation: 0.45, brightness: 0.80, alpha: 1.0)

        return (color1, color2)
    }

    // MARK: - Drawing

    private static func drawGradient(in context: UIGraphicsImageRendererContext, size: CGSize, seed: UInt64) {
        let (color1, color2) = colorsFromSeed(seed)

        let cgColors = [color1.cgColor, color2.cgColor]
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let gradient = CGGradient(colorsSpace: colorSpace,
                                        colors: cgColors as CFArray,
                                        locations: [0.0, 1.0]) else { return }

        context.cgContext.drawLinearGradient(
            gradient,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: size.width, y: size.height),
            options: []
        )
    }

    private static func drawBookIcon(in context: UIGraphicsImageRendererContext, size: CGSize) {
        // Draw a "book.fill" SF Symbol centered on the canvas.
        // Fall back to a simple rectangle if the symbol isn't available.
        let iconSize = CGSize(width: size.width * 0.35, height: size.height * 0.35)
        let iconOrigin = CGPoint(x: (size.width - iconSize.width) / 2,
                                 y: (size.height - iconSize.height) / 2 - iconSize.height * 0.08)
        let iconRect = CGRect(origin: iconOrigin, size: iconSize)

        let symbolConfig = UIImage.SymbolConfiguration(pointSize: iconSize.width, weight: .light)
        if let symbolImage = UIImage(systemName: "book.fill", withConfiguration: symbolConfig) {
            // Tint the symbol white with slight transparency
            let tinted = symbolImage.withTintColor(.white.withAlphaComponent(0.85), renderingMode: .alwaysOriginal)
            tinted.draw(in: iconRect)
        } else {
            // Fallback: simple white rectangle
            UIColor.white.withAlphaComponent(0.85).setFill()
            context.cgContext.fill(iconRect)
        }
    }

    private static func drawTitleInitial(in context: UIGraphicsImageRendererContext, size: CGSize, title: String?) {
        guard let initial = title?.trimmingCharacters(in: .whitespacesAndNewlines).first else { return }

        let fontSize = size.width * 0.14
        let yPosition = size.height * 0.72

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center

        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: UIColor.white.withAlphaComponent(0.7),
            .paragraphStyle: paragraphStyle
        ]

        let text = String(initial).uppercased()
        let attributedString = NSAttributedString(string: text, attributes: attributes)
        let textSize = attributedString.size()
        let textRect = CGRect(x: (size.width - textSize.width) / 2,
                              y: yPosition,
                              width: textSize.width,
                              height: textSize.height)
        attributedString.draw(in: textRect)
    }
}
