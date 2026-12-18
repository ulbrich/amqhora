package amqhora

import (
	"context"
	"errors"
	"maps"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// The reference schema is built from the embedded schema.sql; these tests
// build it from other text, to show how a schema that does not run, or that
// leaves sqlite_schema damaged, is reported.

func TestSchemaObjectsOfTheEmbeddedSchema(t *testing.T) {
	objects := get[map[string]schemaObject](t)(schemaObjects(schemaSQL))
	for _, name := range append([]string{"nodes", "versions", "blobs", "meta"}, optimisationIndexes...) {
		if _, there := objects[name]; !there {
			t.Errorf("the reference schema has no %s; it has %v", name, slices.Sorted(maps.Keys(objects)))
		}
	}
	if got := objects["nodes_parent"]; got.typ != "index" || got.sql != indexSQL["nodes_parent"] {
		t.Errorf("nodes_parent is %+v, want the index %q", got, indexSQL["nodes_parent"])
	}
}

func TestSchemaObjectsReportsABrokenSchema(t *testing.T) {
	for _, c := range []struct{ name, schema, want string }{
		{"SQL that does not run", "CREATE TABL t(x)", "syntax error"},
		// a stored statement SQLite cannot parse makes the next query fail
		{"a stored statement that does not parse", "CREATE TABLE t(x); PRAGMA writable_schema = ON; " +
			"UPDATE sqlite_schema SET sql = 'garbage' WHERE name = 't'; PRAGMA writable_schema = RESET",
			"malformed database schema"},
		{"an entry without a name", "CREATE TABLE t(x); PRAGMA writable_schema = ON; " +
			"INSERT INTO sqlite_schema VALUES ('table', NULL, 't2', 0, 'CREATE TABLE t2(y)')",
			"converting NULL to string"},
	} {
		t.Run(c.name, func(t *testing.T) {
			objects, err := schemaObjects(c.schema)
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("got %v, %v; want an error with %q", objects, err, c.want)
			}
		})
	}
}

// When the reference schema cannot be built, Open fails with that error: the
// file is not to blame, so it is not NOT_A_CONTAINER.
func TestOpenFailsWhenTheReferenceSchemaFails(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	ok(t, get[*Container](t)(Create(ctx, path)).Close())

	saved := canonicalSchema
	defer func() { canonicalSchema = saved }()
	canonicalSchema = func() (map[string]schemaObject, error) { return schemaObjects("CREATE TABL t(x)") }
	c, err := Open(ctx, path)
	if err == nil {
		c.Close()
		t.Fatal("Open succeeded without a reference schema")
	}
	if errors.Is(err, ErrNotAContainer) || !strings.Contains(err.Error(), "syntax error") {
		t.Fatalf("got %v, want the syntax error of the reference schema", err)
	}

	canonicalSchema = saved
	ok(t, get[*Container](t)(Open(ctx, path)).Close())
}

func TestIndexStatements(t *testing.T) {
	got := indexStatements("-- the index; with a comment\nCREATE  INDEX nodes_parent\n  ON nodes(parent_id);\n" +
		"CREATE INDEX nodes_head ON nodes(head_version_id); CREATE INDEX other ON t(x);\n" +
		"CREATE INDEX tombstones_version ON tombstones(version)")
	want := map[string]string{
		"nodes_parent":       "CREATE INDEX nodes_parent ON nodes(parent_id)",
		"nodes_head":         "CREATE INDEX nodes_head ON nodes(head_version_id)",
		"tombstones_version": "CREATE INDEX tombstones_version ON tombstones(version)",
	}
	if !maps.Equal(got, want) {
		t.Errorf("got %q, want %q", got, want)
	}
}

// A schema without one of the optimisation indexes is a broken build, found
// when the package is initialised.
func TestIndexStatementsPanicsWithoutAnIndex(t *testing.T) {
	defer func() {
		if got := recover(); got != "amqhora: schema.sql has no index nodes_head" {
			t.Errorf("recovered %v", got)
		}
	}()
	indexStatements("CREATE INDEX nodes_parent ON nodes(parent_id); CREATE INDEX tombstones_version ON tombstones(version)")
	t.Error("no panic")
}
