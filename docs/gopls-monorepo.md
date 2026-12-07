# Making gopls usable on our Go monorepo in Neovim

December 2026. Neovim 0.12.6, gopls v0.24.0, Go 1.27.3, on an M4 Max with 36GB of RAM.

## Summary

When I loaded the whole monorepo into gopls, so I could find every caller of
an RPC across all services, Neovim took 94–106s to answer a hover and about
2.5 minutes before gopls went quiet. That was on every start, and the first
start took 6–9 minutes. Most of a restart went on a single command: gopls runs
`go list` over the whole repo to find its tens of thousands of packages, and
none of gopls's caches cover that step.

I also found that gopls gave wrong answers in worktrees. It resolved imports
to the main checkout, so go-to-definition and diagnostics showed the main
branch's code instead of the branch I was on.

After the changes in this PR:

| Scenario (whole repo unless stated) | Before | After |
|---|---|---|
| Restart in the main checkout: until hover works / until gopls is idle | 94–106s / 144–152s | 11–14s / 55–72s, or 5–6s to hover if Neovim closed less than a minute ago |
| First start after a day's `git pull` | 93s / 155s | 29s / 160s (I'd expect about 20s to hover in a real checkout, see step 7) |
| Restart in a worktree¹ | wrong results | 11–13s / 61–90s |
| One service, main checkout | 1–3s / ~20s | unchanged |
| One service, worktree¹ | wrong results | 1.4–2.2s / 20–25s |
| References to a widely used proto type | baseline | the same in every configuration |
| RAM with two whole-repo Neovims open | not measured, but I worried about 2 × 15GB | 16–19GB peak and 8–15GB settled, in total |

