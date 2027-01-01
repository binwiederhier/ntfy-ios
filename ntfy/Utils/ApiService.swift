import Foundation

class ApiService {
    static let shared = ApiService()
    static let userAgent = "ntfy/\(Config.version) (build \(Config.build); iOS \(Config.osVersion))"
    
    private let tag = "ApiService"
    private let sessionConfiguration: () -> URLSessionConfiguration

    /// Tests pass a configuration with a stub URLProtocol
    init(sessionConfiguration: @escaping () -> URLSessionConfiguration = { .default }) {
        self.sessionConfiguration = sessionConfiguration
    }
    
    func poll(subscription: Subscription, user: BasicUser?, completionHandler: @escaping ([Message]?, Error?) -> Void) {
        guard let url = URL(string: subscription.urlString()) else {
            completionHandler(nil, URLError(.badURL))
            return
        }
        let since = subscription.lastNotificationId ?? "all"
        let urlString = "\(url)/json?poll=1&since=\(since)"
        
        Log.d(tag, "Polling from \(urlString) with user \(user?.username ?? "anonymous")")
        fetchJsonData(urlString: urlString, user: user, completionHandler: completionHandler)
    }
    
    func poll(subscription: Subscription, messageId: String, user: BasicUser?, completionHandler: @escaping (Message?, Error?) -> Void) {
        poll(baseUrl: subscription.baseUrl ?? "?", topic: subscription.topic ?? "?", messageId: messageId, user: user, completionHandler: completionHandler)
    }

