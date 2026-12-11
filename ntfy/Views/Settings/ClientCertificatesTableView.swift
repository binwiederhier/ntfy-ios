import SwiftUI
import UniformTypeIdentifiers

/// Settings rows for the client certificates (mTLS), one per server, laid out like the custom
/// headers above them. The certificates live in the keychain, which SwiftUI cannot observe,
/// so the list is reloaded whenever the editor closes.
struct ClientCertificatesTableView: View {
    @State private var entries: [ClientCertificateEntry] = []
    @State private var editor: ClientCertificateEditor?

    var body: some View {
        List {
            ForEach(entries) { entry in
                Button {
                    editor = .view(entry)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.certificate.subjectSummary)
                        Text(clientCertificateSummary(entry))
                            .font(.footnote)
                            .foregroundColor(entry.certificate.isExpired ? .red : .gray)
                    }
                    .foregroundColor(.primary)
                }
            }
            Button {
                editor = .add
            } label: {
                HStack {
                    Image(systemName: "plus")
                    Text("Add client certificate")
                }
                .foregroundColor(.primary)
            }
            .padding(.all, 4)
        }
        .onAppear { reload() }
        .sheet(item: $editor, onDismiss: reload) { editor in
            ClientCertificateEditorView(existing: editor.entry) {
                self.editor = nil
            }
        }
    }

    private func reload() {
        let store = ServerConfigStore.shared
        entries = store.allClientCertificateBaseUrls().compactMap { baseUrl in
            store.getClientCertificate(baseUrl: baseUrl).map { ClientCertificateEntry(baseUrl: baseUrl, certificate: $0) }
        }
    }
}

struct ClientCertificateEntry: Identifiable, Equatable {
    let baseUrl: String
    let certificate: ClientCertificate

    var id: String {
        baseUrl
    }
}

private enum ClientCertificateEditor: Identifiable {
    case add
    case view(ClientCertificateEntry)

    var id: String {
        switch self {
        case .add: return "add"
        case .view(let entry): return entry.id
        }
    }

    var entry: ClientCertificateEntry? {
        if case .view(let entry) = self {
            return entry
        }
        return nil
    }
}

private extension ClientCertificate {
    var isExpired: Bool {
        notValidAfter.map { $0 < Date() } ?? false
    }
}

/// Worded as in the Android app.
private func clientCertificateSummary(_ entry: ClientCertificateEntry) -> String {
    let issuer = entry.certificate.issuer ?? "unknown issuer"
    let server = shortUrl(url: entry.baseUrl)
    guard let notValidAfter = entry.certificate.notValidAfter else {
        return "Client certificate, issued by \(issuer), used for connections to \(server)"
    }
    if entry.certificate.isExpired {
        return "Client certificate, issued by \(issuer), expired, used for connections to \(server)"
    }
    let expires = notValidAfter.formatted(date: .abbreviated, time: .omitted)
    return "Client certificate, issued by \(issuer), expires \(expires), used for connections to \(server)"
}

/// Adding takes two steps, as in the Android app: choose the file and enter its password, then
/// review the certificate before saving it. An existing certificate can be viewed or deleted.
struct ClientCertificateEditorView: View {
    let existing: ClientCertificateEntry?
    let onDone: () -> Void

