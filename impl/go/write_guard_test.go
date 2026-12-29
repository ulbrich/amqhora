package amqhora_test

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

// TestConformanceWriteGuard runs conformance/write_guard.json: each statement
// in the callback of a write, which either runs and commits with the new
// version or is refused, and then changes nothing, also when the callback
// ignores the error (conformance/README.md, "write_guard.json").
func TestConformanceWriteGuard(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "conformance", "write_guard.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Format string
		Setup  []string
		Cases  []struct {
			Name   string
			SQL    string
			Values []string
			Expect string
		}
		Final []struct {
			SQL   string
			Value string
		}
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	if doc.Format != "amqhora-conformance/1" {
		t.Fatalf("format %q", doc.Format)
	}
	ctx := context.Background()
	c, _ := newStreamingContainerAt(t)
	db := must[*sql.DB](t)(c.OpenAppDB(ctx))
	defer db.Close()
	for _, s := range doc.Setup {
		must[sql.Result](t)(db.ExecContext(ctx, s))
	}
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	check(t, c.SetKeepCopies(ctx, f, amqhora.KeepAll))
	must[[]amqhora.SearchHit](t)(c.Search().Query(ctx, "a", 10))
	for _, tc := range doc.Cases {
		args := make([]any, len(tc.Values))
		for i, v := range tc.Values {
			args[i] = v
		}
		run := func(ignore bool) error {
			_, err := writeWith(ctx, c, f, strings.NewReader("x"), "text/plain",
				func(tx *amqhora.WriteTx, _ amqhora.ID) error {
					_, err := tx.Exec(ctx, tc.SQL, args...)
					if ignore {
						return nil
					}
					return err
				})
			return err
		}
		if tc.Expect == "ok" {
			if err := run(false); err != nil {
				t.Errorf("%s: %q: %v", tc.Name, tc.SQL, err)
			}
			continue
		}
		before := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c))
		for _, ignore := range []bool{false, true} {
			if err := run(ignore); !errors.Is(err, amqhora.ErrInvalidArgument) {
				t.Errorf("%s: %q (error ignored: %v): %v", tc.Name, tc.SQL, ignore, err)
			}
			if after := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c)); !reflect.DeepEqual(after, before) {
				t.Errorf("%s: %q (error ignored: %v) changed the container", tc.Name, tc.SQL, ignore)
			}
		}
	}
	for _, q := range doc.Final {
		var got sql.NullString
		check(t, db.QueryRowContext(ctx, q.SQL).Scan(&got))
		if got.String != q.Value {
			t.Errorf("%s: %q, want %q", q.SQL, got.String, q.Value)
		}
	}
}
