package amqhora

import (
	"context"
	"strings"
)

// VacuumInto writes a copy of the container's database to path, as a test
// makes a second copy of a container to merge with.
func (c *Container) VacuumInto(ctx context.Context, path string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	_, err := c.conn.ExecContext(ctx, "VACUUM INTO ?", path)
	return err
}

// StoreCMS stores a SignedData as another program wrote it: of version
// (in file) if version is not nil, else of the container. It runs the checks
// of SignVersionCMS and SignContainerCMS but takes the bytes as they are.
func (c *Container) StoreCMS(ctx context.Context, file, version *ID, der []byte, signer string) (ID, error) {
	stored := func(context.Context, []byte) ([]byte, error) { return der, nil }
	if version == nil {
		return c.signContainer(ctx, signer, schemeCMS, nil, stored)
	}
	return c.signVersion(ctx, *file, *version, signer, schemeCMS, nil, stored)
}

// VerifyEd25519 is the strict Ed25519 verification of Verify, for the
// vectors in conformance/crypto.json.
var VerifyEd25519 = verifyEd25519

// RawDump lists every row of every table of the container, every column in
// schema order, as SQLite's quote() gives it: the canonical raw dump of
// conformance/README.md, which the conformance runners compare across the
// implementations (make conformance-cross).
func (c *Container) RawDump(ctx context.Context) (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	tables, err := c.selectStrings(ctx, "SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name")
	if err != nil {
		return "", err
	}
	var out strings.Builder
	for _, table := range tables {
		columns, err := c.selectStrings(ctx, "SELECT name FROM pragma_table_info(?) ORDER BY cid", table)
		if err != nil {
			return "", err
		}
		quoted := make([]string, len(columns))
		for i, col := range columns {
			quoted[i] = "quote(\"" + col + "\")"
		}
		where := "" // meta.created_by names the library that wrote the file
		if table == "meta" {
			where = " WHERE key <> 'created_by'"
		}
		rows, err := c.selectStrings(ctx, "SELECT "+strings.Join(quoted, " || ',' || ")+" FROM \""+table+"\""+where+" ORDER BY "+
			strings.Join(quoted, ", "))
		if err != nil {
			return "", err
		}
		out.WriteString(table + "\n")
		for _, r := range rows {
			out.WriteString(" " + r + "\n")
		}
	}
	return out.String(), nil
}

func (c *Container) selectStrings(ctx context.Context, query string, args ...any) ([]string, error) {
	rows, err := c.conn.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var found []string
	for rows.Next() {
		var s string
		if err := rows.Scan(&s); err != nil {
			return nil, err
		}
		found = append(found, s)
	}
	return found, rows.Err()
}
