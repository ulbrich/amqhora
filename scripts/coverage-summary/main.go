// Command coverage-summary prints the table of `make coverage`: the line
// coverage of each part of the repository, then every source file below a
// threshold, worst first. scripts/coverage.sh runs the tests and calls it.
//
// Usage:
//
//	coverage-summary [-repo DIR] [-min 90] [-strict] [-failed "NAME..."] PART...
//
// Each PART is name:format:report:root. The format is go (a Go cover profile,
// counted in statements), lcov (cargo-llvm-cov, Dart's format_coverage,
// Node's test runner, Elixir's cover through impl/elixir's test support) or
// jacoco (JaCoCo's XML report). The report path is relative to the
// repository, as is root: only files below root are counted.
// For go, root is the module's folder, whose go.mod names the import path the
// profile uses; for jacoco, it is the source folder that holds the package
// folders.
// The libraries' helpers for the tests of apps (testSupport) are not
// counted. -failed names the parts whose tests failed: their numbers cover the tests
// that ran, and the table says so.
//
// Files that load on one operating system only (onlyOn: the bindings to that
// system's libraries) cannot be covered on another. Measured elsewhere, they
// are printed in a section of their own, "Only measurable on …", with their
// numbers, and count neither in their part's total nor for -strict.
//
// The exit status is 1 with -strict when a file is below -min, 2 when a
// report cannot be read, otherwise 0.
package main

import (
	"bufio"
	"encoding/xml"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"sort"
	"strconv"
	"strings"
)

// file is the coverage of one source file: lines (statements for Go).
type file struct {
	path           string
	total, covered int
}

type part struct {
	name, unit string
	failed     bool
	files      []file
}

func main() {
	repo := flag.String("repo", ".", "the repository's root")
	minimum := flag.Float64("min", 90, "list the files below this percentage")
	strict := flag.Bool("strict", false, "exit with status 1 when a file is below -min")
	failed := flag.String("failed", "", "the parts whose tests failed, separated by spaces")
	flag.Parse()

	root, err := filepath.Abs(*repo)
	if err == nil {
		root, err = filepath.EvalSymlinks(root)
	}
	if err != nil {
		fail(err)
	}

	var parts []part
	for _, spec := range flag.Args() {
		fields := strings.SplitN(spec, ":", 4)
		if len(fields) != 4 {
			fail(fmt.Errorf("%q: want name:format:report:root", spec))
		}
		name, format, report, dir := fields[0], fields[1], filepath.Join(root, fields[2]), fields[3]
		var p part
		switch format {
		case "go":
			p, err = readGo(root, report, dir)
		case "lcov":
			p, err = readLcov(root, report, dir)
		case "jacoco":
			p, err = readJacoco(root, report, dir)
		default:
			err = fmt.Errorf("unknown format %q", format)
		}
		if err != nil {
			fail(fmt.Errorf("%s: %w", name, err))
		}
		p.name = name
		p.failed = slices.Contains(strings.Fields(*failed), name)
		parts = append(parts, p)
	}

	listed := printTable(parts, *minimum, runtime.GOOS)
	if *strict && listed > 0 {
		fmt.Printf("\n%d files below %g%% (COVERAGE_STRICT)\n", listed, *minimum)
		os.Exit(1)
	}
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, "coverage-summary:", err)
	os.Exit(2)
}

func percent(covered, total int) float64 {
	if total == 0 {
		return 100
	}
	return 100 * float64(covered) / float64(total)
}

