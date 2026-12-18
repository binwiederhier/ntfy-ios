import Foundation
import Testing
@testable import ntfy

struct ClientCertificateTests {
    @Test(arguments: [TestCertificates.clientAes, TestCertificates.clientLegacy])
    func loadingReadsTheDetailsShownInSettings(pkcs12: Data) throws {
        let certificate = try ClientCertificate.load(pkcs12: pkcs12, passphrase: TestCertificates.passphrase)
        #expect(certificate.subjectSummary == TestCertificates.clientSubject)
        #expect(certificate.issuer == TestCertificates.clientIssuer)
        #expect(certificate.notValidAfter == TestCertificates.clientNotValidAfter)
        #expect(certificate.pkcs12 == pkcs12)
    }

    @Test func aWrongPassphraseIsReportedAsSuch() {
        #expect(throws: ClientCertificateError.wrongPassphrase) {
            try ClientCertificate.load(pkcs12: TestCertificates.clientAes, passphrase: "wrong")
        }
    }

    @Test func aCertificateWithoutItsKeyIsRejected() {
        #expect(throws: ClientCertificateError.noIdentity) {
            try ClientCertificate.load(pkcs12: TestCertificates.clientWithoutKey, passphrase: TestCertificates.passphrase)
        }
    }

    @Test func somethingThatIsNotPkcs12IsRejected() {
        #expect(throws: (any Error).self) {
            try ClientCertificate.load(pkcs12: Data("not a certificate".utf8), passphrase: TestCertificates.passphrase)
        }
    }

    @Test func malformedDerYieldsNoDetailsRatherThanACrash() {
        for bytes in [[], [0x30], [0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF], [0x30, 0x03, 0x30, 0x01]] as [[UInt8]] {
            #expect(X509Info.issuerName(der: Data(bytes)) == nil)
            #expect(X509Info.notAfter(der: Data(bytes)) == nil)
        }
    }
}
