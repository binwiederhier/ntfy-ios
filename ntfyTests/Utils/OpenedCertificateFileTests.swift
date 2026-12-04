import Foundation
import Testing
import UniformTypeIdentifiers
@testable import ntfy

struct OpenedCertificateFileTests {
    /// .ntfyp12 is the extension iOS lets ntfy open; .p12 and .pfx are kept in case one arrives.
    @Test(arguments: ["client.ntfyp12", "CLIENT.NTFYP12", "client.p12", "client.pfx", "CLIENT.P12"])
    func aPkcs12FileIsOpened(name: String) throws {
        let url = try temporaryFile(TestCertificates.clientAes, name: name)
        defer { removeTemporaryFile(url) }
        let file = try #require(OpenedCertificateFile.open(url, container: nil))
        #expect(file.name == name)
        #expect(file.contents == .success(TestCertificates.clientAes))
    }

    @Test(arguments: ["ntfy://ntfy.sh/mytopic", "https://example.com/client.p12"])
    func otherUrlsAreLeftAlone(url: String) throws {
        #expect(OpenedCertificateFile.open(try #require(URL(string: url)), container: nil) == nil)
    }

    @Test(arguments: ["client.txt", "client.crt", "client.ntfyp12.txt", "client"])
    func otherFilesAreLeftAlone(name: String) throws {
        let url = try temporaryFile(TestCertificates.clientAes, name: name)
        defer { removeTemporaryFile(url) }
        #expect(OpenedCertificateFile.open(url, container: nil) == nil)
    }

