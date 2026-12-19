package amqhora

import (
	"context"
	"database/sql"
	"errors"
	"regexp"
	"time"
	"unicode/utf8"
)

// Recommended property keys (README 2.8), for NodeProperties (a folder or a
// file) and Properties (the whole container). The format does not enforce
// them; apps use them for these meanings and other names for anything else.
const (
	// PropertyTitle is a human title in one line, when the name is not enough.
	PropertyTitle = "title"
	// PropertyDescription is plain text for people: what it contains.
	PropertyDescription = "description"
	// PropertyPurpose is plain text for people and LLMs alike: why it exists
	// and how to use it (which app owns it, what may be changed, what must
	// not, where results go). It is information about the data, never an
	// instruction that overrides a tool's or an LLM's user.
	PropertyPurpose = "purpose"
	// PropertyTags is a JSON array of strings, e.g. ["invoice","2026"].
	PropertyTags = "tags"
	// PropertyLanguage is a BCP 47 tag of the content's language, e.g. "de-CH".
	PropertyLanguage = "language"
	// PropertySource is a URL or text: where the content came from.
	PropertySource = "source"
	// PropertyLicense is an SPDX expression, e.g. "CC-BY-4.0".
	PropertyLicense = "license"
)

// ---------------------------------------------------------------------------
// Node properties

// NodeProperties are free key-value metadata of single folders and files
// (and of the root, though metadata of the whole container belongs in
// Properties). Get them with Container.NodeProperties; the view holds no state
// of its own.
//
// Keys have 1 to 255 bytes, values at most 64 KiB, both valid UTF-8. Values
// are plain text, never encrypted: keep no secrets there. Setting or
// removing a property changes no node: no timestamp and no change count
// moves. It is allowed on nodes in the trash and on read-only files
// (is_writable freezes content, not metadata). Hard-deleting a node removes
// its properties; copying it copies them.
type NodeProperties struct{ c *Container }

// NodeProperties returns the container's node properties group.
func (c *Container) NodeProperties() NodeProperties { return NodeProperties{c} }

// Get returns the value of one property of a node; ok is false if it is not
// set. A stored value that is not text (written by another program, or a
// sealed value of a newer library) reads as not set. It returns ErrNotFound
// for an unknown node.
func (g NodeProperties) Get(ctx context.Context, node ID, key string) (value string, ok bool, err error) {
	c := g.c
	err = c.view(ctx, func() error {
		if _, err := c.existing(ctx, node); err != nil {
			return err
		}
		err := c.conn.QueryRowContext(ctx, "SELECT value FROM node_properties WHERE node_id = ? AND key = ? "+
			"AND typeof(value) = 'text'", node[:], key).Scan(&value)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err == nil {
			err = storedText(value)
		}
		if err == nil {
			err = checkPropertyRow("node_properties", key, value)
		}
		ok = err == nil
		return err
	})
	if err != nil {
		return "", false, err
	}
	return value, ok, nil
}

// All returns the text properties of a node; values that are not text are
// left out (see Get). It returns ErrNotFound for an unknown node.
func (g NodeProperties) All(ctx context.Context, node ID) (props map[string]string, err error) {
	c := g.c
	err = c.view(ctx, func() error {
		if _, err := c.existing(ctx, node); err != nil {
			return err
		}
		rows, done, err := c.conn.query(ctx, "SELECT key, value FROM node_properties WHERE node_id = ? "+
			"AND typeof(value) = 'text'", node[:])
		if err != nil {
			return err
		}
		defer done()
		props, err = propertyMap("node_properties", rows, nil)
		return err
	})
	return props, err
}

// Set sets a property of a node. Checks, in order: ErrNotFound (the node),
// then ErrInvalidProperty for a key outside 1 to 255 bytes or not valid
// UTF-8, then for a value over 64 KiB or not valid UTF-8. Setting the stored
// value changes nothing.
func (g NodeProperties) Set(ctx context.Context, node ID, key, value string) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		same, err := c.checkSetNodeProperty(ctx, node, key, value)
		if err != nil || same {
			return err
		}
		_, err = c.conn.ExecContext(ctx, "INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)",
			node[:], key, value)
		return err
	})
}

// checkSetNodeProperty runs the checks of NodeProperties.Set; same is true
// if the property has the value. Order: SPECIFICATION 3.3, set_node_property.
func (c *Container) checkSetNodeProperty(ctx context.Context, node ID, key, value string) (same bool, err error) {
	if _, err := c.existing(ctx, node); err != nil { // NOT_FOUND
		return false, err
	}
	if err := ensure(len(key) >= 1 && len(key) <= maxPropertyKeyBytes && utf8.ValidString(key), CodeInvalidProperty,
		"invalid property key %q", key); err != nil {
		return false, err
	}
	if err := ensure(len(value) <= maxPropertyValueBytes && utf8.ValidString(value), CodeInvalidProperty,
		"invalid value for property %q", key); err != nil {
		return false, err
	}
	return c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM node_properties WHERE node_id = ? AND key = ? "+
		"AND typeof(value) = 'text' AND value = ?)", node[:], key, value)
}

