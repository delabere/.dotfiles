package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"testing"
)

// These tests run the real `go` wrapper (which builds this helper from
// source) in scratch git repos. After each change to a repo they check two
// things: the wrapper prints the same packages as a real `go list`, and it
// replayed (hit), patched or listed everything (miss) as expected.

// gopls's whole-workspace query, as gopls v0.24 runs it.
var goplsFlags = []string{"list", "-e",
	"-json=Name,ImportPath,Error,Dir,GoFiles,IgnoredGoFiles,IgnoredOtherFiles,CFiles,CgoFiles,CXXFiles,MFiles,HFiles,FFiles,SFiles,SwigFiles,SwigCXXFiles,SysoFiles,TestGoFiles,XTestGoFiles,CompiledGoFiles,Export,DepOnly,Imports,ImportMap,TestImports,XTestImports,ForTest,DepsErrors,Module,EmbedFiles",
	"-compiled=true", "-test=true", "-export=false", "-deps=true", "-find=false", "-buildvcs=false", "-pgo=off", "--"}

type repo struct {
	t      *testing.T
	dir    string
	env    []string
	log    string
	realGo string
	wrapGo string
}

func newRepo(t *testing.T, gopathMode bool, files map[string]string) *repo {
	t.Helper()
	realGo, err := exec.LookPath("go")
	if err != nil {
		t.Skip("no go on PATH")
	}
	tmp, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	wrapDir, err := filepath.Abs("../bin")
	if err != nil {
		t.Fatal(err)
	}
	r := &repo{t: t, realGo: realGo, wrapGo: filepath.Join(wrapDir, "go"), log: filepath.Join(tmp, "log")}
	var env []string
	for _, kv := range os.Environ() {
		name, _, _ := strings.Cut(kv, "=")
		if strings.HasPrefix(name, "GO") || name == "PATH" || name == "PWD" {
			continue
		}
		env = append(env, kv)
	}
	env = append(env,
		"PATH="+wrapDir+string(os.PathListSeparator)+filepath.Dir(realGo)+string(os.PathListSeparator)+os.Getenv("PATH"),
		"GOLIST_CACHE_DIR="+filepath.Join(tmp, "cache"),
		"GOLIST_CACHE_LOG="+r.log,
		"GOFLAGS=", "GOWORK=off", "GOTOOLCHAIN=local",
		"GOCACHE="+testGOCACHE,
	)
	if gopathMode {
		r.dir = filepath.Join(tmp, "gopath", "src", "example.com", "t")
		env = append(env, "GO111MODULE=off", "GOPATH="+filepath.Join(tmp, "gopath"))
	} else {
		r.dir = filepath.Join(tmp, "repo")
		env = append(env, "GO111MODULE=on", "GOPATH="+filepath.Join(tmp, "gopath"))
		if _, ok := files["go.mod"]; !ok {
			files["go.mod"] = "module example.com/t\n\ngo 1.22\n"
		}
	}
	r.env = env
	for name, content := range files {
		r.write(name, content)
	}
	r.git("init", "-q", "-b", "main", ".")
	r.commit("init")
	return r
}

// testGOCACHE is shared by every test, so the helper and cgo outputs are built
// once, and kept apart from the user's own GOCACHE.
var testGOCACHE string

func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "golistcache-gocache")
	if err != nil {
		panic(err)
	}
	testGOCACHE = dir
	code := m.Run()
	exec.Command("chmod", "-R", "u+w", dir).Run() // go makes its cache read-only
	os.RemoveAll(dir)
	os.Exit(code)
}

func (r *repo) write(name, content string) {
	r.t.Helper()
	p := filepath.Join(r.dir, name)
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		r.t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
		r.t.Fatal(err)
	}
}

func (r *repo) remove(name string) {
	r.t.Helper()
	if err := os.RemoveAll(filepath.Join(r.dir, name)); err != nil {
		r.t.Fatal(err)
	}
}

func (r *repo) git(args ...string) {
	r.t.Helper()
	cmd := exec.Command("git", append([]string{"-c", "user.email=t@t", "-c", "user.name=t"}, args...)...)
	cmd.Dir = r.dir
	if out, err := cmd.CombinedOutput(); err != nil {
		r.t.Fatalf("git %v: %v\n%s", args, err, out)
	}
}

