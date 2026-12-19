# Delivery, polls and deleted messages

## Two ways a message arrives

- **Push:** through FCM topics (the old path) or sent straight to this device's Firebase installation ID (FID), known as
  device delivery ([ntfy#2251](https://github.com/binwiederhier/ntfy/issues/2251)). The server picks which one through
  `requested_delivery`, and `DeviceRegistrar` switches between them.
- **Poll:** `GET /<topic>/json?poll=1&since=<id>`. The app polls when it launches, when it opens on device delivery, and
  a minute after switching to device.

## Only polls move the cursor

`Subscription.lastNotificationId` is the `since=` cursor, and only a poll moves it. If a push moved it, a dropped
push would be skipped for good:

```
push A  ✗ dropped
push B  → cursor = B
poll since=B → nothing after B, so A is lost
```

Device sends aren't retried, so a dropped push really can happen. Because the cursor trails behind pushed messages,
polls return messages the app already has. They're skipped by id.

## Why deleted ids are remembered

A pushed message is usually newer than the cursor. Once you delete it, its id isn't in the store anymore, so without a
record the next poll stores it again. `DeletedNotification` holds the id and the message's time.

## Why "the poll passed it" isn't enough

`since=C` returns every message **written after C, or published in C's second or later**
(`message/cache.go`, `MessagesAfterMarker`). Times are whole seconds. That causes two cases:

```
Same second: A and B both at 12:00:05; you delete A
  poll → A, B → cursor = B
  poll since=B → A again (same second as B)

Late write: a cluster node loses its database, pushes A at 12:00:05, writes it at 12:10
  poll → C (12:03) → cursor = C
  poll since=C → A (written after C)
```

The server allows the second case on purpose, so that a node cut off from the database keeps delivering.

## The rule

A deleted id is kept until the poll cursor is more than `Store.deletedIdWindow` (1 hour) newer than the message.

- **Covers:** same-second replays, and nodes that reconnect within an hour. A node that's down longer than that is an
  outage, and a deleted notification may show up once more.
- **Stays small:** deleting a message an hour or more behind the cursor stores nothing, so "Delete all" on old history
  costs nothing. What's kept is recent deletes the cursor hasn't moved past, plus quiet topics until their next message.
- **Unknown cursor:** if the cursor's message isn't stored, the id is kept until a poll moves the cursor.