    /// Read as is, so Next reports it exactly as it does for a bad file picked in settings.
    @Test func aFileThatIsNotPkcs12IsOpenedAndFailsOnLoad() throws {
        let url = try temporaryFile(Data("not a certificate".utf8))
        defer { removeTemporaryFile(url) }
        let file = try #require(OpenedCertificateFile.open(url, container: nil))
        let data = try file.contents.get()
        #expect(throws: (any Error).self) {
            try ClientCertificate.load(pkcs12: data, passphrase: TestCertificates.passphrase)
        }
    }

    @Test func aFileOverTheLimitOpensWithAnError() throws {
        let url = try temporaryFile(Data(count: CertificateFile.maxSize + 1))
        defer { removeTemporaryFile(url) }
        let file = try #require(OpenedCertificateFile.open(url, container: nil))
        #expect(file.contents == .failure(.tooLarge))
    }

    @Test func aMissingFileOpensWithAnError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).p12")
        let file = try #require(OpenedCertificateFile.open(url, container: nil))
        #expect(file.contents == .failure(.unreadable))
    }

    /// Where the simulator puts a file opened from Files (iOS 27): in the app's own tmp.
    @Test func theInboxesIncludeTheOneInTmp() throws {
        let bundleIdentifier = try #require(Bundle.main.bundleIdentifier)
        let tmpInbox = FileManager.default.temporaryDirectory.appendingPathComponent("\(bundleIdentifier)-Inbox")
        let paths = OpenedCertificateFile.defaultInboxes.map(\.standardizedFileURL.path)
        #expect(paths.contains(tmpInbox.standardizedFileURL.path))
        #expect(paths.contains(OpenedCertificateFile.appContainer.appendingPathComponent("Documents/Inbox").standardizedFileURL.path))
    }

    /// Opened with the app's real container, as AppDelegate does.
    @Test func aCopyInTheTmpInboxIsRemovedOnceRead() throws {
        let bundleIdentifier = try #require(Bundle.main.bundleIdentifier)
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("\(bundleIdentifier)-Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let url = inbox.appendingPathComponent("\(UUID().uuidString).ntfyp12")
        try TestCertificates.clientAes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try #require(OpenedCertificateFile.open(url))
        #expect(file.contents == .success(TestCertificates.clientAes))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aCopyAnywhereInTheContainerIsRemoved() throws {
        let container = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: container) }
        let url = try write(TestCertificates.clientAes, to: container.appendingPathComponent("Documents/Inbox/client.ntfyp12"))
        _ = try #require(OpenedCertificateFile.open(url, container: container))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// Including a folder whose name only starts like the container's, and a path that climbs
    /// out of it with "..".
    @Test(arguments: ["other/client.ntfyp12", "container-other/client.ntfyp12", "container/Documents/../../other/client.ntfyp12"])
    func aFileOutsideTheContainerIsKept(path: String) throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let container = root.appendingPathComponent("container")
        try FileManager.default.createDirectory(at: container.appendingPathComponent("Documents"), withIntermediateDirectories: true)
        let kept = try write(TestCertificates.clientAes, to: root.appendingPathComponent(path).standardizedFileURL)
        let file = try #require(OpenedCertificateFile.open(root.appendingPathComponent(path), container: container))
        #expect(file.contents == .success(TestCertificates.clientAes))
        #expect(FileManager.default.fileExists(atPath: kept.path))
    }

    @Test func leftoverCopiesAreRemovedFromTheInboxesOnly() throws {
        let container = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: container) }
        let inboxes = OpenedCertificateFile.inboxes(container: container, bundleIdentifier: "io.heckel.ntfy")
        #expect(inboxes.map(\.lastPathComponent) == ["Inbox", "io.heckel.ntfy-Inbox"])
        let leftovers = try inboxes.map { try write(TestCertificates.clientAes, to: $0.appendingPathComponent("client.ntfyp12")) }
        let elsewhere = try write(TestCertificates.clientAes, to: container.appendingPathComponent("Documents/client.ntfyp12"))
        OpenedCertificateFile.removeLeftoverCopies(in: inboxes)
        for leftover in leftovers {
            #expect(!FileManager.default.fileExists(atPath: leftover.path))
        }
        #expect(FileManager.default.fileExists(atPath: elsewhere.path))
    }

    @Test func openingTheSameFileTwiceGivesTwoSheets() throws {
        let url = try temporaryFile(TestCertificates.clientAes)
        defer { removeTemporaryFile(url) }
        let first = try #require(OpenedCertificateFile.open(url, container: nil))
        let second = try #require(OpenedCertificateFile.open(url, container: nil))
        #expect(first.id != second.id)
    }

    /// Info.plist exports the type, so the test host (the app) resolves it from the extension.
    @Test(arguments: ["ntfyp12", "NTFYP12"])
    func theNtfyExtensionResolvesToTheExportedType(fileExtension: String) throws {
        let type = try #require(UTType(filenameExtension: fileExtension))
        #expect(type == .ntfyPkcs12)
        #expect(type.identifier == "io.heckel.ntfy.pkcs12")
        #expect(type.preferredMIMEType == "application/x-ntfy-pkcs12")
    }

    /// Conforming to com.rsa.pkcs-12 could pull the type into the system rule that keeps .p12
    /// files from other apps.
    @Test func theExportedTypeIsDataButNotPkcs12() {
        #expect(UTType.ntfyPkcs12.conforms(to: .data))
        #expect(!UTType.ntfyPkcs12.conforms(to: .pkcs12))
    }

    @Test func thePickerOffersBothTypes() {
        #expect(UTType.clientCertificateTypes.contains(.ntfyPkcs12))
        #expect(UTType.clientCertificateTypes.contains(.pkcs12))
    }

    /// The sheet opens as if the file had been picked in it; the user enters the server.
    @Test func theEditorStartsWithTheOpenedFile() {
        let file = OpenedCertificateFile(name: "client.ntfyp12", contents: .success(TestCertificates.clientAes))
        let fields = ClientCertificateEditorFields(opened: file)
        #expect(fields.pickedFileName == "client.ntfyp12")
        #expect(fields.pkcs12 == TestCertificates.clientAes)
        #expect(fields.password.isEmpty)
        #expect(fields.baseUrl.isEmpty)
        #expect(fields.errorMessage == nil)
    }

    @Test func theEditorStartsWithAnErrorForAFileThatCouldNotBeRead() {
        let file = OpenedCertificateFile(name: "client.ntfyp12", contents: .failure(.unreadable))
        let fields = ClientCertificateEditorFields(opened: file)
        #expect(fields.pickedFileName == nil)
        #expect(fields.pkcs12 == nil)
        #expect(fields.password.isEmpty)
        #expect(fields.baseUrl.isEmpty)
        #expect(fields.errorMessage == "Could not read client.ntfyp12")
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func write(_ data: Data, to url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

}
