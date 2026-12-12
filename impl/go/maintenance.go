package amqhora

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"errors"
	"fmt"
	gohash "hash"
)

// Maintenance checks, repairs and compacts the container, writes clean
// copies, collects unused content and dumps the whole state. Get it with
// Container.Maintenance; it holds no state of its own.
type Maintenance struct{ c *Container }

// Maintenance returns the container's maintenance operations group.
func (c *Container) Maintenance() Maintenance { return Maintenance{c} }

// ProblemKind is what Check finds wrong with a container file. The values are
// the same in every implementation.
type ProblemKind string

const (
	// ProblemIntegrity: PRAGMA integrity_check reports damage of the SQLite
	// file itself.
	ProblemIntegrity ProblemKind = "integrity"
	// ProblemForeignKey: a row refers to a row that does not exist (PRAGMA
	// foreign_key_check).
	ProblemForeignKey ProblemKind = "foreign_key"
	// ProblemUnreachableNode: a node that cannot be reached from the root; its
	// parents form a cycle or lead nowhere.
	ProblemUnreachableNode ProblemKind = "unreachable_node"
	// ProblemOrphanedBlob: content that no version uses; CollectGarbage or Repair
	// removes it.
	ProblemOrphanedBlob ProblemKind = "orphaned_blob"
	// ProblemDamagedContent: chunks missing, of the wrong size, or not
	// matching the content's hash.
	ProblemDamagedContent ProblemKind = "damaged_content"
	// ProblemMissingIndex: an index that only speeds things up is missing;
	// the file is still a container (R9). Repair creates it.
	ProblemMissingIndex ProblemKind = "missing_index"
	// ProblemMissingExtensionTable: the register of extension tables names a
	// table the file does not have. Registering may come before the table
	// (a migration), so Repair leaves it alone.
	ProblemMissingExtensionTable ProblemKind = "missing_extension_table"
)

// Problem is one problem Check found.
type Problem struct {
	Kind   ProblemKind
	Detail string // what is wrong, for people: a table and row, a hash or SQLite's message
}

func (p Problem) String() string { return string(p.Kind) + ": " + p.Detail }

// Check looks for damage of the file's physical state, which the operations
// always keep valid but a crash of the storage, a bug elsewhere or a hand
// edit can break. It returns what it finds; empty means healthy. With
// content, every blob's chunks are read and its hash checked, which reads the
// whole file. Sealed content is checked only while the container is
// unlocked; locked, only its chunk sizes are.
func (g Maintenance) Check(ctx context.Context, content bool) (problems []Problem, err error) {
	c := g.c
	err = c.view(ctx, func() error {
		problems, err = c.problems(ctx, content)
		return err
	})
	return problems, err
}

func (c *Container) problems(ctx context.Context, content bool) ([]Problem, error) {
	problems := []Problem{}
	add := func(kind ProblemKind, format string, args ...any) {
		problems = append(problems, Problem{kind, fmt.Sprintf(format, args...)})
	}
	// table by table if a virtual table could run its module's check on the
	// file's data
	checks, err := c.integrityChecks(ctx, "integrity_check")
	if err != nil {
		return nil, err
	}
	for _, q := range checks {
		if err := c.eachRow(ctx, q, nil, func(rows *sql.Rows) error {
			var line string
			if err := rows.Scan(&line); err != nil {
				return err
			}
			if line != "ok" {
				add(ProblemIntegrity, "%s", line)
			}
			return nil
		}); err != nil {
			return nil, err
		}
	}
	if err := c.eachRow(ctx, "SELECT \"table\", rowid, parent FROM pragma_foreign_key_check", nil, func(rows *sql.Rows) error {
		var table, parent string
		var rowid sql.NullInt64
		if err := rows.Scan(&table, &rowid, &parent); err != nil {
			return err
		}
		row := "null"
		if rowid.Valid {
			row = fmt.Sprint(rowid.Int64)
		}
		add(ProblemForeignKey, "%s row %s refers to a missing %s", table, row, parent)
		return nil
	}); err != nil {
		return nil, err
	}
	if err := c.eachRow(ctx, "WITH RECURSIVE down(id) AS (SELECT id FROM nodes WHERE parent_id IS NULL "+
		childStep+") "+
		"SELECT id FROM nodes WHERE id NOT IN (SELECT id FROM down) ORDER BY id", nil, func(rows *sql.Rows) error {
		var raw []byte
		if err := rows.Scan(&raw); err != nil {
			return err
		}
		if id, err := idFromBytes(raw); err == nil {
			add(ProblemUnreachableNode, "node %s", id)
		} else {
			add(ProblemUnreachableNode, "node %x", raw)
		}
		return nil
	}); err != nil {
		return nil, err
	}
	if err := c.eachRow(ctx, "SELECT hash FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash) ORDER BY hash",
		nil, func(rows *sql.Rows) error {
			var hash []byte
			if err := rows.Scan(&hash); err != nil {
				return err
			}
			add(ProblemOrphanedBlob, "blob %x", hash)
			return nil
		}); err != nil {
		return nil, err
	}
	missing, _, err := c.missingIndexes(ctx)
	if err != nil {
		return nil, err
	}
	for _, name := range missing {
		add(ProblemMissingIndex, "index %s", name)
	}
	if err := c.eachRow(ctx, "SELECT name FROM extension_tables WHERE name NOT IN "+
		"(SELECT name FROM sqlite_schema WHERE type = 'table') ORDER BY name", nil, func(rows *sql.Rows) error {
		var name string
		if err := rows.Scan(&name); err != nil {
			return err
		}
		add(ProblemMissingExtensionTable, "table %s", lossyUTF8([]byte(name)))
		return nil
	}); err != nil {
		return nil, err
	}
	if !content {
		return problems, nil
	}
	type blob struct {
		hash               []byte
		size               int64
		sealed, compressed bool
	}
	var blobs []blob
	if err := c.eachRow(ctx, "SELECT hash, size, encryption IS NOT NULL, compression IS NOT NULL FROM blobs ORDER BY hash",
		nil, func(rows *sql.Rows) error {
			var b blob
			if err := rows.Scan(&b.hash, &b.size, &b.sealed, &b.compressed); err != nil {
				return err
			}
			blobs = append(blobs, b)
			return nil
		}); err != nil {
		return nil, err
	}
	for _, b := range blobs {
		damage, err := c.blobDamage(ctx, b.hash, b.size, b.sealed, b.compressed)
		if err != nil {
			return nil, err
		}
		if damage != "" {
			add(ProblemDamagedContent, "blob %x: %s", b.hash, damage)
		}
	}
	return problems, nil
}

