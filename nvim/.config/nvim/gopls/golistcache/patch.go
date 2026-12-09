package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"slices"
	"sort"
	"strings"
)

// Patching: when only some packages changed since the cached listing, list
// just those (with their deps and test variants) and splice the result into
// the cached output, rather than listing the whole workspace again.

const maxPatchDirs = 3000

type listEntry struct {
	raw        []byte
	ImportPath string
	Dir        string
	ForTest    string
	DepOnly    bool
	Imports    []string
	// The fields below are only read from the listing's packages.
	TestImports  []string
	XTestImports []string
	EmbedFiles   []string
	Error        *struct{ Err string }
}

func (e *listEntry) isVariant() bool {
	return e.ForTest != "" || strings.HasSuffix(e.ImportPath, ".test")
}

// base is the package a test variant belongs to: "p [q.test]" -> "p".
func base(importPath string) string {
	b, _, _ := strings.Cut(importPath, " ")
	return b
}

// variantOf is the package whose test a variant is built for: "p [q.test]" -> "q".
func variantOf(e *listEntry) string {
	if e.ForTest != "" {
		return e.ForTest
	}
	return strings.TrimSuffix(e.ImportPath, ".test")
}

func decodeList(r io.Reader) ([]*listEntry, error) {
	dec := json.NewDecoder(r)
	var out []*listEntry
	for dec.More() {
		var raw json.RawMessage
		if err := dec.Decode(&raw); err != nil {
			return nil, err
		}
		e := &listEntry{raw: raw}
		if err := json.Unmarshal(raw, e); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, nil
}

// splitPatterns accepts the args of a listing of the whole workspace, from its
// root: flags, "--", then "./..." or "<top>/..." and optionally "builtin".
func splitPatterns(args []string, top string) ([]string, bool) {
	for i, a := range args {
		if a != "--" {
			continue
		}
		wild := false
		for _, p := range args[i+1:] {
			switch p {
			case "./...", top + "/...":
				wild = true
			case "builtin":
			default:
				return nil, false
			}
		}
		return args[:i+1], wild
	}
	return nil, false
}

// matchedByWildcard reports whether "./..." can match the directory at rel.
func matchedByWildcard(rel string) bool {
	for _, c := range strings.Split(rel, "/") {
		if c == "vendor" || c == "testdata" || strings.HasPrefix(c, ".") || strings.HasPrefix(c, "_") {
			return rel == "." && c == "."
		}
	}
	return true
}

func hasGoFiles(dir string) bool {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return false
	}
	for _, e := range entries {
		if !e.IsDir() && strings.HasSuffix(e.Name(), ".go") {
			return true
		}
	}
	return false
}

func isNoGoError(e *listEntry) bool {
	return e.Error != nil && (strings.Contains(e.Error.Err, "no Go files") ||
		strings.Contains(e.Error.Err, "build constraints exclude all Go files"))
}

// errorsOf is a package's own error and those of its deps, which go list
// copies into every package that imports it. Import stacks are left out: they
// name whichever importer go list reached the package from first, which
// changes with what is listed rather than with the error.
func errorsOf(e *listEntry) string {
	type pkgError struct{ Err, Pos string }
	var f struct {
		Error      *pkgError
		DepsErrors []pkgError
	}
	json.Unmarshal(e.raw, &f)
	var errs []string
	for _, d := range f.DepsErrors {
		errs = append(errs, d.Pos+": "+d.Err)
	}
	sort.Strings(errs) // their order varies from run to run
	if f.Error != nil {
		errs = append(errs, "own "+f.Error.Pos+": "+f.Error.Err)
	}
	return strings.Join(errs, "\n")
}

// vendoredPackage splits a path under a vendor directory into the directory
// holding the vendored package and its import path.
func vendoredPackage(p string) (dir, importPath string, ok bool) {
	parts := strings.Split(path.Dir(p), "/")
	for i := len(parts) - 1; i >= 0; i-- {
		if parts[i] == "vendor" && i < len(parts)-1 {
			return path.Dir(p), strings.Join(parts[i+1:], "/"), true
		}
	}
	return "", "", false
}

func isVendored(p string) bool {
	_, _, ok := vendoredPackage(p)
	return ok
}