    @State private var baseUrl = ""
    @State private var pickedFileName: String?
    @State private var pkcs12: Data?
    @State private var password = ""
    @State private var loaded: ClientCertificate?
    @State private var importing = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationView {
            Form {
                if let existing {
                    Section(footer: Text("This certificate is used to authenticate with the server below.")) {
                        details(existing.certificate, baseUrl: existing.baseUrl)
                    }
                    Section {
                        Button("Delete certificate", role: .destructive) {
                            ServerConfigStore.shared.deleteClientCertificate(baseUrl: existing.baseUrl)
                            onDone()
                        }
                    }
                } else if let loaded {
                    Section(footer: Text("Review the certificate and save it. It will be used to authenticate with this server.")) {
                        details(loaded, baseUrl: normalizedBaseUrl)
                    }
                } else {
                    Section(footer: Text("Import a certificate for mutual TLS authentication (PKCS#12). "
                                         + "This certificate will be used when connecting to the server.")) {
                        TextField("Service URL, e.g. https://ntfy.home.io", text: $baseUrl)
                            .disableAutocapitalization()
                            .disableAutocorrection(true)
                        if isHttpUrl {
                            Text(ClientCertificateError.notHttps.errorDescription ?? "")
                                .font(.footnote)
                                .foregroundColor(.red)
                        } else if let existingServer {
                            Text("A client certificate already exists for \(shortUrl(url: existingServer))")
                                .font(.footnote)
                                .foregroundColor(.red)
                        }
                        Button(pickedFileName ?? "Choose PKCS#12 file (.p12)") {
                            importing = true
                        }
                        SecureField("Password", text: $password)
                    }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundColor(.red)
                    }
                }
            }
            .navigationTitle(existing == nil ? "Add client certificate" : "Client certificate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(existing == nil ? "Cancel" : "Close", action: onDone)
                }
                // The condition sits inside the item: `if` directly in a toolbar needs iOS 16.
                ToolbarItem(placement: .navigationBarTrailing) {
                    if existing == nil {
                        if loaded == nil {
                            Button("Next", action: load)
                                .disabled(!isServiceUrl || existingServer != nil || pkcs12 == nil)
                        } else {
                            Button("Save", action: save)
                        }
                    }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.pkcs12]) { result in
                readPickedFile(result)
            }
        }
    }

    @ViewBuilder
    private func details(_ certificate: ClientCertificate, baseUrl: String) -> some View {
        DetailRow("Subject", value: certificate.subjectSummary)
        DetailRow("Issuer", value: certificate.issuer ?? "unknown")
        if let notValidAfter = certificate.notValidAfter {
            DetailRow("Valid until", value: notValidAfter.formatted(date: .abbreviated, time: .omitted))
        }
        DetailRow("Service URL", value: shortUrl(url: baseUrl))
    }

    private var normalizedBaseUrl: String {
        normalizeBaseUrl(baseUrl)
    }

    /// A server with the same scheme, host and port that already has a certificate. TLS can only
    /// present one certificate per host, so a second one would never be used.
    private var existingServer: String? {
        isServiceUrl ? ServerConfigStore.shared.clientCertificateBaseUrl(sameOriginAs: normalizedBaseUrl) : nil
    }

    /// Only https: a certificate is presented during the TLS handshake, which http never has.
    private var isServiceUrl: Bool {
        normalizedBaseUrl.range(of: "^https://.+", options: [.regularExpression, .caseInsensitive]) != nil
    }

    private var isHttpUrl: Bool {
        normalizedBaseUrl.range(of: "^http://.+", options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func readPickedFile(_ result: Result<URL, Error>) {
        errorMessage = nil
        do {
            let url = try result.get()
            // A file picked from outside the app's sandbox is readable only inside this scope.
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            pkcs12 = try Data(contentsOf: url)
            pickedFileName = url.lastPathComponent
        } catch {
            errorMessage = "Invalid certificate file"
        }
    }

    private func load() {
        guard let pkcs12 else {
            return
        }
        do {
            loaded = try ClientCertificate.load(pkcs12: pkcs12, passphrase: password)
            errorMessage = nil
        } catch ClientCertificateError.noIdentity {
            errorMessage = ClientCertificateError.noIdentity.errorDescription
        } catch {
            errorMessage = "Wrong password or invalid PKCS#12 file"
        }
    }

    private func save() {
        guard let loaded else {
            return
        }
        do {
            try ServerConfigStore.shared.saveClientCertificate(baseUrl: normalizedBaseUrl, certificate: loaded)
            onDone()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// LabeledContent would do this, but it needs iOS 16 and the app still supports iOS 15.
private struct DetailRow: View {
    let label: String
    let value: String

    init(_ label: String, value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).foregroundColor(.gray).multilineTextAlignment(.trailing)
        }
    }
}
