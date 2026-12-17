import Foundation
import CryptoKit

func topicUrl(baseUrl: String, topic: String) -> String {
    return "\(normalizeBaseUrl(baseUrl))/\(topic)"
}

func topicShortUrl(baseUrl: String, topic: String) -> String {
    return shortUrl(url: topicUrl(baseUrl: baseUrl, topic: topic))
}

func topicAuthUrl(baseUrl: String, topic: String) -> String {
    return "\(normalizeBaseUrl(baseUrl))/\(topic)/auth"
}

/// Upstream topic of a subscription on another server, using the server's cached upstream topic key (if any).
func topicHash(baseUrl: String, topic: String) -> String {
    return topicHash(baseUrl: baseUrl, topic: topic, key: Store.getUpstreamTopicKey(baseUrl: baseUrl))
}

/// SHA256 of "<baseUrl>/<topic>", or of "<baseUrl>/<topic>/<key>" if the server sets upstream-topic-key.
/// Must match upstreamTopic in the ntfy server (server/server.go).
func topicHash(baseUrl: String, topic: String, key: String?) -> String {
    var url = topicUrl(baseUrl: normalizeBaseUrl(baseUrl), topic: topic)
    if let key, !key.isEmpty {
        url += "/\(key)"
    }
    let digest = SHA256.hash(data: Data(url.utf8))
    return digest.compactMap { String(format: "%02x", $0)}.joined()
}

func firebaseTopic(baseUrl: String, topic: String) -> String {
    return firebaseTopic(baseUrl: baseUrl, topic: topic, key: Store.getUpstreamTopicKey(baseUrl: baseUrl))
}

func firebaseTopic(baseUrl: String, topic: String, key: String?) -> String {
    return normalizeBaseUrl(baseUrl) == normalizeBaseUrl(Config.appBaseUrl)
        ? topic
        : topicHash(baseUrl: baseUrl, topic: topic, key: key)
}

func normalizeBaseUrl(_ baseUrl: String) -> String {
    var normalized = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    while normalized.hasSuffix("/") {
        normalized.removeLast()
    }
    return normalized
}

func shortUrl(url: String) -> String {
    return url
        .replacingOccurrences(of: "http://", with: "")
        .replacingOccurrences(of: "https://", with: "")
}

func formatBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
}

func parseAllTags(_ tags: String?) -> [String] {
    return (tags?.components(separatedBy: ",") ?? [])
        .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
}

func parseEmojiTags(_ tags: String?) -> [String] {
    return parseEmojiTags(parseAllTags(tags))
}

func parseEmojiTags(_ tags: [String]?) -> [String] {
    guard let tags = tags else { return [] }
    var emojiTags: [String] = []
    for tag in tags {
        if let emoji = EmojiManager.shared.getEmojiByAlias(alias: tag) {
            emojiTags.append(emoji.getUnicode())
        }
    }
    return emojiTags
}

func parseNonEmojiTags(_ tags: String?) -> [String] {
    return parseAllTags(tags)
        .filter { EmojiManager.shared.getEmojiByAlias(alias: $0) == nil }
}
