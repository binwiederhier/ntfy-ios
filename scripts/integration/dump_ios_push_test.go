package firebase

// Copied into an ntfy checkout by build-server.sh: writes the iOS device push this server version builds.

import (
	"encoding/json"
	"os"
	"testing"

	"heckel.io/ntfy/v2/model"
)

func TestDumpIOSPush(t *testing.T) {
	m := &model.Message{
		ID:       "abcDEF123456",
		Time:     1797638487,
		Event:    model.MessageEvent,
		Topic:    "integration",
		Title:    "Hello title",
		Message:  "Hello body",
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
	if err := os.WriteFile(os.Getenv("IOS_PUSH_OUT"), b, 0o644); err != nil {
		t.Fatal(err)
	}
}
