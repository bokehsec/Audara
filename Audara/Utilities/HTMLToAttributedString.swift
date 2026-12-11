//
//  HTMLToAttributedString.swift
//  Audara
//
//  String extension for converting HTML content to AttributedString
//  Used for rendering podcast show notes from RSS feeds
//

import Foundation
import SwiftUI
import UIKit

extension String {

    /// Convert HTML string to SwiftUI AttributedString with a specific font size.
    /// Preserves bold/italic/paragraph structure while stripping hardcoded colours.
    /// - Parameter pointSize: The base font size to use. Defaults to 12 (caption2-equivalent).
    func htmlToAttributedString(pointSize: CGFloat = 12) -> AttributedString {
        let wrapped = """
        <html><head><meta charset="UTF-8">
        <style>body { font-family: -apple-system; font-size: \(Int(pointSize))px; }</style>
        </head><body>\(self)</body></html>
        """
        guard let wrappedData = wrapped.data(using: .utf8) else {
            return AttributedString(self)
        }

        do {
            let nsAttr = try NSAttributedString(
                data: wrappedData,
                options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue
                ],
                documentAttributes: nil
            )
            // Re-apply the target point size while preserving bold/italic traits,
            // then strip foreground colours so the view's environment colour applies.
            let mutable = NSMutableAttributedString(attributedString: nsAttr)
            mutable.enumerateAttribute(.font, in: NSRange(location: 0, length: mutable.length)) { value, range, _ in
                if let existingFont = value as? UIFont {
                    let newFont = existingFont.withSize(pointSize)
                    mutable.addAttribute(.font, value: newFont, range: range)
                }
            }
            mutable.removeAttribute(.foregroundColor, range: NSRange(location: 0, length: mutable.length))

            var attributed = AttributedString(mutable)
            // Also clear SwiftUI-layer foreground colour just in case.
            for run in attributed.runs {
                attributed[run.range].foregroundColor = nil
            }
            return attributed
        } catch {
            return AttributedString(strippingHTMLTags())
        }
    }

    /// Strip HTML tags and decode common entities — suitable for row previews
    /// where a short plain-text snippet is all that's needed.
    func strippingHTMLTags() -> String {
        replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
