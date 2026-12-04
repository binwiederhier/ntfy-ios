import Foundation
import Security
@testable import ntfy

/// Throwaway certificates for these tests only; their keys protect nothing. A test CA issued a
/// server certificate for localhost and a client certificate, all valid until 2036-11-29.
/// Made with OpenSSL 3:
///
///     openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout ca.key -out ca.crt \
///         -days 3650 -subj "/O=ntfy tests/CN=ntfy test CA"
///     openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout server.key -out server.csr -subj "/CN=localhost"
///     openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 3650 -out server.crt \
///         -extfile <(printf "subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n")
///     openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout client.key -out client.csr \
///         -subj "/OU=Test device/CN=test@example.com"
///     openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 3650 -out client.crt \
///         -extfile <(printf "extendedKeyUsage=clientAuth\n")
///     openssl pkcs12 -export -inkey server.key -in server.crt -passout pass:fixture-pass -out server.p12
///     openssl pkcs12 -export -inkey client.key -in client.crt -certfile ca.crt -passout pass:fixture-pass -out client-aes.p12
///     openssl pkcs12 -export -legacy -inkey client.key -in client.crt -certfile ca.crt -passout pass:fixture-pass -out client-legacy.p12
///     openssl pkcs12 -export -nokeys -in client.crt -passout pass:fixture-pass -out client-nokey.p12
enum TestCertificates {
    static let passphrase = "fixture-pass"
    static let clientSubject = "test@example.com"
    static let clientIssuer = "ntfy test CA"
    /// The client certificate's notAfter, 2036-11-29 02:12:01 UTC.
    static let clientNotValidAfter = Date(timeIntervalSince1970: 2111537521)

    /// Server certificate and key for localhost (OpenSSL 3 defaults: AES-256-CBC, PBKDF2).
    static let server = Data(base64Encoded: """
MIIEZAIBAzCCBBIGCSqGSIb3DQEHAaCCBAMEggP/MIID+zCCAqoGCSqGSIb3DQEHBqCCApswggKX
AgEAMIICkAYJKoZIhvcNAQcBMF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBAHJEgJ3XY4
bTZsuOlwLGNDAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQOS98BmwyoHAxDHnudFMh
ooCCAiDKs6szn+RXK5Y8lkNzO/ELcKc+BnfgO/CirGJ3Z6oRQON9u6rwzywGNHs7153b2foDZdvI
9jVq3KFTPJzNEUU0q3rrtnqX9hWVS4sfuCp20iiUyjRw5JSjtDpo1rInnSd0JmAugI+IjStn62S5
lC65WByiWnmgg84hcal1LrJq5/eBxQa661sAQ9Gryp9RHrfjgiixmfsE9noaNVxEOnlN9B+xSHAe
s/SM6NL6AMDdhiOWiQlD+KwdSX22/xslcMuevgaM7q8Hpv/CbFIi5GSu5wbves6Qo7FDBe2/3Zrv
lwVTmuRNfTUGVbgr9wESWZeLY1a43Cn1kjsGjwwFu9DGOoUmo5lkhbtqeH0a6yKaS4WgyuVo7xC3
GKtzSNARoVQHBRWU0nTrtadrBlmQsEo83hVh9yZZw/5HnJVniiB+bTfYGwQDi8QA8ASV8msRXTM+
dmDVhhwoDoEmrzLMMDoi8OjlMeRNPo5GaV+WEiTC6EMBRP62ZAzgYfbw2cEzZ5NGNYSHB04iB337
mi3umMOvfRmMTu2kDJqYyQrsiLUcVTio5dQtlC6i0pGUZN6vsGFaB7rVZsuFuf0QnsRCVdjDEpel
60NKZKfgMdALAKrXusYMhB3/FWvWTO60xF9qnqGCTRJ9FCNv7K2QVErcZiOZ3oiQSlQRsmZQ7F32
aNmKmr1mdc24EXByL697lBvSBYkQPBSNkYVfrr5HbP0LlvMFMIIBSQYJKoZIhvcNAQcBoIIBOgSC
ATYwggEyMIIBLgYLKoZIhvcNAQwKAQKggfcwgfQwXwYJKoZIhvcNAQUNMFIwMQYJKoZIhvcNAQUM
MCQEEB7qUgnIP7qFyrvcgMd4ggQCAggAMAwGCCqGSIb3DQIJBQAwHQYJYIZIAWUDBAEqBBD7GeCC
XW7ES0Kg8dFKnW78BIGQbuoJ+prbOB+xAGaOgbHfODTidOOrGtIjDUeo3AEJikcOa8GlhDVNl5z6
+dcXL45VOFN/v082GMAreiPsXYPZMTkQGuraoKSh7xVvKOwmtUp/Tv7PEHH83Le59W3ZvDz90qE7
9JY+PJZ859/6n0v1vGhnhayTuTXg2VNQvoEzNm4osXXHOg2LozUaj60YAF9oMSUwIwYJKoZIhvcN
AQkVMRYEFJKwCDt7NOM0RGx2pMszl70y2dTWMEkwMTANBglghkgBZQMEAgEFAAQg4FxTT7w1nklS
Xyn0VAcSyZiuZ0xhvRr2Y8DJYJgsaNsEEBZdohfaQV1agPlMtq7qzu4CAggA
""", options: .ignoreUnknownCharacters)!