// patch writes to dir what `go list args` would print, given the cached
// listing and the paths that changed since it was made. It fails when the
// change could affect packages it doesn't list again.
func patch(realGo string, args []string, top string, cachedList io.Reader, changed []string, dir string) (string, error) {
	gopathMode := os.Getenv("GO111MODULE") == "off"
	// go list reports paths under the working directory as the shell named
	// it, which may be a symlink to the git toplevel.
	if pwd := os.Getenv("PWD"); pwd != "" {
		if real, err := filepath.EvalSymlinks(pwd); err == nil && real == top {
			top = pwd
		}
	}
	flags, ok := splitPatterns(args, top)
	if !ok {
		return "", fmt.Errorf("not a whole-workspace listing")
	}
	if !hasFields(flags) {
		return "", fmt.Errorf("listing lacks fields needed to patch")
	}

	cached, err := decodeList(cachedList)
	if err != nil {
		return "", err
	}

	byPath := make(map[string]*listEntry, len(cached))
	byDir := make(map[string]*listEntry)
	importers := make(map[string][]*listEntry)
	users := make(map[string][]*listEntry) // importers, including tests
	variants := make(map[string][]string)  // package -> packages whose tests have a variant of it
	for _, e := range cached {
		byPath[e.ImportPath] = e
		if e.isVariant() {
			if e.ForTest != "" && base(e.ImportPath) != e.ForTest {
				variants[base(e.ImportPath)] = append(variants[base(e.ImportPath)], e.ForTest)
			}
			continue
		}
		if e.Dir != "" {
			byDir[e.Dir] = e
		}
		for _, imp := range e.Imports {
			importers[imp] = append(importers[imp], e)
		}
		for _, imps := range [][]string{e.Imports, e.TestImports, e.XTestImports} {
			for _, imp := range imps {
				users[imp] = append(users[imp], e)
			}
		}
	}

	// Directories whose packages need listing again.
	dirs := map[string]bool{}
	replace := map[string]bool{} // import paths whose cached entries are stale
	for _, p := range changed {
		rel := path.Dir(p)
		switch name := path.Base(p); {
		case wholeFileNames[name]:
			if !gopathMode {
				return "", fmt.Errorf("%s changed", p)
			}
			// go.mod and friends mean nothing in GOPATH mode.
		case kind(p) != "name" && isVendored(p):
			// Vendored packages are only listed as deps; list a workspace
			// package that imports them instead.
			vdir, importPath, _ := vendoredPackage(p)
			e := byDir[filepath.Join(top, vdir)]
			if e == nil {
				if byPath[importPath] != nil {
					return "", fmt.Errorf("%s may now resolve an import", p)
				}
				continue // nothing imports it
			}
			r := workspaceImporter(e.ImportPath, importers, top)
			if r == "" {
				return "", fmt.Errorf("%s is only imported by tests", vdir)
			}
			replace[e.ImportPath] = true
			dirs[r] = true
		case kind(p) == "name":
			// Other files only matter if a package embeds them.
			for a := rel; ; a = path.Dir(a) {
				if e := byDir[filepath.Join(top, a)]; e != nil && (len(e.EmbedFiles) > 0 || e.Error != nil) {
					dirs[a] = true
				}
				if a == "." || a == "/" {
					break
				}
			}
		default:
			dirs[rel] = true
		}
	}

	// A changed package's variants in other packages' tests are stale too.
	for rel := range dirs {
		if e := byDir[filepath.Join(top, rel)]; e != nil {
			for _, t := range variants[e.ImportPath] {
				if te := byPath[t]; te != nil && te.Dir != "" {
					if r, err := filepath.Rel(top, te.Dir); err == nil {
						dirs[filepath.ToSlash(r)] = true
					}
				}
			}
		}
	}
	if len(dirs) > maxPatchDirs {
		return "", fmt.Errorf("%d directories changed", len(dirs))
	}

	// fromFresh: packages whose entries come from the new listing.
	// testsFresh: packages whose tests' variants come from the new listing.
	fromFresh, testsFresh, removed := replace, map[string]bool{}, map[string]bool{}
	var patterns []string
	for rel := range dirs {
		abs := filepath.Join(top, rel)
		listed := matchedByWildcard(rel) && hasGoFiles(abs)
		if old := byDir[abs]; old != nil {
			fromFresh[old.ImportPath] = true
			testsFresh[old.ImportPath] = true
			if !listed {
				removed[old.ImportPath] = true
			}
		}
		if listed {
			if rel == "." {
				patterns = append(patterns, ".")
			} else {
				patterns = append(patterns, "./"+rel)
			}
		}
	}

	fresh, stderr, err := listPatterns(realGo, flags, patterns)
	if err != nil {
		return "", err
	}
	listed := map[string]bool{}
	markListed := func(entries []*listEntry) {
		for _, e := range entries {
			if e.isVariant() || e.DepOnly {
				continue
			}
			if isNoGoError(e) {
				// "./..." skips directories without buildable Go files.
				removed[e.ImportPath] = true
			}
			listed[e.ImportPath] = true
			fromFresh[e.ImportPath] = true
			testsFresh[e.ImportPath] = true
		}
	}
	markListed(fresh)

	// A changed import can give another package's test a new variant, which
	// only listing that package's test produces.
	var more []string
	for _, x := range newTestVariants(cached, fresh, listed, byPath) {
		if old := byPath[x]; old != nil && old.Dir != "" && !listed[x] {
			if rel, err := filepath.Rel(top, old.Dir); err == nil {
				more = append(more, "./"+filepath.ToSlash(rel))
			}
		}
	}
	if len(more) > 0 {
		extra, extraStderr, err := listPatterns(realGo, flags, more)
		if err != nil {
			return "", err
		}
		markListed(extra)
		fresh = append(fresh, extra...)
		stderr = append(stderr, extraStderr...)
		patterns = append(patterns, more...)
	}

	// Errors spread to every importer, and a removed package that is still
	// imported becomes one, so either means listing everything.
	freshImports := map[string][]string{}
	for _, e := range fresh {
		if e.isVariant() || removed[e.ImportPath] {
			continue
		}
		if old := byPath[e.ImportPath]; old != nil && errorsOf(old) != errorsOf(e) {
			return "", fmt.Errorf("errors of %s changed", e.ImportPath)
		}
		if !e.DepOnly {
			freshImports[e.ImportPath] = append(append(append([]string{}, e.Imports...), e.TestImports...), e.XTestImports...)
		}
	}
	for r := range removed {
		for _, u := range users[r] {
			imps, relisted := freshImports[u.ImportPath]
			if !removed[u.ImportPath] && (!relisted || slices.Contains(imps, r)) {
				return "", fmt.Errorf("removed %s is imported by %s", r, u.ImportPath)
			}
		}
	}

	gone := func(e *listEntry) bool {
		return removed[base(e.ImportPath)] || e.isVariant() && removed[variantOf(e)]
	}
	var merged []*listEntry
	for _, e := range cached {
		if gone(e) || (e.isVariant() && testsFresh[variantOf(e)]) || (!e.isVariant() && fromFresh[e.ImportPath]) {
			continue
		}
		merged = append(merged, e)
	}
	written := map[string]bool{}
	for _, e := range fresh {
		if gone(e) || written[e.ImportPath] || (e.DepOnly && listed[e.ImportPath]) {
			continue
		}
		var take bool
		if e.isVariant() {
			take = testsFresh[variantOf(e)]
		} else {
			take = fromFresh[e.ImportPath] || byPath[e.ImportPath] == nil
		}
		if take {
			written[e.ImportPath] = true
			merged = append(merged, e)
		}
	}

	var buf bytes.Buffer
	for _, e := range reachable(merged) {
		buf.Write(e.raw)
		buf.WriteByte('\n')
	}

	if err := os.WriteFile(filepath.Join(dir, "stdout"), buf.Bytes(), 0o644); err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(dir, "stderr"), stderr, 0o644); err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(dir, "rc"), []byte("0"), 0o644); err != nil {
		return "", err
	}
	return fmt.Sprintf("dirs=%d listed=%d removed=%d", len(dirs), len(patterns), len(removed)), nil
}

