// Command golistcache replays the output of gopls's whole-workspace `go list`
// while the checkout's package graph is unchanged.
//
// `go list` output depends on each Go file's header (build constraints,
// package clause, imports, //go:embed lines), on which files exist, and on a
// few files read whole (go.mod, go.sum, vendor/modules.txt, cgo and assembly
// sources). Function bodies don't matter, so edits, commits and branch switches
// that leave those alone still get a cached answer.
//
// The replayed output holds the same packages as a real listing, but not
// necessarily in the same order, and with stderr from when it was made. Two
// fields can be out of date: the generated file names of test mains (p.test),
// which change with test function names, and the import stacks in errors.
// Gitignored files are not checked, so adding, changing or removing them
// isn't noticed.
//
// With GOLIST_CACHE_SCOPE set to a directory, only the packages under it,
// their test variants and their deps are replayed, as a listing of dir/...
// would print them, except that packages outside dir keep DepOnly false.
//
// It is run by the `go` wrapper in ../bin, only for `go list -deps ... dir/...`
// invoked from the root of a git checkout.
package main

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"go/scanner"
	"go/token"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	keepEntries = 6
	// Above this many changed paths, comparing costs more than it saves.
	maxChangedPaths = 5000
	// Untracked directories with more files than this make the checkout
	// uncacheable.
	maxUntrackedFiles = 20000
)

type state struct {
	Head string `json:"head"`
	// Snap holds the descriptor of every path that differed from Head when
	// the entry was saved.
	Snap map[string]string `json:"snap"`
	// headLog identifies the state of HEAD's reflog, which changes whenever
	// HEAD moves.
	headLog string
}

// entry is a cached listing, opened so that a concurrent replacement can't
// mix its files with another entry's.
type entry struct {
	st             state
	stdout, stderr *os.File
	rc             int
	gocacheFiles   []string
}

func main() {
	realGo := os.Getenv("GOLIST_CACHE_REAL_GO")
	if realGo == "" {
		fmt.Fprintln(os.Stderr, "golistcache: GOLIST_CACHE_REAL_GO not set")
		os.Exit(2)
	}
	os.Exit(run(realGo, os.Args[1:]))
}