    func poll(baseUrl: String, topic: String, messageId: String, user: BasicUser?, completionHandler: @escaping (Message?, Error?) -> Void) {
        guard let url = URL(string: "\(topicUrl(baseUrl: baseUrl, topic: topic))/json?poll=1&id=\(messageId)") else {
            completionHandler(nil, URLError(.badURL))
            return
        }
        Log.d(tag, "Polling single message from \(url) with user \(user?.username ?? "anonymous")")
        
        let request = newRequest(url: url, user: user)
        newSession(timeout: 30).dataTask(with: request) { (data, response, error) in
            if let error = error {
                completionHandler(nil, error)
                return
            }
            guard let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) else {
                completionHandler(nil, URLError(.badServerResponse))
                return
            }
            guard let data = data else {
                completionHandler(nil, URLError(.badServerResponse))
                return
            }
            do {
                let message = try JSONDecoder().decode(Message.self, from: data)
                completionHandler(message, nil)
            } catch {
                completionHandler(nil, error)
            }
        }.resume()
    }

    func publish(
        subscription: Subscription,
        user: BasicUser?,
        message: String,
        title: String,
        priority: Int = 3,
        tags: [String] = [],
        completionHandler: ((Error?) -> Void)? = nil
    ) {
        guard let url = URL(string: subscription.urlString()) else {
            completionHandler?(URLError(.badURL))
            return
        }
        var request = newRequest(url: url, user: user)

        Log.d(tag, "Publishing to \(url)")
        
        request.httpMethod = "POST"
        request.setValue(title, forHTTPHeaderField: "Title")
        request.setValue(String(priority), forHTTPHeaderField: "Priority")
        request.setValue(tags.joined(separator: ","), forHTTPHeaderField: "Tags")
        request.httpBody = message.data(using: String.Encoding.utf8)
        newSession(timeout: 10).dataTask(with: request) { (data, response, error) in
            if let error {
                Log.e(self.tag, "Error publishing message", error)
                completionHandler?(error)
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                completionHandler?(URLError(.badServerResponse))
                return
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                let publishError = PublishError(httpResponse: httpResponse, data: data)
                Log.e(self.tag, "Publishing message failed", publishError)
                completionHandler?(publishError)
                return
            }
            Log.d(self.tag, "Publishing message succeeded", response)
            completionHandler?(nil)
        }.resume()
    }
    
    func checkAuth(baseUrl: String, topic: String, user: BasicUser?, completionHandler: @escaping(AuthResult) -> Void) {
        guard let url = URL(string: topicAuthUrl(baseUrl: baseUrl, topic: topic)) else { return }
        let request = newRequest(url: url, user: user)
        Log.d(tag, "Checking auth for \(url) with user \(user?.username ?? "anonymous")")
        newSession(timeout: 10).dataTask(with: request) { (data, response, error) in
            if let error = error {
                Log.e(self.tag, "Error checking auth: \(error)")
                completionHandler(.Error(error.localizedDescription))
            } else if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
                if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                    completionHandler(.Unauthorized)
                } else {
                    completionHandler(.Error("Unexpected response from server: \(httpResponse.statusCode)"))
                }
            } else if let data = data {
                do {
                    let result = try JSONDecoder().decode(AuthCheckResponse.self, from: data)
                    Log.d(self.tag, "Auth result: \(result)")
                    if result.success == true {
                        completionHandler(.Success)
                    } else {
                        completionHandler(.Error("Unexpected response from server"))
                    }
                } catch {
                    Log.e(self.tag, "Error handling auth response: \(error)")
                    completionHandler(.Error("Unexpected response from server. Is this a ntfy server?"))
                }
            }
        }.resume()
    }

    /// Registers the device's full state with the app server (POST /v1/devices). See DeviceRegistrationOutcome
    /// for how the response maps to an outcome.
    func registerDevice(_ registration: DeviceRegistrationRequest, user: BasicUser?, completionHandler: @escaping (DeviceRegistrationOutcome) -> Void) {
        guard let url = URL(string: devicesUrl(baseUrl: Config.appBaseUrl)) else {
            completionHandler(.failed(DeviceRegistrationError(reason: "bad URL")))
            return
        }
        var request = newRequest(url: url, user: user)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONEncoder().encode(registration)
        } catch {
            completionHandler(.failed(DeviceRegistrationError(reason: "cannot encode registration: \(error)")))
            return
        }
        Log.d(tag, "Registering device (delivery \(registration.delivery.rawValue)) with \(registration.topics.count) topic(s) at \(url), user \(user?.username ?? "anonymous")")
        newSession(timeout: 30).dataTask(with: request) { (data, response, error) in
            if let error {
                completionHandler(.failed(DeviceRegistrationError(reason: error.localizedDescription)))
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                completionHandler(.failed(DeviceRegistrationError(reason: "no HTTP response")))
                return
            }
            completionHandler(.fromRegisterResponse(httpResponse, data: data))
        }.resume()
    }

    /// Deletes the device's registration (DELETE /v1/devices/<id>), when no subscriptions are left.
    func deleteDevice(id: String, user: BasicUser?, completionHandler: @escaping (DeviceRegistrationOutcome) -> Void) {
        guard let url = URL(string: "\(devicesUrl(baseUrl: Config.appBaseUrl))/\(id)") else {
            completionHandler(.failed(DeviceRegistrationError(reason: "bad URL")))
            return
        }
        var request = newRequest(url: url, user: user)
        request.httpMethod = "DELETE"
        Log.d(tag, "Deleting device registration at \(devicesUrl(baseUrl: Config.appBaseUrl))")
        newSession(timeout: 30).dataTask(with: request) { (data, response, error) in
            if let error {
                completionHandler(.failed(DeviceRegistrationError(reason: error.localizedDescription)))
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                completionHandler(.failed(DeviceRegistrationError(reason: "no HTTP response")))
                return
            }
            completionHandler(.fromDeleteResponse(httpResponse, data: data))
        }.resume()
    }

    private func fetchJsonData<T: Decodable>(urlString: String, user: BasicUser?, completionHandler: @escaping ([T]?, Error?) -> ()) {
        guard let url = URL(string: urlString) else {
            completionHandler(nil, URLError(.badURL))
            return
        }
        let request = newRequest(url: url, user: user)
        newSession(timeout: 30).dataTask(with: request) { (data, response, error) in
            if let error {
                Log.e(self.tag, "Error fetching data", error)
                completionHandler(nil, error)
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                completionHandler(nil, URLError(.badServerResponse))
                return
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                Log.e(self.tag, "Unexpected response \(httpResponse.statusCode) from \(url)")
                // 401 and 403 get their own code, so the app can tell a wrong or missing user apart from a broken server
                if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                    completionHandler(nil, URLError(.userAuthenticationRequired))
                } else {
                    let description = "Unexpected response from server: \(httpResponse.statusCode)"
                    completionHandler(nil, URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: description]))
                }
                return
            }
            guard let data = data else {
                completionHandler(nil, URLError(.badServerResponse))
                return
            }
            do {
                let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
                var notifications: [T] = []
                for jsonLine in lines {
                    guard let jsonData = jsonLine.data(using: .utf8) else {
                        throw URLError(.cannotDecodeContentData)
                    }
                    notifications.append(try JSONDecoder().decode(T.self, from: jsonData))
                }
                completionHandler(notifications, nil)
            } catch {
                Log.e(self.tag, "Error fetching data", error)
                completionHandler(nil, error)
            }
        }.resume()
    }
    
    private func newRequest(url: URL, user: BasicUser?) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(ApiService.userAgent, forHTTPHeaderField: "User-Agent")
        if let user = user {
            request.setValue(user.toHeader(), forHTTPHeaderField: "Authorization")
        }
        return request
    }
    
    private func newSession(timeout: TimeInterval) -> URLSession {
        let sessionConfig = sessionConfiguration()
        sessionConfig.timeoutIntervalForRequest = timeout
        sessionConfig.timeoutIntervalForResource = timeout
        return URLSession(configuration: sessionConfig)
    }
}

