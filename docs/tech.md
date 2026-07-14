# vox_dbmirror — design & security rationale

Why the resource is shaped the way it is. Read this before changing sync or ingest logic.

## Core principle: a MIRROR, not a router

vox_sqlite is the **source of truth for the hot path**. SQLite is fast locally
(~28k batched writes/sec, benchmarked in-engine); external Postgres over PostgREST is
~276 ms/op. The game must **never** block on Postgres.

So this is deliberately **not** a query router (it does not transparently send synchronous
vox_sqlite calls to async vox_postgres — that would freeze the thread or break the sync
contract). It is a **background mirror**: local writes happen normally and are replicated
out on a timer; external edits are pulled in on a timer.

## Why server-only, no client surface

Game clients are never in the loop. Credentials, table lists, and sync logic all live
server-side. There is no client script — so nothing here can be read or forged from a
player's Lua state. (This is also why the config lives in `server/`, mirroring vox_postgres's
0.1.1 hardening: a `shared` file can load into the client state.)

## The untrusted-ingest surface (the #1 thing to get right)

Data **pulled** from Postgres is untrusted. Anyone who could write the external table — a
leaked key, a too-broad RLS policy, a rogue admin — could inject `cash = 1e12`, hostile
strings, or nested structures. Before a pulled row touches SQLite, `cleanPulledRow`:

1. **Whitelists columns** — only `pk` + the configured `columns` survive; any extra column
   an attacker added is dropped.
2. **Requires a scalar pk** and **rejects non-scalar column values** (a nested object/array
   never gets written).
3. **Parameter-binds every value** — the write goes through vox_sqlite's `Upsert`, which
   binds values as `?` params and validates identifiers; a value is never concatenated into
   SQL. So a value can carry no SQL meaning.
4. Runs the optional per-table **`validate(data)`** hook for range/enum checks on high-value
   columns (e.g. reject out-of-range money).

A rejected row is logged and skipped; the cursor still advances so a bad row can't spin the
puller. This path is covered by offline unit tests (`dev/`).

Push is the inverse and lower-risk (local → external), but the same discipline applies on
the Supabase side: the edge function's per-table `ALLOWED` allow-list is the write boundary,
and RLS scopes external reads.

## Two-way only for admin/reference data

`twoway` is safe for jobs / prices / MDT / bans — data a human intentionally edits in a GUI.
Live player hot-state (inventory/money while online) must stay `oneway`: the game is
authoritative, and an external edit racing a live write is a footgun even in FiveM/Heidi.
This is guidance, enforced by config choice, not code.

## Change detection: shadow signatures (v1)

Chosen because it is **non-invasive** — the mirror never alters a user's schema (no added
columns, no triggers on their tables). It keeps its own `_voxmirror_meta` signatures and
diffs a full read each tick. Trade-off: O(rows) per tick, fine for the small admin/reference
tables that are the two-way core, heavier for large tables.

The signature is length-prefixed + type-tagged per whitelisted value, so it is
collision-safe (a value can't forge a field boundary) and a string `"1"` never matches a
number `1`. Both the source read and the post-pull re-read use vox_sqlite's numeric-coercing
`query`/`single` (native `Database.Select` stringifies numerics), so signatures are stable.

**Fast-follow — `detect="timestamp"`:** for large/hot tables, an `updated_at` column +
trigger on the *local* table plus a cursor read (`WHERE updated_at > cursor`) reads only
changed rows — the same mechanism the pull side already uses on Postgres. It is invasive
(mutates the user's schema), so it earns its way in per-table, after the simple core is
in-engine-validated. `detect.lua` is written behind a small interface so this slots in
without touching `mirror.lua`.

## Loop suppression

A row pulled from Postgres and written to SQLite must not be re-pushed as a "local change"
next tick (infinite echo). After a pull write, the mirror re-reads the row and stores its
signature in `_voxmirror_meta`; the next push diff then sees it as unchanged. Even if a
signature mismatched, the worst case is one redundant *idempotent* upsert of an identical
value — never an echo of differing values — so the design is robust.

## Conflict resolution

For `twoway`, the tick **pulls before it pushes**. If a row changed on both sides in one
window, the pull applies the external value locally (and updates the signature), so the push
skips it — **external-wins**, which matches "the GUI edit was intentional." Field-level merge
is out of scope in v1.

## Cross-package boundary

- **vox_sqlite** exports are synchronous and return plain data — they cross the export
  boundary fine (that is vox_sqlite's whole design). The mirror calls them directly. It
  must **never** open the `.db` itself (HELIX opens it exclusively; vox_sqlite owns it).
- **vox_postgres** is async over HTTP. A callback handed into an export is stripped and a
  blocked export never sees the HTTP completion, so the mirror uses the `begin*`/`poll`
  service layer (`beginSelect`/`beginUpsert`/`beginDelete` + an await loop) — plain-data
  handles that cross cleanly. All Postgres access runs inside the tick's coroutine.

## Failure modes

- **Network down:** push/pull skip the tick and retry; local is unaffected (source of truth).
  A failed push batch is not marked synced, so it retries.
- **Initial sync:** the first tick sees every row as new (empty meta) → pushes all, batched.
- **Schema drift:** a missing column is simply absent from the row and skipped; the mirror
  never crashes on it (vox_sqlite's API is never-raise).

## Re-verify on HELIX / vox_* updates

- The push upsert depends on `vox-pg-write` v0.4.0's `op=upsert` — confirm it's deployed.
- If a future HELIX build transmits POST bodies, vox_postgres writes may move off the edge
  function; the mirror is unaffected (it calls vox_postgres's API, not HTTP directly).
- The `_numscalar` numeric-coercion in vox_sqlite is load-bearing for stable signatures —
  see vox_sqlite's `tech.md`.