func (r *repo) commit(msg string) {
	r.git("add", "-A")
	r.git("commit", "-q", "--allow-empty", "-m", msg)
}

// list runs the workspace query through goBin from dir and returns stdout.
func (r *repo) list(goBin, dir string) ([]byte, int) {
	r.t.Helper()
	args := append(append([]string{}, goplsFlags...), r.dir+"/...", "builtin")
	cmd := exec.Command(goBin, args...)
	cmd.Dir = dir
	cmd.Env = append(append([]string{}, r.env...), "PWD="+dir)
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	rc := 0
	if exit, ok := err.(*exec.ExitError); ok {
		rc = exit.ExitCode()
	} else if err != nil {
		r.t.Fatalf("%s list: %v\n%s", goBin, err, stderr.String())
	}
	return stdout.Bytes(), rc
}

// expect lists the workspace through the wrapper and checks the outcome
// ("hit", "patch", "miss", or "pass" for no helper involvement) and that
// the packages printed match a real `go list`.
func (r *repo) expect(step, want string) {
	r.expectFrom(step, want, r.dir)
}

func (r *repo) expectFrom(step, want, dir string) {
	r.t.Helper()
	before, _ := os.ReadFile(r.log)
	got, gotRC := r.list(r.wrapGo, dir)
	after, _ := os.ReadFile(r.log)
	real, realRC := r.list(r.realGo, dir)

	outcome := "pass"
	for _, line := range strings.Split(string(after[len(before):]), "\n") {
		for _, o := range []string{"hit", "patch", "miss"} {
			if strings.Contains(line, " "+o+" key=") {
				outcome = o
			}
		}
	}
	if outcome != want {
		r.t.Errorf("%s: got %s, want %s; log:\n%s", step, outcome, want, after[len(before):])
	}
	if gotRC != realRC {
		r.t.Errorf("%s: exit code %d, real go list %d", step, gotRC, realRC)
	}
	if diff := comparePackages(got, real); diff != "" {
		r.t.Errorf("%s: output differs from go list:\n%s", step, diff)
	}
}

// comparePackages compares two listings as sets of packages. It skips test
// mains ("p.test"): their generated file names change with test function
// names, which no header records, and gopls ignores test mains.
func comparePackages(got, want []byte) string {
	index := func(data []byte) map[string]string {
		entries, err := decodeList(bytes.NewReader(data))
		if err != nil {
			return map[string]string{"decode error": err.Error()}
		}
		m := map[string]string{}
		for _, e := range entries {
			var p struct{ Name string }
			json.Unmarshal(e.raw, &p)
			if strings.HasSuffix(e.ImportPath, ".test") && p.Name == "main" {
				continue
			}
			m[e.ImportPath] = withoutImportStacks(e.raw)
		}
		return m
	}
	g, w := index(got), index(want)
	var diffs []string
	for k, v := range w {
		switch gv, ok := g[k]; {
		case !ok:
			diffs = append(diffs, "missing "+k)
		case gv != v:
			diffs = append(diffs, fmt.Sprintf("differs %s\n  got:  %.300s\n  want: %.300s", k, gv, v))
		}
	}
	for k := range g {
		if _, ok := w[k]; !ok {
			diffs = append(diffs, "extra "+k)
		}
	}
	sort.Strings(diffs)
	return strings.Join(diffs, "\n")
}

// withoutImportStacks drops errors' import stacks, which name whichever
// importer go list reached a package from first, so patching can't keep them
// exact.
func withoutImportStacks(raw []byte) string {
	var p map[string]any
	if err := json.Unmarshal(raw, &p); err != nil {
		return string(raw)
	}
	if e, ok := p["Error"].(map[string]any); ok {
		delete(e, "ImportStack")
	}
	if deps, ok := p["DepsErrors"].([]any); ok {
		for _, d := range deps {
			if e, ok := d.(map[string]any); ok {
				delete(e, "ImportStack")
			}
		}
	}
	out, _ := json.Marshal(p)
	return string(out)
}

