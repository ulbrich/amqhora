// Runs the conformance tests generated from the Lean specification
// (conformance/*.json) against this implementation.
package amqhora_test

import (
	"bytes"
	"context"
	"crypto"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/x509"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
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
	Scheme       string          `json:"scheme"`    // "cms", or "" for Ed25519
	Signature    string          `json:"signature"` // cms: the SignedData (DER, hex) the container stores
	Build        *cmsBuild       `json:"build"`     // cms: what the external signer gives the library
	Anchors      []string        `json:"anchors"`   // verify: trust anchors (DER, hex)
	Time         *int64          `json:"time"`      // verify: the time to validate at
	Result       string          `json:"result"`    // a query's result
	Sealed       bool            `json:"sealed"`
	SealedName   bool            `json:"sealed_name"`
	Password     *string         `json:"password"`
	RawKey       string          `json:"raw_key"` // hex
	Label        *string         `json:"label"`
	DataKey      string          `json:"data_key"` // hex; the first random bytes, then key_id
	KeyID        string          `json:"key_id"`
	Now          *int64          `json:"now"`
	Expect       string          `json:"expect"`
	// read_range: the range and the bytes it gives; write: the content in pieces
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
	Entries json.RawMessage `json:"entries"`
	SQL     string          `json:"sql"` // a statement another program runs on the container's file
}

type testCase struct {
	Name      string          `json:"name"`
	CreatedAt int64           `json:"created_at"`
	ChunkSize int             `json:"chunk_size"`
	Steps     []step          `json:"steps"`
	Final     json.RawMessage `json:"final"`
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
func TestConformanceCMS(t *testing.T)        { runFile(t, "cms.json") }
func TestConformanceEncryption(t *testing.T) { runFile(t, "encryption.json") }
func TestConformanceCopy(t *testing.T)       { runFile(t, "copy.json") }
func TestConformanceExchange(t *testing.T)   { runFile(t, "exchange.json") }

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
		t.Run(tc.Name, func(t *testing.T) { runCase(t, tc, rawDumpPath(name, i)) })
	}
}

