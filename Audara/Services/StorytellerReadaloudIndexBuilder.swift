//
//  StorytellerReadaloudIndexBuilder.swift
//  Audara
//
//  ST-03R: builds the sentence clip index for a readaloud book.
//
//  The readaloud EPUB is fetched by explicit byte ranges (central directory, then only
//  the `*.smil` entries — tens of KB instead of hundreds of MB). Its audio files are named
//  `<track>-<segment>` (e.g. `00001-00007.mp4`), 1-based: segment N of original track T.
//  Each segment starts at the Nth chapter anchor of track T on the server timeline, so clip
//  times are placed per chapter and never accumulate drift (one Catch-22 chapter differs
//  from the original by 2.8 s). Verified live: docs/validation/2026-09-24-storyteller-api-contract.md.
//

import Foundation

enum StorytellerReadaloudError: Error, Equatable {
    case noMediaOverlays
    case unrecognizedAudioLayout(String)
    case segmentOverrun(String)
}

struct StorytellerSMILPar: Equatable {
    /// Text source resolved to the publication root, without fragment.
    let textHref: String
    let fragment: String
    /// Audio source resolved to the publication root.
    let audioHref: String
    let clipBegin: Double
    let clipEnd: Double
}

enum StorytellerReadaloudIndexBuilder {
    /// Allowed overrun of a segment's last clip past the next chapter anchor.
    static let overrunTolerance = 5.0

    // MARK: - Pure parsing and placement

    static func parseSMIL(_ xml: Data, path: String) -> [StorytellerSMILPar] {
        let delegate = SMILParserDelegate(path: path)
        let parser = XMLParser(data: xml)
        parser.delegate = delegate
        parser.parse()
        return delegate.pars
    }

    static func buildIndex(
        pars: [StorytellerSMILPar],
        map: StorytellerTrackMap,
        fingerprint: String
    ) throws -> StorytellerReadaloudIndex {
        guard !pars.isEmpty else { throw StorytellerReadaloudError.noMediaOverlays }
        let anchors = StorytellerTrackMapBuilder.chapterAnchors(for: map)
        let starts = map.serverStarts

        var segmentStart: [String: Double] = [:]
        var segmentLimit: [String: Double] = [:]
        for audio in orderedUnique(pars.map(\.audioHref)) {
            guard let (track, segment) = segmentNumbers(audio),
                  track >= 1, track <= anchors.count,
                  segment >= 1, segment <= anchors[track - 1].count else {
                throw StorytellerReadaloudError.unrecognizedAudioLayout(audio)
            }
            let trackAnchors = anchors[track - 1]
            let start = trackAnchors[segment - 1]
            let trackEnd = starts[track - 1] + map.tracks[track - 1].serverDuration
            segmentStart[audio] = start
            segmentLimit[audio] = (segment < trackAnchors.count ? trackAnchors[segment] : trackEnd) - start
        }

        var maxEnd: [String: Double] = [:]
        let clips = pars.map { par -> StorytellerReadaloudIndex.Clip in
            maxEnd[par.audioHref] = max(maxEnd[par.audioHref] ?? 0, par.clipEnd)
            let base = segmentStart[par.audioHref] ?? 0
            return .init(href: par.textHref, fragment: par.fragment,
                         serverBegin: base + par.clipBegin, serverEnd: base + par.clipEnd)
        }
        for (audio, end) in maxEnd where end > (segmentLimit[audio] ?? .infinity) + overrunTolerance {
            throw StorytellerReadaloudError.segmentOverrun(audio)
        }
        return StorytellerReadaloudIndex(fingerprint: fingerprint, clips: clips)
    }

    /// `Audio/00001-00007.mp4` → (1, 7).
    static func segmentNumbers(_ audioHref: String) -> (Int, Int)? {
        let stem = (audioHref as NSString).lastPathComponent
        let base = (stem as NSString).deletingPathExtension
        let parts = base.split(separator: "-")
        guard parts.count == 2, let track = Int(parts[0]), let segment = Int(parts[1]) else { return nil }
        return (track, segment)
    }

    static func resolve(_ relative: String, against filePath: String) -> String {
        var parts = filePath.split(separator: "/").map(String.init)
        parts.removeLast()
        for component in relative.split(separator: "/").map(String.init) {
            if component == ".." { if !parts.isEmpty { parts.removeLast() } }
            else if component != "." { parts.append(component) }
        }
        return parts.joined(separator: "/")
    }

    /// SMIL clock values: `12.5s`, `1500ms`, `h:mm:ss.fff`, `mm:ss`, or bare seconds.
    static func clockSeconds(_ raw: String?) -> Double? {
        guard var value = raw?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value.hasSuffix("ms") { return Double(value.dropLast(2)).map { $0 / 1000 } }
        if value.hasSuffix("s") { value.removeLast() }
        if value.hasSuffix("min") { return Double(value.dropLast(3)).map { $0 * 60 } }
        if value.hasSuffix("h") { return Double(value.dropLast()).map { $0 * 3600 } }
        let pieces = value.split(separator: ":").compactMap { Double($0) }
        guard !pieces.isEmpty, pieces.count == value.split(separator: ":").count else { return nil }
        return pieces.reduce(0) { $0 * 60 + $1 }
    }