func run(realGo string, args []string) int {
	start := time.Now()
	cwd, err := os.Getwd()
	if err != nil {
		return passthrough(realGo, args)
	}
	top, err := gitOut(cwd, "rev-parse", "--show-toplevel")
	if err != nil {
		return passthrough(realGo, args)
	}
	top = strings.TrimSpace(top)

	key, err := configKey(realGo, args, cwd)
	if err != nil {
		return passthrough(realGo, args)
	}
	keyDur := time.Since(start)
	root := cacheRoot()
	dir := filepath.Join(root, key)

	var base *entry
	var diff []string
	if e, err := openEntry(dir); err == nil {
		defer e.close()
		var gocacheOK bool
		var diffErr error
		var validateDur, gocacheDur time.Duration
		var wg sync.WaitGroup
		wg.Add(2)
		go func() {
			defer wg.Done()
			t := time.Now()
			diff, diffErr = differing(top, e.st)
			validateDur = time.Since(t)
		}()
		go func() {
			defer wg.Done()
			t := time.Now()
			gocacheOK = filesExist(e.gocacheFiles)
			gocacheDur = time.Since(t)
		}()
		wg.Wait()
		if diffErr == nil && len(diff) == 0 && gocacheOK {
			now := time.Now()
			_ = os.Chtimes(dir, now, now)
			check := time.Since(start)
			replay(e.stdout, e.stderr)
			logf("hit key=%s check=%.2fs (key=%.2fs validate=%.2fs gocache=%.2fs) total=%.2fs",
				key[:12], check.Seconds(), keyDur.Seconds(), validateDur.Seconds(), gocacheDur.Seconds(), time.Since(start).Seconds())
			return e.rc
		}
		var why string
		switch {
		case diffErr != nil:
			why = diffErr.Error()
		case !gocacheOK:
			why = "cgo files gone from GOCACHE"
		default:
			why = fmt.Sprintf("%d paths differ, first %s", len(diff), diff[0])
			if os.Getenv("GOLIST_CACHE_NO_PATCH") == "" {
				base = e
			}
		}
		logf("stale key=%s reason=%q check=%.2fs", key[:12], why, time.Since(start).Seconds())
	}

	// Snapshot before running go list, so edits made while it runs make the
	// next validation fail rather than pass.
	snapStart := time.Now()
	st, snapErr := snapshot(top)
	snapDur := time.Since(snapStart)

	tmp, err := os.MkdirTemp(root, "tmp.")
	if err != nil {
		if err := os.MkdirAll(root, 0o755); err == nil {
			tmp, err = os.MkdirTemp(root, "tmp.")
		}
		if err != nil {
			return passthrough(realGo, args)
		}
	}
	defer os.RemoveAll(tmp)
	listStart := time.Now()
	rc := 0
	patched := false
	if base != nil {
		summary, err := patch(realGo, args, top, base.stdout, diff, tmp)
		if err == nil {
			patched = true
			logf("patch key=%s snapshot=%.2fs patch=%.2fs %s", key[:12], snapDur.Seconds(), time.Since(listStart).Seconds(), summary)
		} else {
			logf("patch failed, listing everything: %v", err)
			listStart = time.Now()
		}
	}
	if !patched {
		rc, err = runInto(realGo, args, tmp)
		if err != nil {
			fmt.Fprintln(os.Stderr, "golistcache:", err)
			return 1
		}
		logf("miss key=%s snapshot=%.2fs go_list=%.2fs rc=%d", key[:12], snapDur.Seconds(), time.Since(listStart).Seconds(), rc)
	}
	if err := replayDir(tmp); err != nil {
		fmt.Fprintln(os.Stderr, "golistcache:", err)
		return 1
	}

	switch {
	case rc != 0:
		return rc
	case snapErr != nil:
		logf("not caching: %v", snapErr)
		return rc
	case headMoved(top, st):
		// A checkout made and undone while go list ran leaves no trace in
		// the snapshot.
		logf("not caching: HEAD moved while listing")
		return rc
	}
	if err := store(realGo, tmp, st); err != nil {
		logf("not caching: %v", err)
		return rc
	}
	os.RemoveAll(dir)
	os.Rename(tmp, dir)
	prune(root)
	return rc
}

// ---- config key ----

// keyedGoEnv are the go env settings that can change what go list prints,
// beyond the GO* and CGO_* environment variables. Their values may come from
// the go env file or defaults.
var keyedGoEnv = []string{
	"GOVERSION", "GOENV", "GOROOT", "GOPATH", "GOFLAGS", "GO111MODULE", "GOWORK", "GOMOD",
	"GOOS", "GOARCH", "GOEXPERIMENT", "GOTOOLCHAIN", "GOPROXY", "GOPRIVATE", "GONOSUMDB",
	"CGO_ENABLED", "CC", "CXX", "PKG_CONFIG", "CGO_CFLAGS", "CGO_CPPFLAGS", "CGO_CXXFLAGS", "CGO_LDFLAGS",
}