¹ Measured in module mode, which is what a worktree uses. A whole-repo start
in a new worktree is cold; see [which mode to use](#lazy-vs-load-it-all).

Four changes make the difference. They're all on by default, and `GOPLS_SPEEDUPS=0 nvim` turns them off and gives the old setup back:

1. Each checkout gets its own build mode. The main checkout keeps GOPATH mode,
   which is correct there and faster. Worktrees use module mode, the only mode
   that resolves imports correctly outside `$GOPATH/src`.
2. A wrapper around the `go` binary caches gopls's whole-repo `go list`. It
   replays the saved output for as long as every Go file's imports and the
   set of files stay the same. Function bodies don't affect `go list`, so most
   starts skip the 60–175s listing. In module mode, a session rooted at one
   service lists only that service, which takes about 2s and needs no cache.
3. After a pull, the wrapper patches the saved output. It lists only the
   packages that changed and splices them in, which takes 1.5–7s against
   55–80s for a full listing. I checked the result against full listings over
   nine steps of real history.
4. gopls keeps its on-disk index. It used to throw most of it away five
   minutes into each session, for two reasons: the default 1GB budget is
   smaller than a whole-repo index, and every `-remote` forwarder process trims
   the shared cache to that default whatever the daemon is told. The config
   now sets a bigger budget where gopls reads it, and starts the daemon itself.

## Where I started

### The repo, as gopls sees it

It's one Go module with a single `go.mod` at the root and vendored
dependencies. There are hundreds of thousands of Go files across thousands of
services, and a whole-repo load is tens of thousands of packages once test
variants are counted. The main branch gets hundreds of commits a day.

The main checkout sits inside `$GOPATH/src`, so it's also a valid GOPATH tree.
Worktrees live outside `$GOPATH/src`.

### The Neovim setup

```lua
vim.lsp.config("gopls", {
  cmd = { "env", "GO111MODULE=off", "gopls", "-remote=auto" },
  root_dir = helpers.service_root_dir_lsp, -- nearest main.go/README.md/go.mod/LICENSE
  filetypes = { "go" },
})
```

GOPATH mode (`GO111MODULE=off`) means gopls only loads the directory it's
rooted at, and the root is the service directory. So day to day gopls loads
one service, which I'll call lazy mode. `:LspToggleGlobalRoot` restarts gopls
at the repo root to load everything for cross-service work. `-remote=auto`
makes every Neovim share one gopls daemon.

### What was wrong

Loading the whole repo took minutes and 14–20GB of RAM, and each new Neovim
session paid most of that again.

The worktree problem I only noticed during this investigation. In a worktree,
GOPATH mode resolves every import of the repo's own packages through
`$GOPATH/src`, which is the main checkout. For one service in a worktree, hundreds
of its dependency packages came from the main checkout. Edits within one
package look fine, which is probably why I never noticed. It goes wrong once a
branch changes a package that another package uses. If a branch adds a field
to a request in the service's proto package and the handler reads it, gopls
reports `req.AccountId undefined` in the handler, and go-to-definition opens
the main checkout's copy of the proto. `go build` and CI pass because they run
in module mode.

## What upstream gopls offers (December 2026)

Nothing in v0.21 to v0.25 (v0.25 is due in January 2027) is aimed at large
single-module repos. v0.24 added an experimental `memoryLimit`, a soft heap
cap that trades CPU for RAM. v0.25 will debounce bursts of file changes after
`git checkout`.

The last big change was in v0.12 (2023), when type information moved to an
on-disk cache shared between processes. The Go team measured about 75% less
memory. Building the first index is still expensive by design
(golang/go#66647); later starts read it back.

`memoryMode: DegradeClosed` has no effect now, though some older editor guides
still recommend it. GOPATH mode isn't going away: the Go team has committed to
keeping it (golang/go#60915), and a proposal to change `GO111MODULE=auto` is on
hold.

I couldn't find a maintained public fork. The closest thing is `sivchari/gopls-lazy`
(June 2026), a proxy that widens gopls's scope as you open files. It's tuned
for much smaller repos, and the worker it runs for whole-workspace queries
would be very heavy on ours.

Several editors can share one gopls process, but they can't share a loaded
workspace. Each connection to the daemon gets its own session with its own
views (`cache.NewSession` per stream in `lsprpc.go`). The disk cache keys
include each file's path, so two worktrees never share entries.

## How I measured

A headless Neovim harness starts gopls with the real config, opens a file and
records five things:

| Measure | What it is |
|---|---|
| hover | Seconds until the first hover request succeeds. Hover waits for the package load, so this is when the editor first responds. |
| idle | Seconds until gopls has used under 1 CPU-second per 5s for three samples in a row. About 15s of it is detection lag, the same in every run. |
| peak RSS | The summed RSS of every gopls process, sampled every 5s. |
| CPU | CPU-seconds used by gopls, not counting the `go list` subprocess. |
| references | `textDocument/references` on a widely used generated proto type and its `Send` method, to check that results stay the same. |

Each configuration had its own `GOPLSCACHE`, so cold runs were really cold and
my everyday cache wasn't touched. Unless I say otherwise, gopls ran as a direct
child of Neovim without the daemon, which made its resources easy to
attribute. "Cold" means an empty gopls cache, and "warm" means a restart with
the cache from the previous run.

Anything that needed the checkout to change, such as pulls and branch
switches, ran in a `git clone --shared` under a private GOPATH in `/tmp`.

Most configurations ran once or twice. Timings varied by about 15% between
identical runs. Peak RSS varied far more, from 6GB to 14GB between identical
warm runs, because it depends on when Go's garbage collector hands memory back
to the OS. Treat the RSS figures as ranges.

The raw data and scripts aren't in this repo.

## Step 1: GOPATH vs module mode for the whole repo

First I needed to know whether dropping `GO111MODULE=off`, which worktrees
need, was safe and what it would cost.

| Run | Hover | Idle | Peak RSS | CPU | References |
|---|---|---|---|---|---|
| GOPATH cold | 103s | 397s | 13.9GB | 1,722s | baseline |
| GOPATH warm | 94s | 144s | 20.3GB | 618s | same |
| module cold | 170s | 514s | 16.2GB | 1,823s | same |
| module warm | 148s | 200s | 17.5GB | 296s | same |

Both modes returned the same references, so module mode is safe. It was
55–75s slower to load in every run. The warm cache more than halved the time
to idle (397s to 144s) but barely changed the time to hover (103s to 94s).
Step 3 explains why.

## Step 2: a build mode per checkout

I changed [`lsp-config.lua`](../nvim/.config/nvim/lua/plugins/lsp-config.lua)
and [`helpers.lua`](../nvim/.config/nvim/lua/config/helpers.lua) so that gopls
uses GOPATH mode only when the root's nearest `go.mod` belongs to the main
checkout. Everything else, including worktrees nested inside the main
checkout, gets module mode. `:LspToggleGlobalRoot` now uses the root of the
checkout the current file is in; it used to load the main checkout even from a
worktree. In module mode `expandWorkspaceToModule = false` keeps type-checking
and diagnostics to the packages under the root.

Both modes can share one daemon, because each forwarder sends its own `go env`,
including `GO111MODULE`, when it opens a session.

As a smoke test with the real config and daemon, I ran go-to-definition on a
shared library type. From the main checkout it opened the main checkout's
copy (GOPATH mode), and from a worktree it opened the worktree's copy (module
mode).

## Step 3: where a warm start's time goes

A warm whole-repo start still took 94–150s before the editor responded. I put
a wrapper around `go` that logged every command gopls ran. One command takes
most of the time:

| Command | GOPATH mode | module mode |
|---|---|---|
| `go list -deps -test -compiled ... ./...` over the whole repo | 88s | 137s |
| goimports background index refresh | usually 1–3s (39s once, with a cold OS file cache) | 2s |
| `go mod tidy` diagnostic, in the background | none | 24s |

gopls's disk cache doesn't help with `go list`, which finds every package from
scratch on every start.

In module mode gopls lists the whole module even when it's rooted at one
service. In v0.24 the initial load queries `<module root>/...` for every
workspace module (`view.go:692`), and `expandWorkspaceToModule = false` only
limits which of the loaded packages gopls type-checks. Starts rooted at one
service:

| One service | Hover | Idle | Peak RSS | CPU |
|---|---|---|---|---|
| GOPATH cold | 3.3s | 25s | 5.2GB | 38s |
| GOPATH warm | 1.1s | 20s | 3.1GB | 15s |
| module cold | 176s | 196s | 9.1GB | 85s |
| module warm | 164s | 185s | 6.9GB | 69s |

So after step 2, every start in a worktree paid for a 3-minute whole-repo
`go list`, even for one service.

## Step 4: caching the whole-repo `go list`

### Why I didn't use `GOPACKAGESDRIVER`

`GOPACKAGESDRIVER` is gopls's official hook for replacing `go list`, and I
looked at it first. Its package format has no `ForTest`, `Module` or
`DepsErrors` fields (`flatPackage` in `go/packages`). Without `ForTest`, gopls
can't tell test variants from normal packages
(`computeWorkspacePackagesLocked`), so it would type-check extra variants and
could return different results.

### How the cache works

A wrapper, [`gopls/bin/go`](../nvim/.config/nvim/gopls/bin/go), goes first on
gopls's `PATH`. It passes every `go` command straight to the real `go`, except
gopls's whole-workspace query: `go list` with `-deps` and a `...` pattern, run
from the root of a git checkout, without temp-file flags like `-overlay`. That
query goes to a small Go program,
[`gopls/golistcache`](../nvim/.config/nvim/gopls/golistcache/), which the
wrapper builds the first time it's needed.

`go list` output depends on three things: each Go file's header (build
constraints, package clause, imports and `//go:embed` lines), which files
exist, and a few files it reads in full (`go.mod`, `go.sum`,
`vendor/modules.txt`, and cgo and assembly sources). Function bodies don't
come into it. The helper finds the end of a file's header with Go's own
tokenizer, so a comment or cgo preamble can't confuse it.

When the helper saves an output, it records `HEAD` and describes every path
that differs from it. A Go file is described by a hash of its header, a file
`go list` reads in full by a hash of its contents, and anything else by
whether it exists. On the next start it asks git which paths differ from the
saved `HEAD` (`git diff --name-only` and the untracked files) and compares
each description with the saved one. If they all match, `go list` would print
the same thing, and the helper replays the saved output. With git's fsmonitor
on, the check takes 0.8s. At the same time it checks that the cgo files the
output points to are still in `GOCACHE`.

That means body edits, commits and branch switches still hit the cache, as
long as they don't touch imports or add or remove files. My first prototype
keyed on the full `git status` instead; it missed after any edit and took
3.5–7s to check.

The helper never changes git state. It runs git with `GIT_OPTIONAL_LOCKS=0`,
so it can't make my own git commands fail on `index.lock`.

`scenario_test.go` builds scratch repos in module and GOPATH mode. After each
change it compares the wrapper's output with a real `go list`, and checks that
the wrapper replayed, patched or listed everything as expected.

### Results for the whole repo

| Run | Hover | Idle | Peak RSS | CPU |
|---|---|---|---|---|
| GOPATH warm, no wrapper (step 1) | 94–106s | 144–152s | 18.9–20.3GB | 550–618s |
| GOPATH, cache hit | 11–14s | 55–72s | 5.9–19.3GB | 109–322s |
| module warm, no wrapper (step 1) | 148–179s | 200–233s | 13.7–17.5GB | 213–296s |
| module, cache hit | 11–13s | 61–90s | 16.5–20.3GB | 233–389s |

A miss costs 0.4–1.2s more than having no wrapper, for taking the snapshot.
After a hit, most of the remaining time is gopls itself. It spends about 7s
turning the package list into its own metadata and reading type information
back from its disk cache.

With the real config, when I started a second Neovim while the daemon was
still running (it stays up for a minute after the last Neovim closes), hover
answered in 5.3–5.6s. The daemon keeps parsed files in memory between
sessions.

### One service in module mode

In module mode, the one-service query and the whole-repo query are the same
command from the same directory, so the cache can serve both. With a hit, a
one-service start took 9s to hover instead of 164s. Most of those 9s were
gopls digesting the whole repo's package list just to use one service's worth
of it.

A plain `go list -deps -test <root>/...` for one service takes under 2s and
prints about 1,300 packages, so the cache isn't needed there at all. For a
session rooted below the module root, Neovim passes the root to the wrapper
through gopls's `env` setting. The wrapper then swaps `./...` in gopls's query
for `<root>/...` and runs the real `go list`, skipping the cache:

| One service, module mode | Hover | Idle | Peak RSS | CPU |
|---|---|---|---|---|
| whole listing replayed from the cache | 8.8–9.3s | 30s | 7.5–7.8GB | 68s |
| only the service listed, no cache | 1.4–2.2s | 20–25s | 3.8–5.5GB | 18–27s |

References within the service were the same in both. Since nothing is
cached, a lazy start in a brand new worktree should be about as fast, with
only gopls's own disk cache cold. I haven't timed that case.

## Step 5: limiting the goimports scan, which wasn't worth it

In GOPATH mode, gopls's goimports index walks all of `$GOPATH/src`. On my
machine that meant about 2.3 million directories outside the repo, most of
them old worktree copies. gopls v0.24 still honours a `.goimportsignore` file
in `$GOPATH/src`, which can exclude them.

The first pair of runs looked like a big win: 98 against 550 CPU-seconds, and
5GB against 19GB. Six alternating repeats, using gopls's own timing, showed
that was noise:

| | Without the ignore file | With it |
|---|---|---|
| Background scan | 3.1s, 2.9s | 1.1s, 1.1s |
| Idle | 55.5s, 56.6s, 59.3s | 55.7s, 56.1s, 55.8s |
| Peak RSS | 6.0–6.9GB | 6.6–13.8GB |

It saves about 2 seconds of background work that nobody would notice, so I
left it out.

## Step 6: gopls was throwing its index away

gopls limits its disk cache to 1GB of content by default. A background loop
trims the cache to that budget 5 minutes after the process starts, then
periodically after that (`filecache.go`). A whole-repo index is about 1.6GB of
content (3.6GB on disk), so any session longer than five minutes lost part of
it and the next start rebuilt it. One warm restart after a trim took 244s to
go idle and used 1,270 CPU-seconds. Without the trim it's 55–72s and 109–160
CPU-seconds.

Raising the budget with `maxFileCacheBytes` takes two fixes, and I confirmed
each by padding a scratch cache with 3GB of sparse files and checking whether
gopls deleted them at the five-minute mark.

First, the setting has to go in the right place. gopls only applies
process-wide options like `maxFileCacheBytes` and `memoryLimit` from
`initializationOptions`. Neovim sends configuration as `settings`, and the
code that would apply them from there returns early unless a workspace
folder's options have changed (`server/workspace.go`), which they never have
at startup. So the config passes it as `init_options`.

Second, every `-remote` forwarder trims the shared cache. With `-remote=auto`,
each Neovim starts a small forwarder process that relays to the daemon. The
forwarder uses the daemon's cache directory, runs the same five-minute trim,
and never receives any options, so it trims to 1GB. I couldn't give the daemon
a different cache directory either, because `-remote=auto` starts the daemon
from the forwarder's binary with the forwarder's environment. So the Neovim
config now starts the daemon itself, with `gopls serve` on a socket named
after the gopls binary (an upgraded gopls gets a new daemon), the real cache,
and the wrapper on its `PATH`. Each forwarder gets a throwaway `GOPLSCACHE` to
trim.

| Scratch cache padded with 3GB, after 5.5 minutes | Padding deleted? |
|---|---|
| gopls directly, no budget set (control) | yes |
| gopls directly, budget in `init_options` | no |
| daemon, budget in `init_options` | no |
| forwarder's cache (forwarders never get options) | yes |

With the real config, my cache grew to 3.2GB during a whole-repo session and
was still 3.2GB eight minutes later.

## Step 7: patching after a pull

### Why the cache wasn't enough

The cache only helps while imports and the set of files stay the same, and
the main branch moves quickly. I replayed its history against the step 4
rules, taking 12 samples at each size:

| Commits pulled | Would still hit | Package directories changed (median) |
|---|---|---|
| 1 | 1 of 12 | 1 |
| 10 | 0 of 12 | 12 |
| 50 | 0 of 12 | 67 |
| 200 | 0 of 12 | 265 |
| a day's worth | 0 of 12 | 544 |

Nearly every pull meant a full 60–175s listing again, even though a day's pull
changes only a few hundred package directories.

### How patching works

When the check finds differences and there's a saved output to start from, the
helper ([`patch.go`](../nvim/.config/nvim/gopls/golistcache/patch.go)) works
out which package directories changed. A directory counts if a Go file's header
or a cgo or assembly file in it changed, or if Go files were added or removed.
A non-Go file only counts if a package at or above it embeds files. When a
vendored package changes, the helper re-lists a workspace package that imports
it.

It also re-lists the packages whose tests have a variant of a changed package
(the `p [q.test]` entries), then runs `go list` with the same flags on just
those directories. A changed import can also give some other package X's test
a new variant: if a changed package now depends on X and one of X's test
imports leads back to it. Only listing X produces that variant, so the helper
lists those packages in a second, small pass.

Then it swaps those packages and their test variants into the saved output,
removes packages that no longer exist, adds new dependencies, and drops
dependency-only packages that nothing reaches any more.

Some changes can affect packages the patch doesn't re-list, and for those the
helper lists everything. That happens when a package's errors change (`go list`
copies them into every package that imports it), when something still imports
a removed package, or when a changed vendored package is only reachable from
tests. In GOPATH mode, `go list` ignores `go.mod`, `go.sum` and
`vendor/modules.txt`, so changes to them don't stop a patch. In module mode
they mean a full listing.

