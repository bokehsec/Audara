import XCTest
@testable import Audara

/// ST-03 / ST-03R: position mapping against recorded live data.
final class StorytellerPositionMapperTests: XCTestCase {

    // MARK: - Maps built from live fixtures

    /// Hatchet: three MP3 parts, readaloud aligned 1:1 with the original files.
    private func hatchetMap(localDurations: [Double]? = nil) throws -> StorytellerTrackMap {
        let tracks: [(href: String, type: String, duration: Double)] = [
            ("Hatchet-Part01.mp3", "audio/mpeg", 4552.061625),
            ("Hatchet-Part02.mp3", "audio/mpeg", 4440.179256),
            ("Hatchet-Part03.mp3", "audio/mpeg", 4346.713125)
        ]
        return try StorytellerTrackMapBuilder.build(
            fingerprint: "d:3:106841680:4060638359018973871",
            packageTracks: tracks,
            localDurations: localDurations ?? tracks.map(\.duration),
            packageChapters: [("Track 1", "Hatchet-Part01.mp3", 0), ("Track 2", "Hatchet-Part02.mp3", 0), ("Track 3", "Hatchet-Part03.mp3", 0)],
            listenManifest: nil
        )
    }

    private func hatchetPars() -> [StorytellerSMILPar] {
        // From readaloud-smil.hatchet-excerpt.json (index_split_006.smil).
        let rows: [(String, Double, Double)] = [
            ("id121-s33", 2172.530, 2173.890),
            ("id121-s34", 2173.890, 2179.930),
            ("id121-s35", 2179.930, 2181.840)
        ]
        var pars = rows.map { StorytellerSMILPar(textHref: "index_split_006.html", fragment: $0.0,
                                                 audioHref: "Audio/00001-00001.mp3", clipBegin: $0.1, clipEnd: $0.2) }
        pars.append(StorytellerSMILPar(textHref: "index_split_022.html", fragment: "id15-s27",
                                       audioHref: "Audio/00003-00001.mp3", clipBegin: 4300.770, clipEnd: 4346.697))
        return pars
    }

    /// The Churn / Catch-22 shape: one M4B with chapters.
    private func singleFileChapteredMap(localDuration: Double = 8287.480454) throws -> StorytellerTrackMap {
        let manifest = StorytellerListenManifest(readingOrder: [
            .init(href: "00000-00001.mp3", type: "audio/mpeg", title: "001", duration: 32.065, size: nil),
            .init(href: "00001-00001.mp3", type: "audio/mpeg", title: "002", duration: 4147.873, size: nil),
            .init(href: "00002-00001.mp3", type: "audio/mpeg", title: "003", duration: 3996.293, size: nil),
            .init(href: "00003-00001.mp3", type: "audio/mpeg", title: "004", duration: 111.249454, size: nil)
        ], toc: nil)
        return try StorytellerTrackMapBuilder.build(
            fingerprint: "d:1:34972949:5224248769565582166",
            packageTracks: [("3.5 - The Churn.m4b", "audio/mp4", 8287.480454)],
            localDurations: [localDuration],
            packageChapters: [("001", "3.5 - The Churn.m4b", 0), ("002", "3.5 - The Churn.m4b", 32.065),
                              ("003", "3.5 - The Churn.m4b", 4179.938), ("004", "3.5 - The Churn.m4b", 8176.231)],
            listenManifest: manifest
        )
    }

    // MARK: - Audio locators

    func testMobileAudioLocatorRoundTrip() throws {
        let mapper = StorytellerPositionMapper(map: try hatchetMap())
        for local in [0.0, 1.5, 4552.0, 4552.061625, 4600.0, 9000.0, 13_338.9] {
            let locator = try XCTUnwrap(mapper.locator(forLocalSeconds: local))
            XCTAssertEqual(mapper.localSeconds(for: locator).seconds ?? -1, local, accuracy: 0.002, "at \(local)")
        }
    }

    func testTrackBoundaryGoesToNextTrack() throws {
        let map = try hatchetMap()
        let mapper = StorytellerPositionMapper(map: map)
        let before = try XCTUnwrap(mapper.locator(forLocalSeconds: 4552.0))
        let at = try XCTUnwrap(mapper.locator(forLocalSeconds: 4552.061625))
        XCTAssertEqual(before.href, "Hatchet-Part01.mp3")
        XCTAssertEqual(at.href, "Hatchet-Part02.mp3")
        XCTAssertEqual(at.timeFragmentSeconds, 0)
    }