func TestModuleScenarios(t *testing.T) {
	r := newRepo(t, false, map[string]string{
		"a/a.go":      "package a\n\nimport \"strings\"\n\nfunc Up(s string) string { return strings.ToUpper(s) }\n",
		"a/a_test.go": "package a\n\nimport \"testing\"\n\nfunc TestUp(t *testing.T) { _ = Up(\"x\") }\n",
		"b/b.go":      "package b\n\nimport \"example.com/t/a\"\n\nfunc B() string { return a.Up(\"b\") }\n",
		"cg/cg.go":    "package cg\n\n// int two(void) { return 2; }\nimport \"C\"\n\nfunc Two() int { return int(C.two()) }\n",
	})
	r.expect("first run", "miss")
	r.expect("unchanged", "hit")

	// The key ignores GOGCCFLAGS: go env reports it with a random temp dir,
	// and the gopls daemon passes each session's `go env` as environment.
	r.env = append(r.env, "GOGCCFLAGS=-ffile-prefix-map=/tmp/go-build123=/tmp/go-build")
	r.expect("random GOGCCFLAGS", "hit")

	// Function bodies don't affect go list.
	r.write("a/a.go", "package a\n\nimport \"strings\"\n\nfunc Up(s string) string { return strings.ToUpper(s + \"\") }\n")
	r.expect("body edit, uncommitted", "hit")
	r.commit("body")
	r.expect("body edit, committed", "hit")
	r.git("checkout", "-q", "-b", "other")
	r.write("b/b.go", "package b\n\nimport \"example.com/t/a\"\n\nfunc B() string { return a.Up(\"bb\") }\n")
	r.commit("other body")
	r.expect("branch with a body-only change", "hit")

	r.write("b/b.go", "package b\n\nimport (\n\t\"example.com/t/a\"\n\t_ \"fmt\"\n)\n\nfunc B() string { return a.Up(\"b\") }\n")
	r.expect("import added", "patch")
	r.expect("unchanged after a patch", "hit")
	r.git("checkout", "-q", "b/b.go")
	r.expect("import reverted", "patch")

	r.write("a/new.go", "package a\n\nfunc New() {}\n")
	r.expect("untracked Go file", "patch")
	r.write("c/c.go", "package c\n")
	r.expect("untracked package", "patch")
	r.remove("c")
	r.remove("a/new.go")
	r.expect("untracked files removed", "patch")

	r.write("a/README.md", "notes\n")
	r.expect("non-Go file in a package without embeds", "patch")
	r.remove("a/README.md")
	r.expect("non-Go file removed", "patch")

	r.git("rm", "-q", "a/a_test.go")
	r.expect("test file deleted", "patch")
	r.git("checkout", "-q", "HEAD", "--", "a/a_test.go")
	r.expect("test file restored", "patch")

	// In module mode go.mod can change any package, so it means a full listing.
	r.write("go.mod", "module example.com/t\n\ngo 1.22\n\n// tweak\n")
	r.expect("go.mod edited", "miss")
	r.git("checkout", "-q", "go.mod")
	r.expect("go.mod restored", "miss")

	// cgo code generation depends on the whole file.
	r.write("cg/cg.go", "package cg\n\n// int two(void) { return 2; }\nimport \"C\"\n\nfunc Two() int { return int(C.two()) + 0 }\n")
	r.expect("cgo body edit", "patch")
	r.git("checkout", "-q", "cg/cg.go")
	r.expect("cgo edit reverted", "patch")

	r.write("a/a.go", "package a // pkg\n\nimport \"strings\"\n\nfunc Up(s string) string { return strings.ToUpper(s + \"\") }\n")
	r.expect("package clause changed", "patch")
	r.git("checkout", "-q", "a/a.go")
	r.expect("package clause restored", "patch")

	r.expectFrom("run from a subdirectory", "pass", filepath.Join(r.dir, "a"))
}

