// Command bench runs one workload of the Amqhora benchmark on the Go
// implementation and prints the result as one line of JSON. The protocol and
// the workloads are described in ../README.md; the Dart and Rust programs do
// exactly the same.
package main

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

// ---------------------------------------------------------------------------
// Deterministic sources, identical in every language

const seed uint64 = 0x416d71686f7261 // "Amqhora"

// t0 is the fixed time of the clock, in Unix milliseconds.
const t0 int64 = 1_700_000_000_000

const mediaType = "application/octet-stream"

func splitmix(state *uint64) uint64 {
	*state += 0x9E3779B97F4A7C15
	z := *state
	z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ^ (z >> 27)) * 0x94D049BB133111EB
	return z ^ (z >> 31)
}

// content returns size bytes of the stream seed ^ tag<<48 ^ i: SplitMix64
// outputs, little-endian.
func content(tag, i uint64, size int) []byte {
	state := seed ^ tag<<48 ^ i
	b := make([]byte, size)
	for off := 0; off < size; off += 8 {
		v := splitmix(&state)
		for j := 0; j < 8 && off+j < size; j++ {
			b[off+j] = byte(v >> (8 * j))
		}
	}
	return b
}

// rng is the container's source of random bytes: one SplitMix64 stream.
type rng struct {
	state uint64
	buf   []byte
}

func newRNG() *rng { return &rng{state: seed ^ 0xFFFF<<48} }

func (r *rng) Read(p []byte) (int, error) {
	for i := range p {
		if len(r.buf) == 0 {
			v := splitmix(&r.state)
			r.buf = make([]byte, 8)
			for j := 0; j < 8; j++ {
				r.buf[j] = byte(v >> (8 * j))
			}
		}
		p[i] = r.buf[0]
		r.buf = r.buf[1:]
	}
	return len(p), nil
}

// ids gives the IDs stream‖n, 8 bytes each, big-endian, n from 1.
type ids struct{ stream, n uint64 }

func (s *ids) NextID() amqhora.ID {
	s.n++
	var id amqhora.ID
	for i := 0; i < 8; i++ {
		id[i] = byte(s.stream >> (8 * (7 - i)))
		id[8+i] = byte(s.n >> (8 * (7 - i)))
	}
	return id
}

type clock struct{ ms int64 }

func (c *clock) Now() time.Time { return time.UnixMilli(c.ms).UTC() }

// sources is what a container is created and opened with.
type sources struct {
	clock *clock
	ids   *ids
	rng   *rng
}

func newSources(stream uint64, ms int64) sources {
	return sources{&clock{ms}, &ids{stream: stream}, newRNG()}
}

func (s sources) options() []amqhora.Option {
	return []amqhora.Option{amqhoratest.WithClock(s.clock), amqhoratest.WithIDSource(s.ids),
		amqhoratest.WithRandom(s.rng)}
}

func (s sources) create(path string) *amqhora.Container {
	var opts []amqhora.CreateOption
	for _, o := range s.options() {
		opts = append(opts, o)
	}
	return must(amqhora.Create(ctx, path, opts...))
}

func (s sources) open(path string) *amqhora.Container {
	var opts []amqhora.OpenOption
	for _, o := range s.options() {
		opts = append(opts, o)
	}
	return must(amqhora.Open(ctx, path, opts...))
}

func folderName(i int) string { return fmt.Sprintf("folder-%03d", i) }
func fileName(i int) string   { return fmt.Sprintf("file-%04d.bin", i) }

// ---------------------------------------------------------------------------
// The result

type phase struct {
	Name    string  `json:"name"`
	Seconds float64 `json:"seconds"`
	Ops     int     `json:"ops"`
	Bytes   int64   `json:"bytes,omitempty"`
}

type result struct {
	Lang     string           `json:"lang"`
	Workload string           `json:"workload"`
	Scale    float64          `json:"scale"`
	Phases   []phase          `json:"phases"`
	Sizes    map[string]int64 `json:"sizes"`
	Check    []string         `json:"check"`
}

var (
	ctx   = context.Background()
	res   result
	dir   string
	scale float64
	dumps = map[string]json.RawMessage{}
	dump  string // where to write the dumps; empty: none
)

// scaled is n times the scale factor, rounded, at least min.
func scaled(n, min int) int {
	v := int(math.Floor(float64(n)*scale + 0.5))
	if v < min {
		return min
	}
	return v
}

// timed runs f and records it as a phase.
func timed(name string, ops int, bytes int64, f func()) {
	start := time.Now()
	f()
	res.Phases = append(res.Phases, phase{name, time.Since(start).Seconds(), ops, bytes})
}

