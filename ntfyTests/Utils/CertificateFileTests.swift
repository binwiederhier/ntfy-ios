import Foundation
import Testing
@testable import ntfy

struct CertificateFileTests {
    @Test func aCertificateIsReadAsIs() throws {
        let url = try temporaryFile(TestCertificates.clientAes)
        defer { removeTemporaryFile(url) }
        #expect(try CertificateFile.read(from: url) == TestCertificates.clientAes)
    }

    @Test func aFileAtTheLimitIsRead() throws {
        let url = try temporaryFile(Data(count: CertificateFile.maxSize))
        defer { removeTemporaryFile(url) }
        #expect(try CertificateFile.read(from: url).count == CertificateFile.maxSize)
    }

    @Test func aFileOverTheLimitIsRefused() throws {
        let url = try temporaryFile(Data(count: CertificateFile.maxSize + 1))
        defer { removeTemporaryFile(url) }
        #expect(throws: CertificateFileError.tooLarge) {
            try CertificateFile.read(from: url)
        }
    }

    @Test func aMissingFileIsUnreadable() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).p12")
        #expect(throws: CertificateFileError.unreadable) {
            try CertificateFile.read(from: url)
        }
        #expect(CertificateFile.contents(of: url) == .failure(.unreadable))
    }

    @Test func messagesNameTheFile() {
        #expect(CertificateFileError.tooLarge.message(fileName: "big.p12") == "big.p12 is too large to be a client certificate")
        #expect(CertificateFileError.unreadable.message(fileName: "client.p12") == "Could not read client.p12")
        #expect(CertificateFileError.unreadable.message(fileName: nil) == "Could not read the file")
    }

    @Test func aFileThatWasReadIsShown() {
        var fields = ClientCertificateEditorFields()
        fields.errorMessage = "Could not read old.p12"
        fields.showRead(name: "client.p12", contents: .success(TestCertificates.clientAes))
        #expect(fields.pickedFileName == "client.p12")
        #expect(fields.pkcs12 == TestCertificates.clientAes)
        #expect(fields.errorMessage == nil)
    }

    /// Otherwise Next would load the earlier file while the message says this one failed.
    @Test func aFileThatFailsToReadClearsTheEarlierOne() {
        var fields = ClientCertificateEditorFields()
        fields.showRead(name: "client.p12", contents: .success(TestCertificates.clientAes))
        fields.showRead(name: "big.p12", contents: .failure(.tooLarge))
        #expect(fields.pickedFileName == nil)
        #expect(fields.pkcs12 == nil)
        #expect(fields.errorMessage == "big.p12 is too large to be a client certificate")
    }
}

/// Writes `data` to a file in a directory of its own; removeTemporaryFile removes both.
func temporaryFile(_ data: Data, name: String = "client.p12") throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(name)
    try data.write(to: url)
    return url
}

func removeTemporaryFile(_ url: URL) {
    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
}