// printTable writes the table and the files below minimum, and returns how many
// files it listed. Files of onlyOn for another system than goos (as
// runtime.GOOS names it) are left out of both and printed after them.
func printTable(parts []part, minimum float64, goos string) int {
	var elsewhere []part
	for i, p := range parts {
		var here, other []file
		for _, f := range p.files {
			if on, ok := onlyOn[f.path]; ok && on != goos {
				other = append(other, f)
			} else {
				here = append(here, f)
			}
		}
		parts[i].files = here
		if len(other) > 0 {
			elsewhere = append(elsewhere, part{name: p.name, files: other})
		}
	}

	fmt.Printf("\n%-12s %-10s %8s %8s %8s\n", "part", "unit", "total", "covered", "%")
	for _, p := range parts {
		total, covered := 0, 0
		for _, f := range p.files {
			total += f.total
			covered += f.covered
		}
		note := ""
		if p.failed {
			note = "  tests failed: covers the tests that ran"
		}
		fmt.Printf("%-12s %-10s %8d %8d %7.1f%%%s\n", p.name, p.unit, total, covered, percent(covered, total), note)
	}

	listed := 0
	for _, p := range parts {
		var low []file
		for _, f := range p.files {
			if percent(f.covered, f.total) < minimum {
				low = append(low, f)
			}
		}
		if len(low) == 0 {
			continue
		}
		// worst first: the lowest percentage, then the most uncovered
		sort.Slice(low, func(i, j int) bool {
			pi, pj := percent(low[i].covered, low[i].total), percent(low[j].covered, low[j].total)
			if pi != pj {
				return pi < pj
			}
			if mi, mj := low[i].total-low[i].covered, low[j].total-low[j].covered; mi != mj {
				return mi > mj
			}
			return low[i].path < low[j].path
		})
		if listed == 0 {
			fmt.Printf("\nFiles below %g%%, worst first (covered/total, uncovered):\n", minimum)
		}
		fmt.Printf("\n%s\n", p.name)
		for _, f := range low {
			fmt.Printf("  %6.1f%%  %11s  %5d  %s\n", percent(f.covered, f.total),
				fmt.Sprintf("%d/%d", f.covered, f.total), f.total-f.covered, f.path)
		}
		listed += len(low)
	}
	if listed == 0 {
		fmt.Printf("\nNo file below %g%%.\n", minimum)
	}

	if len(elsewhere) > 0 {
		var systems []string
		for _, p := range elsewhere {
			for _, f := range p.files {
				if name := systemName(onlyOn[f.path]); !slices.Contains(systems, name) {
					systems = append(systems, name)
				}
			}
		}
		slices.Sort(systems)
		fmt.Printf("\nOnly measurable on %s, not counted above (covered/total, uncovered):\n", strings.Join(systems, "/"))
		for _, p := range elsewhere {
			fmt.Printf("\n%s\n", p.name)
			for _, f := range p.files {
				fmt.Printf("  %6.1f%%  %11s  %5d  %s (%s)\n", percent(f.covered, f.total),
					fmt.Sprintf("%d/%d", f.covered, f.total), f.total-f.covered, f.path, systemName(onlyOn[f.path]))
			}
		}
	}
	return listed
}

// onlyOn are the source files that load on one operating system only, as
// runtime.GOOS names it: the bindings to that system's own libraries, which
// no test can run elsewhere. Only files whose every line needs that system
// belong here; code for several systems stays counted.
var onlyOn = map[string]string{
	"impl/dart/lib/src/hashing_bcrypt.dart":        "windows",
	"impl/dart/lib/src/hashing_common_crypto.dart": "darwin",
	"impl/dart/lib/src/hashing_libcrypto.dart":     "linux",
}

// systemName is the usual name of the operating system goos.
func systemName(goos string) string {
	switch goos {
	case "darwin":
		return "macOS"
	case "windows":
		return "Windows"
	case "linux":
		return "Linux"
	}
	return goos
}

// below reports the path of name relative to root, and whether it lies in the
// folder dir (relative to root). name may be absolute or relative to base.
func below(root, base, dir, name string) (string, bool) {
	if !filepath.IsAbs(name) {
		name = filepath.Join(base, name)
	}
	rel, err := filepath.Rel(root, name)
	if err != nil || strings.HasPrefix(rel, "..") {
		// a path through a symbolic link, as a tool may report it
		real, err := filepath.EvalSymlinks(name)
		if err != nil {
			return "", false
		}
		if rel, err = filepath.Rel(root, real); err != nil {
			return "", false
		}
	}
	rel = filepath.ToSlash(rel)
	if isTestSupport(rel) {
		return rel, false
	}
	return rel, strings.HasPrefix(rel, strings.TrimSuffix(dir, "/")+"/")
}

// isTestSupport reports whether the file at path (relative to the
// repository) is one of testSupport.
func isTestSupport(path string) bool {
	return slices.ContainsFunc(testSupport, func(p string) bool { return path == p || strings.HasPrefix(path, p+"/") })
}

// testSupport are the libraries' helpers for the tests of apps (fixed
// clocks, ID and random sources), files or folders: the apps' tests use them,
// so they are not counted.
var testSupport = []string{
	"impl/go/amqhoratest",
	"impl/rust/src/testing.rs",
	"impl/dart/lib/testing.dart",
	"impl/dart/lib/src/testing.dart",
	"impl/kotlin/src/main/kotlin/org/amqhora/testing",
	"impl/typescript/src/testing.ts",
	"impl/elixir/lib/amqhora/testing.ex",
}

func sorted(files map[string]*file) []file {
	out := make([]file, 0, len(files))
	for _, f := range files {
		if f.total > 0 {
			out = append(out, *f)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].path < out[j].path })
	return out
}

