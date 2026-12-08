import Testing
@testable import ntfy

@MainActor
struct SubscriptionTests {
    let store = Store(inMemory: true)

    @Test(arguments: [
        (nil, "example.com/garage"),
        ("", "example.com/garage"),
        ("Garage door", "Garage door"),
    ] as [(String?, String)])
    func displayNameFallsBackToShortUrl(customDisplayName: String?, want: String) {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "garage")
        subscription.customDisplayName = customDisplayName
        #expect(subscription.displayName() == want)
    }

    @Test(arguments: [
        (nil, "garage"),
        ("", "garage"),
        ("Garage door", "Garage door")
    ] as [(String?, String)])
    func displayNameHidesServerWhenAsked(customDisplayName: String?, want: String) {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "garage")
        subscription.customDisplayName = customDisplayName
        #expect(subscription.displayName(showServer: false) == want)
    }

    @Test func newSubscriptionUsesGlobalCriticalAlerts() {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "garage")
        #expect(subscription.criticalAlertsSetting == .useGlobal)
    }

    @Test(arguments: [
        (Int16(-1), CriticalAlertsSetting.useGlobal),
        (0, .off),
        (1, .on),
        (7, .useGlobal)
    ])
    func criticalAlertsSettingFromStoredValue(stored: Int16, want: CriticalAlertsSetting) {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "garage")
        subscription.criticalAlerts = stored
        #expect(subscription.criticalAlertsSetting == want)
    }
}
