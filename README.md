# vox_dbmirror

> Keep selected **vox_sqlite** tables in sync with an external **Postgres** (Supabase) —
> so your server data is viewable + editable in a GUI, backed up off-box, and readable
> by a website / dashboard. Server-side. **v0.1.0** — see [CHANGELOG](CHANGELOG.md).
>
> ⚠ **In-engine validation is owed** for v0.1.0 (code + offline unit tests done; a live
> booted run against real Supabase is pending). Treat it as a reviewed draft until then.

Part of the **vox_\* DB family**:

| Resource | Role |
|---|---|
| [vox_sqlite](https://github.com/GrizzyVV/vox_sqlite) | local store — fast hot path, **source of truth** |
| [vox_postgres](https://github.com/GrizzyVV/vox_postgres) | external store — Supabase / PostgREST |
| **vox_dbmirror** | keeps the two in sync (this resource) |

## What it does

vox_sqlite stays the source of truth for your hot path — the game never waits on
Postgres. In the background, vox_dbmirror:

- **Pushes** locally-changed rows of flagged tables **out** to Postgres (idempotent upsert).
- **Pulls** externally-changed rows **in** for tables you mark `twoway` (e.g. an admin
  edits a job's salary in the Supabase table editor → it flows back into the game).
- Your **website reads Postgres directly** (RLS-scoped); the **game reads SQLite**.

The pitch: keep fast local SQLite, and get Supabase's GUI (a Heidi replacement),
off-box backup, and web/dashboard access **for free** — without changing your hot-path DB.

## Requirements

- **vox_sqlite** and **vox_postgres** installed, loaded, and configured. In `config.json`,
  list them **before** vox_dbmirror.
- A Supabase project (see vox_postgres's setup) with `vox-pg-write` **v0.4.0+** deployed
  (it adds the `upsert` op this resource pushes with).

## Install

1. Drop `vox_dbmirror/` into your resources and add it to `config.json` **after**
   vox_sqlite and vox_postgres.
2. Postgres side: run [`sql/setup_supabase.sql`](sql/setup_supabase.sql) — it adds an
   `updated_at` column + trigger (needed by the `twoway` pull cursor) and sane RLS
   starting policies. Repeat the per-table block for each table you mirror.
3. Edge function: add each mirrored table to the `ALLOWED` map in
   `supabase/functions/vox-pg-write/index.ts` (its writable columns + pk) and redeploy.
   This is the write-authorization boundary.
4. Configure `server/config.lua` (below) and restart.

## Configure (`server/config.lua`)

```lua
VoxDbMirrorConfig = {
    Enabled  = true,
    Interval = 15,     -- seconds between sync ticks
    BatchSize = 50,
    Tables = {
        jobs = {
            mode = "twoway", pk = "name",
            columns = { "label", "salary", "grades" },
        },
        mdt_reports = {
            mode = "twoway", pk = "id",
            columns = { "title", "officer", "status", "notes" },
        },
        player_data = {                     -- view-only externally (live hot-state)
            mode = "oneway", pk = "citizenid",
            columns = { "name", "job", "cash" },
        },
    },
}
```

- **Unlisted tables are never synced.** Default `mode` is `oneway` (safe).
- `columns` is a **whitelist and a security control** — only listed columns ever sync.
- `syncDeletes = true` (per table) also propagates a local row deletion to Postgres. Default off.
- `validate = function(data) ... end` (per table) runs on **pulled** rows — return `false`
  to reject a row (range/enum guard on untrusted external data).

## ⚠ Two-way is for admin / reference data only

Make a table `twoway` only when you want external GUI edits to flow back into the game,
and only for **admin/reference data** — jobs, prices, MDT reports, bans. **Never** make a
live-player-hot-state table (inventory/money while a player is online) `twoway`: the game
is authoritative there and editing a live row is a footgun even in FiveM/Heidi. Mirror
those `oneway` (view-only externally).

## Security model (read `docs/tech.md`)

- **Server-only**, no client surface by design.
- Credentials live in vox_postgres's server config + the edge-function environment —
  never here.
- **Pulled data is untrusted**: only whitelisted, scalar columns are applied, every value
  is parameter-bound (never SQL), and an optional `validate` hook adds range/enum checks.
- **Column scoping** keeps secrets/PII on the box; **tight RLS** on Supabase.

## Status / control exports

```lua
local st = exports['vox_dbmirror']:getStatus()   -- { enabled, interval, tables, stats }
exports['vox_dbmirror']:syncNow()                -- trigger an immediate tick (async)
```

## Conflict & loop handling

- **Loop suppression:** a row pulled from Postgres updates the local shadow signature, so
  the next push sees it as unchanged and never echoes it back out.
- **Conflict (row changed both sides in one window):** for `twoway` tables, **external
  wins** — the pull runs before the push, so the GUI edit lands and the local change is
  superseded. Field-level merge is out of scope in v1.

## Limitations (v1)

- Change detection is **shadow-signature** (a full read of each flagged table per tick):
  cheap for admin/reference tables, heavier for large ones. A `detect="timestamp"` mode
  (updated_at + trigger + cursor) for large/hot tables is a planned fast-follow.
- Bulk writes ride the edge-function query string — keep `BatchSize` modest.
- No real-time (poll, not websockets); external **deletes** do not cascade to local rows.