    func testLocalDurationsDifferingFromServerAreRespected() throws {
        // AVFoundation measured part 1 as 2 s longer than the server did.
        let map = try hatchetMap(localDurations: [4554.061625, 4440.179256, 4346.713125])
        let mapper = StorytellerPositionMapper(map: map)
        let locator = StorytellerLocator(href: "Hatchet-Part02.mp3", type: "audio/mpeg", title: nil,
                                         locations: .init(fragments: ["t=10"], progression: nil, totalProgression: nil))
        guard case .exact(let seconds) = mapper.localSeconds(for: locator) else { return XCTFail("expected exact") }
        XCTAssertEqual(seconds, 4564.061625, accuracy: 0.0001)
    }

    func testRecordedTestLocatorFromLiveServer() throws {
        // Written to Mark Twain Disc 1 during validation (25%, track 1).
        let map = try StorytellerTrackMapBuilder.build(
            fingerprint: "d:4", packageTracks: [
                ("Mark Twain Audio Collection (Disc 1) - 01 - The Boys' Ambition.mp3", "audio/mpeg", 1721.6),
                ("Mark Twain Audio Collection (Disc 1) - 02 - Completing My Ed.mp3", "audio/mpeg", 562.626667)
            ],
            localDurations: [1721.6, 562.626667], packageChapters: [], listenManifest: nil)
        let locator = StorytellerLocator(
            href: "Mark%20Twain%20Audio%20Collection%20(Disc%201)%20-%2001%20-%20The%20Boys'%20Ambition.mp3",
            type: "audio/mpeg", title: "Track 01",
            locations: .init(fragments: ["t=1089.28333325"], progression: 0.6327, totalProgression: 0.25))
        XCTAssertEqual(StorytellerPositionMapper(map: map).localSeconds(for: locator).seconds ?? 0, 1089.28333325, accuracy: 0.0001)
    }

    func testProgressionFallbackWhenNoTimeFragment() throws {
        let mapper = StorytellerPositionMapper(map: try hatchetMap())
        let locator = StorytellerLocator(href: "Hatchet-Part03.mp3", type: "audio/mpeg", title: nil,
                                         locations: .init(fragments: [], progression: 0.5, totalProgression: nil))
        XCTAssertEqual(mapper.localSeconds(for: locator).seconds ?? 0, 4552.061625 + 4440.179256 + 4346.713125 / 2, accuracy: 0.001)
    }

    func testWebPlayerGeneratedChapterTrackMapsIntoSingleFile() throws {
        let mapper = StorytellerPositionMapper(map: try singleFileChapteredMap())
        let locator = StorytellerLocator(href: "00001-00001.mp3", type: "audio/mpeg", title: "002",
                                         locations: .init(fragments: ["t=10"], progression: nil, totalProgression: nil))
        XCTAssertEqual(mapper.localSeconds(for: locator).seconds ?? 0, 42.065, accuracy: 0.001)
        // Audara always writes the original file.
        XCTAssertEqual(mapper.locator(forLocalSeconds: 42.065)?.href, "3.5 - The Churn.m4b")
    }

    func testSingleFileChaptersComeFromListenManifest() throws {
        let manifest = StorytellerListenManifest(readingOrder: [
            .init(href: "00000-00001.mp3", type: "audio/mpeg", title: "One", duration: 30, size: nil),
            .init(href: "00001-00001.mp3", type: "audio/mpeg", title: "Two", duration: 70, size: nil)
        ], toc: [
            .init(href: "00000-00001.mp3#t=0", type: nil, title: "One", duration: nil, size: nil),
            .init(href: "00001-00001.mp3#t=2", type: nil, title: "Two", duration: nil, size: nil)
        ])
        let map = try StorytellerTrackMapBuilder.build(
            fingerprint: "d:1", packageTracks: [("original.m4b", "audio/mp4", 100)],
            localDurations: [100], packageChapters: [], listenManifest: manifest)
        XCTAssertEqual(map.chapters.map(\.title), ["One", "Two"])
        XCTAssertEqual(map.chapters.map(\.serverStart), [0, 32])
    }