### Checking it against real history

I walked a clone through nine steps of the main branch's history. At each step
I ran the wrapper, patching from the previous step, and a real full
`go list`, then compared every package entry field by field:

| Step | Directories changed | Patch | Full `go list` | Entries differing |
|---|---|---|---|---|
| base | – | – (full listing, 88s) | 65s | – |
| +1 commit | 3 | 1.7s | 61s | 0 |
| +10 commits | 23 | 1.8s | 64s | 0 |
| +50 commits | 72 | 2.3s | 62s | 0 |
| +100 commits | 115 | 3.2s | 67s | 0 |
| +200 commits | 251 | 5.0s | 70s | 0 |
| +150 commits | 203 | 4.2s | 61s | 0 |
| back 299 commits | 359 | 5.6s | 67s | 0 |
| +1 commit | – | hit | 59s | 0 |

Every step patched; none needed a full listing.

The zeros leave out two kinds of difference that don't matter. Test main
packages (`p.test`) have generated file names based on their content, which
change when a test function is added, and gopls skips test mains
(`isTestMain` in `cache/load.go`). One package's `DepsErrors` come out in a
different order, but they also differ between two plain `go list` runs.

### The first start after a day's pull

This ran in the clone, for the whole repo in GOPATH mode. I warmed everything
at one commit, pulled a day's worth of commits, then started gopls from the
same warm caches with and without patching:

| Run | Hover | Idle | CPU |
|---|---|---|---|
| warm, before the pull | 16s | 61s | 168s |
| after the pull, no patching | 93s | 155s | 454s |
| after the pull, patched | 29s | 160s | 653s |
| next restart | 16s | 56s | 204s |

The clone has no fsmonitor, so the wrapper spent 12s in git there, against
about 2.5s in my real checkout. I'd expect about 20s to hover in a real
checkout. Time to idle doesn't improve, because after a pull gopls still has
to type-check whatever changed and everything that depends on it.

## Step 8: RAM with several Neovims open

I'd worried that each whole-repo Neovim cost about 15GB, so two at once would
run a 36GB machine out of memory. I measured two sessions sharing one daemon,
as the config sets them up:

| Two whole-repo sessions | First on its own | Peak, both | Settled, both |
|---|---|---|---|
| both in the main checkout | 15.6GB | 15.8GB | 14.5GB |
| main checkout and a worktree (the worktree loading cold) | 5.5–7.6GB | 19.3GB | 7.5–9GB |

The RSS doesn't add up. Most of a single session's RSS is heap that Go's
garbage collector has freed but hasn't returned to the OS yet, and a second
session in the same process reuses it. Separate gopls processes without the
daemon would each hold their own spare heap, which is one more reason to keep
the daemon.