    /// Client certificate and key, with OpenSSL 3's default encryption (AES-256-CBC, PBKDF2).
    static let clientAes = Data(base64Encoded: """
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
ABJathdbabACAggA
""", options: .ignoreUnknownCharacters)!

    /// The same client certificate with legacy encryption (3DES, SHA-1), as older tools export it.
    static let clientLegacy = Data(base64Encoded: """
MIIFogIBAzCCBWAGCSqGSIb3DQEHAaCCBVEEggVNMIIFSTCCBD8GCSqGSIb3DQEHBqCCBDAwggQs
AgEAMIIEJQYJKoZIhvcNAQcBMBwGCiqGSIb3DQEMAQYwDgQIVrJaDTvDbUsCAggAgIID+GfCveqX
xska7Bor82iiy3+Bk2fjXLT8TNWBnvojd5UNCMqtThzbl0HvPGui6H1oqeES+57sH2wZ7IEt0XjK
m4XI0a8e//V1L47vG1oPICGfKNVmWFwKCLmPb2fXzFKsJwCbh6838ZtXHfD/BGGYnzOMete4mx+o
3oXk/yHvAtxNfjrrqH6djOvvLHIeTK147jlvbGcgEO4Rn5izEEtfRzvfyjAK9bEKVlZsKvWuIiFV
WbzTkWR8lAqwZS5S37PoSyIBkWFX51UsmfDcfp1CUDHfmDRRjWggPh/e1+Axgtr8PZK2lez4/7uH
ogzVf3oeFjpsqla+kRQoFufzdtcW9EY/vEZnwON6wJtFc6LDqkKla7135B56Zt6kCcqA4eOlbBX0
bWIcgXR2m9GyDyjwb63IEXQkHhmk12SE6F/3DK8U5syS+Bh3SoT7jsmoT1qz8rG6YezW1S8S56ce
IfK1Vgmkc22nSl3AX6rgu2O9XqvRtMdxFh8jzpvnWqDQ58h2d54CKnVSCrVdBmhXASwrF+Qm21CM
a0GQJC8T5s7TVAufq/KmAeUHgH/qZDn20mpCa6H4C0viWoUjGc1kOdWMgNwFgh5Ij+/pS14aHeWf
ZpLVT1dFI2Tw9ec2hyfZ9vah9HjJz0LbQEFnehP7wtMcGUdwvxNFNtlsErNEppG2rWbZSM6qmH1x
ZioiUCg02mxsmFuqksW0su4LCKPbEZfMbqaOnCh9MJOTOWgUAXlPjJH0mHKAUhqr+PmnCwpIl1y1
jgrMtcqeUM2kNaPsETknaVbQTBBr+8egZwoiAtWXpbheTVJiuiMxs7i+1oxJbEFTEx/fqBp5LxyG
+lW6fWCJI2uMUvIbcXOPLaJwFQwag3qFTMpniqHAATlFjcNF2dgKeHMkgdnmFnTAnyVL7qxolQZ8
Z2pFGOaDyOLR/9DT58jEtl1WzL9EEq9n/C1vv04qghAJOBt81Frfg7VgaXdOLYQhfjbcJlEBfXrx
vXvGcFaaIYfUUZEsdwimaHcLk34P+IwdD0CuFMCDvZpNhMarx80Y3GK+YUFumv6cqrX6OoqqskRR
2GtrcAasjD7QaC183LrI2VG2DmOURttEOKdh2LIMIvhPTcs/fSBE45rouCHItw5FPyyiuIOD/828
Us+M0reDsmz7LTad0OiuZVVLv/Hm3Zl8AVBf5nAusX0yPjPcWDgs9lJz6Zj2ZK4c6aGuObNlQV4N
pImIqzN4CjpEtuHICUI6RbL0qatsEzzHUo2Td3/py3OqZ3G1wux6BMsy2Upd58kcJnP0e5sMDaYV
5zjRZ9cJZfZ1SPW56Bc5S3M2vcHgnVVBZHFmJmez//izqw79MODb3IxlMIIBAgYJKoZIhvcNAQcB
oIH0BIHxMIHuMIHrBgsqhkiG9w0BDAoBAqCBtDCBsTAcBgoqhkiG9w0BDAEDMA4ECM4lK+0AvhDN
AgIIAASBkJy/5rC8elOB3C/7/f6y+adrqAby24vwwGzmEbL5kkCA5IW5nX3V/oHMuSzCyPbfIypd
NXm9elPoYwGAafudi1Hp5T/PKxyz0IeLri42/p5QInQWfH1d9JG2cE7VFeL3A8yU/6t6hWh4nHN1
AsMFdNgK5H8aRVHcJBPoSL3LKbNdffsA2RHJCg1WjBDCoBghLjElMCMGCSqGSIb3DQEJFTEWBBQ5
QpA672zspcu1RgqNAywrsCQT6DA5MCEwCQYFKw4DAhoFAAQUm05zXU5sEppCv7cAq/NoK0R/FSAE
EMVG0dj7OoKxnfQRmDO/cY8CAggA
""", options: .ignoreUnknownCharacters)!