    func testUnknownHrefFallsBackToApproximateProportion() throws {
        let mapper = StorytellerPositionMapper(map: try hatchetMap())
        let locator = StorytellerLocator(href: "missing.mp3", type: "audio/mpeg", title: nil,
                                         locations: .init(fragments: ["t=5"], progression: nil, totalProgression: 0.5))
        guard case .approximate(let seconds) = mapper.localSeconds(for: locator) else { return XCTFail("expected approximate") }
        XCTAssertEqual(seconds, 13_338.954006 / 2, accuracy: 0.01)
    }

    func testInvalidValuesAreRejected() throws {
        let mapper = StorytellerPositionMapper(map: try hatchetMap())
        let nan = StorytellerLocator(href: "Hatchet-Part01.mp3", type: "audio/mpeg", title: nil,
                                     locations: .init(fragments: ["t=nan"], progression: nil, totalProgression: nil))
        XCTAssertEqual(mapper.localSeconds(for: nan), .unmappable(.invalidValue))
        let nothing = StorytellerLocator(href: "x", type: "text/plain", title: nil, locations: nil)
        XCTAssertEqual(mapper.localSeconds(for: nothing), .unmappable(.unknownHref))
        XCTAssertNil(mapper.locator(forLocalSeconds: .infinity))
    }

    func testCompletionWritesEndOfBookNotZero() throws {
        let mapper = StorytellerPositionMapper(map: try hatchetMap())
        let locator = try XCTUnwrap(mapper.locator(forLocalSeconds: 0, completion: true))
        XCTAssertEqual(locator.href, "Hatchet-Part03.mp3")
        XCTAssertEqual(locator.locations?.totalProgression, 1.0)
        XCTAssertEqual(locator.timeFragmentSeconds ?? 0, 4346.713, accuracy: 0.001)
    }

