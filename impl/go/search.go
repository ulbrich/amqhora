package amqhora

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"strings"
	"unicode/utf8"
)

// Search is full-text search over names, the node properties title,
// description, purpose and tags, and the content of text files (SPECIFICATION 2.14,
// "The search index"). Get it with Container.Search.
//
// The index is the derived table cache_search, an FTS5 table any tool can
// query. The library keeps nothing up to date while writing: a search first
// brings the index up to date. Sealed names and content, and nodes in the
// trash, are never indexed. The index is plain text in the file: share a
// container with Maintenance.CleanCopy, which leaves it out. A container
// opened with ReadOnly keeps its index in a temporary database of its own
// instead, and never reads the file's.
type Search struct{ c *Container }

// Search returns the container's search group.
func (c *Container) Search() Search { return Search{c} }

// SearchHit is one node a search found.
type SearchHit struct {
	Node    ID
	Version ID     // the file's current version; zero for folders and files without content
	Path    string // as in the view live_nodes: names from the root, a sealed name as {32 hex digits}
	Snippet string // the best-matching part of a column, the match in [ and ]
}

const (
	// DefaultSearchLimit is the number of hits apps ask for when they have no
	// reason to ask for another.
	DefaultSearchLimit = 50
	// MaxSearchLimit is the most hits one query returns.
	MaxSearchLimit = 1000
	// maxQueryBytes is the longest query.
	maxQueryBytes = 4096
	// maxIndexedContent is the largest content that is indexed.
	maxIndexedContent = 16 << 20
)

// searchDDL defines cache_search, exactly; a table of that name with other
// SQL is dropped and built again.
const searchDDL = "CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, " +
	"node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2')"

// searchShadowTables are the tables FTS5 keeps for cache_search.
var searchShadowTables = []string{"cache_search_data", "cache_search_idx", "cache_search_content",
	"cache_search_docsize", "cache_search_config"}