// configKey identifies a listing by everything besides the checkout that can
// change its output, including the helper's own build.
func configKey(realGo string, args []string, cwd string) (string, error) {
	goEnv, err := exec.Command(realGo, append([]string{"env", "-json"}, keyedGoEnv...)...).Output()
	if err != nil {
		return "", err
	}
	self, err := os.Executable()
	if err != nil {
		return "", err
	}
	var env []string
	for _, kv := range os.Environ() {
		name, _, _ := strings.Cut(kv, "=")
		// GOGCCFLAGS is only reported by go env, never read, and holds a random
		// temp dir; the gopls daemon passes each session `go env` as environment.
		if (strings.HasPrefix(name, "GO") || strings.HasPrefix(name, "CGO_")) &&
			name != "GOPLSCACHE" && name != "GOGCCFLAGS" && !strings.HasPrefix(name, "GOLIST_CACHE") {
			env = append(env, kv)
		}
	}
	sort.Strings(env)
	h := sha256.New()
	fmt.Fprintf(h, "helper %s\ncwd %s\ngo env %s\n", filepath.Base(self), cwd, goEnv)
	for _, a := range args {
		fmt.Fprintf(h, "arg %s\n", a)
	}
	for _, kv := range env {
		fmt.Fprintf(h, "env %s\n", kv)
	}
	return hex.EncodeToString(h.Sum(nil))[:32], nil
}

// ---- snapshot and validation ----

// snapshot records the state of the checkout. Ignored files are left out, as
// listing them takes seconds in a large checkout.
func snapshot(top string) (state, error) {
	out, err := gitOut(top, "rev-parse", "--path-format=absolute", "--git-path", "logs/HEAD", "HEAD")
	if err != nil {
		return state{}, err
	}
	logPath, head, _ := strings.Cut(strings.TrimSpace(out), "\n")
	paths, err := changedPaths(top, head)
	if err != nil {
		return state{}, err
	}
	snap := make(map[string]string, len(paths))
	for _, p := range paths {
		snap[p] = descNow(top, p)
	}
	return state{Head: head, Snap: snap, headLog: fileStamp(logPath)}, nil
}

// headMoved reports whether HEAD has moved since st was taken, even if it
// has since moved back.
func headMoved(top string, st state) bool {
	logPath, err := gitOut(top, "rev-parse", "--path-format=absolute", "--git-path", "logs/HEAD")
	return err != nil || fileStamp(strings.TrimSpace(logPath)) != st.headLog
}

func fileStamp(path string) string {
	info, err := os.Stat(path)
	if err != nil {
		return "absent"
	}
	return fmt.Sprintf("%d %d", info.Size(), info.ModTime().UnixNano())
}

// differing lists the paths whose descriptor differs from the snapshot in st.
// It fails when there are too many changes to be worth comparing.
func differing(top string, st state) ([]string, error) {
	paths, err := changedPaths(top, st.Head)
	if err != nil {
		return nil, err
	}
	set := make(map[string]bool, len(paths)+len(st.Snap))
	for _, p := range paths {
		set[p] = true
	}
	for p := range st.Snap {
		set[p] = true
	}
	if len(set) > maxChangedPaths {
		return nil, fmt.Errorf("%d changed paths", len(set))
	}

	var fromHead []string
	for p := range set {
		if _, ok := st.Snap[p]; !ok {
			fromHead = append(fromHead, p)
		}
	}
	headDescs, err := descsAt(top, st.Head, fromHead)
	if err != nil {
		return nil, err
	}

	var diff []string
	for p := range set {
		then, ok := st.Snap[p]
		if !ok {
			then = headDescs[p]
		}
		if descNow(top, p) != then {
			diff = append(diff, p)
		}
	}
	sort.Strings(diff)
	return diff, nil
}

// changedPaths lists every path whose state may differ from commit base:
// tracked files changed since base (committed, staged or not) and untracked
// files.
func changedPaths(top, base string) ([]string, error) {
	var untracked []string
	var untrackedErr error
	done := make(chan struct{})
	go func() {
		defer close(done)
		untracked, untrackedErr = untrackedPaths(top)
	}()
	diff, err := gitOut(top, "diff", "--name-only", "-z", "--no-renames", base)
	<-done
	if err != nil {
		return nil, err
	}
	if untrackedErr != nil {
		return nil, untrackedErr
	}
	var paths []string
	for _, p := range strings.Split(diff, "\x00") {
		if p != "" {
			paths = append(paths, p)
		}
	}
	return append(paths, untracked...), nil
}

