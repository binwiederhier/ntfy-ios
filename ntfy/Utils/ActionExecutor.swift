import Foundation
import UIKit

struct ActionExecutor {
    private static let tag = "ActionExecutor"

    /// Calls completionHandler on the main queue once the action is done; for "http", when the request has finished
    static func execute(_ action: Action, completionHandler: @escaping () -> Void = {}) {
        Log.d(tag, "Executing user action", action)
        switch action.action {
        case "view":
            if let url = URL(string: action.url ?? "") {
                open(url: url)
            } else {
                Log.w(tag, "Unable to parse action URL", action)
            }
        case "http":
            http(action, completionHandler: completionHandler)
            return
        default:
            Log.w(tag, "Action \(action.action) not supported", action)
        }
        completionHandler()
    }
    
    private static func http(_ action: Action, completionHandler: @escaping () -> Void) {
        guard let actionUrl = action.url, let url = URL(string: actionUrl) else {
            Log.w(tag, "Unable to execute HTTP action, no or invalid URL", action)
            completionHandler()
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

        var backgroundTask = UIBackgroundTaskIdentifier.invalid
        let task = URLSession.shared.dataTask(with: request) { (data, response, error) in
            defer {
                DispatchQueue.main.async {
                    completionHandler()
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                }
            }
            guard error == nil else {
                Log.e(self.tag, "Error performing HTTP \(method)", error!)
                return
            }
            Log.d(self.tag, "HTTP \(method) succeeded", response)
        }
        // If the background time (about 30 seconds) runs out first, give up, or iOS would end the app
        backgroundTask = UIApplication.shared.beginBackgroundTask { task.cancel() }
        task.resume()
    }
    
    private static func open(url: URL) {
        Log.d(tag, "Opening URL \(url)")
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
}
