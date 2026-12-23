#!/bin/bash
# Runs DeviceDeliveryIntegrationTests: the app in the simulator against a local ntfy server, one scenario per server.
# Usage: run.sh [scenario...]   (default: all; see the scenario_* functions)
#
# Needs: NTFY_SERVER (ntfy with /v1/devices), NTFY_OLD_SERVER (a release without it), FIREBASE_KEY
# (fake-firebase-key.sh) and IOS_PUSH (build-server.sh's payload). Set SKIP_BUILD=1 to reuse the last build.
# See docs/dev/testing.md.
set -u
cd "$(dirname "$0")/../.." || exit 1

: "${NTFY_SERVER:?}" "${NTFY_OLD_SERVER:?}" "${FIREBASE_KEY:?}" "${IOS_PUSH:?}"
WORK=${WORK:-build/integration}
PORT=18090
DESTINATION=${DESTINATION:-platform=iOS Simulator,name=iPhone 17,OS=latest}
XCODE_FLAGS=(-project ntfy.xcodeproj -scheme ntfy -derivedDataPath build/DerivedData
  -clonedSourcePackagesDirPath build/SourcePackages COMPILER_INDEX_STORE_ENABLE=NO
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=)
PASS=0
FAIL=0
SERVER_PID=

wait_for() { # <seconds> <command...>: polls until the command succeeds
  local deadline=$((SECONDS + $1))
  until "${@:2}" >/dev/null 2>&1; do
    [ $SECONDS -lt $deadline ] || return 1
    sleep 0.2
  done
}

start_server() { # <binary> <default delivery, or - for an old server> <state dir> [default access]
  rm -rf "$3"
  mkdir -p "$3"
  if [ "$2" = "-" ]; then
    "$1" serve --listen-http 127.0.0.1:$PORT --base-url http://127.0.0.1:$PORT --cache-file "$3/cache.db" \
      > "$3/server.log" 2>&1 &
  else
    "$1" --log-level debug serve --listen-http 127.0.0.1:$PORT --base-url http://127.0.0.1:$PORT \
      --cache-file "$3/cache.db" --auth-file "$3/auth.db" --auth-default-access "${4:-read-write}" \
      --firebase-key-file "$FIREBASE_KEY" --experimental-firebase-default-delivery "$2" > "$3/server.log" 2>&1 &
  fi
  SERVER_PID=$!
  wait_for 10 curl -sf "127.0.0.1:$PORT/v1/health" && return
  echo "  FAIL server did not start:"
  cat "$3/server.log"
  FAIL=$((FAIL + 1))
  return 1
}

stop_server() {
  [ -n "$SERVER_PID" ] || return 0
  kill "$SERVER_PID" 2>/dev/null
  wait "$SERVER_PID" 2>/dev/null
  SERVER_PID=
}

run_test() { # <scenario> <test name>
  TEST_RUNNER_NTFY_INTEGRATION="$1" TEST_RUNNER_NTFY_INTEGRATION_PUSH="$(cd "$(dirname "$IOS_PUSH")" && pwd)/$(basename "$IOS_PUSH")" \
    TEST_RUNNER_NTFY_INTEGRATION_STATE="$(cd "$WORK" && pwd)/state.plist" \
    xcodebuild test-without-building "${XCODE_FLAGS[@]}" -destination "$DESTINATION" \
    -only-testing:"ntfyTests/DeviceDeliveryIntegrationTests/$2()" > "$WORK/test-$1.log" 2>&1
  local rc=$?
  # A test whose scenario didn't reach it is skipped, and xcodebuild still exits 0
  [ $rc = 0 ] && grep -q "✔ Test $2() passed" "$WORK/test-$1.log" && return 0
  grep -E "✘|Expectation failed|recorded an issue|skipped|\\.swift:[0-9]+:[0-9]+: error:" "$WORK/test-$1.log" | sed 's/^/    /' | head -12
  return 1
}

check() { # <label> <command...>
  if "${@:2}"; then
    echo "  ok   $1"
    PASS=$((PASS + 1))
  else
    echo "  FAIL $1"
    FAIL=$((FAIL + 1))
  fi
}

db() { sqlite3 "$D/auth.db" "$1"; }
is() { [ "$(db "$1")" = "$2" ]; } # <query> <expected>
queued_device_send() { wait_for 10 grep -q "Queued Firebase message for 1 of 1 device(s)" "$D/server.log"; }

scenario_topic() {
  D=$WORK/topic
  start_server "$NTFY_SERVER" topic "$D" || return
  check "app: registers and stays on FCM topics" run_test topic topicServerKeepsTheAppOnTopics
  check "server: row delivery=topic, requested=topic" is "select delivery||','||requested_delivery from device where fid='fidTopic'" "topic,topic"
  check "server: the topic is stored for the device" is "select count(*) from device_topic t join device d on d.id=t.device_id where d.fid='fidTopic' and t.topic='it-topic'" 1
  stop_server
}

scenario_device() {
  D=$WORK/device
  start_server "$NTFY_SERVER" device "$D" || return
  check "app: reports device first, then leaves FCM topics" run_test device deviceServerSwitchesTheAppAfterReporting
  check "server: row delivery=device" is "select delivery from device where fid='fidDevice'" device
  check "server: a publish queues a device send" queued_device_send
  stop_server
}

