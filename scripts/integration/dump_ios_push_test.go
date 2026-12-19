package firebase

// Copied into an ntfy checkout by build-server.sh: writes the iOS device pushes this server version builds, a short
// message and one long enough to be truncated.

import (
	"encoding/json"
	"os"
	"strings"
	"testing"

	"heckel.io/ntfy/v2/model"
)

func TestDumpIOSPush(t *testing.T) {
	out := os.Getenv("IOS_PUSH_OUT")
	dumpIOSPush(t, "Hello body", out)
	dumpIOSPush(t, strings.Repeat("long body ", 400), strings.TrimSuffix(out, ".json")+"-truncated.json")
}

func dumpIOSPush(t *testing.T, body, path string) {
	m := &model.Message{
		ID:       "abcDEF123456",
		Time:     1797638487,
		Event:    model.MessageEvent,
		Topic:    "integration",
		Title:    "Hello title",
		Message:  body,
		Priority: 4,
		Tags:     []string{"warning"},
		Click:    "https://example.com",
	}
	fm, err := toDeviceMessage(m, "ios", "https://ntfy.sh")
	if err != nil {
		t.Fatal(err)
	}
	b, err := json.MarshalIndent(withFID(fm, "fakeFid"), "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, b, 0o644); err != nil {
		t.Fatal(err)
	}
}