func listPatterns(realGo string, flags, patterns []string) ([]*listEntry, []byte, error) {
	if len(patterns) == 0 {
		return nil, nil, nil
	}
	cmd := exec.Command(realGo, append(append([]string{}, flags...), patterns...)...)
	var out, errb bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errb
	if err := cmd.Run(); err != nil {
		return nil, nil, fmt.Errorf("go list: %v: %s", err, firstLine(errb.String()))
	}
	entries, err := decodeList(&out)
	return entries, errb.Bytes(), err
}

// newTestVariants finds workspace packages X whose test gains a variant of a
// listed package Q: Q now depends on X, and X's tests import something that
// leads to Q.
func newTestVariants(cached, fresh []*listEntry, listed map[string]bool, oldByPath map[string]*listEntry) []string {
	imports := map[string][]string{}
	tests := map[string][]string{}
	workspace := map[string]bool{}
	have := map[string]bool{}
	note := func(entries []*listEntry) {
		for _, e := range entries {
			if e.isVariant() {
				if e.ForTest != "" {
					have[base(e.ImportPath)+" "+e.ForTest] = true
				}
				continue
			}
			imports[e.ImportPath] = e.Imports
			tests[e.ImportPath] = append(append([]string{}, e.TestImports...), e.XTestImports...)
			if !e.DepOnly {
				workspace[e.ImportPath] = true
			}
		}
	}
	note(cached)
	note(fresh)
	importers := map[string][]string{}
	for p, imps := range imports {
		for _, imp := range imps {
			importers[imp] = append(importers[imp], p)
		}
	}

	var out []string
	found := map[string]bool{}
	for q := range listed {
		if old := oldByPath[q]; old != nil && sameStrings(old.Imports, imports[q]) {
			continue // no new dependency paths start here
		}
		deps := closure(imports, q)
		var dependents map[string]bool
		for x := range deps {
			if x == q || listed[x] || found[x] || !workspace[x] || len(tests[x]) == 0 || have[q+" "+x] {
				continue
			}
			if dependents == nil {
				dependents = closure(importers, q)
			}
			for _, t := range tests[x] {
				if dependents[t] {
					found[x] = true
					out = append(out, x)
					break
				}
			}
		}
	}
	return out
}

