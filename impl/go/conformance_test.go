// Runs the conformance tests generated from the Lean specification
// (conformance/*.json) against this implementation.
package amqhora_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

// scriptedClock is a clock the test sets before every step.
type scriptedClock struct{ ms int64 }

func (c *scriptedClock) Now() time.Time { return time.UnixMilli(c.ms).UTC() }

// scriptedIDs hands out exactly the IDs the test queues. With rootWhenEmpty,
// as for copies, a missing ID is the root's, as in the model.
type scriptedIDs struct {
	queue         []amqhora.ID
	rootWhenEmpty bool
}

func (s *scriptedIDs) NextID() amqhora.ID {
	if len(s.queue) == 0 {
		if s.rootWhenEmpty {
			return amqhora.RootID
		}
		panic("the test did not provide an ID")
	}
	id := s.queue[0]
	s.queue = s.queue[1:]
	return id
}

// scriptedRandom gives the bytes the test queues first, then those of the
// deterministic stream of the step (conformance/README.md): SHA-256 of the
// step's number and a block counter, 8 bytes big-endian each.
type scriptedRandom struct {
	queue  [][]byte
	step   uint64
	block  uint64
	stream []byte
}

// startStep restarts the stream for step n (0 before the first step).
func (r *scriptedRandom) startStep(n int) { r.step, r.block, r.stream = uint64(n), 0, nil }

func (r *scriptedRandom) Read(p []byte) (int, error) {
	if len(r.queue) == 0 {
		for n := 0; n < len(p); {
			if len(r.stream) == 0 {
				var seed [16]byte
				binary.BigEndian.PutUint64(seed[:8], r.step)
				binary.BigEndian.PutUint64(seed[8:], r.block)
				sum := sha256.Sum256(seed[:])
				r.stream, r.block = sum[:], r.block+1
			}
			m := copy(p[n:], r.stream)
			r.stream, n = r.stream[m:], n+m
		}
		return len(p), nil
	}
	if len(r.queue[0]) != len(p) {
		panic(fmt.Sprintf("the test queued %d random bytes, %d were asked for", len(r.queue[0]), len(p)))
	}
	n := copy(p, r.queue[0])
	r.queue = r.queue[1:]
	return n, nil
}

type step struct {
	Op           string          `json:"op"`
	ID           string          `json:"id"`
	Parent       string          `json:"parent"`
	Name         *string         `json:"name"`
	Value        json.RawMessage `json:"value"` // a flag, or a property's value
	Key          string          `json:"key"`
	NewVersionID string          `json:"new_version_id"`
	NewIDs       []string        `json:"new_ids"`
	VersionID    string          `json:"version_id"`
	Content      string          `json:"content"`
	MediaType    string          `json:"media_type"`
	Comment      *string         `json:"comment"`
	CreatedBy    *string         `json:"created_by"`
	Image        string          `json:"image"` // hex
	MaxPx        int             `json:"max_px"`
	NewSigID     string          `json:"new_signature_id"`
	PrivateKey   string          `json:"private_key"` // Ed25519 private key (seed), hex
	PublicKey    string          `json:"public_key"`  // its public key, hex
	Signer       *string         `json:"signer"`
	Result       string          `json:"result"` // a query's result
	Sealed       bool            `json:"sealed"`
	SealedName   bool            `json:"sealed_name"`
	Sealing      string          `json:"sealing"` // like_current, sealed or plain
	Password     *string         `json:"password"`
	RawKey       string          `json:"raw_key"` // hex
	Label        *string         `json:"label"`
	DataKey      string          `json:"data_key"` // hex; the first random bytes, then key_id
	KeyID        string          `json:"key_id"`
	Now          *int64          `json:"now"`
	Expect       string          `json:"expect"`
	// read_range: the range and the bytes it gives; write and create_file_with_content: the content in pieces
	Start  *int64   `json:"start"`
	End    *int64   `json:"end"`
	Bytes  string   `json:"bytes"`
	Pieces []string `json:"pieces"`
	// exchange (conformance_exchange_test.go)
	Format  string          `json:"format"`
	Archive json.RawMessage `json:"archive"`
	Into    string          `json:"into"`
	From    string          `json:"from"`
	Files   *int            `json:"files"`
	// import: a file entry whose name a file holds updates that file
	UpdateExisting bool            `json:"update_existing"`
	Entries        json.RawMessage `json:"entries"`
	SQL            string          `json:"sql"` // a statement another program runs on the container's file
	// the register of extension tables
	Purpose string  `json:"purpose"`
	Owner   *string `json:"owner"`
	// search: the query, the limit and, on success, the hits as a set
	Query string          `json:"query"`
	Limit int             `json:"limit"`
	Hits  json.RawMessage `json:"hits"`
	// seal_value and open_value: the place, what is sealed, and the statement
	// that stores the sealed value or reads it
	sealedPlace
}

