# A shared compilation cache for package targets only

Agents work in parallel worktrees, each with its own DerivedData, so a worktree's first
`build-for-testing` compiles everything on a host whose CPU limits throughput. Xcode 27 can replay a
compile from a content-addressed cache (CAS) instead of running it. A cache key holds absolute paths,
and two roots differ per worktree: the checkout, and its `DerivedData/WorkoutTracker-<hash>` dir, which
also holds SourcePackages. Xcode's prefix mapping can rename both to fixed names (`/^wt`, `/^dd`).

We measured on 2026-12-25 on the Mac mini from ADR-0020 with Xcode 27.0 (27A266a). Each row is
`test-sim.sh`'s `build-for-testing` line for a generic arm64 simulator, in a worktree whose DerivedData
had been deleted, against a cache that a second worktree at another path had filled. Before and after
alternate inside one build slot. CPU seconds are what `scripts/dev-usage.sh record` meters.

| Fresh build, median of 5 rounds | CPU s | Wall s |
|---|---|---|
| Nothing cached | 361.2 (346.8 to 367.5) | 58.3 |
| Packages cached | 319.0 (317.3 to 339.4) | 52.1 |

Packages cached was cheaper in every round, by 18.3 to 43.9 CPU s, median 31.8. All 429 cacheable
compiles hit. Later edits give some of that back:

| Edit in the fresh build's DerivedData, median CPU s | Nothing cached | Packages cached |
|---|---|---|
| One function body (2 runs) | 11.5 | 10.5 |
| One member added to a type (7 runs) | 30.7 (27.3 to 31.1) | 39.0 (30.6 to 51.1) |

We do not know why the member edit costs more. The metered worktrees ran about 3 builds after their first
one, so at worst, with every one a member edit, about 25 of the 32 CPU s come back. With #1266's build
settings on as well, the member edit cost 31.9 (28.5 to 33.8), so the two belong together.

The rounds ran the same line from a benchmark script. `test-sim.sh` itself, in a new worktree and on another
simulator than the run that filled the cache, hit 429 of 429 and took 332 CPU s.

One worktree, one run per cell, at 1-minute loads of 10 to 80:

| Build | Nothing cached | Every target cached |
|---|---|---|
| Fresh, same sources as an earlier worktree | 378.9 | 49.7 |
| Fresh, one function body edited | 373.7 | 91.9 |
| Warm, one function body edited (2 runs) | 12.2, 11.4 | 13.0, 12.1 |
| Warm, one member added to a type (2 runs) | 32.2, 32.7 | 239.1, 237.4 |

- **Caching every target makes the first build four to seven times cheaper, and an interface edit seven
  times dearer.** Without the maps the edit recompiles 3 files of `WorkoutTrackerTests`. With them it
  recompiles all of `WorkoutTrackerTests` and `WorkoutTrackerSnapshotTests`. Two such edits spend what
  the first build saved.
- **It also breaks tests.** A compile that sees the checkout as `/^wt` bakes `/^wt/...` into
  `#filePath`. `RepositoryFiles` finds the repository by walking up from it, and the snapshot tests find
  their references through it. In October, 13 unit tests failed this way (#1040).
- **Caching the app and widget as well as the packages gains nothing.** It cost 291.0 CPU s fresh
  against 329.0 for packages alone, then 256.7 against 215.7 on the first edit, because a replayed
  module has no incremental state and its first edit compiles all of it.

## Decision

- **Only Swift package targets use the cache.** `scripts/compile-cache.sh` sets
  `COMPILATION_CACHE_ENABLE_CACHING` to `$(WORKOUT_COMPILE_CACHE_$(PROJECT_NAME:c99extidentifier):default=YES)`
  and `WORKOUT_COMPILE_CACHE_WorkoutTracker=NO`. Xcode expands it per target, so the `WorkoutTracker`
  project's targets compile uncached and keep their real paths.
- **The helper is the one source of the settings.** `test-sim.sh`, `verify.sh`'s builds, and
  `check-each-commit.sh` source it. `WORKOUT_COMPILE_CACHE=0` leaves it empty.
- **Xcode expands the two roots.** The maps are `$(WORKSPACE_DIR:dir:standardizepath)=/^wt` and
  `$(OBJROOT:dir:standardizepath:dir:standardizepath)=/^dd`, passed single-quoted. `SRCROOT` names the
  package checkout in a package target, so it would not do.
- **The CAS is the repo's own.** It is
  `~/Library/Developer/Xcode/DerivedData/WorkoutTracker.CompilationCache.noindex`, one per host. Xcode's
  default CAS holds other projects' entries, and our size limit would prune them. The dot keeps it out of
  the `WorkoutTracker-*` globs the scripts use to find and prune a worktree's DerivedData.
- **The cache's size limit is 2 GB, and the limit is soft.** One cold fill takes 0.5 GB. Xcode collects old
  generations itself, and in a trial with a 300 MB limit the cache settled at 824 MB.

## Why a hit is never stale

A key is a hash of everything the compile reads, not a timestamp or a version: the content of the
source and of every header and module the dependency scanner found, the compiler's own identity, and
the full command line, with only the two roots renamed. A changed package version, build setting, SDK
or Xcode therefore gives another key, which misses and compiles. The maps can hide one difference only,
where the checkout and its DerivedData sit, and the inputs under them are still hashed by content.

We tried to get a stale result in a worktree whose packages had all been replayed:

| Change in that worktree's package checkout | Result |
|---|---|
| A line added to a Swift source | Missed, and the new object holds the line |
| A public function renamed that another package calls | The calling package fails to compile |
| A private C header edited | Both objects that include it are rebuilt with the edit |
| `#error` added to that header | The build fails, as it does with nothing cached |

An object that two worktrees compile under one key is not always the same file. The C objects match byte
for byte. The Swift objects differ, and in the 23 we compared by section (Jinja and GTMAppAuth) only
`__LLVM,__swift_modhash` does, 16 bytes that hold a module hash. Code, data and relocations match.

## Consequences

- A package's debug info names `/^wt` and `/^dd` paths, so stepping into a package in LLDB needs
  `settings set target.source-map`. The app's and the tests' own debug info is unchanged.
- A replayed Swift package's `.d` files name the DerivedData of the worktree that filled the cache. When
  that directory is deleted, the next build elsewhere replays the packages once, about 5 CPU s.
- Building one DerivedData with and without these settings by turns replays or recompiles the packages,
  23 to 28 CPU s to turn them on and 55 to 57 to turn them off. The `build-for-testing` line in
  `AGENTS.md` passes them for that reason. Xcode does not.
- CI is unchanged. It caches every target with no maps and pins its paths under `runner.temp`.
- Deleting the CAS costs one cold build, and the next build in each existing DerivedData recompiles too:
  21 CPU s with no edit, 206 with an app edit, in one run each without #1266's settings. Concurrent builds share it safely.
- A truncated CAS file can fail every build that uses the cache, until the cache is deleted or
  `WORKOUT_COMPILE_CACHE=0` is set. A damaged index says `CAS error ... cache poisoned`, and a damaged data
  file `CAS operation failed: not a compile job result`. Builds killed partway or stopped by a full disk
  did not damage it.
