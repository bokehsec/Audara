import CryptoKit
import Foundation

enum ChecksumHelper {
    /// SHA-256 of an in-memory buffer, hex-encoded. Matches the formatting used
    /// by the streaming URL variant below and by `DataExportService`.
    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(of url: URL) -> String? {
        guard let stream = InputStream(url: url) else { return nil }
        var hasher = SHA256()
        stream.open()
        defer { stream.close() }
        if stream.streamStatus == .error {
            return nil
        }
        let bufferSize = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read < 0 { return nil }
            if read == 0 { break }
            hasher.update(data: Data(bytes: buffer, count: read))
        }
        if stream.streamStatus == .error || stream.streamError != nil {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