type testCase struct {
	Name      string          `json:"name"`
	CreatedAt int64           `json:"created_at"`
	ChunkSize int             `json:"chunk_size"`
	Steps     []step          `json:"steps"`
	Final     json.RawMessage `json:"final"`
	Reads     []read          `json:"reads"`
}

// TestConformanceEd25519Verify checks the strict verification rule (that of
// libsodium) against the list ed25519_verify of conformance/crypto.json.
func TestConformanceEd25519Verify(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "conformance", "crypto.json"))
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Verify *[]struct {
			Source    string `json:"source"`
			Case      string `json:"case"`
			PublicKey string `json:"public_key"`
			Message   string `json:"message"`
			Signature string `json:"signature"`
			Valid     bool   `json:"valid"`
		} `json:"ed25519_verify"`
	}
	if err := json.Unmarshal(raw, &file); err != nil {
		t.Fatal(err)
	}
	if file.Verify == nil {
		t.Skip("crypto.json has no ed25519_verify list")
	}
	for _, c := range *file.Verify {
		got := amqhora.VerifyEd25519(unhex(t, c.PublicKey), unhex(t, c.Message), unhex(t, c.Signature))
		if got != c.Valid {
			t.Errorf("%s (%s): valid %v, want %v", c.Source, c.Case, got, c.Valid)
		}
	}
}

func TestConformanceTree(t *testing.T)       { runFile(t, "tree.json") }
func TestConformanceContent(t *testing.T)    { runFile(t, "content.json") }
func TestConformanceHistory(t *testing.T)    { runFile(t, "history.json") }
func TestConformancePreviews(t *testing.T)   { runFile(t, "previews.json") }
func TestConformanceSignatures(t *testing.T) { runFile(t, "signatures.json") }
func TestConformanceEncryption(t *testing.T) { runFile(t, "encryption.json") }
func TestConformanceCopy(t *testing.T)       { runFile(t, "copy.json") }
func TestConformanceExchange(t *testing.T)   { runFile(t, "exchange.json") }
func TestConformanceMetadata(t *testing.T)   { runFile(t, "metadata.json") }
func TestConformanceValues(t *testing.T)     { runFile(t, "values.json") }

func runFile(t *testing.T, name string) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "conformance", name))
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Format string
		Cases  []testCase
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	if doc.Format != "amqhora-conformance/1" {
		t.Fatalf("unknown format %q", doc.Format)
	}
	if len(doc.Cases) == 0 {
		t.Fatal("no cases")
	}
	for i, tc := range doc.Cases {
		path := rawDumpPath(name, i)
		t.Run(tc.Name, func(t *testing.T) { runCase(t, tc, path) })
	}
}

// rawDumpPath is where case i of a file writes its canonical raw dump: below
// the directory AMQHORA_RAW_DUMP_DIR names, if it is set, and only for the
// slices make conformance-cross compares; else "".
func rawDumpPath(file string, i int) string {
	dir := os.Getenv("AMQHORA_RAW_DUMP_DIR")
	slice := file[:len(file)-len(filepath.Ext(file))]
	switch slice {
	case "tree", "content", "history", "previews", "signatures", "encryption", "copy", "exchange", "metadata",
		"values":
	default:
		return ""
	}
	if dir == "" {
		return ""
	}
	return filepath.Join(dir, fmt.Sprintf("%s-%03d.txt", slice, i+1))
}

