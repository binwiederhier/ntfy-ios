import Foundation
import UniformTypeIdentifiers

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

/// Reads a PKCS#12 file chosen in settings or opened in ntfy from another app, so both are
/// refused for the same reasons.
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

extension UTType {
    /// A PKCS#12 file renamed to .ntfyp12, declared in Info.plist. iOS keeps .p12 and .pfx
    /// (com.rsa.pkcs-12) for itself and never offers them to other apps from Files or the share
    /// sheet, so a certificate can only be opened in ntfy from another app under this extension.
    /// It conforms to public.data only: conforming to com.rsa.pkcs-12 could bring it under the
    /// same system rule.
    static let ntfyPkcs12 = UTType(exportedAs: "io.heckel.ntfy.pkcs12", conformingTo: .data)

    /// The file types the certificate picker offers and ntfy opens from other apps. The contents
    /// are the same PKCS#12 bytes whichever extension the file has.
    static let clientCertificateTypes: [UTType] = [.ntfyPkcs12, .pkcs12]
}

/// A PKCS#12 file another app opened in ntfy (Files, "Open in", the share sheet), shown in the
/// add certificate sheet as if it had been picked there.
struct OpenedCertificateFile: Identifiable, Equatable {
    private static let tag = "OpenedCertificateFile"

    /// The extension of `UTType.ntfyPkcs12`, matched by name too in case the type is not
    /// registered when a file arrives.
    static let ntfyPkcs12Extension = "ntfyp12"

    /// Opening the same file twice shows a fresh sheet rather than keeping the old one.
    let id = UUID()
    let name: String
    let contents: Result<Data, CertificateFileError>

    /// The app's own container (Documents, Library, tmp). Info.plist sets
    /// LSSupportsOpeningDocumentsInPlace to false, so iOS hands ntfy a copy of every file it
    /// opens, and a copy inside the container is ntfy's to delete.
    static var appContainer: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    /// Where iOS puts those copies: tmp/<bundle id>-Inbox on recent iOS (seen in the
    /// simulator), Documents/Inbox on older versions.
    static func inboxes(container: URL, bundleIdentifier: String?) -> [URL] {
        var inboxes = [container.appendingPathComponent("Documents/Inbox", isDirectory: true)]
        if let bundleIdentifier {
            inboxes.append(container.appendingPathComponent("tmp/\(bundleIdentifier)-Inbox", isDirectory: true))
        }
        return inboxes
    }

    static var defaultInboxes: [URL] {
        inboxes(container: appContainer, bundleIdentifier: Bundle.main.bundleIdentifier)
    }

    /// Nil when the URL is not a .ntfyp12, .p12 or .pfx file, which leaves it to other URL
    /// handling. iOS delivers only .ntfyp12 today; .p12 and .pfx are still accepted in case a
    /// later iOS or another route hands one over. A file that cannot be read still opens the
    /// sheet, which says why, as it does for a picked file.
    ///
    /// The copy holds a private key and is not needed once read (a saved certificate lives in
    /// the keychain), so it is deleted if it is inside `container`. A file anywhere else is
    /// never touched; nil never deletes.
    static func open(_ url: URL, container: URL? = appContainer) -> OpenedCertificateFile? {
        guard url.isFileURL, isCertificateFileName(url) else {
            return nil
        }
        let contents = CertificateFile.contents(of: url)
        if let container, isInside(url, container) {
            remove(url)
        }
        return OpenedCertificateFile(name: url.lastPathComponent, contents: contents)
    }

    /// Deletes copies left in the inboxes, for instance when ntfy was closed before it read a
    /// file it was handed, or a delete failed.
    static func removeLeftoverCopies(in inboxes: [URL] = defaultInboxes) {
        for inbox in inboxes {
            guard let files = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil) else {
                continue
            }
            files.forEach(remove)
        }
    }

    private static func isCertificateFileName(_ url: URL) -> Bool {
        let fileExtension = url.pathExtension
        if fileExtension.lowercased() == ntfyPkcs12Extension {
            return true
        }
        guard let type = UTType(filenameExtension: fileExtension) else {
            return false
        }
        return UTType.clientCertificateTypes.contains { type.conforms(to: $0) }
    }

    private static func isInside(_ url: URL, _ directory: URL) -> Bool {
        // The same folder can appear as /var and /private/var, and ".." could climb out of it.
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let directoryPath = directory.standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasPrefix(directoryPath + "/")
    }

    /// The path and name stay out of the log: the file is a private key the user may have named
    /// after a person or a server.
    private static func remove(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            Log.w(tag, "Could not delete a copy of an opened certificate file (error \((error as NSError).code))")
        }
    }
}