func TestTestVariants(t *testing.T) {
	// a's external test imports v and w; v imports a, so "v [a.test]" exists.
	r := newRepo(t, false, map[string]string{
		"a/a.go":      "package a\n\nfunc Up(s string) string { return s }\n",
		"a/x_test.go": "package a_test\n\nimport (\n\t\"testing\"\n\n\t_ \"example.com/t/v\"\n\t_ \"example.com/t/w\"\n)\n\nfunc TestX(t *testing.T) {}\n",
		"v/v.go":      "package v\n\nimport \"example.com/t/a\"\n\nfunc V() string { return a.Up(\"v\") }\n",
		"w/w.go":      "package w\n\nfunc W() {}\n",
	})
	r.expect("first run", "miss")
	r.write("v/v.go", "package v\n\nimport (\n\t\"strings\"\n\n\t\"example.com/t/a\"\n)\n\nfunc V() string { return strings.ToLower(a.Up(\"v\")) }\n")
	r.expect("import change in a package with a test variant", "patch")
	// w now imports a, so a's test gains "w [a.test]", which only listing a produces.
	r.write("w/w.go", "package w\n\nimport \"example.com/t/a\"\n\nfunc W() { _ = a.Up(\"w\") }\n")
	r.expect("a test variant appears", "patch")
	r.remove("w")
	r.write("a/x_test.go", "package a_test\n\nimport (\n\t\"testing\"\n\n\t_ \"example.com/t/v\"\n)\n\nfunc TestX(t *testing.T) {}\n")
	r.expect("package and its test import deleted", "patch")
}

func TestEmbeds(t *testing.T) {
	r := newRepo(t, false, map[string]string{
		"e/e.go":            "package e\n\nimport \"embed\"\n\n//go:embed static\nvar FS embed.FS\n",
		"e/static/one.txt":  "one\n",
		"e/other/notes.txt": "x\n",
	})
	r.expect("first run", "miss")
	r.write("e/static/two.txt", "two\n")
	r.expect("file added to an embedded directory", "patch")
	r.write("e/static/sub/three.txt", "three\n")
	r.expect("file added to an embedded subdirectory", "patch")
}

func TestHeaderEdgeCases(t *testing.T) {
	r := newRepo(t, false, map[string]string{
		// A cgo preamble line that looks like a Go declaration.
		"cg/cg.go": "package cg\n\n/*\nconst int x = 1;\nint two(void) { return 2; }\n*/\nimport \"C\"\n\nimport \"strings\"\n\nfunc Two() int { _ = strings.ToUpper; return int(C.two()) }\n",
		// A comment line before the package clause that looks like a declaration.
		"d/d.go": "/*\ntype Foo is documented here.\n*/\npackage d\n\nimport \"strings\"\n\nvar _ = strings.ToUpper\n",
		"k/k.go": "package k\n\nfunc K() {}\n",
	})
	r.expect("first run", "miss")
	r.write("cg/cg.go", "package cg\n\n/*\nconst int x = 1;\nint two(void) { return 2; }\n*/\nimport \"C\"\n\nimport (\n\t\"strings\"\n\t_ \"fmt\"\n)\n\nfunc Two() int { _ = strings.ToUpper; return int(C.two()) }\n")
	r.expect("import added after a cgo preamble with a declaration-like line", "patch")
	r.write("d/d.go", "/*\ntype Foo is documented here.\n*/\npackage d\n\nimport (\n\t\"strings\"\n\t_ \"fmt\"\n)\n\nvar _ = strings.ToUpper\n")
	r.expect("import added after a comment with a declaration-like line", "patch")
	r.write("k/k.go", "//go:build ignore\n\npackage k\n\nfunc K() {}\n")
	r.expect("build constraint excludes every file", "patch")
	r.write("d/x.txt", "x\n")
	r.write("d/d.go", "/*\ntype Foo is documented here.\n*/\npackage d\n\nimport (\n\t\"strings\"\n\t_ \"embed\"\n)\n\nvar _ = strings.ToUpper\n")
	r.expect("embed imported", "patch")
	r.write("d/d.go", "/*\ntype Foo is documented here.\n*/\npackage d\n\nimport (\n\t\"strings\"\n\t_ \"embed\"\n)\n\nvar _ = strings.ToUpper\n\n//go:embed x.txt\nvar s string\n")
	r.expect("go:embed line added below the header", "patch")
}