// rawDumpPath is where case i of a file writes its canonical raw dump: below
// the directory AMQHORA_RAW_DUMP_DIR names, if it is set, and only for the
// slices make conformance-cross compares; else "".
func rawDumpPath(file string, i int) string {
	dir := os.Getenv("AMQHORA_RAW_DUMP_DIR")
	slice := file[:len(file)-len(filepath.Ext(file))]
	switch slice {
	case "tree", "content", "history", "previews", "signatures", "encryption", "copy":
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
	c, err := amqhora.Create(ctx, path, amqhora.WithClock(clock), amqhora.WithIDSource(ids),
		amqhora.WithChunkSize(tc.ChunkSize), amqhora.WithRandom(random), amqhora.WithArgon2(8, 1))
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
		var before amqhora.Dump
		if s.Expect != "ok" {
			before = must[amqhora.Dump](t)(c.Dump(ctx))
		}
		if got := run(ctx, c, ids, random, s, x); got != s.Expect {
			t.Fatalf("step %d (%s %s): got %s, want %s", i+1, s.Op, s.ID, got, s.Expect)
		}
		if s.Expect != "ok" {
			if after := must[amqhora.Dump](t)(c.Dump(ctx)); !reflect.DeepEqual(after, before) {
				t.Fatalf("step %d (%s %s) failed but changed the state", i+1, s.Op, s.ID)
			}
		}
		if s.Op == "verify" && s.Expect == "ok" {
			got := must[amqhora.Verification](t)(c.VerifyWith(ctx, amqhora.MustParseID(s.ID), verifyOptions(s)))
			if string(got.Status) != s.Result {
				t.Fatalf("step %d: verify gives %s, want %s", i+1, got.Status, s.Result)
			}
		}
		// the library builds exactly the SignedData of the fixture
		if s.Scheme == "cms" && s.Expect == "ok" {
			stored := must[[]amqhora.Signature](t)(c.Signatures(ctx))
			sid := amqhora.MustParseID(s.NewSigID)
			for _, g := range stored {
				if g.ID == sid && !bytes.Equal(g.Signature, unhex(t, s.Signature)) {
					t.Fatalf("step %d: the stored SignedData differs\ngot:  %x\nwant: %s", i+1, g.Signature, s.Signature)
				}
			}
		}
	}

	dump, err := c.Dump(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := normalize(t, dump), normalize(t, tc.Final); !reflect.DeepEqual(got, want) {
		g, _ := json.MarshalIndent(got, "", " ")
		w, _ := json.MarshalIndent(want, "", " ")
		t.Fatalf("final state differs\ngot:  %s\nwant: %s", g, w)
	}
	for _, g := range dump.Signatures {
		if g.Scheme == "cms" { // needs anchors and a time; the steps check it
			continue
		}
		status, err := c.Verify(ctx, amqhora.MustParseID(g.ID))
		if errors.Is(err, amqhora.ErrLocked) {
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
		nodeOpts = append(nodeOpts, amqhora.SealedName())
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
		_, err = c.CreateFile(ctx, id(s.Parent), name(), nodeOpts...)
	case "rename":
		err = c.Rename(ctx, id(s.ID), name())
	case "move":
		err = c.Move(ctx, id(s.ID), id(s.Parent))
	case "soft_delete":
		err = c.SoftDelete(ctx, id(s.ID))
	case "restore":
		if s.Name == nil {
			err = c.Restore(ctx, id(s.ID))
		} else {
			err = c.RestoreAs(ctx, id(s.ID), name())
		}
	case "purge":
		err = c.Purge(ctx, id(s.ID))
	case "set_deletable":
		err = c.SetDeletable(ctx, id(s.ID), decode[bool](s.Value))
	case "set_writable":
		err = c.SetWritable(ctx, id(s.ID), decode[bool](s.Value))
	case "set_property":
		err = c.SetProperty(ctx, s.Key, decode[string](s.Value))
	case "remove_property":
		err = c.RemoveProperty(ctx, s.Key)
	case "write":
		ids.queue = append(ids.queue, id(s.NewVersionID))
		opts := notes(s)
		if s.Sealed {
			opts = append(opts, amqhora.Sealed())
		}
		if s.Pieces != nil {
			_, err = c.WriteFrom(ctx, id(s.ID), &piecesReader{pieces: s.Pieces}, s.MediaType, opts...)
		} else {
			_, err = c.Write(ctx, id(s.ID), []byte(s.Content), s.MediaType, opts...)
		}
	case "read_range":
		return readRange(ctx, c, s)
	case "create_file_with_content":
		ids.queue = append(ids.queue, id(s.ID), id(s.NewVersionID))
		var opts []amqhora.FileOption
		if s.SealedName {
			opts = append(opts, amqhora.SealedName())
		}
		if s.Sealed {
			opts = append(opts, amqhora.Sealed())
		}
		for _, o := range notes(s) {
			opts = append(opts, o)
		}
		_, err = c.CreateFileWithContent(ctx, id(s.Parent), name(), []byte(s.Content), s.MediaType, opts...)
	case "set_head":
		err = c.SetHead(ctx, id(s.ID), id(s.VersionID))
	case "revert":
		ids.queue = append(ids.queue, id(s.NewVersionID))
		_, err = c.Revert(ctx, id(s.ID), id(s.VersionID), notes(s)...)
	case "soft_delete_version":
		err = c.SoftDeleteVersion(ctx, id(s.ID), id(s.VersionID))
	case "restore_version":
		err = c.RestoreVersion(ctx, id(s.ID), id(s.VersionID))
	case "set_keep_copies":
		copies := amqhora.KeepAll
		if v := decode[*int](s.Value); v != nil {
			copies = *v
		}
		err = c.SetKeepCopies(ctx, id(s.ID), copies)
	case "empty_trash":
		err = c.EmptyTrash(ctx)
	case "gc_blobs":
		err = c.GCBlobs(ctx)
	case "set_preview":
		image, decodeErr := hex.DecodeString(s.Image)
		if decodeErr != nil {
			panic(decodeErr)
		}
		err = c.SetPreview(ctx, id(s.ID), image, s.MaxPx)
	case "use_as_container_preview":
		err = c.UseAsContainerPreview(ctx, id(s.ID))
	case "remove_previews":
		err = c.RemovePreviews(ctx, id(s.ID))
	case "sign_version", "sign_container":
		ids.queue = append(ids.queue, id(s.NewSigID))
		var file, version *amqhora.ID
		if s.Op == "sign_version" {
			f, v := id(s.ID), id(s.VersionID)
			file, version = &f, &v
		}
		switch {
		case s.Scheme == "" && file != nil:
			_, err = c.SignVersion(ctx, *file, *version, testKey(s), deref(s.Signer))
		case s.Scheme == "":
			_, err = c.SignContainer(ctx, testKey(s), deref(s.Signer))
		case s.Build == nil: // a SignedData another program wrote, stored as it is
			_, err = c.StoreCMS(ctx, file, version, unhexOrPanic(s.Signature), deref(s.Signer))
		case file != nil:
			_, err = c.SignVersionCMS(ctx, *file, *version, s.Build.signer(), deref(s.Signer), s.Build.options())
		default:
			_, err = c.SignContainerCMS(ctx, s.Build.signer(), deref(s.Signer), s.Build.options())
		}
	case "verify":
		_, err = c.VerifyWith(ctx, id(s.ID), verifyOptions(s))
	case "add_password", "add_key":
		ids.queue = append(ids.queue, id(s.ID))
		if s.DataKey != "" {
			keyID := id(s.KeyID)
			random.queue = append(random.queue, unhexOrPanic(s.DataKey), keyID[:])
		}
		if s.Op == "add_password" {
			_, err = c.AddPassword(ctx, *s.Password, deref(s.Label))
		} else {
			_, err = c.AddKey(ctx, unhexOrPanic(s.RawKey), deref(s.Label))
		}
	case "unlock":
		if s.Password != nil {
			err = c.Unlock(ctx, *s.Password)
		} else {
			err = c.UnlockWithKey(ctx, unhexOrPanic(s.RawKey))
		}
	case "lock":
		c.Lock()
	case "remove_key":
		err = c.RemoveKey(ctx, id(s.ID))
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
		err = c.Seal(ctx, id(s.ID))
	case "import":
		for _, i := range s.NewIDs {
			ids.queue = append(ids.queue, id(i))
		}
		ids.rootWhenEmpty = true
		err = x.importStep(ctx, c, s)
	case "export":
		err = x.exportStep(ctx, c, s)
	case "sql":
		x.sqlStep(s)
	case "rekey":
		ids.queue = append(ids.queue, id(s.ID))
		keyID := id(s.KeyID)
		random.queue = append(random.queue, unhexOrPanic(s.DataKey), keyID[:])
		if s.Password != nil {
			_, err = c.RekeyWithPassword(ctx, *s.Password, deref(s.Label))
		} else {
			_, err = c.RekeyWithKey(ctx, unhexOrPanic(s.RawKey), deref(s.Label))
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

// cmsBuild is what the external signer of a CMS step gives the library.
type cmsBuild struct {
	Certificates []string `json:"certificates"` // DER, hex; the signer's first
	Algorithm    string   `json:"algorithm"`
	SigningTime  *int64   `json:"signing_time"`
	RawSignature string   `json:"raw_signature"` // hex
	// CAdES-T: what the timestamper returns, and the sign options' TSA anchors
	TimestampToken *string  `json:"timestamp_token"`
	TSAAnchors     []string `json:"tsa_anchors"`
	TSATime        int64    `json:"tsa_time"`
}

// replaySigner gives the library the certificates and the signature value of
// a fixture; the library must build the fixture's SignedData around them.
type replaySigner struct {
	certs []*x509.Certificate
	alg   amqhora.CMSAlgorithm
	raw   []byte
}

func (r replaySigner) Certificates() []*x509.Certificate { return r.certs }
func (r replaySigner) Algorithm() amqhora.CMSAlgorithm   { return r.alg }
func (r replaySigner) SignCMS(context.Context, []byte) ([]byte, error) {
	return r.raw, nil
}

func (b *cmsBuild) signer() amqhora.CMSSigner {
	r := replaySigner{alg: amqhora.CMSAlgorithm(b.Algorithm), raw: unhexOrPanic(b.RawSignature)}
	for _, h := range b.Certificates {
		cert, err := x509.ParseCertificate(unhexOrPanic(h))
		if err != nil {
			panic(err)
		}
		r.certs = append(r.certs, cert)
	}
	return r
}

func (b *cmsBuild) options() amqhora.CMSSignOptions {
	var o amqhora.CMSSignOptions
	if b.SigningTime != nil {
		o.SigningTime = time.UnixMilli(*b.SigningTime)
	}
	if b.TimestampToken != nil {
		token := unhexOrPanic(*b.TimestampToken)
		o.Timestamp = func(context.Context, []byte, crypto.Hash) ([]byte, error) { return token, nil }
		o.TSAAnchors = verifyOptions(step{Anchors: b.TSAAnchors}).Anchors
		if len(o.TSAAnchors) > 0 {
			o.Time = time.UnixMilli(b.TSATime)
		}
	}
	return o
}

// verifyOptions are a verify step's trust anchors and time.
func verifyOptions(s step) amqhora.VerifyOptions {
	var o amqhora.VerifyOptions
	for _, h := range s.Anchors {
		cert, err := x509.ParseCertificate(unhexOrPanic(h))
		if err != nil {
			panic(err)
		}
		o.Anchors = append(o.Anchors, cert)
	}
	if s.Time != nil {
		o.Time = time.UnixMilli(*s.Time)
	}
	return o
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
	c, err := amqhora.Create(context.Background(), amqhora.Memory, amqhora.WithClock(s.clock), amqhora.WithIDSource(s.ids),
		amqhora.WithChunkSize(mc.ChunkSize), amqhora.WithRandom(s.random), amqhora.WithArgon2(8, 1))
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
	c, err := amqhora.Open(ctx, path, amqhora.WithClock(copy.clock), amqhora.WithIDSource(copy.ids),
		amqhora.WithRandom(copy.random), amqhora.WithArgon2(8, 1))
	if err != nil {
		t.Fatal(err)
	}
	copy.c = c
	return copy
}

func (s *mergeSide) runAll(t *testing.T, steps []step, label string) {
	t.Helper()
	for i, st := range steps {
		if st.Now != nil {
			s.clock.ms = *st.Now
		}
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
	for _, mc := range doc.Cases {
		t.Run(mc.Name, func(t *testing.T) {
			// both directions, each from scratch; the first also merges twice
			for _, aFirst := range []bool{true, false} {
				runMergeCase(t, mc, aFirst)
			}
		})
	}
}

func runMergeCase(t *testing.T, mc mergeCase, aFirst bool) {
	ctx := context.Background()
	a := newMergeSide(t, mc, "ffffffffffffffffffffffffffffffff")
	defer a.c.Close()
	a.runAll(t, mc.Base, "base")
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
			into.runAll(t, []step{st.step}, label)
			continue
		}
		from := sides[st.From]
		fromBefore := must[amqhora.Dump](t)(from.c.Dump(ctx))
		before := must[amqhora.Dump](t)(into.c.Dump(ctx))
		conflicts, err := into.c.Merge(ctx, from.c)
		if got := mergeCode(t, label, err); got != st.Expect {
			t.Fatalf("%s: got %s, want %s", label, got, st.Expect)
		} else if got == "ok" {
			sameJSON(t, label, must[amqhora.Dump](t)(into.c.Dump(ctx)), st.Merged)
			sameJSON(t, label+": conflicts", conflictList(conflicts), st.Conflicts)
		} else if !reflect.DeepEqual(must[amqhora.Dump](t)(into.c.Dump(ctx)), before) {
			t.Fatalf("%s: a failed merge changed the state", label)
		}
		if !reflect.DeepEqual(must[amqhora.Dump](t)(from.c.Dump(ctx)), fromBefore) {
			t.Fatalf("%s: the other copy changed", label)
		}
	}
	a.runAll(t, mc.A, "A")
	b.runAll(t, mc.B, "B")
	into, from, direction, want := a, b, "A merges B", mc.Conflicts
	if !aFirst {
		into, from, direction, want = b, a, "B merges A", mc.ConflictsB
	}
	before := must[amqhora.Dump](t)(into.c.Dump(ctx))
	fromBefore := must[amqhora.Dump](t)(from.c.Dump(ctx))
	conflicts, err := into.c.Merge(ctx, from.c)
	got := mergeCode(t, direction, err)
	if got != mc.Expect {
		t.Fatalf("%s: got %s, want %s", direction, got, mc.Expect)
	}
	after := must[amqhora.Dump](t)(into.c.Dump(ctx))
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
			sameJSON(t, "merging again changes nothing", must[amqhora.Dump](t)(into.c.Dump(ctx)), mc.Merged)
			itself := into.copyTo(t, filepath.Join(t.TempDir(), "itself.amqhora"))
			if again, err := into.c.Merge(ctx, itself.c); err != nil {
				t.Fatalf("merging with itself: %v", err)
			} else if len(again) != 0 {
				t.Fatalf("merging with itself reports %v", again)
			}
			check(t, itself.c.Close())
			sameJSON(t, "merging with itself changes nothing", must[amqhora.Dump](t)(into.c.Dump(ctx)), mc.Merged)
		}
	} else if !reflect.DeepEqual(after, before) {
		t.Fatalf("%s: a failed merge changed the state", direction)
	}
	if fromAfter := must[amqhora.Dump](t)(from.c.Dump(ctx)); !reflect.DeepEqual(fromAfter, fromBefore) {
		t.Fatalf("%s: the other copy changed", direction)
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