    func testTotalProgressionCrossesNinetyEightPercentAtTheRightPoint() throws {
        let mapper = StorytellerPositionMapper(map: try hatchetMap())
        let total = 13_338.954006
        XCTAssertLessThan(try XCTUnwrap(mapper.locator(forLocalSeconds: total * 0.979)?.locations?.totalProgression), 0.98)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(mapper.locator(forLocalSeconds: total * 0.981)?.locations?.totalProgression), 0.98)
    }

    // MARK: - Readaloud

    func testHatchetStoredSentenceResolvesToVerifiedTime() throws {
        var map = try hatchetMap()
        map.readaloud = try StorytellerReadaloudIndexBuilder.buildIndex(pars: hatchetPars(), map: map, fingerprint: "f:1")
        let mapper = StorytellerPositionMapper(map: map)
        // The real stored position on the server (validation report §8).
        let stored = StorytellerLocator(href: "index_split_006.html", type: "application/xhtml+xml", title: nil,
                                        locations: .init(fragments: ["id121-s34"], progression: 0.2018, totalProgression: 0.1672))
        XCTAssertEqual(mapper.localSeconds(for: stored), .exact(2173.89))
    }

    func testOutgoingReadaloudLocatorNamesThePlayingSentence() throws {
        var map = try hatchetMap()
        map.readaloud = try StorytellerReadaloudIndexBuilder.buildIndex(pars: hatchetPars(), map: map, fingerprint: "f:1")
        let locator = try XCTUnwrap(StorytellerPositionMapper(map: map).locator(forLocalSeconds: 2175.0))
        XCTAssertEqual(locator.href, "index_split_006.html")
        XCTAssertEqual(locator.type, "application/xhtml+xml")
        XCTAssertEqual(locator.locations?.fragments, ["id121-s34"])
    }

    func testReadaloudSegmentsInThirdTrackPlaceOnGlobalTimeline() throws {
        var map = try hatchetMap()
        map.readaloud = try StorytellerReadaloudIndexBuilder.buildIndex(pars: hatchetPars(), map: map, fingerprint: "f:1")
        let last = try XCTUnwrap(map.readaloud?.clips.last)
        XCTAssertEqual(last.serverBegin, 4552.061625 + 4440.179256 + 4300.77, accuracy: 0.001)
    }

    func testCatch22StyleChapterSegmentsAnchorPerChapter() throws {
        // Single M4B: readaloud file 00001-00003 is chapter index 2 (starts at 4179.938).
        let map = try singleFileChapteredMap()
        let pars = [
            StorytellerSMILPar(textHref: "OEBPS/part3.xhtml", fragment: "part3-s0", audioHref: "Audio/00001-00003.mp4", clipBegin: 0, clipEnd: 4),
            StorytellerSMILPar(textHref: "OEBPS/part3.xhtml", fragment: "part3-s1", audioHref: "Audio/00001-00003.mp4", clipBegin: 4, clipEnd: 3998.5)
        ]
        let index = try StorytellerReadaloudIndexBuilder.buildIndex(pars: pars, map: map, fingerprint: "f")
        XCTAssertEqual(index.clips[1].serverBegin, 4179.938 + 4, accuracy: 0.001)
    }

    func testSegmentOverrunBeyondToleranceIsRejected() throws {
        let map = try singleFileChapteredMap()
        let pars = [StorytellerSMILPar(textHref: "a.xhtml", fragment: "s0", audioHref: "Audio/00001-00001.mp4", clipBegin: 0, clipEnd: 60)]
        // Chapter 001 is 32 s long; a 60 s clip means the layout assumption is wrong.
        XCTAssertThrowsError(try StorytellerReadaloudIndexBuilder.buildIndex(pars: pars, map: map, fingerprint: "f")) {
            XCTAssertEqual($0 as? StorytellerReadaloudError, .segmentOverrun("Audio/00001-00001.mp4"))
        }
    }

    func testUnrecognizedAudioNamingIsRejected() throws {
        let pars = [StorytellerSMILPar(textHref: "a.xhtml", fragment: "s0", audioHref: "Audio/chapter1.mp3", clipBegin: 0, clipEnd: 1)]
        XCTAssertThrowsError(try StorytellerReadaloudIndexBuilder.buildIndex(pars: pars, map: try hatchetMap(), fingerprint: "f"))
    }

    func testTextLocatorWithoutSentenceIsApproximate() throws {
        var map = try hatchetMap()
        map.readaloud = try StorytellerReadaloudIndexBuilder.buildIndex(pars: hatchetPars(), map: map, fingerprint: "f:1")
        let locator = StorytellerLocator(href: "index_split_006.html", type: "application/xhtml+xml", title: nil,
                                         locations: .init(fragments: [], progression: 0.0, totalProgression: 0.16, position: 5))
        XCTAssertEqual(StorytellerPositionMapper(map: map).localSeconds(for: locator), .approximate(2172.53))
    }

    func testSMILParsingResolvesPathsAndClockValues() throws {
        let xml = """
        <smil xmlns="http://www.w3.org/ns/SMIL" version="3.0"><body><seq>
          <par id="p1"><text src="../index_split_006.html#id121-s34"/><audio src="../Audio/00001-00001.mp3" clipBegin="2173.890s" clipEnd="2179.930s"/></par>
          <par id="p2"><text src="../OEBPS/part%2025.xhtml#s1"/><audio src="../Audio/00001-00002.mp4" clipBegin="0:01:00.5" clipEnd="61500ms"/></par>
        </seq></body></smil>
        """
        let pars = StorytellerReadaloudIndexBuilder.parseSMIL(Data(xml.utf8), path: "MediaOverlays/index_split_006.smil")
        XCTAssertEqual(pars.count, 2)
        XCTAssertEqual(pars[0], StorytellerSMILPar(textHref: "index_split_006.html", fragment: "id121-s34",
                                                  audioHref: "Audio/00001-00001.mp3", clipBegin: 2173.89, clipEnd: 2179.93))
        XCTAssertEqual(pars[1].textHref, "OEBPS/part 25.xhtml")
        XCTAssertEqual(pars[1].clipBegin, 60.5, accuracy: 0.0001)
        XCTAssertEqual(pars[1].clipEnd, 61.5, accuracy: 0.0001)
    }

    func testTrackMapSurvivesJSONRoundTrip() throws {
        var map = try singleFileChapteredMap()
        map.readaloud = StorytellerReadaloudIndex(fingerprint: "f", clips: [.init(href: "a.xhtml", fragment: "s", serverBegin: 1, serverEnd: 2)])
        let decoded = try JSONDecoder().decode(StorytellerTrackMap.self, from: JSONEncoder().encode(map))
        XCTAssertEqual(decoded, map)
        XCTAssertEqual(decoded.alternateTracks.count, 4)
    }

    // MARK: - ZIP

    func testZipCentralDirectoryAndStoredAndDeflatedEntries() throws {
        let zip = try Self.makeZip([("manifest.json", Data("{\"a\":1}".utf8)), ("Audio/one.mp3", Data(repeating: 7, count: 1000))])
        let entries = try ZipDirectory.entries(tail: zip, tailOffset: 0, totalSize: Int64(zip.count))
        XCTAssertEqual(entries.map(\.name), ["manifest.json", "Audio/one.mp3"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).zip")
        try zip.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let reader = try ZipFileReader(url: url)
        XCTAssertEqual(try reader.data(for: reader.entries[0]), Data("{\"a\":1}".utf8))
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: out) }
        try reader.extract(reader.entries[1], to: out)
        XCTAssertEqual(try Data(contentsOf: out), Data(repeating: 7, count: 1000))
    }

    func testZipRejectsTraversalAndDetectsCorruption() throws {
        XCTAssertThrowsError(try ZipDirectory.safeRelativePath(.init(name: "../evil.mp3", method: 0, crc32: 0, compressedSize: 0,
                                                                     uncompressedSize: 0, localHeaderOffset: 0, isSymlink: false)))
        XCTAssertThrowsError(try ZipDirectory.safeRelativePath(.init(name: "/abs.mp3", method: 0, crc32: 0, compressedSize: 0,
                                                                     uncompressedSize: 0, localHeaderOffset: 0, isSymlink: false)))
        XCTAssertThrowsError(try ZipDirectory.safeRelativePath(.init(name: "link", method: 0, crc32: 0, compressedSize: 0,
                                                                     uncompressedSize: 0, localHeaderOffset: 0, isSymlink: true)))
        let zip = try Self.makeZip([("m.json", Data("{}".utf8)), ("a.mp3", Data(repeating: 1, count: 100))])
        let entry = try ZipDirectory.entries(tail: zip, tailOffset: 0, totalSize: Int64(zip.count))[1]
        let start = Int(entry.localHeaderOffset)
        let payloadStart = start + (try ZipDirectory.localHeaderLength(zip.subdata(in: start..<(start + 30))))
        var payload = zip.subdata(in: payloadStart..<(payloadStart + 100))
        XCTAssertEqual(try ZipDirectory.decode(payload, entry: entry), Data(repeating: 1, count: 100))
        payload[10] ^= 0xFF
        XCTAssertThrowsError(try ZipDirectory.decode(payload, entry: entry)) {
            XCTAssertEqual($0 as? ZipError, .crcMismatch("a.mp3"))
        }
    }

    func testZipNeedsRangeWhenDirectoryIsOutsideTail() throws {
        let zip = try Self.makeZip([("a.mp3", Data(repeating: 1, count: 5000))])
        let tailStart = zip.count - 30
        XCTAssertThrowsError(try ZipDirectory.entries(tail: zip.subdata(in: tailStart..<zip.count), tailOffset: Int64(tailStart), totalSize: Int64(zip.count))) {
            guard case ZipError.needsRange = $0 else { return XCTFail("unexpected \($0)") }
        }
    }

    func testCRC32KnownValue() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
    }

    /// Writes a minimal ZIP: first entry deflated, others stored.
    static func makeZip(_ files: [(String, Data)]) throws -> Data {
        var out = Data()
        var central = Data()
        func u16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
        func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        for (i, (name, data)) in files.enumerated() {
            let method = i == 0 ? 8 : 0
            let payload: Data = method == 8 ? (try (data as NSData).compressed(using: .zlib) as Data) : data
            let crc = CRC32.checksum(data)
            let offset = UInt32(out.count)
            let nameData = Data(name.utf8)
            let sizes: [Data] = [u32(crc), u32(UInt32(payload.count)), u32(UInt32(data.count))]

            var local = Data()
            for part in [u32(0x04034b50), u16(20), u16(0), u16(method), u16(0), u16(0)] { local.append(part) }
            for part in sizes { local.append(part) }
            for part in [u16(nameData.count), u16(0), nameData, payload] { local.append(part) }
            out.append(local)

            var header = Data()
            for part in [u32(0x02014b50), u16(20), u16(20), u16(0), u16(method), u16(0), u16(0)] { header.append(part) }
            for part in sizes { header.append(part) }
            for part in [u16(nameData.count), u16(0), u16(0), u16(0), u16(0), u32(0), u32(offset), nameData] { header.append(part) }
            central.append(header)
        }
        let cdOffset = UInt32(out.count)
        out.append(central)
        var eocd = Data()
        for part in [u32(0x06054b50), u16(0), u16(0), u16(files.count), u16(files.count),
                     u32(UInt32(central.count)), u32(cdOffset), u16(0)] { eocd.append(part) }
        out.append(eocd)
        return out
    }
}