func untrackedPaths(top string) ([]string, error) {
	out, err := gitOut(top, "status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=all")
	if err != nil {
		return nil, err
	}
	var paths []string
	fields := strings.Split(out, "\x00")
	for i := 0; i < len(fields); i++ {
		f := fields[i]
		if len(f) < 4 {
			continue
		}
		code, p := f[:2], f[3:]
		if code[0] == 'R' || code[0] == 'C' {
			i++ // the next field is the rename source
		}
		if code != "??" {
			continue
		}
		if !strings.HasSuffix(p, "/") {
			paths = append(paths, p)
			continue
		}
		count := 0
		err := filepath.WalkDir(filepath.Join(top, p), func(path string, d fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if d.IsDir() {
				if d.Name() == ".git" {
					return filepath.SkipDir
				}
				return nil
			}
			count++
			if count > maxUntrackedFiles {
				return fmt.Errorf("untracked directory %s has over %d files", p, maxUntrackedFiles)
			}
			rel, _ := filepath.Rel(top, path)
			paths = append(paths, filepath.ToSlash(rel))
			return nil
		})
		if err != nil {
			return nil, err
		}
	}
	return paths, nil
}

// ---- descriptors ----

// Files go list reads in full; anything else only matters by name.
var wholeFileNames = map[string]bool{"go.mod": true, "go.sum": true, "go.work": true, "go.work.sum": true, "modules.txt": true}
var wholeFileExts = map[string]bool{
	".s": true, ".S": true, ".sx": true, ".c": true, ".cc": true, ".cpp": true, ".cxx": true,
	".h": true, ".hh": true, ".hpp": true, ".hxx": true, ".m": true, ".f": true, ".F": true,
	".for": true, ".f90": true, ".syso": true, ".swig": true, ".swigcxx": true,
}

func kind(p string) string {
	switch {
	case strings.HasSuffix(p, ".go"):
		return "go"
	case wholeFileNames[filepath.Base(p)] || wholeFileExts[filepath.Ext(p)]:
		return "whole"
	default:
		return "name"
	}
}

func descNow(top, p string) string {
	full := filepath.Join(top, p)
	info, err := os.Lstat(full)
	if err != nil {
		return "absent"
	}
	if info.IsDir() {
		return "dir"
	}
	if info.Mode()&fs.ModeSymlink != 0 {
		target, _ := os.Readlink(full)
		return "symlink:" + target
	}
	k := kind(p)
	if k == "name" {
		return "present"
	}
	data, err := os.ReadFile(full)
	if err != nil {
		return "unreadable"
	}
	return describe(k, data)
}

func describe(k string, data []byte) string {
	if k == "go" {
		return goHeader(data)
	}
	return "whole:" + sum(data)
}

// goHeader hashes the parts of a Go file that go list reads: everything up to
// the end of the imports, plus //go:embed lines. cgo files, and files whose
// header doesn't scan, are hashed whole.
func goHeader(data []byte) string {
	end, cgo, ok := headerEnd(data)
	if cgo || !ok {
		return "gofull:" + sum(data)
	}
	h := sha256.New()
	h.Write(data[:end])
	for _, line := range bytes.Split(data[end:], []byte{'\n'}) {
		if bytes.Contains(line, []byte("//go:embed")) {
			h.Write([]byte{'\n'})
			h.Write(line)
		}
	}
	return "go:" + hex.EncodeToString(h.Sum(nil))
}