func runCase(t *testing.T, tc testCase, rawPath string) {
	ctx := context.Background()
	clock := &scriptedClock{ms: tc.CreatedAt}
	ids := &scriptedIDs{queue: []amqhora.ID{amqhora.MustParseID("ffffffffffffffffffffffffffffffff")}}
	random := &scriptedRandom{}
	// a case with an sql step keeps its container in a file, which the
	// statement changes on a connection of its own
	path := amqhora.Memory
	for _, s := range tc.Steps {
		if s.Op == "sql" {
			path = filepath.Join(t.TempDir(), "case.amqhora")
		}
	}
	c, err := amqhora.Create(ctx, path, amqhoratest.WithClock(clock), amqhoratest.WithIDSource(ids),
		amqhora.WithChunkSize(tc.ChunkSize), amqhoratest.WithRandom(random), amqhoratest.WithArgon2(8, 1))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	x := &exchangeState{t: t, dir: t.TempDir(), container: path}
	for i, s := range tc.Steps {
		if s.Now != nil {
			clock.ms = *s.Now
		}
		random.startStep(i + 1)
		// a failing step must change nothing, also nothing a later step would hide
		var before amqhoratest.Dump
		if s.Expect != "ok" {
			before = must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c))
		}
		if got := run(ctx, c, ids, random, s, x); got != s.Expect {
			t.Fatalf("step %d (%s %s): got %s, want %s", i+1, s.Op, s.ID, got, s.Expect)
		}
		if s.Expect != "ok" {
			if after := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c)); !reflect.DeepEqual(after, before) {
				t.Fatalf("step %d (%s %s) failed but changed the state", i+1, s.Op, s.ID)
			}
		}
		if s.Op == "verify" && s.Expect == "ok" {
			if got := must[amqhora.SignatureStatus](t)(c.Signatures().Verify(ctx, amqhora.MustParseID(s.ID))); string(got) != s.Result {
				t.Fatalf("step %d: verify gives %s, want %s", i+1, got, s.Result)
			}
		}
	}

	dump, err := amqhoratest.DumpOf(ctx, c)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := normalize(t, dump), normalize(t, tc.Final); !reflect.DeepEqual(got, want) {
		g, _ := json.MarshalIndent(got, "", " ")
		w, _ := json.MarshalIndent(want, "", " ")
		t.Fatalf("final state differs\ngot:  %s\nwant: %s", g, w)
	}
	checkReads(t, ctx, c, path, tc.Reads)
	for _, g := range dump.Signatures {
		status, err := c.Signatures().Verify(ctx, amqhora.MustParseID(g.ID))
		if errors.Is(err, amqhora.ErrLocked) || (g.Scheme != "ed25519" && errors.Is(err, amqhora.ErrUnsupportedVersion)) {
			continue
		}
		if err != nil || status == amqhora.SignatureInvalid {
			t.Fatalf("signature %s is %s: %v", g.ID, status, err)
		}
	}
	for _, v := range dump.Versions {
		if v.Sealed && !dump.Unlocked {
			continue
		}
		// a sealed version's content is checked against its HMAC while reading
		content, err := c.ReadVersion(ctx, amqhora.MustParseID(v.Node), amqhora.MustParseID(v.ID))
		if err != nil {
			t.Fatal(err)
		}
		if sum := sha256.Sum256(content); !v.Sealed && hex.EncodeToString(sum[:]) != v.Blob {
			t.Fatalf("version %s reads back other content", v.ID)
		}
		// the same, chunk by chunk
		r, err := c.OpenReader(ctx, amqhora.MustParseID(v.Node), amqhora.OfVersion(amqhora.MustParseID(v.ID)))
		if err != nil {
			t.Fatal(err)
		}
		streamed, err := io.ReadAll(r)
		if err != nil {
			t.Fatal(err)
		}
		check(t, r.Close())
		if !bytes.Equal(streamed, content) {
			t.Fatalf("version %s streams other content", v.ID)
		}
	}
	if rawPath != "" {
		raw, err := c.RawDump(ctx)
		if err != nil {
			t.Fatal(err)
		}
		check(t, os.MkdirAll(filepath.Dir(rawPath), 0o755))
		check(t, os.WriteFile(rawPath, []byte(tc.Name+"\n"+raw), 0o644))
	}
}

