//
//  OPMLWriter.swift
//  Audara
//
//  Serialises podcast subscriptions to OPML 2.0 for portable backup/export.
//  Counterpart to OPMLParser (import). Deliberately dependency-free and
//  synchronous so it is trivially unit-testable without Core Data or iCloud.
//

import Foundation

enum OPMLWriter {

    /// Builds an OPML 2.0 document listing the supplied podcast subscriptions.
    ///
    /// Only `feedURL` and `title` are required by consumers; everything else is
    /// emitted as optional attributes when present. Feeds without a usable
    /// http(s) `feedURL` are skipped — an outline without `xmlUrl` is useless to
    /// any importer, including our own `OPMLParser`.
    ///
    /// - Parameters:
    ///   - podcasts: Subscriptions to include, in the order supplied.
    ///   - title: Head title for the document.
    ///   - dateCreated: Head `dateCreated`, RFC 822 formatted.
    /// - Returns: A complete OPML document as a UTF-8 `String`.
    static func makeOPML(
        podcasts: [ExportedPodcast],
        title: String = "Audara Subscriptions",
        dateCreated: Date = Date()
    ) -> String {
        var lines: [String] = []
        lines.append(#"<?xml version="1.0" encoding="UTF-8"?>"#)
        lines.append(#"<opml version="2.0">"#)
        lines.append("  <head>")
        lines.append("    <title>\(escape(title))</title>")
        lines.append("    <dateCreated>\(rfc822.string(from: dateCreated))</dateCreated>")
        lines.append("  </head>")
        lines.append("  <body>")

        for podcast in podcasts {
            guard let outline = outlineElement(for: podcast) else { continue }
            lines.append("    \(outline)")
        }

        lines.append("  </body>")
        lines.append("</opml>")
        // Trailing newline: POSIX convention, and some OPML consumers are picky.
        return lines.joined(separator: "\n") + "\n"
    }

    /// Convenience: UTF-8 encoded form of `makeOPML`, ready to write to disk.
    static func makeOPMLData(
        podcasts: [ExportedPodcast],
        title: String = "Audara Subscriptions",
        dateCreated: Date = Date()
    ) -> Data {
        Data(makeOPML(podcasts: podcasts, title: title, dateCreated: dateCreated).utf8)
    }

    // MARK: - Internals

    /// Emits a single `<outline>` element, or nil when the feed URL is unusable.
    private static func outlineElement(for podcast: ExportedPodcast) -> String? {
        guard let feedURL = normalisedFeedURL(podcast.feedURL) else { return nil }

        // `text` is the OPML-required display attribute; `title` is emitted
        // alongside it for readers that prefer it. OPMLParser reads `text` first.
        var attributes: [(String, String)] = [
            ("type", "rss"),
            ("text", podcast.title),
            ("title", podcast.title),
            ("xmlUrl", feedURL)
        ]

        if let author = podcast.author, !author.isEmpty {
            attributes.append(("audara:author", author))
        }
        if let description = podcast.description, !description.isEmpty {
            attributes.append(("description", description))
        }
        if let category = podcast.category, !category.isEmpty {
            attributes.append(("category", category))
        }
        if let language = podcast.language, !language.isEmpty {
            attributes.append(("language", language))
        }

        let rendered = attributes
            .map { "\($0.0)=\"\(escape($0.1))\"" }
            .joined(separator: " ")
        return "<outline \(rendered)/>"
    }

    /// Mirrors `OPMLParser`'s acceptance rules so a round-trip is lossless:
    /// trimmed, absolute, and http(s) only.
    private static func normalisedFeedURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme) else {
            return nil
        }
        return trimmed
    }

    /// Escapes the five XML predefined entities. Ampersand must be replaced
    /// first, otherwise it double-escapes the entities introduced below it.
    private static func escape(_ value: String) -> String {
        var escaped = value.replacingOccurrences(of: "&", with: "&amp;")
        escaped = escaped.replacingOccurrences(of: "<", with: "&lt;")
        escaped = escaped.replacingOccurrences(of: ">", with: "&gt;")
        escaped = escaped.replacingOccurrences(of: "\"", with: "&quot;")
        escaped = escaped.replacingOccurrences(of: "'", with: "&apos;")
        // Control characters are illegal in XML 1.0 even when escaped; strip
        // them rather than emit a document that fails to parse. Tab, newline
        // and carriage return are legal and preserved.
        return escaped.filter { character in
            guard let ascii = character.unicodeScalars.first?.value,
                  character.unicodeScalars.count == 1 else { return true }
            if ascii == 0x09 || ascii == 0x0A || ascii == 0x0D { return true }
            return ascii >= 0x20
        }
    }

    /// RFC 822 date, as specified for OPML head elements. Fixed POSIX locale so
    /// output does not vary with the user's region.
    private static let rfc822: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter
    }()
}