// headerEnd finds the offset of the first token after a Go file's package
// clause and imports, and whether it imports "C".
func headerEnd(data []byte) (end int, cgo, ok bool) {
	file := token.NewFileSet().AddFile("", -1, len(data))
	var s scanner.Scanner
	ok = true
	s.Init(file, data, func(token.Position, string) { ok = false }, 0)
	inClause := false // inside the package clause or an import declaration
	depth := 0
	for first := true; ok; first = false {
		pos, tok, lit := s.Scan()
		switch {
		case tok == token.EOF:
			return len(data), cgo, ok
		case first && tok != token.PACKAGE:
			return 0, false, false
		case tok == token.PACKAGE || tok == token.IMPORT:
			inClause = true
		case tok == token.LPAREN && inClause:
			depth++
		case tok == token.RPAREN && inClause:
			depth--
		case tok == token.SEMICOLON && depth == 0:
			inClause = false
		case tok == token.STRING && inClause:
			if path, err := strconv.Unquote(lit); err == nil && path == "C" {
				cgo = true
			}
		case !inClause:
			return file.Offset(pos), cgo, ok
		}
	}
	return 0, false, false
}

// descsAt describes paths as they are in commit rev.
func descsAt(top, rev string, paths []string) (map[string]string, error) {
	out := make(map[string]string, len(paths))
	if len(paths) == 0 {
		return out, nil
	}
	cmd := exec.Command("git", "-C", top, "cat-file", "--batch")
	cmd.Env = gitEnv()
	var in bytes.Buffer
	for _, p := range paths {
		fmt.Fprintf(&in, "%s:%s\n", rev, p)
	}
	cmd.Stdin = &in
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	r := bufio.NewReader(stdout)
	for _, p := range paths {
		hdr, err := r.ReadString('\n')
		if err != nil {
			cmd.Wait()
			return nil, fmt.Errorf("cat-file: %w", err)
		}
		fields := strings.Fields(hdr)
		if len(fields) == 2 && fields[1] == "missing" {
			out[p] = "absent"
			continue
		}
		if len(fields) != 3 {
			cmd.Wait()
			return nil, fmt.Errorf("cat-file: unexpected %q", hdr)
		}
		size, err := strconv.Atoi(fields[2])
		if err != nil {
			cmd.Wait()
			return nil, err
		}
		data := make([]byte, size+1) // content plus trailing newline
		if _, err := io.ReadFull(r, data); err != nil {
			cmd.Wait()
			return nil, err
		}
		data = data[:size]
		switch fields[1] {
		case "blob":
			k := kind(p)
			if k == "name" {
				out[p] = "present"
			} else {
				out[p] = describe(k, data)
			}
		case "tree":
			out[p] = "dir"
		default:
			out[p] = fields[1]
		}
	}
	if err := cmd.Wait(); err != nil {
		return nil, err
	}
	// Symlinks are blobs in git; tell them apart so they match descNow.
	return fixSymlinks(top, rev, out)
}

func fixSymlinks(top, rev string, descs map[string]string) (map[string]string, error) {
	var args []string
	for p, d := range descs {
		if d != "absent" && d != "dir" {
			args = append(args, p)
		}
	}
	if len(args) == 0 {
		return descs, nil
	}
	sort.Strings(args)
	lsArgs := append([]string{"ls-tree", "-z", rev, "--"}, args...)
	out, err := gitOut(top, lsArgs...)
	if err != nil {
		return nil, err
	}
	for _, rec := range strings.Split(out, "\x00") {
		meta, p, ok := strings.Cut(rec, "\t")
		if !ok || !strings.HasPrefix(meta, "120000 ") {
			continue
		}
		fields := strings.Fields(meta)
		target, err := gitOut(top, "cat-file", "blob", fields[2])
		if err != nil {
			return nil, err
		}
		descs[p] = "symlink:" + target
	}
	return descs, nil
}

// ---- storage ----

func cacheRoot() string {
	if d := os.Getenv("GOLIST_CACHE_DIR"); d != "" {
		return d
	}
	if d, err := os.UserCacheDir(); err == nil {
		return filepath.Join(d, "gopls-golist")
	}
	return filepath.Join(os.TempDir(), "gopls-golist")
}