// run runs one step and returns "ok" or the error code; x holds the archives
// of an exchange case.
func run(ctx context.Context, c *amqhora.Container, ids *scriptedIDs, random *scriptedRandom, s step,
	x *exchangeState) string {
	defer func() { ids.queue, ids.rootWhenEmpty, random.queue = nil, false, nil }()
	var nodeOpts []amqhora.NodeOption
	if s.Sealed {
		nodeOpts = append(nodeOpts, amqhora.WithSealedName())
	}
	id := func(hex string) amqhora.ID { return amqhora.MustParseID(hex) }
	name := func() string { return *s.Name }
	var err error
	switch s.Op {
	case "create_folder":
		ids.queue = append(ids.queue, id(s.ID))
		_, err = c.CreateFolder(ctx, id(s.Parent), name(), nodeOpts...)
	case "create_file":
		ids.queue = append(ids.queue, id(s.ID))
		var opts []amqhora.FileOption
		for _, o := range nodeOpts {
			opts = append(opts, o)
		}
		_, err = c.CreateFile(ctx, id(s.Parent), name(), opts...)
	case "rename":
		err = c.Rename(ctx, id(s.ID), name())
	case "move":
		err = c.Move(ctx, id(s.ID), id(s.Parent))
	case "move_as":
		err = c.MoveAs(ctx, id(s.ID), id(s.Parent), name())
	case "soft_delete":
		err = c.Trash().Delete(ctx, id(s.ID))
	case "restore":
		if s.Name == nil {
			err = c.Trash().Restore(ctx, id(s.ID))
		} else {
			err = c.Trash().RestoreAs(ctx, id(s.ID), name())
		}
	case "purge":
		err = c.Trash().Purge(ctx, id(s.ID))
	case "set_deletable":
		err = c.SetDeletable(ctx, id(s.ID), decode[bool](s.Value))
	case "set_writable":
		err = c.SetWritable(ctx, id(s.ID), decode[bool](s.Value))
	case "set_property":
		err = c.Properties().Set(ctx, s.Key, decode[string](s.Value))
	case "remove_property":
		err = c.Properties().Remove(ctx, s.Key)
	case "write":
		ids.queue = append(ids.queue, id(s.NewVersionID))
		opts := append(notes(s), sealing(s), amqhora.WithMediaType(s.MediaType))
		_, err = c.Write(ctx, id(s.ID), content(s), opts...)
	case "read_range":
		return readRange(ctx, c, s)
	case "set_node_property":
		err = c.NodeProperties().Set(ctx, id(s.ID), s.Key, decode[string](s.Value))
	case "remove_node_property":
		err = c.NodeProperties().Remove(ctx, id(s.ID), s.Key)
	case "register_extension":
		err = c.Extensions().Register(ctx, name(), s.Purpose, deref(s.Owner))
	case "remove_extension":
		err = c.Extensions().Remove(ctx, name())
	case "search":
		return search(ctx, c, s)
	case "create_file_with_content":
		ids.queue = append(ids.queue, id(s.ID), id(s.NewVersionID))
		var opts []amqhora.FileOption
		if s.SealedName {
			opts = append(opts, amqhora.WithSealedName())
		}
		opts = append(opts, sealing(s), amqhora.WithMediaType(s.MediaType), amqhora.WithContent(content(s)))
		for _, o := range notes(s) {
			opts = append(opts, o)
		}
		_, err = c.CreateFile(ctx, id(s.Parent), name(), opts...)
	case "set_head":
		err = c.SetHead(ctx, id(s.ID), id(s.VersionID))
	case "revert":
		ids.queue = append(ids.queue, id(s.NewVersionID))
		_, err = c.Revert(ctx, id(s.ID), id(s.VersionID), append(notes(s), sealing(s))...)
	case "soft_delete_version":
		err = c.Trash().DeleteVersion(ctx, id(s.ID), id(s.VersionID))
	case "restore_version":
		err = c.Trash().RestoreVersion(ctx, id(s.ID), id(s.VersionID))
	case "set_keep_copies":
		copies := amqhora.KeepAll
		if v := decode[*int](s.Value); v != nil {
			copies = *v
		}
		err = c.SetKeepCopies(ctx, id(s.ID), copies)
	case "empty_trash":
		err = c.Trash().Empty(ctx)
	case "gc_blobs":
		err = c.Maintenance().CollectGarbage(ctx)
	case "set_preview":
		image, decodeErr := hex.DecodeString(s.Image)
		if decodeErr != nil {
			panic(decodeErr)
		}
		err = c.Previews().Set(ctx, id(s.ID), image, s.MaxPx)
	case "use_as_container_preview":
		err = c.Previews().UseAsContainer(ctx, id(s.ID))
	case "remove_previews":
		err = c.Previews().Remove(ctx, id(s.ID))
	case "sign_version":
		ids.queue = append(ids.queue, id(s.NewSigID))
		_, err = c.Signatures().SignVersion(ctx, id(s.ID), id(s.VersionID), testKey(s), deref(s.Signer))
	case "sign_container":
		ids.queue = append(ids.queue, id(s.NewSigID))
		_, err = c.Signatures().SignContainer(ctx, testKey(s), deref(s.Signer))
	case "verify":
		_, err = c.Signatures().Verify(ctx, id(s.ID))
	case "add_password", "add_key":
		ids.queue = append(ids.queue, id(s.ID))
		if s.DataKey != "" {
			keyID := id(s.KeyID)
			random.queue = append(random.queue, unhexOrPanic(s.DataKey), keyID[:])
		}
		if s.Op == "add_password" {
			_, err = c.Encryption().AddPassword(ctx, *s.Password, deref(s.Label))
		} else {
			_, err = c.Encryption().AddKey(ctx, unhexOrPanic(s.RawKey), deref(s.Label))
		}
	case "unlock":
		if s.Password != nil {
			err = c.Encryption().Unlock(ctx, *s.Password)
		} else {
			err = c.Encryption().UnlockWithKey(ctx, unhexOrPanic(s.RawKey))
		}
	case "lock":
		c.Encryption().Lock()
	case "remove_key":
		err = c.Encryption().RemoveKey(ctx, id(s.ID))
	case "copy":
		for _, i := range s.NewIDs {
			ids.queue = append(ids.queue, id(i))
		}
		ids.rootWhenEmpty = true
		if s.Name == nil {
			_, err = c.Copy(ctx, id(s.ID), id(s.Parent))
		} else {
			_, err = c.CopyAs(ctx, id(s.ID), id(s.Parent), name())
		}
	case "seal":
		err = c.Encryption().Seal(ctx, id(s.ID))
	case "import":
		for _, i := range s.NewIDs {
			ids.queue = append(ids.queue, id(i))
		}
		ids.rootWhenEmpty = true
		err = x.importStep(ctx, c, s)
	case "export":
		err = x.exportStep(ctx, c, s)
	case "seal_value":
		err = s.sealedPlace.seal(x.t, ctx, c, x.container, s.SQL)
	case "open_value":
		var plain string
		if plain, err = s.sealedPlace.open(x.t, ctx, c, x.container, s.SQL); err == nil && plain != s.Plain {
			x.t.Fatalf("open_value gives %q, want %q", plain, s.Plain)
		}
	case "sql":
		x.sqlStep(s)
	case "rekey":
		ids.queue = append(ids.queue, id(s.ID))
		keyID := id(s.KeyID)
		random.queue = append(random.queue, unhexOrPanic(s.DataKey), keyID[:])
		if s.Password != nil {
			_, err = c.Encryption().RekeyWithPassword(ctx, *s.Password, deref(s.Label))
		} else {
			_, err = c.Encryption().RekeyWithKey(ctx, unhexOrPanic(s.RawKey), deref(s.Label))
		}
	default:
		panic(fmt.Sprintf("unknown operation %q", s.Op))
	}
	var e *amqhora.Error
	switch {
	case err == nil:
		return "ok"
	case errors.As(err, &e):
		return string(e.Code)
	case errors.Is(err, amqhora.ErrDamagedArchive):
		return "DAMAGED_ARCHIVE"
	case errors.Is(err, amqhora.ErrUnportableName):
		return "UNPORTABLE_NAME"
	case errors.Is(err, amqhora.ErrTooLargeForZIP):
		return "TOO_LARGE_FOR_ZIP"
	default:
		return "unexpected error: " + err.Error()
	}
}

