import Foundation

enum CertificateFileError: Error, Equatable {
    case tooLarge
    case unreadable

    /// Names the file, so a message left over from an earlier pick is not taken for this one.
    /// The name is nil only when the picker failed before handing over a file.
    func message(fileName: String?) -> String {
        switch self {
        case .tooLarge: return "\(fileName ?? "The file") is too large to be a client certificate"
        case .unreadable: return "Could not read \(fileName ?? "the file")"
        }
    }
}

/// Reads a PKCS#12 file chosen in settings.
enum CertificateFile {
    /// A PKCS#12 file with a key and a long chain is a few kilobytes. Anything this large is not
    /// a client certificate, so it is refused before it is read into memory.
    static let maxSize = 1_000_000

    /// A file picked from outside the app's sandbox is readable only inside its security scope.
    static func read(from url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            // One byte past the limit is enough to tell that a file is over it.
            data = try handle.read(upToCount: maxSize + 1) ?? Data()
        } catch {
            throw CertificateFileError.unreadable
        }
        guard data.count <= maxSize else {
            throw CertificateFileError.tooLarge
        }
        return data
    }

    /// `read(from:)` as a value, for callers that show the outcome rather than handle it.
    static func contents(of url: URL) -> Result<Data, CertificateFileError> {
        Result { try read(from: url) }
            .mapError { $0 as? CertificateFileError ?? .unreadable }
    }
}
