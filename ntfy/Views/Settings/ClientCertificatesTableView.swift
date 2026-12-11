import SwiftUI
import UniformTypeIdentifiers

/// Settings rows for the client certificates (mTLS), one per server, laid out like the custom
/// headers above them. The certificates live in the keychain, which SwiftUI cannot observe,
/// so the list is reloaded whenever the editor closes, including the one for a file opened in
/// ntfy from another app.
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
        .onReceive(NotificationCenter.default.publisher(for: .clientCertificatesChanged)) { _ in
            reload()
        }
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

extension NSNotification.Name {
    /// Posted when the sheet for a certificate file opened from another app goes away, since
    /// that sheet is not presented from the settings list.
    static let clientCertificatesChanged = NSNotification.Name("clientCertificatesChanged")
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

/// The add sheet's fields that do not depend on a view, kept apart so tests can check them.
struct ClientCertificateEditorFields: Equatable {
    var baseUrl = ""
    var password = ""
    var pickedFileName: String?
    var pkcs12: Data?
    var errorMessage: String?

    init() {}

    /// A file opened in ntfy from another app starts out as if it had been picked in the sheet.
    /// The server is left for the user to enter, as when adding a certificate in settings: it
    /// cannot be guessed from the subscriptions, since a server that needs this certificate
    /// refuses a subscription until the certificate is saved.
    init(opened: OpenedCertificateFile) {
        showRead(name: opened.name, contents: opened.contents)
    }

    /// A file that was read replaces the previous one. One that was not also clears the previous
    /// one, so Next cannot go on with a file other than the one the message is about.
    mutating func showRead(name: String?, contents: Result<Data, CertificateFileError>) {
        switch contents {
        case .success(let data):
            pickedFileName = name
            pkcs12 = data
            errorMessage = nil
        case .failure(let error):
            pickedFileName = nil
            pkcs12 = nil
            errorMessage = error.message(fileName: name)
        }
    }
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

    /// A file opened in ntfy from another app starts out as if it had been picked here.
    init(existing: ClientCertificateEntry? = nil, opened: OpenedCertificateFile? = nil, onDone: @escaping () -> Void) {
        self.existing = existing
        self.onDone = onDone
        let fields = opened.map(ClientCertificateEditorFields.init(opened:)) ?? ClientCertificateEditorFields()
        _baseUrl = State(initialValue: fields.baseUrl)
        _password = State(initialValue: fields.password)
        _pickedFileName = State(initialValue: fields.pickedFileName)
        _pkcs12 = State(initialValue: fields.pkcs12)
        _errorMessage = State(initialValue: fields.errorMessage)
    }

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
                                         + "This certificate will be used when connecting to the server. "
                                         + "To open a certificate from Files or Mail, rename it to end in .ntfyp12.")) {
                        TextField("Service URL, e.g. https://ntfy.home.io", text: $baseUrl)
                            .disableAutocapitalization()
                            .disableAutocorrection(true)
                        if isHttpUrl {
                            Text(ClientCertificateError.notHttps.errorDescription ?? "")
                                .font(.footnote)
                                .foregroundColor(.red)
                        } else if let existingServer {
                            // Says how to go on, since a renewed certificate for the same server lands here.
                            Text("A client certificate already exists for \(shortUrl(url: existingServer)). "
                                 + "Delete it under Settings > Client certificates first.")
                                .font(.footnote)
                                .foregroundColor(.red)
                        }
                        Button(pickedFileName ?? "Choose certificate file (.p12, .ntfyp12)") {
                            importing = true
                        }
                        .accessibilityHint(pickedFileName == nil ? "" : "Choose a different file")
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
            .fileImporter(isPresented: $importing, allowedContentTypes: UTType.clientCertificateTypes) { result in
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
        var fields = ClientCertificateEditorFields()
        switch result {
        case .success(let url):
            fields.showRead(name: url.lastPathComponent, contents: CertificateFile.contents(of: url))
        case .failure:
            fields.showRead(name: nil, contents: .failure(.unreadable))
        }
        pickedFileName = fields.pickedFileName
        pkcs12 = fields.pkcs12
        errorMessage = fields.errorMessage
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