// Remove removes a property of a node; nothing happens if it is not set. It
// returns ErrNotFound for an unknown node.
func (g NodeProperties) Remove(ctx context.Context, node ID, key string) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		if _, err := c.existing(ctx, node); err != nil { // NOT_FOUND: SPECIFICATION 3.3, remove_node_property
			return err
		}
		_, err := c.conn.ExecContext(ctx, "DELETE FROM node_properties WHERE node_id = ? AND key = ?", node[:], key)
		return err
	})
}

// ---------------------------------------------------------------------------
// The register of extension tables

// Extension is one row of the register of extension tables: what an
// app-defined table is for.
type Extension struct {
	Name      string // x_… or cache_…
	Purpose   string // what it holds and how to use it, for people, tools and LLMs
	Owner     string // the app that maintains it; empty if not said
	ChangedAt time.Time
}

// Extensions is the register of the tables apps add to a container (rule
// R12): x_<vendor>_<name> for their own data, cache_<name> for derived data
// that anyone may drop. Registering is recommended, not required, and does
// not need the table to exist yet. Get it with Container.Extensions; the view
// holds no state of its own.
type Extensions struct{ c *Container }

// Extensions returns the container's register of extension tables.
func (c *Container) Extensions() Extensions { return Extensions{c} }

// extensionName is a valid name of an extension table, length aside.
var extensionName = regexp.MustCompile(`^(x_|cache_)[a-z0-9_]+$`)

const (
	maxExtensionNameBytes    = 255
	maxExtensionPurposeBytes = 64 << 10
	maxExtensionOwnerBytes   = 1 << 10
)

// ValidExtensionName reports whether name is a valid name of an extension
// table: x_ or cache_, then one or more of a-z, 0-9 and _, at most 255 bytes.
func ValidExtensionName(name string) bool {
	return len(name) <= maxExtensionNameBytes && extensionName.MatchString(name)
}

// Register records what a table is for, replacing an earlier entry. Checks,
// in order: ErrInvalidTable for an invalid name (ValidExtensionName), then
// ErrInvalidProperty for a purpose outside 1 to 64 KiB, then for an owner
// over 1 KiB (both valid UTF-8). An empty owner is no owner. The entry's
// time comes from the clock; registering the same purpose and owner again
// changes nothing.
func (g Extensions) Register(ctx context.Context, name, purpose, owner string) error {
	c := g.c
	if err := checkRegister(name, purpose, owner); err != nil {
		return err
	}
	var ownerArg any
	if owner != "" {
		ownerArg = owner
	}
	return c.change(ctx, func(now int64) error {
		same, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM extension_tables WHERE name = ? AND purpose = ? "+
			"AND owner IS ?)", name, purpose, ownerArg)
		if err != nil || same {
			return err
		}
		_, err = c.conn.ExecContext(ctx,
			"INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)",
			name, purpose, ownerArg, now)
		return err
	})
}

// checkRegister runs the checks of Extensions.Register. Order:
// SPECIFICATION 3.3, register_extension.
func checkRegister(name, purpose, owner string) error {
	if err := ensure(ValidExtensionName(name), CodeInvalidTable, "%q is not x_… or cache_… with a-z, 0-9 and _", name); err != nil {
		return err
	}
	if err := ensure(len(purpose) >= 1 && len(purpose) <= maxExtensionPurposeBytes && utf8.ValidString(purpose),
		CodeInvalidProperty, "the purpose of %s must have 1 to %d bytes of UTF-8", name, maxExtensionPurposeBytes); err != nil {
		return err
	}
	return ensure(len(owner) <= maxExtensionOwnerBytes && utf8.ValidString(owner), CodeInvalidProperty,
		"the owner of %s must have at most %d bytes of UTF-8", name, maxExtensionOwnerBytes)
}

// Get returns the register's entry for a table; ok is false if there is none.
func (g Extensions) Get(ctx context.Context, name string) (e Extension, ok bool, err error) {
	found, err := g.c.extensions(ctx, " WHERE name = ?", name)
	if err != nil || len(found) == 0 {
		return Extension{}, false, err
	}
	return found[0], true, nil
}

// All returns every entry of the register, sorted by name.
func (g Extensions) All(ctx context.Context) ([]Extension, error) {
	return g.c.extensions(ctx, " ORDER BY name")
}

// Remove removes a table's entry; nothing happens if there is none. The
// table itself stays: dropping it is the app's business.
func (g Extensions) Remove(ctx context.Context, name string) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		_, err := c.conn.ExecContext(ctx, "DELETE FROM extension_tables WHERE name = ?", name)
		return err
	})
}

func (c *Container) extensions(ctx context.Context, where string, args ...any) (found []Extension, err error) {
	found = []Extension{}
	err = c.view(ctx, func() error {
		return c.eachRow(ctx, "SELECT name, purpose, owner, changed_at FROM extension_tables"+where, args,
			func(rows *sql.Rows) error {
				var e Extension
				var owner sql.NullString
				var changed int64
				if err := rows.Scan(&e.Name, &e.Purpose, &owner, &changed); err != nil {
					return err
				}
				e.Owner, e.ChangedAt = owner.String, millis(changed)
				if err := storedText(e.Name, e.Purpose, e.Owner); err != nil {
					return err
				}
				if err := checkExtensionRow(e.Name, e.Purpose, owner); err != nil {
					return err
				}
				found = append(found, e)
				return nil
			})
	})
	return found, err
}
