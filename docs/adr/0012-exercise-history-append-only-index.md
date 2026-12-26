# Exercise History: append-only entry index

Supersedes [ADR-0002](0002-last-performed-local-index.md).

Amended by [ADR-0018](0018-rpe-table-history-load-suggestion.md): when a skip or a deleted Set Log leaves the Viewed Session with no Logged Set of an Exercise, the live path retracts the entry it wrote for that Session. A Set Log removed on the Sheet is not retracted (#812). That is the one exception to append-only.

Athletes need to open an Exercise's history mid-Session — the last ~5 entries, read in seconds at the rack, offline. ADR-0002's `last_performed` index cannot serve this: `LastPerformedIndex.ingest` overwrites the single row per exercise name, destroying every older entry on each sync.

We replace the single-entry index with one append-only `exercise_history` table. Each row is an **entry** — an Exercise as logged in one past Session: display string (Set Logs in Set order, or Legacy Log / Unstructured Set Log text as entered), date, `source` (tab·week·day), full name, and base name. `source` is the dedup key, because dates degrade to `.distantPast` when unparseable. Existing `last_performed` rows seed the table. **Last Performed** becomes a query over these rows — most recent entry via a three-tier ladder: full name including Cadence, then base name, then Movement level — while Exercise History queries the same rows at Movement level throughout (matching rules: [ADR-0013](0013-movement-level-matching.md)). There is no second store and no dual write.

The table is filled at sync-time by extending the existing lazy backfill (now `ExerciseHistoryFill`, #565). The stopping rule is coverage-based: scan Block tabs backwards until every current-Block Exercise has at least 5 entries, counted per Cadence-stripped base name, or tabs are exhausted — typically a 2–3 tab reach. Coverage counting at base-name level may occasionally over-fetch a tab relative to movement-level matching; that errs toward more data on device, never less. After the initial fill, ordinary sync appends entries as the athlete logs. Reads are fully offline.

Fill robustness lives in the Sheets client, independent of storage: no artificial throttle (sequential single-tab GETs at this reach never approach the 60 reads/min quota); exponential backoff on 429/5xx (1s, 2s, 4s, 8s, then the tab is failed); on a failed tab the fill halts and resumes on the next sync from a persisted deepest-ingested-tab cursor — never a silent skip, because a hole in the middle corrupts the coverage count and triggers pointless deeper scanning. Re-ingesting a tab is idempotent via `source` dedup, so the cursor is advisory. The fill publishes per-tab progress, and the UI surfaces it as a visible, playful progress affordance rather than filling silently.

**Amended 2026-12-25:** the cursor names every historical tab the fill has ingested, not the deepest one, and a clean finish keeps it. A tab is read once, because the index never prunes and ingests every occurrence a tab holds. Before, a fill that ran out of tabs cleared its cursor, so one Exercise with fewer than 5 past entries made every sync read the whole history again: 41 requests and 4.7 MB at 40 Block tabs. A tab is read again when its entries may no longer stand:

- Another spreadsheet synced in between. An entry's `source` names no spreadsheet, so the other one's `Block 26 · W1 D1` overwrites this one's, and only the spreadsheet synced last keeps a cursor.
- The app updated, because the parser may find more in the tab. Every build counts, whether or not its parser changed, so no one has to remember to bump a version. A local build carries no stamp and does not trigger it.
- The tab was the current one, or was missing from the Sheet, at a sync since.
- Set Logs for it were still queued when it was read.

A sync that starts while an earlier one's fill is still reading takes over, and the earlier fill ingests nothing more.

An edit made on the Sheet to a historical tab after its one read reaches Exercise History only with the next of those re-reads. Before, a sync picked it up while coverage was short and missed it once coverage held, so an entry's freshness turned on whether some other Exercise was new. The tab list carries titles alone, so a tab deleted and replaced under the same title between two syncs also reads as the one already ingested.

The evidence function is extended so Unstructured Set Logs count as completion evidence, as the glossary already promises — an Exercise completed only through Unstructured Set Logs earns an entry, rendered as its raw entered text. Fully Skipped occurrences earn no entry.

**Considered alternatives:** On-demand backwards scan at tap time — rejected; it is the approach ADR-0002 already rejected, and the gym-floor context makes offline binding. Persisting old Blocks for per-Set structured fidelity — rejected; the validated digest view renders one line of text per entry and consumes no queryable Set structure, while the change would break the single-Block invariant across `WorkoutStore.reload`, `SyncCoordinator.replacePersistedBlock`, and bootstrap. A CloudKit tier — rejected; it would mirror a re-derivable ≲1 MB index at real infrastructure cost (the Exercise History architecture research at `d73db6d:docs/research/2026-07-11-performance-history-architecture.md`).

<!-- doc-symbols: not-in-tree LastPerformedIndex.ingest d73db6d:docs/research/2026-07-11-performance-history-architecture.md -->
