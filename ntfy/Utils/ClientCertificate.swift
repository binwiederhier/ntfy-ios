import Foundation
import Security

/// A client certificate for mutual TLS, configured per server as in the Android app: a PKCS#12
/// bundle and its passphrase. The original bytes are kept, rather than an imported identity, so
/// the app and the notification service extension can each import it themselves. Subject,
/// issuer and expiry are read once when it is added, for the settings screen.
struct ClientCertificate: Codable, Equatable {
    var pkcs12: Data
    var passphrase: String
    var subjectSummary: String
    var issuer: String?
    var notValidAfter: Date?
}

enum ClientCertificateError: LocalizedError, Equatable {
    case wrongPassphrase
    case noIdentity
    case unreadable(OSStatus)
    case keychain(OSStatus)
    /// TLS client certificates only exist on https connections, so one saved for http:// would
    /// never be presented.
    case notHttps

    var errorDescription: String? {
        switch self {
        case .wrongPassphrase: return "The passphrase is incorrect."
        case .noIdentity: return "The file does not contain a certificate with its private key."
        case .unreadable(let status): return "The file could not be read as a PKCS#12 certificate (error \(status))."
        case .keychain(let status): return "The certificate could not be saved to the keychain (error \(status))."
        case .notHttps: return "Client certificates need an https:// server."
        }
    }
}

extension ClientCertificate {
    /// Imports the bundle once up front, so a wrong passphrase is reported when the user adds it
    /// rather than on the first connection.
    static func load(pkcs12: Data, passphrase: String) throws -> ClientCertificate {
        let identity = try importIdentity(pkcs12: pkcs12, passphrase: passphrase)
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        let summary = certificate.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? "Client certificate"
        let der = certificate.map { SecCertificateCopyData($0) as Data }
        return ClientCertificate(
            pkcs12: pkcs12,
            passphrase: passphrase,
            subjectSummary: summary,
            issuer: der.flatMap(X509Info.issuerName(der:)),
            notValidAfter: der.flatMap(X509Info.notAfter(der:))
        )
    }

    static func importIdentity(pkcs12: Data, passphrase: String) throws -> SecIdentity {
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: passphrase] as CFDictionary
        let status = SecPKCS12Import(pkcs12 as CFData, options, &items)
        switch status {
        case errSecSuccess:
            break
        case errSecAuthFailed:
            throw ClientCertificateError.wrongPassphrase
        default:
            throw ClientCertificateError.unreadable(status)
        }
        guard
            let entries = items as? [[String: Any]],
            let entry = entries.first,
            let identity = entry[kSecImportItemIdentity as String]
        else {
            throw ClientCertificateError.noIdentity
        }
        // A CF type: the conditional cast always succeeds, so it cannot be written as `as?`.
        return identity as! SecIdentity // swiftlint:disable:this force_cast
    }
}

/// Just enough DER parsing to show a certificate's issuer and expiry, which iOS has no public
/// API for (SecCertificateCopyValues is macOS only).
enum X509Info {
    private static let commonNameOid: [UInt8] = [0x55, 0x04, 0x03] // 2.5.4.3
    private static let organizationOid: [UInt8] = [0x55, 0x04, 0x0A] // 2.5.4.10

    static func notAfter(der: Data) -> Date? {
        guard var tbs = tbsAfterSignature(der: der), tbs.element() != nil, // issuer
              var validity = tbs.sequence(), validity.element() != nil, let notAfter = validity.element() else {
            return nil
        }
        return parseTime(tag: notAfter.tag, value: notAfter.value)
    }

    /// The issuer's common name, else its organization, as the Android app shows it.
    static func issuerName(der: Data) -> String? {
        guard var tbs = tbsAfterSignature(der: der), var issuer = tbs.sequence() else {
            return nil
        }
        var attributes: [(oid: [UInt8], value: String)] = []
        while issuer.peekTag() == 0x31, let rdn = issuer.element() { // SET of AttributeTypeAndValue
            var set = DERReader(bytes: rdn.value)
            while var pair = set.sequence() {
                if let oid = pair.element(), let value = pair.element(), let text = String(bytes: value.value, encoding: .utf8) {
                    attributes.append((oid.value, text))
                }
            }
        }
        return attributes.first { $0.oid == commonNameOid }?.value ?? attributes.first { $0.oid == organizationOid }?.value
    }

    /// Positioned at the issuer, after version, serial number and signature algorithm.
    private static func tbsAfterSignature(der: Data) -> DERReader? {
        var reader = DERReader(bytes: [UInt8](der))
        guard var certificate = reader.sequence(), var tbs = certificate.sequence() else {
            return nil
        }
        if tbs.peekTag() == 0xA0 {
            _ = tbs.element() // [0] version, absent in v1 certificates
        }
        guard tbs.element() != nil, tbs.element() != nil else {
            return nil
        }
        return tbs
    }

    private static func parseTime(tag: UInt8, value: [UInt8]) -> Date? {
        guard let text = String(bytes: value, encoding: .ascii) else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        switch tag {
        case 0x17: formatter.dateFormat = "yyMMddHHmmss'Z'" // UTCTime
        case 0x18: formatter.dateFormat = "yyyyMMddHHmmss'Z'" // GeneralizedTime
        default: return nil
        }
        return formatter.date(from: text)
    }
}

/// Definite lengths only, which DER (and so X.509) always uses.
struct DERReader {
    private let bytes: [UInt8]
    private var index = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    func peekTag() -> UInt8? {
        index < bytes.count ? bytes[index] : nil
    }

    mutating func element() -> (tag: UInt8, value: [UInt8])? {
        guard index + 2 <= bytes.count else {
            return nil
        }
        let tag = bytes[index]
        var length = Int(bytes[index + 1])
        var cursor = index + 2
        if length & 0x80 != 0 {
            let lengthBytes = length & 0x7F
            guard lengthBytes > 0, lengthBytes <= 4, cursor + lengthBytes <= bytes.count else {
                return nil
            }
            length = 0
            for byte in bytes[cursor..<cursor + lengthBytes] {
                length = (length << 8) | Int(byte)
            }
            cursor += lengthBytes
        }
        guard cursor + length <= bytes.count else {
            return nil
        }
        index = cursor + length
        return (tag, Array(bytes[cursor..<cursor + length]))
    }

    mutating func sequence() -> DERReader? {
        guard peekTag() == 0x30, let element = element() else {
            return nil
        }
        return DERReader(bytes: element.value)
    }
}
