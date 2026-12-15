package errintake

import (
	"regexp"
	"testing"
)

func TestParseEnvelopeMultiItem(t *testing.T) {
	body := `{"event_id":"abc","dsn":"https://k@h/1"}
{"type":"event"}
{"message":"hi"}
{"type":"transaction"}
{"transaction":"t"}
{"type":"attachment","length":11}
hello
world
{"type":"event"}
{"message":"last"}`
	h, items, err := ParseEnvelope([]byte(body))
	if err != nil {
		t.Fatal(err)
	}
	if h["event_id"] != "abc" {
		t.Fatalf("header: %v", h)
	}
	want := []string{"event", "transaction", "attachment", "event"}
	if len(items) != len(want) {
		t.Fatalf("got %d items", len(items))
	}
	for i, w := range want {
		if items[i].Type != w {
			t.Errorf("item %d type %q want %q", i, items[i].Type, w)
		}
	}
	if string(items[2].Payload) != "hello\nworld" {
		t.Errorf("attachment payload %q", items[2].Payload)
	}
	if string(items[3].Payload) != `{"message":"last"}` {
		t.Errorf("last payload %q", items[3].Payload)
	}
}

func TestParseEnvelopeBad(t *testing.T) {
	for _, b := range []string{"", "garbage", "{}\nnot json\n{}"} {
		if _, _, err := ParseEnvelope([]byte(b)); err == nil {
			t.Errorf("expected error for %q", b)
		}
	}
}

func TestParseStoreAndLevel(t *testing.T) {
	ev, err := ParseStore([]byte(`{"level":"warning"}`))
	if err != nil || EventLevel(ev) != "warning" {
		t.Fatalf("%v %v", ev, err)
	}
	if EventLevel(map[string]any{}) != "error" {
		t.Error("default level")
	}
	if _, err := ParseStore([]byte("nope")); err == nil {
		t.Error("expected error")
	}
}

func TestEventIDGenerated(t *testing.T) {
	if EventID(map[string]any{"event_id": "given"}) != "given" {
		t.Error("should keep given id")
	}
	id := EventID(map[string]any{})
	if !regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(id) {
		t.Errorf("bad id %q", id)
	}
	if id == EventID(map[string]any{}) {
		t.Error("ids should differ")
	}
}