## Lazy vs load-it-all

I've kept both modes. Lazy is the default, and I switch to loading everything
only when the work needs it.

| | Lazy (default, service root) | Load it all (`:LspToggleGlobalRoot`) |
|---|---|---|
| Start, main checkout | 1–3s (GOPATH mode) | 11–14s to respond, 55–72s to idle; 5–6s if the daemon is still running |
| First start after a pull, main checkout | 1–3s | about 20s to respond, about 160s to idle |
| Start, worktree | 1.4–2.2s to respond, 20–25s to idle (module mode, only the service listed) | 11–13s to respond, 61–90s to idle |
| First start in a new worktree | a few seconds (I haven't timed a cold one) | 8–9 minutes of heavy CPU (501–514s cold in module mode), once per worktree |
| RAM | 3–5GB | 6–20GB; a second session in the same daemon adds little |
| References and rename | within the service | across the repo |
| Diagnostics | the service | every package in the repo |

Lazy mode is enough for normal work in one or two services. Go-to-definition
into libraries and other services' protos still works, because gopls loads
dependencies even though it doesn't type-check them as workspace packages.

Loading everything is for questions about the whole repo: every caller of an
RPC or generated proto function, renaming something shared, or checking what a
library change would affect. I toggle back afterwards to get the RAM back.

Two whole-repo sessions at once are fine with the shared daemon, at 16–19GB
peak in total. Three cold loads at once would be pushing it on 36GB.

## Known gaps and what's next

The biggest cost left is time to idle after a pull, about 160s, which is gopls
type-checking what changed. A git `post-merge` hook could start a background
whole-repo load after each pull, so the index is warm before I open Neovim. I
haven't built it.

The cache trusts git to see every change, so it doesn't check gitignored files
or GOPATH dependencies outside the repo. Listing ignored files would add about
2s to every check, and no gitignored Go file in the repo belongs to a package
`go list` loads. While gopls is running it reloads a changed file's package
with a narrow `go list` that skips the cache, so a stale entry would only
affect the next start. If a result ever looks wrong, `rm -rf
~/Library/Caches/gopls-golist` and `:LspRestart` will fix it, and
`GOLIST_CACHE_NO_PATCH=1` turns patching off.

I haven't checked module-mode patching against history the way I did for
GOPATH mode, though the scenario tests do run in module mode. Any change to
`go.mod`, `go.sum` or `vendor/modules.txt` makes it list everything.

The one-service rewrite relies on gopls asking for `./...`. If a later gopls
phrases its query differently, the wrapper passes it through unchanged, so a
lazy worktree session would be slow again but still correct.

An agent has reviewed the code, but no person has yet.

The daemon exits a minute after the last Neovim closes. A longer
`-listen.timeout` would let more restarts answer in 5–6s instead of 11–14s, at
the cost of holding RAM while no editor is open. I haven't measured it.