struct BasicUser {
    let username: String
    let password: String
    
    func toHeader() -> String {
        return "Basic " + String(format: "%@:%@", username, password).data(using: String.Encoding.utf8)!.base64EncodedString()
    }
}

enum AuthResult {
    case Success
    case Unauthorized
    case Error(String)
}

struct AuthCheckResponse: Codable {
    let success: Bool?
    let code: Int?
    let http: Int?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case success, code, http, error
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.success = try container.decodeIfPresent(Bool.self, forKey: .success)
        self.code = try container.decodeIfPresent(Int.self, forKey: .code)
        self.http = try container.decodeIfPresent(Int.self, forKey: .http)
        self.error = try container.decodeIfPresent(String.self, forKey: .error)
    }
}

/// What the app does (request) or what the server wants (response): FCM topics, or sends to this device's
/// Firebase installation ID (FID).
enum FcmDelivery: String, Codable, Equatable {
    case topic
    case device
}

/// Full device state for POST /v1/devices. A nil `id` is omitted (first registration).
struct DeviceRegistrationRequest: Encodable, Equatable {
    var id: String?
    /// Firebase installation ID (FID), which FCM sends to
    let fid: String
    let platform: String
    let version: String
    /// What the app does now; the server sends to the FID only once this says `device`
    let delivery: FcmDelivery
    let topics: [DeviceTopic]
    /// FCM messages received in the last 72 hours by path (ntfy#2394); servers that don't know it ignore it
    var received: DeviceReceivedCounts?

    enum CodingKeys: String, CodingKey {
        case id
        case fid
        case platform
        case version
        case delivery
        case topics
        case received
    }
}

/// One registered topic: the topic name for the app server, `sha256(baseUrl/topic)` for other servers.
struct DeviceTopic: Encodable, Equatable {
    let topic: String
}

struct DeviceRejectedTopic: Decodable, Equatable {
    let topic: String
    let code: Int
}

struct DeviceRegistrationResponse: Decodable, Equatable {
    let success: Bool
    let id: String?
    /// What the server wants this device to do
    let requestedDelivery: FcmDelivery
    let rejected: [DeviceRejectedTopic]

    enum CodingKeys: String, CodingKey {
        case success
        case id
        case requestedDelivery = "requested_delivery"
        case rejected
    }