func check(format string, args ...any) { res.Check = append(res.Check, fmt.Sprintf(format, args...)) }

func size(name, path string) {
	info, err := os.Stat(path)
	if err != nil {
		panic(err)
	}
	res.Sizes[name] = info.Size()
}

func takeDump(name string, c *amqhora.Container) {
	if dump == "" {
		return
	}
	d := must(amqhoratest.DumpOf(ctx, c))
	dumps[name] = must(json.Marshal(d))
}

func hashAll(parts [][]byte) string {
	h := sha256.New()
	for _, p := range parts {
		h.Write(p)
	}
	return hex.EncodeToString(h.Sum(nil))
}

func must[T any](v T, err error) T {
	if err != nil {
		panic(err)
	}
	return v
}

func ok(err error) {
	if err != nil {
		panic(err)
	}
}

// ---------------------------------------------------------------------------
// Workloads

// fillFiles makes n files of 4 KiB with one version each: in the root, or
// in folders of 100 if folders is set. It returns the files and versions.
func fillFiles(c *amqhora.Container, n int, folders bool) (files, versions []amqhora.ID) {
	parent := amqhora.RootID
	for i := 0; i < n; i++ {
		if folders && i%100 == 0 {
			parent = must(c.CreateFolder(ctx, amqhora.RootID, folderName(i/100)))
		}
		f := must(c.CreateFile(ctx, parent, fileName(i)))
		files = append(files, f)
		versions = append(versions, must(c.Write(ctx, f, amqhora.Bytes(content(1, uint64(i), 4096)),
			amqhora.WithMediaType(mediaType))))
	}
	return files, versions
}