scenario_rollout() {
  D=$WORK/rollout
  start_server "$NTFY_SERVER" topic "$D" || return
  check "app: first registration stays on topics" run_test rollout-1 rolloutStartsOnTopic
  check "server: row requested=topic before the flip" is "select requested_delivery from device where fid='fidRollout'" topic
  db "update device set requested_delivery='device' where fid='fidRollout'"
  check "app: the next registration switches to device, same id" run_test rollout-2 rolloutFlipSwitchesToDevice
  check "server: row delivery=device after the flip" is "select delivery from device where fid='fidRollout'" device
  check "server: one row for the device" is "select count(*) from device where fid='fidRollout'" 1
  check "server: a publish queues a device send" queued_device_send
  db "update device set requested_delivery='topic' where fid='fidRollout'"
  check "app: a rollback switches back to FCM topics" run_test rollout-3 rollbackSwitchesTheAppBackToTopics
  check "server: row delivery=topic after the rollback" is "select delivery from device where fid='fidRollout'" topic
  db "delete from device_topic where device_id in (select id from device where fid='fidRollout'); delete from device where fid='fidRollout'"
  check "app: a lost row is registered again" run_test rollout-4 lostRowIsRegisteredAgain
  check "server: one row again" is "select count(*) from device where fid='fidRollout'" 1
  check "app: removing the last subscription deletes the registration" run_test rollout-5 removingTheLastSubscriptionDeletesTheRegistration
  check "server: no row left" is "select count(*) from device where fid='fidRollout'" 0
  stop_server
}

scenario_added() {
  D=$WORK/added
  start_server "$NTFY_SERVER" device "$D" || return
  check "app: a subscription added on device delivery is registered" run_test added subscriptionAddedOnDeviceIsRegistered
  check "server: both topics stored" is "select count(*) from device_topic t join device d on d.id=t.device_id where d.fid='fidAdded'" 2
  stop_server
}

scenario_many() {
  D=$WORK/many
  start_server "$NTFY_SERVER" device "$D" || return
  check "app: 101 topics (40070) keeps it on FCM topics" run_test many tooManyTopicsStaysOnTopics
  check "server: no row" is "select count(*) from device where fid='fidMany'" 0
  stop_server
}

scenario_rejected() {
  D=$WORK/rejected
  start_server "$NTFY_SERVER" topic "$D" deny-all || return
  check "app: an unreadable topic is rejected, the rest registers" run_test rejected unreadableTopicIsRejected
  check "server: the device is registered" is "select count(*) from device where fid='fidRejected'" 1
  check "server: row without the topic" is "select count(*) from device_topic t join device d on d.id=t.device_id where d.fid='fidRejected'" 0
  stop_server
}

scenario_truncated() {
  D=$WORK/truncated
  start_server "$NTFY_SERVER" topic "$D" || return
  check "app: a truncated push fetches the full message" run_test truncated truncatedPushFetchesTheFullMessage
  stop_server
}

scenario_old() {
  D=$WORK/old
  start_server "$NTFY_OLD_SERVER" - "$D" || return
  check "server: answers 400 with code 40010" sh -c "curl -s -X POST 127.0.0.1:$PORT/v1/devices -d '{}' | grep -q 40010"
  check "app: stays on topics, even with the toggle on" run_test old oldServerKeepsTopicsEvenWithTheToggle
  stop_server
}

scenario_poll() {
  D=$WORK/poll
  start_server "$NTFY_SERVER" topic "$D" || return
  check "app: a deleted message stays deleted across polls" run_test poll deletedMessageStaysDeletedAcrossPolls
  stop_server
}

scenario_replay() {
  D=$WORK/replay
  start_server "$NTFY_SERVER" topic "$D" || return
  check "app: a deleted message in the cursor's second stays deleted" run_test replay deletedMessageInTheCursorsSecondStaysDeleted
  stop_server
}

scenario_payload() {
  check "app: parses the server's iOS device push (aps.alert)" run_test payload devicePushPayloadParses
}

trap stop_server EXIT
mkdir -p "$WORK"
if [ "${SKIP_BUILD:-}" != 1 ]; then
  echo "== build (APP_BASE_URL=http://127.0.0.1:$PORT)"
  xcodebuild build-for-testing -showBuildTimingSummary "${XCODE_FLAGS[@]}" -destination "$DESTINATION" APP_BASE_URL="http://127.0.0.1:$PORT" \
    > "$WORK/build.log" 2>&1 || { tail -30 "$WORK/build.log"; exit 1; }
fi
# CI boots the simulator in the background while the app builds
if [ -n "${SIMULATOR:-}" ]; then
  echo "== wait for the simulator"
  xcrun simctl bootstatus "$SIMULATOR" -b > "$WORK/boot.log" 2>&1 || { tail -5 "$WORK/boot.log"; exit 1; }
fi
[ $# -gt 0 ] || set -- topic device rollout added many rejected old poll replay payload truncated
for s in "$@"; do
  echo "== $s"
  "scenario_$s"
done
echo "passed $PASS, failed $FAIL"
[ $FAIL = 0 ]