// Query returns the nodes that match query, FTS5's MATCH syntax (terms,
// "phrases", AND, OR, NOT, prefix*, column filters), best first (FTS5's
// rank, then node ID), at most limit (1 to MaxSearchLimit) of them. It
// first brings the index up to date. It returns ErrInvalidQuery for an empty
// query (or only spaces), one over 4,096 bytes or not UTF-8, a limit out of
// range, or a query FTS5 refuses. The refresh and the query run in one
// transaction; a refused query rolls the refresh back too.
func (g Search) Query(ctx context.Context, query string, limit int) (hits []SearchHit, err error) {
	c := g.c
	if strings.Trim(query, " ") == "" || len(query) > maxQueryBytes || !utf8.ValidString(query) {
		return nil, fail(CodeInvalidQuery, "a query has 1 to %d bytes of UTF-8 and is not blank", maxQueryBytes)
	}
	if limit < 1 || limit > MaxSearchLimit {
		return nil, fail(CodeInvalidQuery, "the limit %d is not between 1 and %d", limit, MaxSearchLimit)
	}
	unlock, err := c.lock(ctx)
	if err != nil {
		return
	}
	defer unlock()
	hits = []SearchHit{}
	err = c.refreshSearch(ctx, func(index *dbConn) error {
		found, err := searchIndexHits(ctx, index, query, limit)
		if err != nil {
			return err
		}
		for _, h := range found {
			var path sql.NullString
			err := c.conn.QueryRowContext(ctx, "SELECT path FROM live_nodes WHERE id = ?", h.Node[:]).Scan(&path)
			if errors.Is(err, sql.ErrNoRows) {
				continue
			}
			if err != nil {
				return err
			}
			h.Path = lossyUTF8([]byte(path.String))
			hits = append(hits, h)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return hits, nil
}

// searchIndexHits runs a query on the cache_search of index: the hits
// without their paths.
func searchIndexHits(ctx context.Context, index *dbConn, query string, limit int) ([]SearchHit, error) {
	rows, err := index.QueryContext(ctx, "SELECT node_id, version_id, snippet(cache_search, -1, '[', ']', '…', 10) "+
		"FROM cache_search WHERE cache_search MATCH ? ORDER BY rank, node_id LIMIT ?", query, limit)
	if err != nil {
		return nil, queryError(ctx, err)
	}
	defer rows.Close()
	var hits []SearchHit
	for rows.Next() {
		var node, version []byte
		var h SearchHit
		var snip sql.NullString
		if err := rows.Scan(&node, &version, &snip); err != nil {
			return nil, err
		}
		if h.Node, err = idFromBytes(node); err != nil {
			return nil, err
		}
		if version != nil {
			if h.Version, err = idFromBytes(version); err != nil {
				return nil, err
			}
		}
		h.Snippet = lossyUTF8([]byte(snip.String))
		hits = append(hits, h)
	}
	return hits, queryError(ctx, rows.Err())
}

// queryError turns SQLite's error about a query (FTS5's syntax errors, an
// unknown column) into ErrInvalidQuery.
func queryError(ctx context.Context, err error) error {
	if err == nil || ctx.Err() != nil {
		return err
	}
	var se interface{ Code() int }
	if errors.As(err, &se) && se.Code()&0xff == 1 { // SQLITE_ERROR
		return failWith(CodeInvalidQuery, err, "SQLite refuses the query")
	}
	return err
}

// Refresh brings the index up to date, creating it if needed. Query does
// this by itself; Refresh lets an app do it at a time of its choosing.
func (g Search) Refresh(ctx context.Context) error {
	c := g.c
	unlock, err := c.lock(ctx)
	if err != nil {
		return err
	}
	defer unlock()
	return c.refreshSearch(ctx, nil)
}

// Drop removes the index from the file; the next search builds it again. On
// a container opened read-only it fails as every write does.
func (g Search) Drop(ctx context.Context) error {
	c := g.c
	unlock, err := c.lock(ctx)
	if err != nil {
		return err
	}
	defer unlock()
	c.searchTrusted = false
	defer c.conn.forget()
	return c.transaction(ctx, true, func() error { return c.dropSearch(ctx) })
}

// dropSearch drops cache_search and any of its shadow tables left behind.
func (c *Container) dropSearch(ctx context.Context) error {
	if _, err := c.conn.ExecContext(ctx, "DROP TABLE IF EXISTS cache_search"); err != nil {
		return err
	}
	for _, t := range searchShadowTables {
		if _, err := c.conn.ExecContext(ctx, "DROP TABLE IF EXISTS "+t); err != nil {
			return err
		}
	}
	return nil
}

// searchDoc is one row of cache_search.
type searchDoc struct {
	version                                 []byte
	name, title, description, purpose, tags string
	content                                 string
	rowid                                   int64
}

func (d searchDoc) sameRow(e searchDoc) bool {
	return bytes.Equal(d.version, e.version) && d.name == e.name && d.title == e.title &&
		d.description == e.description && d.purpose == e.purpose && d.tags == e.tags
}

// refreshSearch brings the search index up to date, then runs then with the
// connection that holds it, all in one transaction; the caller holds the
// lock. If then fails, the refresh is rolled back too.
//
// On a container that may be written, the index is cache_search in the
// file, brought up to date in one write transaction, so that no other
// connection can write the index in between. An index the library did not
// make or refresh on this connection, with other SQL, or that another
// connection may have written since (PRAGMA data_version, read under the
// write lock), is not trusted: it is dropped and built from scratch, so a
// damaged table in someone else's file is never read.
//
// On a container opened read-only, the index is cache_search in a temporary
// database of its own (Container.searchIndex), so the file is never written
// and its own cache_search never read; see refreshPrivateSearch.
func (c *Container) refreshSearch(ctx context.Context, then func(index *dbConn) error) error {
	if c.readOnly {
		return c.refreshPrivateSearch(ctx, then)
	}
	wasTrusted := c.searchTrusted
	c.searchTrusted = false
	var version int64
	rebuilt := false
	defer func() {
		if rebuilt {
			c.conn.forget()
		}
	}()
	err := c.transaction(ctx, true, func() error {
		if err := c.conn.QueryRowContext(ctx, "PRAGMA data_version").Scan(&version); err != nil {
			return err
		}
		var ddl sql.NullString
		err := c.conn.QueryRowContext(ctx, "SELECT sql FROM sqlite_schema WHERE name = 'cache_search'").Scan(&ddl)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		trusted := wasTrusted && version == c.searchDataVersion && ddl.Valid && ddl.String == searchDDL
		if !trusted {
			rebuilt = true
			if err := c.dropSearch(ctx); err != nil {
				return err
			}
			if _, err := c.conn.ExecContext(ctx, searchDDL); err != nil {
				return err
			}
		}
		if err := c.updateSearch(ctx, c.conn, trusted); err != nil {
			return err
		}
		if then != nil {
			return then(c.conn)
		}
		return nil
	})
	if err != nil {
		return err
	}
	// commits of this connection do not change data_version
	c.searchTrusted, c.searchDataVersion = true, version
	return nil
}

// refreshPrivateSearch is refreshSearch on a container opened read-only. The
// temporary database is opened by the first search; the index in it is
// brought up to date in a read transaction of the container whenever PRAGMA
// data_version shows that another connection committed. Nothing else writes
// it, so it is updated row by row, never rebuilt.
func (c *Container) refreshPrivateSearch(ctx context.Context, then func(index *dbConn) error) error {
	if c.searchIndex == nil {
		index, err := openSearchIndex(ctx)
		if err != nil {
			return err
		}
		c.searchIndex = index
	}
	index := c.searchIndex.conn
	wasCurrent := c.searchTrusted
	c.searchTrusted = false
	var version int64
	err := c.transaction(ctx, false, func() error {
		if err := c.conn.QueryRowContext(ctx, "PRAGMA data_version").Scan(&version); err != nil {
			return err
		}
		if _, err := index.ExecContext(ctx, "BEGIN"); err != nil {
			return err
		}
		err := func() error {
			if !wasCurrent || version != c.searchDataVersion {
				if err := c.updateSearch(ctx, index, true); err != nil {
					return err
				}
			}
			if then != nil {
				return then(index)
			}
			return nil
		}()
		if err != nil {
			_, _ = index.ExecContext(context.WithoutCancel(ctx), "ROLLBACK")
			return err
		}
		_, err = index.ExecContext(ctx, "COMMIT")
		return err
	})
	if err != nil {
		return err
	}
	c.searchTrusted, c.searchDataVersion = true, version
	return nil
}

// searchIndex is the temporary database that holds the search index of a
// container opened read-only.
type searchIndex struct {
	db   *sql.DB
	conn *dbConn
}

// openSearchIndex opens a temporary database with an empty cache_search. Its
// empty name makes SQLite keep it in memory and spill it to a temporary file
// of its own.
func openSearchIndex(ctx context.Context) (*searchIndex, error) {
	db, err := sql.Open("sqlite", "")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	conn, err := db.Conn(ctx)
	if err == nil {
		_, err = conn.ExecContext(ctx, searchDDL)
		if err != nil {
			conn.Close()
		}
	}
	if err != nil {
		db.Close()
		return nil, err
	}
	return &searchIndex{db: db, conn: newDBConn(conn)}, nil
}

// close closes the temporary database.
func (s *searchIndex) close() error {
	if s == nil {
		return nil
	}
	return errors.Join(s.conn.Close(), s.db.Close())
}

// updateSearch writes the rows of the cache_search of index that differ from
// what should be indexed; with incremental false the table is empty.
func (c *Container) updateSearch(ctx context.Context, index *dbConn, incremental bool) error {
	want, err := c.searchDocs(ctx)
	if err != nil {
		return err
	}
	have := map[ID]searchDoc{}
	var extra []int64
	if incremental {
		err := eachRow(ctx, index, "SELECT rowid, node_id, version_id, name, title, description, purpose, tags FROM cache_search",
			nil, func(rows *sql.Rows) error {
				var d searchDoc
				var node, version []byte
				var name, title, description, purpose, tags sql.NullString
				if err := rows.Scan(&d.rowid, &node, &version, &name, &title, &description, &purpose, &tags); err != nil {
					return err
				}
				id, err := idFromBytes(node)
				_, dup := have[id]
				if _, wanted := want[id]; err != nil || dup || !wanted {
					extra = append(extra, d.rowid)
					return nil
				}
				d.version = version
				d.name, d.title, d.description = name.String, title.String, description.String
				d.purpose, d.tags = purpose.String, tags.String
				have[id] = d
				return nil
			})
		if err != nil {
			return err
		}
	}
	for _, rowid := range extra {
		if _, err := index.ExecContext(ctx, "DELETE FROM cache_search WHERE rowid = ?", rowid); err != nil {
			return err
		}
	}
	for _, id := range sortedIDs(want) {
		d := want[id]
		old, there := have[id]
		if there && old.sameRow(d) {
			continue
		}
		if there && bytes.Equal(old.version, d.version) {
			_, err := index.ExecContext(ctx, "UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, "+
				"tags = ? WHERE rowid = ?", d.name, d.title, d.description, d.purpose, d.tags, old.rowid)
			if err != nil {
				return err
			}
			continue
		}
		if err := c.searchContent(ctx, &d); err != nil {
			return err
		}
		if there {
			_, err := index.ExecContext(ctx, "UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, "+
				"tags = ?, content = ?, version_id = ? WHERE rowid = ?",
				d.name, d.title, d.description, d.purpose, d.tags, d.content, blobArg(d.version), old.rowid)
			if err != nil {
				return err
			}
			continue
		}
		_, err := index.ExecContext(ctx, "INSERT INTO cache_search (name, title, description, purpose, tags, content, "+
			"node_id, version_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
			d.name, d.title, d.description, d.purpose, d.tags, d.content, id[:], blobArg(d.version))
		if err != nil {
			return err
		}
	}
	return nil
}

// searchDocs returns what should be indexed, without content: every node
// that is not in the trash, not the root and has a plain name.
func (c *Container) searchDocs(ctx context.Context) (map[ID]searchDoc, error) {
	prop := func(key string) string {
		return "(SELECT value FROM node_properties WHERE node_id = l.id AND key = '" + key + "' AND typeof(value) = 'text')"
	}
	docs := map[ID]searchDoc{}
	err := c.eachRow(ctx, "SELECT l.id, l.name, l.head_version_id, "+prop(PropertyTitle)+", "+prop(PropertyDescription)+", "+
		prop(PropertyPurpose)+", "+prop(PropertyTags)+" FROM live_nodes l WHERE l.type <> 'root' AND typeof(l.name) = 'text'",
		nil, func(rows *sql.Rows) error {
			var node, version []byte
			var name string
			var title, description, purpose, tags sql.NullString
			if err := rows.Scan(&node, &name, &version, &title, &description, &purpose, &tags); err != nil {
				return err
			}
			id, err := idFromBytes(node)
			if err != nil {
				return err
			}
			if err := storedText(name); err != nil {
				return err
			}
			docs[id] = searchDoc{version: version, name: name, title: validOrEmpty(title), description: validOrEmpty(description),
				purpose: validOrEmpty(purpose), tags: validOrEmpty(tags)}
			return nil
		})
	return docs, err
}

// validOrEmpty is a property's text, empty if it is not set or not UTF-8.
func validOrEmpty(s sql.NullString) string {
	if !s.Valid || !utf8.ValidString(s.String) {
		return ""
	}
	return s.String
}

// searchContent sets d.content: the version's content if it is plain text of
// at most 16 MiB in valid UTF-8 with a textual media type, else empty.
func (c *Container) searchContent(ctx context.Context, d *searchDoc) error {
	d.content = ""
	if d.version == nil {
		return nil
	}
	id, err := idFromBytes(d.version)
	if err != nil {
		return err
	}
	v, err := c.version(ctx, id)
	if err != nil {
		return err
	}
	if v.Sealed || v.Size > maxIndexedContent || !textualMediaType(v.MediaType) {
		return nil
	}
	content, err := c.readBlob(ctx, v)
	if err != nil {
		return err
	}
	if utf8.Valid(content) {
		d.content = string(content)
	}
	return nil
}

// textualMediaType reports whether content of this media type is indexed:
// text/*, JSON, XML, YAML, JavaScript, TOML, or a +json or +xml type.
func textualMediaType(mediaType string) bool {
	t, _, _ := strings.Cut(mediaType, ";")
	t = strings.ToLower(strings.Trim(t, " \t"))
	switch t {
	case "application/json", "application/xml", "application/yaml", "application/javascript", "application/toml":
		return true
	}
	return strings.HasPrefix(t, "text/") || strings.HasSuffix(t, "+json") || strings.HasSuffix(t, "+xml")
}