    /// The client certificate without its private key, which cannot be used to authenticate.
    static let clientWithoutKey = Data(base64Encoded: """
MIIC5wIBAzCCApUGCSqGSIb3DQEHAaCCAoYEggKCMIICfjCCAnoGCSqGSIb3DQEHBqCCAmswggJn
AgEAMIICYAYJKoZIhvcNAQcBMF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBDrFMKzEszu
gVaHRqctj2HHAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQCpSBlgbzzd9O7+XECJJq
OICCAfD08S56bnDlH0h23gkWx9QuuJdsAUApjC3D0H5PG5HmFQa+SNXD8MqZyEpChgJLCYFMyoHT
jhJv8HPU7lhPryYW4BqwvrDT7CuAe/Ycn2q4RZb/vCxmWY1ejKlWlxvzPgRlbtFVU8/nZg3Ks6yX
TBY819acLJljBUH3mVebPGx1CsPNGj5vSDMifuDZTXz3SfliIrUDodx4Raf3CqOgz1N45Y11Dxst
TCNRYdpQ2UBFTeXYv7bNQ+ReZRWaA8WqbNzFcK11K7WkDDOBnYzubgWmNORWf2tePN1cNgUEnh+R
gb9U+nEBEwTm0Ic2zEoircobKYKa/fJq7bQYLbUYiZyc0bWpu6OAkbHxiM8BvxGztMEarutoe6Mn
knwSODmrG2zcFMUnN3yBmJz0PXxR6VB2BC410OkPwgFB/IxK6TFex7K/b28B7M9ii/NDoQH0hu4M
Q0RgVkKepa6hPwKXRRWKMrr/sZDlOLpmoCGZd3XtTj2LBxZJayxloxmqXYMy3q8CdX3vyXuyo222
qU//04wXqonFwjzG/lyYw4Ycan9I/ma3DSTUixU2hpm3VJ+n2FKT2uPl3RHagP5yhWC61ibACDeT
/FE22mJoD99/4eZ0gBajbz8wZ5ggGbvIz64sD2CIo6xWMPOh4GwBsiVL06RmMEkwMTANBglghkgB
ZQMEAgEFAAQgjXybF0fI19oYiLqckUDRVOyb+RtQ8wcUrecLSHapjA0EEOfH3fupCKaxCOIs2SRi
vbQCAggA
""", options: .ignoreUnknownCharacters)!

    static func identity(_ pkcs12: Data) throws -> SecIdentity {
        try ClientCertificate.importIdentity(pkcs12: pkcs12, passphrase: passphrase)
    }
}