func TestErrorsSpreadToImporters(t *testing.T) {
	// A package's errors show up in every package that imports it, so a change
	// to them can't be patched by listing the changed package alone.
	r := newRepo(t, false, map[string]string{
		"a/a.go": "package a\n\nfunc A() {}\n",
		"b/b.go": "package b\n\nimport \"example.com/t/a\"\n\nvar _ = a.A\n",
		"c/c.go": "package c\n\nimport \"example.com/t/b\"\n\nvar _ = b.X\n",
		"m/m.go": "package m\n\nimport _ \"example.com/t/later\"\n",
	})
	r.expect("first run", "miss")
	r.write("a/a.go", "package a\n\nimport _ \"example.com/t/nope\"\n\nfunc A() {}\n")
	r.expect("broken import added", "miss")
	r.git("checkout", "-q", "a/a.go")
	r.expect("broken import removed", "miss")
	r.write("later/l.go", "package later\n")
	r.expect("package added that something already imported", "miss")
	r.remove("later")
	r.expect("imported package removed again", "miss")
	r.write("x/x.go", "package x\n\nimport _ \"example.com/t/y\"\n")
	r.write("y/y.go", "package y\n")
	r.expect("new packages", "patch")
	r.write("y/y.go", "package y\n\nimport _ \"example.com/t/x\"\n")
	r.expect("import cycle introduced", "miss")
	r.remove("x")
	r.remove("y")
	r.expect("cycle removed along with everything that imported it", "patch")
	r.remove("a/a.go")
	r.expect("imported package loses all its files", "miss")
}

func TestGOPATHMode(t *testing.T) {
	r := newRepo(t, true, map[string]string{
		"go.mod":                           "module example.com/t\n\ngo 1.22\n",
		"a/a.go":                           "package a\n\nimport \"ex.com/lib\"\n\nfunc A() { lib.L() }\n",
		"a/a_test.go":                      "package a\n\nimport (\n\t\"testing\"\n\n\t\"ex.com/require\"\n)\n\nfunc TestA(t *testing.T) { require.R() }\n",
		"vendor/ex.com/lib/l.go":           "package lib\n\nfunc L() {}\n",
		"vendor/ex.com/assert/a.go":        "package assert\n\nfunc X() {}\n",
		"vendor/ex.com/require/r.go":       "package require\n\nimport \"ex.com/assert\"\n\nfunc R() { assert.X() }\n",
		"n/n.go":                           "package n\n\nimport \"ex.com/nested\"\n\nvar _ = nested.N\n",
		"n/vendor/ex.com/nested/nested.go": "package nested\n\nconst N = 1\n",
	})
	r.expect("first run", "miss")
	// GOPATH mode doesn't read go.mod.
	r.write("go.mod", "module example.com/t\n\ngo 1.23\n")
	r.expect("go.mod edited", "patch")
	r.write("vendor/ex.com/lib/l.go", "package lib\n\nimport _ \"strings\"\n\nfunc L() {}\n")
	r.expect("vendored package gains an import", "patch")
	r.write("n/vendor/ex.com/nested/nested.go", "package nested\n\nimport _ \"strings\"\n\nconst N = 1\n")
	r.expect("package in a nested vendor directory gains an import", "patch")
	// assert is only reachable from a test, which patching can't re-list
	// through a vendored package's importers.
	r.write("vendor/ex.com/assert/a.go", "package assert\n\nimport _ \"strings\"\n\nfunc X() {}\n")
	r.expect("vendored package used only by tests gains an import", "miss")
}

func TestTrimmedGOCACHE(t *testing.T) {
	r := newRepo(t, false, map[string]string{
		"cg/cg.go": "package cg\n\n// int two(void) { return 2; }\nimport \"C\"\n\nfunc Two() int { return int(C.two()) }\n",
	})
	r.expect("first run", "miss")
	matches, _ := filepath.Glob(filepath.Join(filepath.Dir(r.log), "cache", "*", "gocache_files"))
	if len(matches) != 1 {
		t.Fatalf("want one cache entry, found %v", matches)
	}
	data, err := os.ReadFile(matches[0])
	if err != nil {
		t.Fatal(err)
	}
	first, _, _ := strings.Cut(string(data), "\n")
	if err := os.Rename(first, first+".bak"); err != nil {
		t.Fatal(err)
	}
	r.expect("cgo output trimmed from GOCACHE", "miss")
	if _, err := os.Stat(first); err != nil {
		os.Rename(first+".bak", first)
	}
	os.Remove(first + ".bak")
}

