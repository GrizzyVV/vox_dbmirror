# vox_dbmirror — developer guide

Server-side background mirror between **vox_sqlite** (local, source of truth) and
**vox_postgres / Supabase** (external). This doc covers integrating and operating it.

## Mental model

- The **game** always reads/writes **vox_sqlite** as normal. You do not change any game code.
- vox_dbmirror runs a background tick. Per flagged table, per tick:
  1. **(twoway) pull** external changes in → validate → write to SQLite.
  2. **push** local changes out → upsert into Postgres.
- The **website/dashboard** reads **Postgres** directly (RLS-scoped). It never touches SQLite.

You mirror a table by listing it in `VoxDbMirrorConfig.Tables` — nothing else in your
game code changes.

## Setup checklist

1. Install + configure **vox_sqlite** and **vox_postgres**; load both **before**
   vox_dbmirror in `config.json`.
2. Deploy `vox-pg-write` **v0.4.0+** (adds `op=upsert`).
3. For each mirrored table:
   - Add it to the edge function `ALLOWED` map (writable columns + pk), redeploy.
   - Run its block from `sql/setup_supabase.sql` (adds `updated_at` + trigger + index + RLS).
   - Add it to `VoxDbMirrorConfig.Tables`.
4. Restart.

## Table config reference

```lua
<table> = {
    mode        = "oneway" | "twoway",   -- default "oneway"
    pk          = "<pk column>",         -- REQUIRED, same name both sides
    columns     = { "col", ... },        -- whitelist; the ONLY columns mirrored
    syncDeletes = true | false,          -- default false; push a local delete out too
    validate    = function(data) ... end -- optional; return false to reject a pulled row
}
```

- **`oneway`** — mirror OUT only; external edits are ignored (the game is authoritative).
  Use for live/hot data you want *visible* externally (dashboards) but not *editable*.
- **`twoway`** — external edits flow back in. **Admin/reference data only** (jobs, prices,
  MDT, bans). Requires `updated_at` on the Postgres table (the pull cursor).

## Exports

```lua
-- current state + per-table last-tick stats
local status = exports['vox_dbmirror']:getStatus()
--> { enabled = true, interval = 15,
--    tables = { jobs = { mode = "twoway", syncDeletes = false }, ... },
--    stats  = { jobs = { pushed=.., pulled=.., deleted=.., rejected=.., failed=.. } } }

-- trigger an immediate sync tick (runs async; returns true if enabled)
exports['vox_dbmirror']:syncNow()
```

## How change detection works (v1: shadow signatures)

The mirror keeps a `_voxmirror_meta(tbl, pkval, sig)` table **it owns** — your tables are
never altered. Each tick it reads the whitelisted columns of a flagged table and compares a
per-row signature to the stored one; changed/new rows push, vanished rows (optionally)
delete. A pulled row updates its own signature, which is how the push avoids echoing it
back (loop suppression).

This is **non-invasive and simple**, ideal for the admin/reference tables that two-way
sync targets. It reads each flagged table fully per tick, so it is heavier on very large
tables — a `detect="timestamp"` mode (an `updated_at` column + trigger + cursor read, like
the pull side) is planned for large/hot tables.

## Operational notes

- The tick is sequential and cooperative (one table, then the next; each Postgres call
  awaited). It will not stampede your DB.
- A failed push batch is **not** marked synced — it retries next tick.
- A pulled row that fails validation is **logged and skipped**, and the cursor still
  advances past it (so a malformed/hostile row can't spin the puller). It re-appears only
  if it is updated again externally.
- Everything is `Verbose`-gated logging under `[vox_dbmirror]`.

## Troubleshooting

- *"no tables configured — idle"* → `VoxDbMirrorConfig.Tables` is empty.
- *"not ready after 2 min"* → vox_sqlite/vox_postgres didn't come up or aren't configured
  (check load order + their configs).
- Pull returns nothing but you edited a row → confirm the table has `updated_at` + the
  trigger (the cursor filters on it), and that it's in the edge-fn `ALLOWED` map + `columns`.
- Push does nothing → confirm the table is in the edge-fn `ALLOWED` map with the pushed
  columns + pk (the edge fn drops non-allowed columns).