// piecesReader returns one piece per Read (if it fits), so that a streaming
// write gets the content in the pieces the step gives.
type piecesReader struct {
	pieces []string
	rest   []byte
}

func (r *piecesReader) Read(p []byte) (int, error) {
	for len(r.rest) == 0 {
		if len(r.pieces) == 0 {
			return 0, io.EOF
		}
		r.rest, r.pieces = []byte(r.pieces[0]), r.pieces[1:]
		if len(r.rest) == 0 {
			return 0, nil // an empty piece: an empty read
		}
	}
	n := copy(p, r.rest)
	r.rest = r.rest[n:]
	return n, nil
}

// readRange runs a read_range step: "ok" if it gives the expected bytes,
// INVALID_RANGE for the plain error of a range outside the content.
func readRange(ctx context.Context, c *amqhora.Container, s step) string {
	file := amqhora.MustParseID(s.ID)
	var opts []amqhora.ReadOption
	if s.VersionID != "" {
		opts = append(opts, amqhora.OfVersion(amqhora.MustParseID(s.VersionID)))
	}
	if s.End != nil {
		opts = append(opts, amqhora.ByteRange(*s.Start, *s.End))
	} else {
		opts = append(opts, amqhora.StartAt(*s.Start))
	}
	r, err := c.OpenReader(ctx, file, opts...)
	var e *amqhora.Error
	switch {
	case errors.As(err, &e):
		return string(e.Code)
	case err != nil:
		return "INVALID_RANGE"
	}
	defer r.Close()
	got, err := io.ReadAll(r)
	if err != nil {
		return "unexpected error: " + err.Error()
	}
	if hex.EncodeToString(got) != s.Bytes {
		return fmt.Sprintf("read %x, not %s", got, s.Bytes)
	}
	return "ok"
}

