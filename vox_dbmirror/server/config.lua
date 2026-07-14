-- vox_dbmirror — configuration (SERVER-ONLY by design).
--
-- This resource keeps selected local vox_sqlite tables in sync with an external
-- Postgres (via vox_postgres / Supabase) so the data is viewable + editable in a GUI
-- (the Supabase table editor), backed up off-box, and readable by a website/dashboard.
--
-- ─────────────────────────── SECURITY (read this) ───────────────────────────
-- * SERVER-ONLY. There is no client script and no client surface. Nothing here is
--   ever exposed to game clients.
-- * The per-table `columns` list is a SECURITY CONTROL, not just a projection: ONLY
--   listed columns are ever mirrored — out (push) or in (pull). Never list secrets,
--   password/hash columns, tokens, licence identifiers, or PII.
-- * Data PULLED from Postgres is UNTRUSTED. Anyone who can write the external table
--   (a compromised key, a mis-scoped RLS policy, a rogue admin) could inject values.
--   On pull, vox_dbmirror applies ONLY the whitelisted columns, ONLY scalar values,
--   and binds every value as a parameter (never as SQL). Add a per-table `validate`
--   hook (below) for range/enum checks on high-value columns (e.g. money).
-- * Credentials live in vox_postgres's own server-only config + the edge-function
--   environment — NEVER here, never in Lua.

VoxDbMirrorConfig = {
    -- Master switch. false = the resource loads but does nothing.
    Enabled = true,

    -- Seconds between sync ticks. Each tick pushes local changes out and (for
    -- `twoway` tables) pulls external changes in. Keep it modest — this is a
    -- background mirror, not a hot path.
    Interval = 15,

    -- Max rows per push/pull batch. Bulk writes ride the edge-function query
    -- string, so keep batches modest. Large tables are paginated across ticks.
    BatchSize = 50,

    -- Console logging of each tick's activity (Verbose-gated, like the other vox_* resources).
    Verbose = true,

    -- ─────────────────────────────── Tables ────────────────────────────────
    -- Unlisted tables are NEVER synced. Default mode is `oneway` (safe: mirror OUT
    -- only, ignore external edits). Only opt a table into `twoway` when you WANT the
    -- external GUI edit to flow back into the game — and only for admin/reference data.
    --
    -- Per-table fields:
    --   mode      = "oneway" | "twoway"   (default "oneway")
    --   pk        = "<primary key column>"   (REQUIRED — must match on both sides)
    --   columns   = { "col", ... }        (whitelist; the ONLY columns mirrored)
    --   syncDeletes = true|false          (push: local row deleted -> delete external too. Default false — safe.)
    --   validate  = function(data) ... end (optional; return false to REJECT a pulled row. Untrusted-ingest guard.)
    --
    -- ⚠ TWO-WAY IS ONLY SAFE FOR ADMIN / REFERENCE DATA (jobs, prices, MDT reports,
    --   bans). NEVER make a live-player-hot-state table (inventory/money while online)
    --   `twoway` — the game is authoritative there; editing a live row is a footgun
    --   even in FiveM/Heidi. Mirror those `oneway` (view-only externally).
    --
    -- ⚠ Each mirrored table must ALSO be added to the vox-pg-write edge function's
    --   `ALLOWED` map (its write-authorization boundary) and get an `updated_at`
    --   column + trigger on the Postgres side (twoway needs it for the pull cursor).
    --   See sql/setup_supabase.sql and the README.
    Tables = {
        -- Examples (commented out — a fresh install syncs NOTHING until you opt in):
        --
        -- jobs = {
        --     mode = "twoway", pk = "name",
        --     columns = { "label", "salary", "grades" },
        -- },
        --
        -- mdt_reports = {
        --     mode = "twoway", pk = "id",
        --     columns = { "title", "officer", "status", "notes" },
        -- },
        --
        -- player_data = {                       -- view-only externally (live hot-state)
        --     mode = "oneway", pk = "citizenid",
        --     columns = { "name", "job", "cash" },
        --     validate = function(data)         -- example range guard on pull (twoway only)
        --         if data.cash and (data.cash < 0 or data.cash > 1e9) then return false end
        --         return true
        --     end,
        -- },
    },
}
