// Package errintake is Sentry-compatible error intake for a wokkud host.
// (Directory is internal/errors; the package name avoids shadowing stdlib errors.)
package errintake

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
)

// Item is one envelope item: its header "type" and raw payload.
type Item struct {
	Type    string
	Payload []byte
}

// decodeObj decodes one JSON object; UseNumber keeps large ints exact.
func decodeObj(b []byte) (map[string]any, error) {
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.UseNumber()
	var m map[string]any
	if err := dec.Decode(&m); err != nil {
		return nil, err
	}
	if m == nil {
		return nil, errors.New("not a JSON object")
	}
	return m, nil
}

// ParseEnvelope parses a Sentry envelope: header line, then item-header and
// payload pairs. Payload length comes from the item header's "length" when
// present, otherwise the payload runs to the next newline.
func ParseEnvelope(body []byte) (map[string]any, []Item, error) {
	line, rest, _ := bytes.Cut(body, []byte("\n"))
	header, err := decodeObj(line)
	if err != nil {
		return nil, nil, fmt.Errorf("envelope header: %w", err)
	}
	var items []Item
	for len(bytes.TrimSpace(rest)) > 0 {
		line, rest, _ = bytes.Cut(rest, []byte("\n"))
		if len(bytes.TrimSpace(line)) == 0 {
			continue // tolerate blank lines between items
		}
		ih, err := decodeObj(line)
		if err != nil {
			return nil, nil, fmt.Errorf("item header: %w", err)
		}
		typ, _ := ih["type"].(string)
		var payload []byte
		if n, ok := ih["length"].(json.Number); ok {
			l, err := n.Int64()
			if err != nil || l < 0 || l > int64(len(rest)) {
				return nil, nil, errors.New("bad item length")
			}
			payload, rest = rest[:l], rest[l:]
			rest = bytes.TrimPrefix(rest, []byte("\n"))
		} else {
			payload, rest, _ = bytes.Cut(rest, []byte("\n"))
		}
		items = append(items, Item{Type: typ, Payload: payload})
	}
	return header, items, nil
}

// ParseStore parses a legacy store-endpoint body (a bare event).
func ParseStore(body []byte) (map[string]any, error) { return decodeObj(body) }

// EventLevel returns the event level, defaulting to "error".
func EventLevel(ev map[string]any) string {
	if l, ok := ev["level"].(string); ok && l != "" {
		return l
	}
	return "error"
}

// EventID returns the event's event_id, or 32 random hex chars when absent.
// It does not modify ev.
func EventID(ev map[string]any) string {
	if id, ok := ev["event_id"].(string); ok && id != "" {
		return id
	}
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}