// readGo reads a Go cover profile. With -coverpkg, every test binary reports
// every block, so a block counts once and is covered if any binary ran it.
func readGo(root, report, dir string) (part, error) {
	module, err := modulePath(filepath.Join(root, dir, "go.mod"))
	if err != nil {
		return part{}, err
	}
	f, err := os.Open(report)
	if err != nil {
		return part{}, err
	}
	defer f.Close()

	type block struct {
		stmts int
		hit   bool
	}
	blocks := map[string]*block{}
	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := scanner.Text()
		if line == "" || strings.HasPrefix(line, "mode:") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) != 3 {
			return part{}, fmt.Errorf("%s: bad line %q", report, line)
		}
		stmts, err1 := strconv.Atoi(fields[1])
		count, err2 := strconv.Atoi(fields[2])
		if err1 != nil || err2 != nil {
			return part{}, fmt.Errorf("%s: bad line %q", report, line)
		}
		b := blocks[fields[0]]
		if b == nil {
			b = &block{stmts: stmts}
			blocks[fields[0]] = b
		}
		b.hit = b.hit || count > 0
	}
	if err := scanner.Err(); err != nil {
		return part{}, err
	}

	files := map[string]*file{}
	for key, b := range blocks {
		name := key[:strings.LastIndex(key, ":")]
		if !strings.HasPrefix(name, module+"/") {
			continue
		}
		path := dir + "/" + strings.TrimPrefix(name, module+"/")
		if isTestSupport(path) {
			continue
		}
		fl := files[path]
		if fl == nil {
			fl = &file{path: path}
			files[path] = fl
		}
		fl.total += b.stmts
		if b.hit {
			fl.covered += b.stmts
		}
	}
	return part{unit: "statements", files: sorted(files)}, nil
}

func modulePath(gomod string) (string, error) {
	data, err := os.ReadFile(gomod)
	if err != nil {
		return "", err
	}
	for _, line := range strings.Split(string(data), "\n") {
		if rest, ok := strings.CutPrefix(strings.TrimSpace(line), "module "); ok {
			return strings.Trim(strings.TrimSpace(rest), `"`), nil
		}
	}
	return "", fmt.Errorf("%s: no module line", gomod)
}

// readLcov reads an LCOV report. A line reported twice (a file in two
// records) is covered if either record ran it.
func readLcov(root, report, dir string) (part, error) {
	f, err := os.Open(report)
	if err != nil {
		return part{}, err
	}
	defer f.Close()

	base := filepath.Dir(report)
	lines := map[string]map[int]bool{}
	var current map[int]bool
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 1<<16), 1<<24)
	for scanner.Scan() {
		line := scanner.Text()
		switch {
		case strings.HasPrefix(line, "SF:"):
			current = nil
			if path, ok := below(root, base, dir, strings.TrimPrefix(line, "SF:")); ok {
				if lines[path] == nil {
					lines[path] = map[int]bool{}
				}
				current = lines[path]
			}
		case strings.HasPrefix(line, "DA:") && current != nil:
			fields := strings.Split(strings.TrimPrefix(line, "DA:"), ",")
			if len(fields) < 2 {
				return part{}, fmt.Errorf("%s: bad line %q", report, line)
			}
			n, err1 := strconv.Atoi(fields[0])
			count, err2 := strconv.ParseInt(fields[1], 10, 64)
			if err1 != nil || err2 != nil {
				return part{}, fmt.Errorf("%s: bad line %q", report, line)
			}
			current[n] = current[n] || count > 0
		case line == "end_of_record":
			current = nil
		}
	}
	if err := scanner.Err(); err != nil {
		return part{}, err
	}

	files := map[string]*file{}
	for path, hits := range lines {
		fl := &file{path: path, total: len(hits)}
		for _, hit := range hits {
			if hit {
				fl.covered++
			}
		}
		files[path] = fl
	}
	return part{unit: "lines", files: sorted(files)}, nil
}

type jacocoCounter struct {
	Type    string `xml:"type,attr"`
	Missed  int    `xml:"missed,attr"`
	Covered int    `xml:"covered,attr"`
}

type jacocoPackage struct {
	Name        string `xml:"name,attr"`
	SourceFiles []struct {
		Name     string          `xml:"name,attr"`
		Counters []jacocoCounter `xml:"counter"`
	} `xml:"sourcefile"`
}

type jacocoGroup struct {
	Groups   []jacocoGroup   `xml:"group"`
	Packages []jacocoPackage `xml:"package"`
}

// readJacoco reads the LINE counters of each source file of a JaCoCo XML
// report. dir is the source folder; files that are not in it (generated
// sources) are left out.
func readJacoco(root, report, dir string) (part, error) {
	data, err := os.ReadFile(report)
	if err != nil {
		return part{}, err
	}
	var top jacocoGroup
	if err := xml.Unmarshal(data, &top); err != nil {
		return part{}, fmt.Errorf("%s: %w", report, err)
	}

	files := map[string]*file{}
	var walk func(g jacocoGroup)
	walk = func(g jacocoGroup) {
		for _, sub := range g.Groups {
			walk(sub)
		}
		for _, pkg := range g.Packages {
			for _, src := range pkg.SourceFiles {
				path := dir + "/" + pkg.Name + "/" + src.Name
				if _, err := os.Stat(filepath.Join(root, path)); err != nil || isTestSupport(path) {
					continue
				}
				for _, c := range src.Counters {
					if c.Type == "LINE" {
						files[path] = &file{path: path, total: c.Missed + c.Covered, covered: c.Covered}
					}
				}
			}
		}
	}
	walk(top)
	return part{unit: "lines", files: sorted(files)}, nil
}