// blobDamage returns why a blob's chunks do not make up its content, or ""
// if they do.
func (c *Container) blobDamage(ctx context.Context, hash []byte, size int64, sealed, compressed bool) (string, error) {
	if compressed {
		return "", nil // a newer format version; reading reports it
	}
	var key *dataKey
	if sealed {
		key = c.key
	}
	var h gohash.Hash
	if key != nil {
		h = hmac.New(sha256.New, key.content)
	} else {
		h = sha256.New()
	}
	overhead := 0
	if sealed {
		overhead = sealedOverhead
	}
	var total int64
	damage := ""
	i := -1
	err := c.eachRow(ctx, "SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", []any{hash},
		func(rows *sql.Rows) error {
			i++
			var seq, chunkSize int64
			var data []byte
			if err := rows.Scan(&seq, &chunkSize, &data); err != nil {
				return err
			}
			if seq != int64(i) {
				damage = fmt.Sprintf("chunk %d is missing", i)
				return errDamaged
			}
			if int64(len(data)) != chunkSize+int64(overhead) {
				damage = fmt.Sprintf("chunk %d has the wrong size", i)
				return errDamaged
			}
			data, err := openChunk(key, hash, seq, data)
			if errors.Is(err, errSealed) {
				damage = fmt.Sprintf("chunk %d does not open", i)
				return errDamaged
			}
			if err != nil {
				return err
			}
			h.Write(data)
			total += chunkSize
			return nil
		})
	if errors.Is(err, errDamaged) {
		return damage, nil
	}
	if err != nil {
		return "", err
	}
	if total != size {
		return fmt.Sprintf("the chunks hold %d bytes, not %d", total, size), nil
	}
	if sealed && key == nil {
		return "", nil
	}
	if !hmac.Equal(h.Sum(nil), hash) {
		return "the content does not match its hash", nil
	}
	return "", nil
}

var errDamaged = errors.New("damaged")

// Repair fixes what can be fixed without losing anything a user made: it
// creates missing optimisation indexes, rebuilds the indexes and removes content no version uses and rows that
// belong to nothing (chunks, properties, previews and signatures whose owner
// is gone). It returns what Check(ctx, content) still finds afterwards:
// damaged content and broken nodes or versions need a backup.
func (g Maintenance) Repair(ctx context.Context, content bool) ([]Problem, error) {
	c := g.c
	err := c.change(ctx, func(int64) error {
		_, create, err := c.missingIndexes(ctx)
		if err != nil {
			return err
		}
		for _, stmt := range append(create,
			"REINDEX",
			"DELETE FROM blob_chunks WHERE blob_hash NOT IN (SELECT hash FROM blobs)",
			"DELETE FROM node_properties WHERE node_id NOT IN (SELECT id FROM nodes)",
			"DELETE FROM previews WHERE node_id NOT IN (SELECT id FROM nodes)",
			"DELETE FROM signatures WHERE version_id IS NOT NULL AND version_id NOT IN (SELECT id FROM versions)",
			"DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)",
		) {
			if _, err := c.conn.ExecContext(ctx, stmt); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return g.Check(ctx, content)
}

// Compact gives the space of deleted data back to the file system
// (incremental vacuum) and returns how many bytes the file shrank by. Deleted
// data is overwritten as it is deleted (secure_delete), so this is about
// size, not privacy. It changes nothing a reader sees.
func (g Maintenance) Compact(ctx context.Context) (int64, error) {
	c := g.c
	unlock, err := c.lock(ctx)
	if err != nil {
		return 0, err
	}
	defer unlock()
	var pageSize, before, after int64
	if err := c.conn.QueryRowContext(ctx, "PRAGMA page_size").Scan(&pageSize); err != nil {
		return 0, err
	}
	if err := c.conn.QueryRowContext(ctx, "PRAGMA page_count").Scan(&before); err != nil {
		return 0, err
	}
	if _, err := c.conn.ExecContext(ctx, "PRAGMA incremental_vacuum"); err != nil {
		return 0, err
	}
	if err := c.conn.QueryRowContext(ctx, "PRAGMA page_count").Scan(&after); err != nil {
		return 0, err
	}
	return (before - after) * pageSize, nil
}

// eachRow runs query and calls f for each row.
func (c *Container) eachRow(ctx context.Context, query string, args []any, f func(*sql.Rows) error) error {
	rows, done, err := c.conn.query(ctx, query, args...)
	if err != nil {
		return err
	}
	defer done()
	for rows.Next() {
		if err := f(rows); err != nil {
			return err
		}
	}
	return rows.Err()
}