func workloadTree() {
	path := filepath.Join(dir, "tree.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	folders := scaled(100, 1)
	timed("create", folders*100, 0, func() {
		for f := 0; f < folders; f++ {
			id := must(c.CreateFolder(ctx, amqhora.RootID, folderName(f)))
			for j := 0; j < 99; j++ {
				must(c.CreateFile(ctx, id, fileName(j)))
			}
		}
	})
	takeDump("tree", c)
	ok(c.Close())
	size("container", path)
}

func workloadSmallWrites() {
	path := filepath.Join(dir, "small.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	n := scaled(1000, 1)
	files := make([]amqhora.ID, n)
	data := make([][]byte, n)
	for i := range n {
		files[i] = must(c.CreateFile(ctx, amqhora.RootID, fileName(i)))
		data[i] = content(1, uint64(i), 4096)
	}
	timed("write", n, int64(n)*4096, func() {
		for i := range n {
			must(c.Write(ctx, files[i], amqhora.Bytes(data[i]), amqhora.WithMediaType(mediaType)))
		}
	})
	takeDump("small", c)
	ok(c.Close())
	size("container", path)
}

func workloadHistory() {
	path := filepath.Join(dir, "history.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	f := must(c.CreateFile(ctx, amqhora.RootID, "history.bin"))
	ok(c.SetKeepCopies(ctx, f, 10))
	n := scaled(500, 12)
	data := make([][]byte, n)
	for i := range n {
		data[i] = content(3, uint64(i), 16384)
	}
	timed("write", n, int64(n)*16384, func() {
		for i := range n {
			must(c.Write(ctx, f, amqhora.Bytes(data[i]), amqhora.WithMediaType(mediaType)))
		}
	})
	check("versions=%d", len(must(c.Versions(ctx, f))))
	takeDump("history", c)
	ok(c.Close())
	size("container", path)
}

// repeated reads block n times.
type repeated struct {
	block []byte
	left  int // blocks still to read
	off   int
}

func (r *repeated) Read(p []byte) (int, error) {
	if r.left == 0 {
		return 0, io.EOF
	}
	n := copy(p, r.block[r.off:])
	r.off += n
	if r.off == len(r.block) {
		r.off = 0
		r.left--
	}
	return n, nil
}

func workloadLarge() {
	path := filepath.Join(dir, "large.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	mib := scaled(256, 1)
	block := content(4, 0, 1<<20)
	total := int64(mib) << 20
	f := must(c.CreateFile(ctx, amqhora.RootID, "large.bin"))
	timed("write", 1, total, func() {
		must(c.Write(ctx, f, amqhora.Stream(&repeated{block: block, left: mib}), amqhora.WithMediaType(mediaType)))
	})
	var read int64
	timed("read", 1, total, func() {
		r := must(c.OpenReader(ctx, f))
		buf := make([]byte, 64<<10)
		for {
			n, err := r.Read(buf)
			read += int64(n)
			if err == io.EOF {
				break
			}
			ok(err)
		}
		ok(r.Close())
	})
	check("read_bytes=%d", read)
	takeDump("large", c)
	ok(c.Close())
	size("container", path)
}

func workloadReads() {
	path := filepath.Join(dir, "reads.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	n := scaled(1000, 1)
	files, _ := fillFiles(c, n, false)
	got := make([][]byte, 0, 3*n)
	timed("read", 3*n, 3*int64(n)*4096, func() {
		for pass := 0; pass < 3; pass++ {
			for _, f := range files {
				got = append(got, must(c.Read(ctx, f)))
			}
		}
	})
	check("read=%s", hashAll(got))
	takeDump("reads", c)
	ok(c.Close())
}

func rawKey() []byte { return content(5, 0, 32) }

const password = "correct horse battery staple"

func workloadEncryption() {
	path := filepath.Join(dir, "encryption.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	must(c.Encryption().AddKey(ctx, rawKey(), "bench"))
	n := scaled(1000, 1)
	data := make([][]byte, n)
	for i := range n {
		data[i] = content(1, uint64(i), 4096)
	}
	files := make([]amqhora.ID, n)
	timed("write", n, int64(n)*4096, func() {
		for i := range n {
			files[i] = must(c.CreateFile(ctx, amqhora.RootID, fileName(i), amqhora.WithSealedName()))
			must(c.Write(ctx, files[i], amqhora.Bytes(data[i]), amqhora.WithMediaType(mediaType),
				amqhora.WithSealing(amqhora.SealingSealed)))
		}
	})
	got := make([][]byte, 0, n)
	timed("read", n, int64(n)*4096, func() {
		for _, f := range files {
			got = append(got, must(c.Read(ctx, f)))
		}
	})
	check("read=%s", hashAll(got))
	takeDump("encryption", c)
	ok(c.Close())
	size("container", path)
}

func workloadUnlock() {
	path := filepath.Join(dir, "unlock.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	must(c.Encryption().AddPassword(ctx, password, "bench"))
	ok(c.Close())
	c = s.open(path)
	timed("unlock", 1, 0, func() { ok(c.Encryption().Unlock(ctx, password)) })
	check("unlocked=%v", c.Encryption().IsUnlocked())
	takeDump("unlock", c)
	ok(c.Close())
}

func workloadSeal() {
	path := filepath.Join(dir, "seal.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	n := scaled(1000, 1)
	fillFiles(c, n, false)
	must(c.Encryption().AddKey(ctx, rawKey(), "bench"))
	timed("seal", 1, int64(n)*4096, func() { ok(c.Encryption().Seal(ctx, amqhora.RootID)) })
	takeDump("seal", c)
	ok(c.Close())
	size("container", path)
}

func signingSeed() []byte {
	seed := make([]byte, 32)
	for i := range seed {
		seed[i] = byte(i)
	}
	return seed
}

func workloadSignatures() {
	path := filepath.Join(dir, "signatures.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	n := scaled(1000, 1)
	files, versions := fillFiles(c, n, false)
	key := ed25519.NewKeyFromSeed(signingSeed())
	sigs := make([]amqhora.ID, n)
	timed("sign", n, 0, func() {
		for i := range n {
			sigs[i] = must(c.Signatures().SignVersion(ctx, files[i], versions[i], key, "Bench Signer"))
		}
	})
	valid := 0
	timed("verify", n, 0, func() {
		for _, g := range sigs {
			if must(c.Signatures().Verify(ctx, g)) == amqhora.SignatureValid {
				valid++
			}
		}
	})
	check("valid=%d", valid)
	takeDump("signatures", c)
	ok(c.Close())
	size("container", path)
}

func workloadExchange() {
	path := filepath.Join(dir, "source.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	n := scaled(1000, 1)
	fillFiles(c, n, true)
	formats := []struct {
		name   string
		format amqhora.Archive
		file   string
	}{{"zip", amqhora.ArchiveZIP, "export.zip"}, {"sqlar", amqhora.ArchiveSQLar, "export.sqlar"},
		{"folder", amqhora.ArchiveFolder, "export"}}
	for k, f := range formats {
		out := filepath.Join(dir, f.file)
		var exported, imported int
		timed("export-"+f.name, n, int64(n)*4096, func() {
			exported = must(c.Export(ctx, out, f.format, amqhora.RootID))
		})
		if f.format != amqhora.ArchiveFolder {
			size(f.name, out)
		}
		into := filepath.Join(dir, "import-"+f.name+".amqhora")
		t := newSources(uint64(10+k), t0)
		d := t.create(into)
		timed("import-"+f.name, n, int64(n)*4096, func() {
			imported = must(d.Import(ctx, out, f.format, amqhora.RootID))
		})
		check("%s=%d/%d", f.name, exported, imported)
		takeDump("import-"+f.name, d)
		ok(d.Close())
	}
	ok(c.Close())
}

func workloadMerge() {
	base := filepath.Join(dir, "base.amqhora")
	s := newSources(1, t0)
	c := s.create(base)
	n := scaled(2000, 4)
	changed := scaled(500, 1)
	renamed := scaled(100, 1)
	files, _ := fillFiles(c, n, true)
	ok(c.Close())
	pathA, pathB := filepath.Join(dir, "a.amqhora"), filepath.Join(dir, "b.amqhora")
	ok(exec.Command("cp", base, pathA).Run())
	ok(exec.Command("cp", base, pathB).Run())
	edit := func(path string, stream uint64, ms int64, from int, suffix string) *amqhora.Container {
		s := newSources(stream, ms)
		c := s.open(path)
		for i := from; i < from+changed; i++ {
			must(c.Write(ctx, files[i], amqhora.Bytes(content(2, uint64(i), 4096)), amqhora.WithMediaType(mediaType)))
		}
		start := 2*changed + (from/changed)*renamed
		for i := start; i < start+renamed; i++ {
			ok(c.Rename(ctx, files[i], fmt.Sprintf("file-%04d-%s.bin", i, suffix)))
		}
		return c
	}
	a := edit(pathA, 2, t0+1000, 0, "a")
	b := edit(pathB, 3, t0+2000, changed, "b")
	var conflicts []amqhora.Conflict
	timed("merge", 1, 0, func() { conflicts = must(a.Merge(ctx, b)) })
	check("conflicts=%d", len(conflicts))
	takeDump("merged", a)
	ok(a.Close())
	ok(b.Close())
	size("container", pathA)
}

func workloadOpen() {
	path := filepath.Join(dir, "open.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	folders := scaled(100, 1)
	versions := scaled(1000, 1)
	written := 0
	for f := 0; f < folders; f++ {
		id := must(c.CreateFolder(ctx, amqhora.RootID, folderName(f)))
		for j := 0; j < 99; j++ {
			file := must(c.CreateFile(ctx, id, fileName(j)))
			if written < versions {
				must(c.Write(ctx, file, amqhora.Bytes(content(1, uint64(written), 4096)),
					amqhora.WithMediaType(mediaType)))
				written++
			}
		}
	}
	ok(c.Close())
	const times = 20
	timed("open", times, 0, func() {
		for range times {
			ok(s.open(path).Close())
		}
	})
	c = s.open(path)
	takeDump("open", c)
	ok(c.Close())
	size("container", path)
}

func workloadCheck() {
	path := filepath.Join(dir, "check.amqhora")
	s := newSources(1, t0)
	c := s.create(path)
	n := scaled(1000, 1)
	fillFiles(c, n, false)
	var problems []amqhora.Problem
	timed("check", 1, int64(n)*4096, func() { problems = must(c.Maintenance().Check(ctx, true)) })
	check("problems=%d", len(problems))
	takeDump("check", c)
	ok(c.Close())
}

var workloads = map[string]func(){
	"tree":         workloadTree,
	"small-writes": workloadSmallWrites,
	"history":      workloadHistory,
	"large":        workloadLarge,
	"reads":        workloadReads,
	"encryption":   workloadEncryption,
	"unlock":       workloadUnlock,
	"seal":         workloadSeal,
	"signatures":   workloadSignatures,
	"exchange":     workloadExchange,
	"merge":        workloadMerge,
	"open":         workloadOpen,
	"check":        workloadCheck,
}

func main() {
	flag.Float64Var(&scale, "scale", 1, "scale factor of the workload's sizes")
	flag.StringVar(&dump, "dump", "", "write the containers' dumps to this file")
	flag.Usage = func() {
		fmt.Fprintln(os.Stderr, "usage: bench [-scale f] [-dump file] <workload> <empty folder>")
	}
	flag.Parse()
	if flag.NArg() != 2 {
		flag.Usage()
		os.Exit(2)
	}
	run, found := workloads[flag.Arg(0)]
	if !found {
		fmt.Fprintf(os.Stderr, "bench: unknown workload %q\n", flag.Arg(0))
		os.Exit(2)
	}
	dir = flag.Arg(1)
	res = result{Lang: "go", Workload: flag.Arg(0), Scale: scale, Phases: []phase{}, Sizes: map[string]int64{},
		Check: []string{}}
	run()
	if dump != "" {
		ok(os.WriteFile(dump, must(json.Marshal(dumps)), 0o644))
	}
	out := must(json.Marshal(res))
	fmt.Println(string(out))
}