// openEntry opens a cached listing's files together, so a run replacing the
// entry meanwhile can't leave this one with missing output.
func openEntry(dir string) (*entry, error) {
	r, err := os.OpenRoot(dir)
	if err != nil {
		return nil, err
	}
	defer r.Close()
	e := &entry{}
	data, err := r.ReadFile("state.json")
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal(data, &e.st); err != nil {
		return nil, err
	}
	if e.st.Head == "" {
		return nil, errors.New("no head")
	}
	if data, err = r.ReadFile("rc"); err != nil {
		return nil, err
	}
	if e.rc, err = strconv.Atoi(strings.TrimSpace(string(data))); err != nil {
		return nil, err
	}
	if data, err = r.ReadFile("gocache_files"); err != nil {
		return nil, err
	}
	e.gocacheFiles = splitLines(string(data))
	if e.stdout, err = r.Open("stdout"); err != nil {
		return nil, err
	}
	if e.stderr, err = r.Open("stderr"); err != nil {
		e.stdout.Close()
		return nil, err
	}
	return e, nil
}

func (e *entry) close() {
	e.stdout.Close()
	e.stderr.Close()
}

func store(realGo, dir string, st state) error {
	data, err := json.Marshal(st)
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(dir, "state.json"), data, 0o644); err != nil {
		return err
	}
	// cgo packages' CompiledGoFiles live in GOCACHE, which go trims itself.
	gocache, err := exec.Command(realGo, "env", "GOCACHE").Output()
	if err != nil {
		return err
	}
	prefix := []byte(`"` + strings.TrimSpace(string(gocache)) + "/")
	stdout, err := os.ReadFile(filepath.Join(dir, "stdout"))
	if err != nil {
		return err
	}
	seen := map[string]bool{}
	var files []string
	for _, line := range bytes.Split(stdout, []byte{'\n'}) {
		i := bytes.Index(line, prefix)
		if i < 0 {
			continue
		}
		rest := line[i+1:]
		if j := bytes.IndexByte(rest, '"'); j > 0 {
			f := string(rest[:j])
			if !seen[f] {
				seen[f] = true
				files = append(files, f)
			}
		}
	}
	return os.WriteFile(filepath.Join(dir, "gocache_files"), []byte(strings.Join(files, "\n")), 0o644)
}

func filesExist(files []string) bool {
	const workers = 16
	var missing atomic.Bool
	var wg sync.WaitGroup
	for w := range workers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := w; i < len(files) && !missing.Load(); i += workers {
				if _, err := os.Stat(files[i]); err != nil {
					missing.Store(true)
				}
			}
		}()
	}
	wg.Wait()
	return !missing.Load()
}

func replay(stdout, stderr io.Reader) {
	io.Copy(os.Stderr, stderr)
	scope := os.Getenv("GOLIST_CACHE_SCOPE")
	if scope == "" {
		io.Copy(os.Stdout, stdout)
		return
	}
	t := time.Now()
	n, err := writeScoped(os.Stdout, stdout, scope)
	if err != nil {
		logf("scoping failed: %v", err)
		return
	}
	logf("scoped to %s: %d packages in %.2fs", scope, n, time.Since(t).Seconds())
}

// writeScoped writes the packages in a listing that a listing of scope/...
// would hold: those in scope, their test variants, and everything they import.
func writeScoped(w io.Writer, r io.Reader, scope string) (int, error) {
	entries, err := decodeList(r)
	if err != nil {
		return 0, err
	}
	byPath := make(map[string]*listEntry, len(entries))
	var queue []string
	for _, e := range entries {
		byPath[e.ImportPath] = e
		if e.ImportPath == "builtin" || !e.DepOnly && (e.Dir == scope || strings.HasPrefix(e.Dir, scope+"/")) {
			queue = append(queue, e.ImportPath)
		}
	}
	seen := make(map[string]bool, len(queue))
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
	bw := bufio.NewWriterSize(w, 1<<20)
	n := 0
	for _, e := range entries {
		if seen[e.ImportPath] {
			bw.Write(e.raw)
			bw.WriteByte('\n')
			n++
		}
	}
	return n, bw.Flush()
}