// searchHit is a hit as the tests write it.
type searchHit struct {
	ID        string  `json:"id"`
	VersionID *string `json:"version_id"`
	Path      string  `json:"path"`
}

// search runs a search step: "ok" if it finds exactly the expected nodes,
// compared as a set (rank and snippets are SQLite's, not compared).
func search(ctx context.Context, c *amqhora.Container, s step) string {
	hits, err := c.Search().Query(ctx, s.Query, s.Limit)
	var e *amqhora.Error
	switch {
	case errors.As(err, &e):
		return string(e.Code)
	case err != nil:
		return "unexpected error: " + err.Error()
	}
	got := []searchHit{}
	for _, h := range hits {
		hit := searchHit{ID: h.Node.Hex(), Path: h.Path}
		if h.Version != (amqhora.ID{}) {
			v := h.Version.Hex()
			hit.VersionID = &v
		}
		got = append(got, hit)
	}
	sort.Slice(got, func(i, j int) bool { return got[i].ID < got[j].ID })
	want := decode[[]searchHit](s.Hits)
	if want == nil {
		want = []searchHit{}
	}
	if !reflect.DeepEqual(got, want) {
		g, _ := json.Marshal(got)
		return fmt.Sprintf("hits %s, not %s", g, s.Hits)
	}
	return "ok"
}

// testKey is the step's Ed25519 key; its public key must be the one the
// step names.
func testKey(s step) ed25519.PrivateKey {
	seed, err := hex.DecodeString(s.PrivateKey)
	if err != nil || len(seed) != ed25519.SeedSize {
		panic(fmt.Sprintf("bad test key %q", s.PrivateKey))
	}
	key := ed25519.NewKeyFromSeed(seed)
	if hex.EncodeToString(key.Public().(ed25519.PublicKey)) != s.PublicKey {
		panic("the test key does not match its public key")
	}
	return key
}

func unhexOrPanic(s string) []byte {
	b, err := hex.DecodeString(s)
	if err != nil {
		panic(err)
	}
	return b
}

