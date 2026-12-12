package logs

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

func TestDetectLevel(t *testing.T) {
	for msg, want := range map[string]string{
		"ERROR boom":      "error",
		"panic: x":        "error",
		"Traceback (most": "error",
		"fatal crash":     "error",
		"WARNING disk":    "warn",
		"INFO up":         "info",
		"error and warn":  "error",
		"GET / 200":       "",
		"terrorist":       "",
	} {
		if got := DetectLevel(msg); got != want {
			t.Errorf("DetectLevel(%q) = %q, want %q", msg, got, want)
		}
	}
}

func TestNewLineTruncates(t *testing.T) {
	const suffix = " …[truncated]"
	// multi-byte runes so the cut lands mid-rune
	l := NewLine(time.Now(), "web", "c1", "stdout", strings.Repeat("é", 10000)+"\r\n")
	if len(l.M) > MaxLineBytes+len(suffix) || !strings.HasSuffix(l.M, suffix) || !utf8.ValidString(l.M) {
		t.Fatalf("bad truncation: len=%d valid=%v", len(l.M), utf8.ValidString(l.M))
	}
	if s := NewLine(time.Now(), "web", "c1", "stdout", "hi\r\n"); s.M != "hi" {
		t.Fatalf("CRLF not stripped: %q", s.M)
	}
}

func TestNewLineTruncatesMidRune(t *testing.T) {
	const suffix = " …[truncated]"
	// 3-byte runes; 16384 % 3 == 1 so the raw cut lands mid-rune
	in := strings.Repeat("€", 6000)
	want := strings.Repeat("€", MaxLineBytes/3) + suffix
	l := NewLine(time.Now(), "web", "c1", "stdout", in)
	if !utf8.ValidString(l.M) || l.M != want {
		t.Fatalf("mid-rune cut wrong: len=%d valid=%v", len(l.M), utf8.ValidString(l.M))
	}
}

func TestNewLineInvalidUTF8(t *testing.T) {
	l := NewLine(time.Now(), "web", "c1", "stderr", "\xff\xfeok")
	b, err := json.Marshal(l)
	if err != nil {
		t.Fatal(err)
	}
	var back Line
	if err := json.Unmarshal(b, &back); err != nil || back.M != l.M {
		t.Fatalf("round trip: %v %q", err, back.M)
	}
	if l.T.Location() != time.UTC {
		t.Fatal("T not UTC")
	}
}