func replayDir(dir string) error {
	stdout, err := os.Open(filepath.Join(dir, "stdout"))
	if err != nil {
		return err
	}
	defer stdout.Close()
	stderr, err := os.Open(filepath.Join(dir, "stderr"))
	if err != nil {
		return err
	}
	defer stderr.Close()
	replay(stdout, stderr)
	return nil
}

func prune(root string) {
	entries, err := os.ReadDir(root)
	if err != nil {
		return
	}
	type item struct {
		path string
		mod  time.Time
	}
	var keep []item
	for _, e := range entries {
		if !e.IsDir() || e.Name() == "bin" {
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		p := filepath.Join(root, e.Name())
		if strings.HasPrefix(e.Name(), "tmp.") {
			if time.Since(info.ModTime()) > time.Hour {
				os.RemoveAll(p) // left behind by a killed run
			}
			continue
		}
		keep = append(keep, item{p, info.ModTime()})
	}
	sort.Slice(keep, func(i, j int) bool { return keep[i].mod.After(keep[j].mod) })
	for _, it := range keep[min(len(keep), keepEntries):] {
		os.RemoveAll(it.path)
	}
}

// ---- processes ----

func runInto(realGo string, args []string, dir string) (int, error) {
	stdout, err := os.Create(filepath.Join(dir, "stdout"))
	if err != nil {
		return 0, err
	}
	defer stdout.Close()
	stderr, err := os.Create(filepath.Join(dir, "stderr"))
	if err != nil {
		return 0, err
	}
	defer stderr.Close()
	cmd := exec.Command(realGo, args...)
	cmd.Stdout, cmd.Stderr = stdout, stderr
	if err := cmd.Start(); err != nil {
		return 0, err
	}
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		for s := range sigs {
			cmd.Process.Signal(s)
		}
	}()
	err = cmd.Wait()
	signal.Stop(sigs)
	close(sigs)
	rc := 0
	if err != nil {
		var exit *exec.ExitError
		if !errors.As(err, &exit) {
			return 0, err
		}
		rc = exit.ExitCode()
	}
	if err := os.WriteFile(filepath.Join(dir, "rc"), []byte(strconv.Itoa(rc)), 0o644); err != nil {
		return 0, err
	}
	return rc, nil
}

func passthrough(realGo string, args []string) int {
	err := syscall.Exec(realGo, append([]string{"go"}, args...), os.Environ())
	fmt.Fprintln(os.Stderr, "golistcache: exec go:", err)
	return 1
}

// Never take git's optional locks: this runs alongside the user's own git
// commands and must not make them fail on index.lock.
func gitEnv() []string {
	return append(os.Environ(), "GIT_OPTIONAL_LOCKS=0")
}

func gitOut(dir string, args ...string) (string, error) {
	cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
	cmd.Env = gitEnv()
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("git %s: %v: %s", strings.Join(args, " "), err, strings.TrimSpace(stderr.String()))
	}
	return string(out), nil
}

// ---- helpers ----

func sum(data []byte) string {
	s := sha256.Sum256(data)
	return hex.EncodeToString(s[:])
}

func splitLines(s string) []string {
	var out []string
	for _, l := range strings.Split(s, "\n") {
		if l != "" {
			out = append(out, l)
		}
	}
	return out
}

func logf(format string, args ...any) {
	path := os.Getenv("GOLIST_CACHE_LOG")
	if path == "" {
		path = filepath.Join(cacheRoot(), "log")
	}
	f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return
	}
	defer f.Close()
	fmt.Fprintf(f, "%s %s\n", time.Now().Format("2006-01-02 15:04:05"), fmt.Sprintf(format, args...))
}