func deref(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

func decode[T any](raw json.RawMessage) T {
	var v T
	if err := json.Unmarshal(raw, &v); err != nil {
		panic(err)
	}
	return v
}

// content is the content of a write step: streamed in its pieces, if it has
// them, else in memory.
func content(s step) amqhora.Content {
	if s.Pieces != nil {
		return amqhora.Stream(&piecesReader{pieces: s.Pieces})
	}
	return amqhora.Bytes([]byte(s.Content))
}

func notes(s step) []amqhora.VersionOption {
	var opts []amqhora.VersionOption
	if s.Comment != nil {
		opts = append(opts, amqhora.WithComment(*s.Comment))
	}
	if s.CreatedBy != nil {
		opts = append(opts, amqhora.WithAuthor(*s.CreatedBy))
	}
	return opts
}

// sealing is the step's "sealing": like_current (also when absent), sealed
// or plain.
func sealing(s step) amqhora.VersionOption {
	switch s.Sealing {
	case "sealed":
		return amqhora.WithSealing(amqhora.SealingSealed)
	case "plain":
		return amqhora.WithSealing(amqhora.SealingPlain)
	case "", "like_current":
		return amqhora.WithSealing(amqhora.SealingLikeCurrent)
	}
	panic("unknown sealing " + s.Sealing)
}

// normalize turns a value into generic JSON, so key order does not matter.
func normalize(t *testing.T, v any) any {
	t.Helper()
	b, ok := v.(json.RawMessage)
	if !ok {
		var err error
		if b, err = json.Marshal(v); err != nil {
			t.Fatal(err)
		}
	}
	var out any
	if err := json.Unmarshal(b, &out); err != nil {
		t.Fatal(err)
	}
	return out
}

type mergeCase struct {
	Name           string          `json:"name"`
	CreatedAt      int64           `json:"created_at"`
	ChunkSize      int             `json:"chunk_size"`
	Base           []step          `json:"base"`
	A              []step          `json:"a"`
	B              []step          `json:"b"`
	Between        []mergeStep     `json:"between"`
	OtherContainer bool            `json:"other_container"`
	Expect         string          `json:"expect"`
	Merged         json.RawMessage `json:"merged"`
	Conflicts      json.RawMessage `json:"conflicts"`
	ConflictsB     json.RawMessage `json:"conflicts_b"`
}

// mergeStep is a step of between: a step on copy a, b or c, or (op merge)
// a merge of copy From into copy Copy.
type mergeStep struct {
	step
	Copy      string          `json:"copy"`
	From      string          `json:"from"`
	Conflicts json.RawMessage `json:"conflicts"`
	Merged    json.RawMessage `json:"merged"`
}

func conflictList(conflicts []amqhora.Conflict) []map[string]string {
	out := []map[string]string{}
	for _, x := range conflicts {
		out = append(out, map[string]string{"kind": x.Kind.String(), "id": x.ID.Hex()})
	}
	return out
}

func mergeCode(t *testing.T, what string, err error) string {
	t.Helper()
	if e := (*amqhora.Error)(nil); errors.As(err, &e) {
		return string(e.Code)
	} else if err != nil {
		t.Fatalf("%s: unexpected error %v", what, err)
	}
	return "ok"
}

// mergeSide is one copy in a merge case, with its scripted clock, IDs and
// random bytes.
type mergeSide struct {
	c      *amqhora.Container
	clock  *scriptedClock
	ids    *scriptedIDs
	random *scriptedRandom
}

func newMergeSide(t *testing.T, mc mergeCase, containerID string) *mergeSide {
	t.Helper()
	s := &mergeSide{clock: &scriptedClock{ms: mc.CreatedAt}, ids: &scriptedIDs{queue: []amqhora.ID{amqhora.MustParseID(containerID)}},
		random: &scriptedRandom{}}
	c, err := amqhora.Create(context.Background(), amqhora.Memory, amqhoratest.WithClock(s.clock),
		amqhoratest.WithIDSource(s.ids),
		amqhora.WithChunkSize(mc.ChunkSize), amqhoratest.WithRandom(s.random), amqhoratest.WithArgon2(8, 1))
	if err != nil {
		t.Fatal(err)
	}
	s.c = c
	return s
}

// copyTo makes a copy of the side's file, opened anew: locked.
func (s *mergeSide) copyTo(t *testing.T, path string) *mergeSide {
	t.Helper()
	ctx := context.Background()
	check(t, s.c.VacuumInto(ctx, path))
	copy := &mergeSide{clock: &scriptedClock{ms: s.clock.ms}, ids: &scriptedIDs{}, random: &scriptedRandom{}}
	c, err := amqhora.Open(ctx, path, amqhoratest.WithClock(copy.clock), amqhoratest.WithIDSource(copy.ids),
		amqhoratest.WithRandom(copy.random), amqhoratest.WithArgon2(8, 1))
	if err != nil {
		t.Fatal(err)
	}
	copy.c = c
	return copy
}

// runAll runs steps on the side; n counts the steps of the case, whose
// number gives each step's random stream.
func (s *mergeSide) runAll(t *testing.T, steps []step, label string, n *int) {
	t.Helper()
	for i, st := range steps {
		if st.Now != nil {
			s.clock.ms = *st.Now
		}
		*n++
		s.random.startStep(*n)
		if got := run(context.Background(), s.c, s.ids, s.random, st, nil); got != st.Expect {
			t.Fatalf("%s step %d (%s %s): got %s, want %s", label, i+1, st.Op, st.ID, got, st.Expect)
		}
	}
}

func TestConformanceMerge(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "conformance", "merge.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Format string
		Cases  []mergeCase
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	if doc.Format != "amqhora-conformance/1" {
		t.Fatalf("unknown format %q", doc.Format)
	}
	if len(doc.Cases) == 0 {
		t.Fatal("no cases")
	}
	for i, mc := range doc.Cases {
		t.Run(mc.Name, func(t *testing.T) {
			// both directions, each from scratch; the first also merges twice
			for _, aFirst := range []bool{true, false} {
				runMergeCase(t, mc, aFirst, mergeRawDumpPath(i, aFirst))
			}
		})
	}
}

// mergeRawDumpPath is where case i of merge.json writes the canonical raw
// dump of the copy merged into: A (a) or B (b); "" without
// AMQHORA_RAW_DUMP_DIR.
func mergeRawDumpPath(i int, aFirst bool) string {
	dir := os.Getenv("AMQHORA_RAW_DUMP_DIR")
	if dir == "" {
		return ""
	}
	into := "a"
	if !aFirst {
		into = "b"
	}
	return filepath.Join(dir, fmt.Sprintf("merge-%03d-%s.txt", i+1, into))
}

func runMergeCase(t *testing.T, mc mergeCase, aFirst bool, rawPath string) {
	ctx := context.Background()
	n := 0 // the steps of the case so far, the merges included
	a := newMergeSide(t, mc, "ffffffffffffffffffffffffffffffff")
	defer a.c.Close()
	a.runAll(t, mc.Base, "base", &n)
	var b *mergeSide
	if mc.OtherContainer {
		b = newMergeSide(t, mc, "fffffffffffffffffffffffffffffffe")
	} else {
		b = a.copyTo(t, filepath.Join(t.TempDir(), "b.amqhora"))
	}
	defer b.c.Close()
	sides := map[string]*mergeSide{"a": a, "b": b}
	for _, st := range mc.Between {
		if st.Copy == "c" || st.From == "c" {
			sides["c"] = a.copyTo(t, filepath.Join(t.TempDir(), "c.amqhora"))
			defer sides["c"].c.Close()
			break
		}
	}
	for i, st := range mc.Between {
		label := fmt.Sprintf("between, step %d (%s: %s)", i+1, st.Copy, st.Op)
		into := sides[st.Copy]
		if st.Op != "merge" {
			into.runAll(t, []step{st.step}, label, &n)
			continue
		}
		n++
		into.random.startStep(n)
		from := sides[st.From]
		fromBefore := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, from.c))
		before := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, into.c))
		conflicts, err := into.c.Merge(ctx, from.c)
		if got := mergeCode(t, label, err); got != st.Expect {
			t.Fatalf("%s: got %s, want %s", label, got, st.Expect)
		} else if got == "ok" {
			sameJSON(t, label, must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, into.c)), st.Merged)
			sameJSON(t, label+": conflicts", conflictList(conflicts), st.Conflicts)
		} else if !reflect.DeepEqual(must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, into.c)), before) {
			t.Fatalf("%s: a failed merge changed the state", label)
		}
		if !reflect.DeepEqual(must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, from.c)), fromBefore) {
			t.Fatalf("%s: the other copy changed", label)
		}
	}
	a.runAll(t, mc.A, "A", &n)
	b.runAll(t, mc.B, "B", &n)
	into, from, direction, want := a, b, "A merges B", mc.Conflicts
	if !aFirst {
		into, from, direction, want = b, a, "B merges A", mc.ConflictsB
	}
	n++
	into.random.startStep(n)
	before := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, into.c))
	fromBefore := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, from.c))
	conflicts, err := into.c.Merge(ctx, from.c)
	got := mergeCode(t, direction, err)
	if got != mc.Expect {
		t.Fatalf("%s: got %s, want %s", direction, got, mc.Expect)
	}
	after := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, into.c))
	if got == "ok" {
		sameJSON(t, direction, after, mc.Merged)
		sameJSON(t, direction+": conflicts", conflictList(conflicts), want)
		if aFirst {
			// a merge that changes nothing reports nothing
			if again, err := into.c.Merge(ctx, from.c); err != nil {
				t.Fatalf("merging again: %v", err)
			} else if len(again) != 0 {
				t.Fatalf("merging again reports %v", again)
			}
			sameJSON(t, "merging again changes nothing", must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, into.c)),
				mc.Merged)
			itself := into.copyTo(t, filepath.Join(t.TempDir(), "itself.amqhora"))
			if again, err := into.c.Merge(ctx, itself.c); err != nil {
				t.Fatalf("merging with itself: %v", err)
			} else if len(again) != 0 {
				t.Fatalf("merging with itself reports %v", again)
			}
			check(t, itself.c.Close())
			sameJSON(t, "merging with itself changes nothing", must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx,
				into.c)), mc.Merged)
		}
	} else if !reflect.DeepEqual(after, before) {
		t.Fatalf("%s: a failed merge changed the state", direction)
	}
	if fromAfter := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, from.c)); !reflect.DeepEqual(fromAfter,
		fromBefore) {
		t.Fatalf("%s: the other copy changed", direction)
	}
	if rawPath != "" {
		raw, err := into.c.RawDump(ctx)
		if err != nil {
			t.Fatal(err)
		}
		check(t, os.MkdirAll(filepath.Dir(rawPath), 0o755))
		check(t, os.WriteFile(rawPath, []byte(mc.Name+"\n"+raw), 0o644))
	}
}

func sameJSON(t *testing.T, what string, got any, want json.RawMessage) {
	t.Helper()
	if g, w := normalize(t, got), normalize(t, want); !reflect.DeepEqual(g, w) {
		gj, _ := json.MarshalIndent(g, "", " ")
		wj, _ := json.MarshalIndent(w, "", " ")
		t.Fatalf("%s: differs\ngot:  %s\nwant: %s", what, gj, wj)
	}
}