    init(success: Bool, id: String?, requestedDelivery: FcmDelivery, rejected: [DeviceRejectedTopic]) {
        self.success = success
        self.id = id
        self.requestedDelivery = requestedDelivery
        self.rejected = rejected
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        success = try container.decodeIfPresent(Bool.self, forKey: .success) ?? false
        id = try container.decodeIfPresent(String.self, forKey: .id)
        // Missing or unknown counts as topic, so a server that doesn't know device delivery never takes us off FCM topics
        let delivery = try? container.decodeIfPresent(String.self, forKey: .requestedDelivery)
        requestedDelivery = delivery.flatMap { FcmDelivery(rawValue: $0) } ?? .topic
        rejected = try container.decodeIfPresent([DeviceRejectedTopic].self, forKey: .rejected) ?? []
    }
}

/// A publish the server refused, with its reason from the ntfy error body when there is one
struct PublishError: LocalizedError {
    let status: Int
    let reason: String?

    init(httpResponse: HTTPURLResponse, data: Data?) {
        status = httpResponse.statusCode
        reason = data.flatMap { try? JSONDecoder().decode(AuthCheckResponse.self, from: $0) }?.error
    }

    var errorDescription: String? {
        reason.map { "The server answered \(status): \($0)" } ?? "The server answered \(status)"
    }
}

/// A failed registration: network error (no status), or a non-2xx with the ntfy error code from the body.
struct DeviceRegistrationError: Equatable {
    var status: Int?
    var code: Int?
    /// Seconds from the Retry-After header (429)
    var retryAfter: TimeInterval?
    var reason: String

    init(status: Int? = nil, code: Int? = nil, retryAfter: TimeInterval? = nil, reason: String) {
        self.status = status
        self.code = code
        self.retryAfter = retryAfter
        self.reason = reason
    }

    init(httpResponse: HTTPURLResponse, data: Data?) {
        let body = data.flatMap { try? JSONDecoder().decode(AuthCheckResponse.self, from: $0) }
        self.init(
            status: httpResponse.statusCode,
            code: body?.code,
            retryAfter: DeviceRegistrationError.parseRetryAfter(httpResponse.value(forHTTPHeaderField: "Retry-After"), now: Date()),
            reason: "HTTP \(httpResponse.statusCode)"
        )
    }

    /// Retry-After is either delay-seconds or an HTTP date (RFC 9110).
    static func parseRetryAfter(_ value: String?, now: Date) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else {
            return nil
        }
        if let seconds = TimeInterval(value) {
            return seconds >= 0 ? seconds : nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else {
            return nil
        }
        return max(0, date.timeIntervalSince(now))
    }
}

enum DeviceRegistrationOutcome: Equatable {
    case registered(DeviceRegistrationResponse)
    case deleted
    /// Server without /v1/devices (old, rolled back, or devices disabled), or the device row is gone
    case notFound
    case failed(DeviceRegistrationError)

    /// Released servers without /v1/devices (up to v2.38.4) answer 400 with this code, since "v1" is a disallowed topic
    static let missingEndpointCode = 40010

    static func fromRegisterResponse(_ httpResponse: HTTPURLResponse, data: Data?) -> DeviceRegistrationOutcome {
        guard (200..<300).contains(httpResponse.statusCode) else {
            return fromFailure(httpResponse, data: data)
        }
        guard let data else {
            return .failed(DeviceRegistrationError(httpResponse: httpResponse, data: data))
        }
        do {
            return .registered(try JSONDecoder().decode(DeviceRegistrationResponse.self, from: data))
        } catch {
            return .failed(DeviceRegistrationError(reason: "cannot decode registration response: \(error)"))
        }
    }

    static func fromDeleteResponse(_ httpResponse: HTTPURLResponse, data: Data?) -> DeviceRegistrationOutcome {
        guard (200..<300).contains(httpResponse.statusCode) else {
            return fromFailure(httpResponse, data: data)
        }
        return .deleted
    }

    private static func fromFailure(_ httpResponse: HTTPURLResponse, data: Data?) -> DeviceRegistrationOutcome {
        let error = DeviceRegistrationError(httpResponse: httpResponse, data: data)
        let missingEndpoint = error.status == 404 || (error.status == 400 && error.code == missingEndpointCode)
        return missingEndpoint ? .notFound : .failed(error)
    }
}