func closure(edges map[string][]string, from string) map[string]bool {
	seen := map[string]bool{from: true}
	queue := []string{from}
	for len(queue) > 0 {
		p := queue[0]
		queue = queue[1:]
		for _, n := range edges[p] {
			if !seen[n] {
				seen[n] = true
				queue = append(queue, n)
			}
		}
	}
	return seen
}

func sameStrings(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// reachable drops dependency-only packages that nothing listed imports any
// more, as a full listing would.
func reachable(entries []*listEntry) []*listEntry {
	byPath := make(map[string]*listEntry, len(entries))
	var queue []string
	for _, e := range entries {
		byPath[e.ImportPath] = e
		if !e.DepOnly {
			queue = append(queue, e.ImportPath)
		}
	}
	seen := make(map[string]bool, len(entries))
	for _, p := range queue {
		seen[p] = true
	}
	for len(queue) > 0 {
		e := byPath[queue[0]]
		queue = queue[1:]
		if e == nil {
			continue
		}
		for _, imp := range e.Imports {
			if !seen[imp] {
				seen[imp] = true
				queue = append(queue, imp)
			}
		}
	}
	out := entries[:0]
	for _, e := range entries {
		if seen[e.ImportPath] {
			out = append(out, e)
		}
	}
	return out
}

// workspaceImporter finds a workspace package that depends on importPath, so
// listing it lists importPath as a dep.
func workspaceImporter(importPath string, importers map[string][]*listEntry, top string) string {
	seen := map[string]bool{importPath: true}
	queue := []string{importPath}
	for len(queue) > 0 {
		p := queue[0]
		queue = queue[1:]
		for _, e := range importers[p] {
			if seen[e.ImportPath] {
				continue
			}
			seen[e.ImportPath] = true
			if rel, err := filepath.Rel(top, e.Dir); err == nil && matchedByWildcard(filepath.ToSlash(rel)) {
				return filepath.ToSlash(rel)
			}
			queue = append(queue, e.ImportPath)
		}
	}
	return ""
}

// hasFields reports whether the listing includes every field patching reads.
func hasFields(flags []string) bool {
	for _, f := range flags {
		if f == "-json" || f == "-json=true" {
			return true
		}
		if list, ok := strings.CutPrefix(f, "-json="); ok {
			have := map[string]bool{}
			for _, name := range strings.Split(list, ",") {
				have[name] = true
			}
			for _, need := range []string{"ImportPath", "Dir", "ForTest", "DepOnly", "Imports", "TestImports", "XTestImports", "EmbedFiles", "Error"} {
				if !have[need] {
					return false
				}
			}
			return true
		}
	}
	return false
}

func firstLine(s string) string {
	l, _, _ := strings.Cut(strings.TrimSpace(s), "\n")
	return l
}
