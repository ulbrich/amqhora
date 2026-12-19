package dump

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// The types encode exactly the canonical form: every final state of every
// generated case decodes into a Dump without an unknown key and encodes
// back to the same JSON.
func TestEveryFinalStateRoundTrips(t *testing.T) {
	files, err := filepath.Glob(filepath.Join("..", "..", "..", "..", "conformance", "*.json"))
	if err != nil || len(files) == 0 {
		t.Fatalf("no conformance files: %v", err)
	}
	states := 0
	for _, file := range files {
		raw, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		var doc struct {
			Cases []map[string]json.RawMessage `json:"cases"`
		}
		if err := json.Unmarshal(raw, &doc); err != nil {
			t.Fatalf("%s: %v", file, err)
		}
		for _, c := range doc.Cases {
			for key, final := range c {
				if key != "final" && !strings.HasPrefix(key, "final_") || bytes.Equal(final, []byte("null")) {
					continue
				}
				states++
				dec := json.NewDecoder(bytes.NewReader(final))
				dec.DisallowUnknownFields()
				var d Dump
				if err := dec.Decode(&d); err != nil {
					t.Fatalf("%s, %s: %v", filepath.Base(file), c["name"], err)
				}
				again, err := json.Marshal(d)
				if err != nil {
					t.Fatal(err)
				}
				if got, want := generic(t, again), generic(t, final); !reflect.DeepEqual(got, want) {
					t.Fatalf("%s, %s: encodes to\n%s\nnot\n%s", filepath.Base(file), c["name"], again, final)
				}
			}
		}
	}
	if states < 1000 {
		t.Fatalf("only %d final states found", states)
	}
}

func generic(t *testing.T, b []byte) any {
	t.Helper()
	var v any
	if err := json.Unmarshal(b, &v); err != nil {
		t.Fatal(err)
	}
	return v
}
