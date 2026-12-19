# Testing

## How we test

Tests follow a pyramid. Each layer up has fewer tests, but each one exercises more of the real system.

1. **Unit tests (wide).** Pure logic and Core Data, in process. Message parsing, notification content, Firebase topic
   names, and the `Store` against an in-memory database. Fast, and run in CI on every pull request.
2. **Integration tests (narrower).** A component talking to its real neighbor. For example, `ApiService` and the
   NSE against HTTP responses, first stubbed, then a real `ntfy serve`.
3. **End-to-end tests (fewest, deepest).** The app in the simulator. Pushes injected with `xcrun simctl push` and UI
   flows driven by XCUITest.

Start at the bottom. A bug fix gets a failing unit test first, then moves up a layer only when the bug lives
between components.

## Conventions

We use [Swift Testing](https://developer.apple.com/documentation/testing) and follow its documented idioms rather
than restating them here. Specific to this repo:

- Tests mirror the source tree, one file per source file: `ntfy/Persistence/Store.swift` is tested in
  `ntfyTests/Persistence/StoreTests.swift`.
- Inputs that vary are parameterized with `@Test(arguments:)` instead of a test per case.
- Each test that touches Core Data creates its own `Store(inMemory: true)`. Tests that touch the store's main-queue
  context are `@MainActor`.
- No real network in unit tests. Use `example.com` hosts in fixtures.
- Adding a Core Data model version: add the previous current version to `ModelMigrationTests.shippedVersions`, so
  stores from every earlier version are tested against the new one.

## Running

Lint (SwiftLint plus plist, JSON, XML and shell checks):

```bash
scripts/lint.sh
```

Tests, the same way CI runs them. The Firebase placeholder is only needed if you don't have a real
`GoogleService-Info.plist`; ad-hoc signing avoids needing an Apple developer team on the simulator.

```bash
scripts/dummy-firebase-plist.sh
xcodebuild test \
  -project ntfy.xcodeproj \
  -scheme ntfy \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest' \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=
```

In Xcode, `Cmd+U` runs the same tests. CI (`.github/workflows/ci.yml`) runs lint, then tests, on every pull request and
push to `main`.

## Integration tests

`DeviceDeliveryIntegrationTests` runs the app's real `DeviceRegistrar`, `ApiService` and `Store` against a local
`ntfy serve`. It covers:
- registration, and the topic and device switch;
- one phone's life across launches: a rollout to device, a rollback, the server losing the row, and removing the last
  subscription;
- a topic added on device delivery, 101 topics, and a topic the user can't read;
- an old server;
- polls and deleted messages (why those matter: [delivery.md](delivery.md));
- the server's real iOS push, and a truncated one with the fetch of the full message.
Firebase is faked on both ends:
- the app's topic calls are recorded;
- the server gets a throwaway key that can't reach Google, so a device send is checked in its log ("Queued Firebase
  message").

`.github/workflows/integration.yml` runs them next to CI. Locally (needs Go):

```bash
mkdir -p build/servers
scripts/integration/build-server.sh 0e0540b0aa3e981bda861e4db44b9ae1b05707d6 build/servers/ntfy build/servers/ios-push.json
scripts/integration/build-server.sh v2.38.4 build/servers/ntfy-old
scripts/integration/fake-firebase-key.sh build/servers/firebase.json
NTFY_SERVER=build/servers/ntfy NTFY_OLD_SERVER=build/servers/ntfy-old FIREBASE_KEY=build/servers/firebase.json \
  IOS_PUSH=build/servers/ios-push.json scripts/integration/run.sh [scenario...]
```

Use the refs from `integration.yml`. A run starts one server per scenario on port 18090, and builds the app with
`APP_BASE_URL` pointing at it. Without `NTFY_INTEGRATION` set, these tests are skipped, so `xcodebuild test` doesn't
need a server.

Not covered, and checked on a phone before a release: real FCM/APNs delivery, and a real Firebase installation ID (the
simulator with the placeholder plist gets none).

## Known gaps

- Unit tests cover helpers, message parsing, notification content and the `Store`. `ApiService`,
  `SubscriptionManager` and the NSE's `didReceive` have no tests.
- `ApiService` creates its own `URLSession`, so tests can't stub HTTP without a small change.
- There is no UI test target.
- CI doesn't collect code coverage.

## Next up

1. **Integration layer.** Let `ApiService` take a `URLSessionConfiguration`, then stub responses with a
   [`URLProtocol`](https://developer.apple.com/documentation/foundation/urlprotocol) subclass. Cover polling and the
   NSE's `poll_request` fetch.
2. **End-to-end layer.** Add a UI test target. Use `xcrun simctl push` to deliver sample payloads to the simulator
   and check what the app and NSE do with them.
3. **Coverage gate.** Once the layers above exist, run with `-enableCodeCoverage YES` and fail CI below a threshold.
