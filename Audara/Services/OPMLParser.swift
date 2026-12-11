//
//  OPMLParser.swift
//  Audara
//
//  OPML (Outline Processor Markup Language) parser for podcast feed import
//

import Foundation

/// Represents a podcast feed from OPML
struct OPMLFeed {
    let title: String?
    let xmlUrl: String  // RSS feed URL
    let htmlUrl: String? // Website URL
    let description: String?
    let type: String?
}

/// Parser for OPML podcast subscription files
class OPMLParser: NSObject {

    // MARK: - Public Methods

    /// Parse OPML data and extract podcast feeds
    /// - Parameter data: OPML file data
    /// - Returns: Array of OPMLFeed objects
    /// - Throws: OPMLParserError if parsing fails
    func parse(_ data: Data) throws -> [OPMLFeed] {
        let parser = XMLParser(data: data)
        let delegate = OPMLParserDelegate()
        parser.delegate = delegate

        guard parser.parse() else {
            if let error = parser.parserError {
                throw OPMLParserError.xmlParsingFailed(error)
            }
            throw OPMLParserError.invalidFormat
        }

        guard !delegate.feeds.isEmpty else {
            throw OPMLParserError.noFeedsFound
        }

        return delegate.feeds
    }
}

// MARK: - Parser Delegate

private class OPMLParserDelegate: NSObject, XMLParserDelegate {

    var feeds: [OPMLFeed] = []
    private var currentElement = ""

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName

        // OPML outline elements contain feed information
        if elementName == "outline" {
            // Check if this is a feed outline (has xmlUrl attribute)
            if let xmlUrl = attributeDict["xmlUrl"], !xmlUrl.isEmpty {
                if let type = attributeDict["type"]?.lowercased(),
                   !type.isEmpty,
                   type != "rss" {
                    return
                }

                let trimmedURL = xmlUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let url = URL(string: trimmedURL),
                      let scheme = url.scheme?.lowercased(),
                      ["http", "https"].contains(scheme) else {
                    return
                }

                let feed = OPMLFeed(
                    title: attributeDict["text"] ?? attributeDict["title"],
                    xmlUrl: trimmedURL,
                    htmlUrl: attributeDict["htmlUrl"],
                    description: attributeDict["description"],
                    type: attributeDict["type"]
                )
                feeds.append(feed)
            }
            // Some OPML files nest feeds in category outlines
            // We handle this by processing all outline elements recursively
        }
    }
}

// MARK: - Errors

enum OPMLParserError: LocalizedError {
    case xmlParsingFailed(Error)
    case invalidFormat
    case noFeedsFound

    var errorDescription: String? {
        switch self {
        case .xmlParsingFailed(let error):
            return "Failed to parse OPML file: \(error.localizedDescription)"
        case .invalidFormat:
            return "Invalid OPML file format"
        case .noFeedsFound:
            return "No podcast feeds found in OPML file"
        }
    }
}
