package amqhora

import "testing"

func TestFileURI(t *testing.T) {
	for in, want := range map[string]string{
		"/tmp/a b.amqhora":   "file:///tmp/a%20b.amqhora?mode=rw&_defensive=1",
		`C:/Users/x.amqhora`: "file:///C:/Users/x.amqhora?mode=rw&_defensive=1",
		"/tmp/q?#%.amqhora":  "file:///tmp/q%3F%23%25.amqhora?mode=rw&_defensive=1",
	} {
		if got := fileURI(in); got != want {
			t.Errorf("fileURI(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestNormalizeSQL(t *testing.T) {
	if got := normalizeSQL("CREATE INDEX   a\r\n  ON t(x) -- why; note\r\n"); got != "CREATE INDEX a ON t(x)" {
		t.Errorf("got %q", got)
	}
}
