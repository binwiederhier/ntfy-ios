import Testing
import UserNotifications
@testable import ntfy

struct CriticalAlertsWarningTests {
    @Test(arguments: [
        (true, UNAuthorizationStatus.authorized, false, true),
        (true, .denied, false, true),
        (true, .denied, true, true),
        (true, .notDetermined, false, false),
        (true, .authorized, true, false),
        (false, .authorized, false, false)
    ])
    func warnsOnlyWhenEnabledWithoutPermission(
        isEnabled: Bool, status: UNAuthorizationStatus, isAuthorized: Bool, want: Bool
    ) {
        var warning = CriticalAlertsWarning()
        let got = warning.shouldWarn(isEnabled: isEnabled, status: status, isAuthorized: isAuthorized)
        #expect(got == want)
    }

    @Test func warnsOncePerRevocation() {
        var warning = CriticalAlertsWarning()
        let got = [false, false, true, false].map { isAuthorized in
            warning.shouldWarn(isEnabled: true, status: .authorized, isAuthorized: isAuthorized)
        }
        #expect(got == [true, false, false, true])
    }
}
