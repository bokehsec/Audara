import XCTest
@testable import Audara

final class ChecksumHelperTests: XCTestCase {

    func testSHA256Hex_WhenFileExists_ReturnsExpectedDigest() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("txt")
        let contents = Data("hello world".utf8)
        try contents.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let checksum = ChecksumHelper.sha256Hex(of: tempURL)

        XCTAssertEqual(
            checksum,
            "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9"
        )
    }

    func testSHA256Hex_WhenFileMissing_ReturnsNil() {
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("missing")

        XCTAssertNil(ChecksumHelper.sha256Hex(of: missingURL))
    }
}
