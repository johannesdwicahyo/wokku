// Package logs collects app container logs into gzip NDJSON blocks.
package logs

import (
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

// MaxLineBytes caps a single message; longer ones are truncated.
const MaxLineBytes = 16384

const truncSuffix = " …[truncated]"

// Line is one log line. JSON keys are short because blocks hold millions.
type Line struct {
	T time.Time `json:"t"`
	P string    `json:"p"` // process
	C string    `json:"c"` // container
	S string    `json:"s"` // stream
	L string    `json:"l"` // level
	M string    `json:"m"` // message
}

// Ported from the engine's Log::LEVEL_PATTERNS (app/models/log.rb); checked in order.
var levelPatterns = []struct {
	level string
	re    *regexp.Regexp
}{
	{"error", regexp.MustCompile(`(?i)\b(ERROR|FATAL|CRITICAL|exception|panic|traceback)\b`)},
	{"warn", regexp.MustCompile(`(?i)\b(WARN|WARNING)\b`)},
	{"info", regexp.MustCompile(`(?i)\b(INFO|NOTICE)\b`)},
}

// DetectLevel returns "error", "warn", "info", or "" when nothing matches.
func DetectLevel(msg string) string {
	for _, p := range levelPatterns {
		if p.re.MatchString(msg) {
			return p.level
		}
	}
	return ""
}

// NewLine builds a Line: trims the trailing newline, scrubs invalid UTF-8,
// truncates to MaxLineBytes, detects the level, and normalises T to UTC.
func NewLine(t time.Time, process, container, stream, msg string) Line {
	msg = strings.ToValidUTF8(strings.TrimRight(msg, "\r\n"), "�")
	if len(msg) > MaxLineBytes {
		cut := MaxLineBytes
		for cut > 0 && !utf8.RuneStart(msg[cut]) {
			cut--
		}
		msg = msg[:cut] + truncSuffix
	}
	return Line{T: t.UTC(), P: process, C: container, S: stream, L: DetectLevel(msg), M: msg}
}