    private static func orderedUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    // MARK: - Remote fetch

    /// Fetches the SMIL entries of the book's readaloud EPUB by byte range.
    static func fetchPars(client: StorytellerAPIClient, bookID: String) async throws -> [StorytellerSMILPar] {
        let probe = try await client.fileRange(bookID: bookID, format: .readaloud, range: 0...0)
        guard let total = probe.totalSize, total > 22 else { throw ZipError.notAZip }

        let tailLength = min(total, 1_048_576)
        var tailStart = total - tailLength
        var tail = try await client.fileRange(bookID: bookID, format: .readaloud, range: tailStart...(total - 1)).data
        let entries: [ZipEntry]
        do {
            entries = try ZipDirectory.entries(tail: tail, tailOffset: tailStart, totalSize: total)
        } catch ZipError.needsRange(let start, _) {
            tailStart = start
            tail = try await client.fileRange(bookID: bookID, format: .readaloud, range: start...(total - 1)).data
            entries = try ZipDirectory.entries(tail: tail, tailOffset: tailStart, totalSize: total)
        }

        let smils = entries.filter { $0.name.lowercased().hasSuffix(".smil") }
            .sorted { $0.localHeaderOffset < $1.localHeaderOffset }
        guard let first = smils.first, let last = smils.last else { throw StorytellerReadaloudError.noMediaOverlays }

        // SMIL files are written together; one contiguous read is usually ~200 KB.
        let spanEnd = min(total - 1, last.localHeaderOffset + 30 + 4096 + last.compressedSize)
        let span = spanEnd - first.localHeaderOffset
        var blobs: [(ZipEntry, Data)] = []
        if span <= 16 * 1_048_576 {
            let blob = try await client.fileRange(bookID: bookID, format: .readaloud, range: first.localHeaderOffset...spanEnd).data
            for entry in smils {
                let local = Int(entry.localHeaderOffset - first.localHeaderOffset)
                guard local + 30 <= blob.count else { throw ZipError.truncated }
                let headerLength = try ZipDirectory.localHeaderLength(blob.subdata(in: local..<(local + 30)))
                let payloadStart = local + headerLength
                let payloadEnd = payloadStart + Int(entry.compressedSize)
                guard payloadEnd <= blob.count else { throw ZipError.truncated }
                blobs.append((entry, blob.subdata(in: payloadStart..<payloadEnd)))
            }
        } else {
            for entry in smils {
                let end = min(total - 1, entry.localHeaderOffset + 30 + 4096 + entry.compressedSize)
                let chunk = try await client.fileRange(bookID: bookID, format: .readaloud, range: entry.localHeaderOffset...end).data
                let headerLength = try ZipDirectory.localHeaderLength(chunk.prefix(30))
                let payloadEnd = headerLength + Int(entry.compressedSize)
                guard payloadEnd <= chunk.count else { throw ZipError.truncated }
                blobs.append((entry, chunk.subdata(in: headerLength..<payloadEnd)))
            }
        }

        var pars: [StorytellerSMILPar] = []
        for (entry, payload) in blobs {
            let xml = try ZipDirectory.decode(payload, entry: entry)
            pars.append(contentsOf: parseSMIL(xml, path: entry.name))
        }
        return pars
    }
}

private final class SMILParserDelegate: NSObject, XMLParserDelegate {
    let path: String
    private(set) var pars: [StorytellerSMILPar] = []
    private var text: String?
    private var audio: (src: String, begin: Double, end: Double)?

    init(path: String) { self.path = path }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        switch localName(name) {
        case "par":
            text = nil; audio = nil
        case "text":
            text = attributes["src"]
        case "audio":
            if let src = attributes["src"],
               let begin = StorytellerReadaloudIndexBuilder.clockSeconds(attributes["clipBegin"] ?? "0"),
               let end = StorytellerReadaloudIndexBuilder.clockSeconds(attributes["clipEnd"]) {
                audio = (src, begin, end)
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard localName(name) == "par", let text, let audio else { return }
        let resolvedText = StorytellerReadaloudIndexBuilder.resolve(text, against: path)
        let pieces = resolvedText.split(separator: "#", maxSplits: 1).map(String.init)
        guard pieces.count == 2 else { return }
        pars.append(StorytellerSMILPar(
            textHref: pieces[0].removingPercentEncoding ?? pieces[0],
            fragment: pieces[1],
            audioHref: StorytellerReadaloudIndexBuilder.resolve(audio.src, against: path),
            clipBegin: audio.begin,
            clipEnd: audio.end
        ))
    }

    private func localName(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }
}
