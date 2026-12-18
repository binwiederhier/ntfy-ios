import Testing
@testable import ntfy

struct HelpersTests {
    @Test(arguments: [
        ("https://ntfy.sh", "https://ntfy.sh"),
        ("https://ntfy.sh/", "https://ntfy.sh"),
        ("https://ntfy.sh///", "https://ntfy.sh"),
        ("  https://example.com/ \n", "https://example.com")
    ])
    func normalizeBaseUrlTrimsWhitespaceAndSlashes(input: String, expected: String) {
        #expect(normalizeBaseUrl(input) == expected)
    }

    @Test func topicUrlJoinsNormalizedBaseUrlAndTopic() {
        #expect(topicUrl(baseUrl: "https://ntfy.sh/", topic: "alerts") == "https://ntfy.sh/alerts")
        #expect(topicAuthUrl(baseUrl: "https://ntfy.sh", topic: "alerts") == "https://ntfy.sh/alerts/auth")
    }

    @Test(arguments: [
        ("https://ntfy.sh", "alerts", "ntfy.sh/alerts"),
        ("http://10.0.0.1:8080", "x", "10.0.0.1:8080/x")
    ])
    func topicShortUrlStripsScheme(baseUrl: String, topic: String, expected: String) {
        #expect(topicShortUrl(baseUrl: baseUrl, topic: topic) == expected)
    }

    @Test func topicHashIsStableSha256OfTopicUrl() {
        let hash = topicHash(baseUrl: "https://example.com", topic: "alerts")
        #expect(hash.count == 64)
        #expect(hash.allSatisfy { $0.isHexDigit })
        // Trailing slashes must not change the hash, or self-hosted subscriptions stop matching.
        #expect(hash == topicHash(baseUrl: "https://example.com/", topic: "alerts"))
        #expect(hash != topicHash(baseUrl: "https://example.com", topic: "other"))
    }

    @Test func firebaseTopicUsesPlainTopicOnlyForDefaultServer() {
        #expect(firebaseTopic(baseUrl: Config.appBaseUrl, topic: "alerts") == "alerts")
        #expect(firebaseTopic(baseUrl: Config.appBaseUrl + "/", topic: "alerts") == "alerts")

        let selfHosted = "https://example.com"
        #expect(firebaseTopic(baseUrl: selfHosted, topic: "alerts") == topicHash(baseUrl: selfHosted, topic: "alerts"))
    }

    /// Same values as the server test (TestServer_UpstreamBaseURL_*), so app and server agree on the upstream topic.
    @Test func topicHashWithKeyMatchesServer() {
        let baseUrl = "http://myserver.internal"
        #expect(topicHash(baseUrl: baseUrl, topic: "mytopic", key: nil)
            == "87c9cddf7b0105f5fe849bf084c6e600be0fde99be3223335199b4965bd7b735")
        #expect(topicHash(baseUrl: baseUrl, topic: "mytopic", key: "")
            == "87c9cddf7b0105f5fe849bf084c6e600be0fde99be3223335199b4965bd7b735")
        #expect(topicHash(baseUrl: baseUrl + "/", topic: "mytopic", key: "0123456789abcdef0123456789abcdef")
            == "fe00c3456f445311c0d3b614960b059d7db66c46466e77e161a1ccc32c1c782e")
    }

    @Test func firebaseTopicUsesCachedUpstreamTopicKey() {
        let selfHosted = "https://keyed-firebase-topic.example.com"
        defer { Store.saveUpstreamTopicKey(baseUrl: selfHosted, key: nil) }

        #expect(firebaseTopic(baseUrl: selfHosted, topic: "alerts") == topicHash(baseUrl: selfHosted, topic: "alerts", key: nil))
        Store.saveUpstreamTopicKey(baseUrl: selfHosted + "/", key: "0123456789abcdef")
        #expect(Store.getUpstreamTopicKey(baseUrl: selfHosted) == "0123456789abcdef")
        #expect(firebaseTopic(baseUrl: selfHosted, topic: "alerts") == topicHash(baseUrl: selfHosted, topic: "alerts", key: "0123456789abcdef"))
        #expect(firebaseTopic(baseUrl: selfHosted, topic: "alerts") != topicHash(baseUrl: selfHosted, topic: "alerts", key: nil))

        // An empty key removes it again
        Store.saveUpstreamTopicKey(baseUrl: selfHosted, key: "")
        #expect(Store.getUpstreamTopicKey(baseUrl: selfHosted) == nil)

        // The app's own server never uses a key
        #expect(firebaseTopic(baseUrl: Config.appBaseUrl, topic: "alerts", key: "0123456789abcdef") == "alerts")
    }

    @Test(arguments: [
        ("a,b, ,,c", ["a", "b", "c"]),
        ("", []),
        (nil, [])
    ] as [(String?, [String])])
    func parseAllTagsDropsBlankEntries(input: String?, expected: [String]) {
        #expect(parseAllTags(input) == expected)
    }

    @Test func emojiTagsAreSplitFromPlainTags() {
        #expect(parseEmojiTags("tada,backup") == ["🎉"])
        #expect(parseNonEmojiTags("tada,backup") == ["backup"])
    }
}