func TestLastingErrorsStillPatch(t *testing.T) {
	// nope stays missing throughout; changing d, which reaches it through a,
	// shouldn't need a full listing.
	r := newRepo(t, false, map[string]string{
		"a/a.go": "package a\n\nimport _ \"example.com/t/nope\"\n",
		"d/d.go": "package d\n\nimport _ \"example.com/t/a\"\n",
	})
	r.expect("first run", "miss")
	r.write("d/d.go", "package d\n\nimport (\n\t_ \"example.com/t/a\"\n\t_ \"strings\"\n)\n")
	r.expect("import added next to one that leads to an error", "patch")
}

func TestHEADMovedDuringListing(t *testing.T) {
	// A checkout made and undone while go list runs leaves the snapshot
	// looking current, so nothing may be cached.
	for _, inWorktree := range []bool{false, true} {
		t.Run(map[bool]string{false: "main", true: "worktree"}[inWorktree], func(t *testing.T) {
			r := newRepo(t, false, map[string]string{"a/a.go": "package a\n"})
			w := *r
			if inWorktree {
				w.dir = filepath.Join(filepath.Dir(r.dir), "wt")
				r.git("worktree", "add", "-q", "-b", "wt", w.dir)
			}
			script := filepath.Join(filepath.Dir(r.dir), "go-with-checkout")
			body := fmt.Sprintf("#!/bin/sh\nif [ \"$1\" = list ]; then git checkout -q --detach && git checkout -q -; fi\nexec %s \"$@\"\n", r.realGo)
			if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
				t.Fatal(err)
			}
			w.env = append(append([]string{}, r.env...), "GOLIST_CACHE_REAL_GO="+script)
			w.expect("HEAD moved and back during the listing", "miss")
			w.env = r.env
			w.expect("next run", "miss")
			w.expect("run after that", "hit")
		})
	}
}

func TestScope(t *testing.T) {
	r := newRepo(t, false, map[string]string{
		"svc/a/a.go":      "package a\n\nimport \"example.com/t/lib\"\n\nvar _ = lib.L\n",
		"svc/a/a_test.go": "package a\n\nimport (\n\t\"testing\"\n\n\t\"example.com/t/testlib\"\n)\n\nfunc TestA(t *testing.T) { testlib.T() }\n",
		"lib/lib.go":      "package lib\n\nconst L = 1\n",
		"testlib/t.go":    "package testlib\n\nfunc T() {}\n",
		"other/o.go":      "package other\n\nimport _ \"strings\"\n",
	})
	r.expect("first run", "miss")

	scope := filepath.Join(r.dir, "svc")
	w := *r
	w.env = append(append([]string{}, r.env...), "GOLIST_CACHE_SCOPE="+scope)
	got, _ := w.list(r.wrapGo, r.dir)

	args := append(append([]string{}, goplsFlags...), scope+"/...", "builtin")
	cmd := exec.Command(r.realGo, args...)
	cmd.Dir = r.dir
	cmd.Env = append(append([]string{}, r.env...), "PWD="+r.dir)
	want, err := cmd.Output()
	if err != nil {
		t.Fatal(err)
	}
	// Outside the scope, the full listing's packages aren't dependency-only.
	if diff := comparePackages(withoutDepOnly(got), withoutDepOnly(want)); diff != "" {
		t.Errorf("scoped replay differs from go list %s/...:\n%s", scope, diff)
	}
	if bytes.Contains(got, []byte(`"example.com/t/other"`)) {
		t.Errorf("scoped replay includes a package outside the scope that nothing in it imports")
	}
}

func withoutDepOnly(listing []byte) []byte {
	entries, err := decodeList(bytes.NewReader(listing))
	if err != nil {
		return listing
	}
	var out bytes.Buffer
	for _, e := range entries {
		var p map[string]any
		json.Unmarshal(e.raw, &p)
		delete(p, "DepOnly")
		line, _ := json.Marshal(p)
		out.Write(line)
		out.WriteByte('\n')
	}
	return out.Bytes()
}
