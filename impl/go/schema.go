package amqhora

import _ "embed"

// SchemaVersion is the schema version this package writes and reads
// (PRAGMA user_version).
const SchemaVersion = 1

// schemaSQL is a copy of schema/amqhora-1.sql, kept in step by
// scripts/schema-sync.sh.
//
//go:embed schema.sql
var schemaSQL string
