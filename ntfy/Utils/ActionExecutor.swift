import Foundation
import UIKit
import UserNotifications

struct ActionExecutor {
    private static let tag = "ActionExecutor"

    /// Runs the action, then calls `completion` on the main queue with whether it succeeded. If the action has `clear`
    /// set, a success also clears the notification that shows the message. For "http" that means a 2xx answer, see
    /// https://docs.ntfy.sh/publish/#send-http-request. Tests pass their own `session` and `clear`.
    static func execute(
        _ action: Action,
        messageId: String,
        session: URLSession = .shared,
        clear: @escaping (String) -> Void = clearNotification,
        completion: @escaping (Bool) -> Void = { _ in }
    ) {
        Log.d(tag, "Executing user action", action)
        let finish = { (succeeded: Bool) in
            DispatchQueue.main.async {
                if succeeded && action.clear == true {
                    clear(messageId)
                }
                completion(succeeded)
            }
        }
        switch action.action {
        case "view":
            if let url = URL(string: action.url ?? "") {
                open(url: url)
                finish(true)
            } else {
                Log.w(tag, "Unable to parse action URL", action)
                finish(false)
            }
        case "http":
            http(action, session: session, completion: finish)
        default:
            Log.w(tag, "Action \(action.action) not supported", action)
            finish(false)
        }
    }

    /// The identifiers of the requests that show the message. They only match the message ID if the app created the
    /// notification after a poll; a push has the server's collapse ID or a random one. The userInfo works for both.
    static func identifiers(of requests: [UNNotificationRequest], forMessage messageId: String) -> [String] {
        requests
            .filter { $0.content.userInfo["id"] as? String == messageId }
            .map(\.identifier)
    }

    private static func clearNotification(messageId: String) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notifications in
            center.removeDeliveredNotifications(withIdentifiers: identifiers(of: notifications.map(\.request), forMessage: messageId))
        }
    }
    
    private static func http(_ action: Action, session: URLSession, completion: @escaping (Bool) -> Void) {
        guard let actionUrl = action.url, let url = URL(string: actionUrl) else {
            Log.w(tag, "Unable to execute HTTP action, no or invalid URL", action)
            completion(false)
            return
        }
        let method = action.method ?? "POST" // POST is the default!!
        let body = action.body ?? ""

        Log.d(tag, "Performing HTTP \(method) \(url)")
        
        var request = URLRequest(url: url)
        request.httpMethod = method
        action.headers?.forEach { key, value in
            request.setValue(value, forHTTPHeaderField: key)
        }
        if !["GET", "HEAD"].contains(method) {
            request.httpBody = body.data(using: .utf8)
        }
        session.dataTask(with: request) { (data, response, error) in
            guard error == nil else {
                Log.e(self.tag, "Error performing HTTP \(method)", error!)
                completion(false)
                return
            }
            guard let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) else {
                Log.w(self.tag, "HTTP \(method) failed", response)
                completion(false)
                return
            }
            Log.d(self.tag, "HTTP \(method) succeeded", response)
            completion(true)
        }.resume()
    }
    
    private static func open(url: URL) {
        Log.d(tag, "Opening URL \(url)")
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
}
