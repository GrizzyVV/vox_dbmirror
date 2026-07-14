-- vox_dbmirror — Supabase (Postgres) setup.
--
-- Run this in the Supabase SQL editor (or via `supabase db` / a migration) ONCE per
-- project, then repeat the per-table block for each table you mirror.
--
-- What it does:
--   1. A reusable trigger function that stamps `updated_at = now()` on every write.
--   2. Per mirrored table: an `updated_at` column + the trigger + an index. The
--      `twoway` PULL reads `WHERE updated_at > <cursor>`, so this column is REQUIRED
--      for any table you pull (twoway). Push-only (oneway) tables do not need it, but
--      it is harmless to add.
--
-- SECURITY REMINDERS (do not skip):
--   * Also add each mirrored table to the vox-pg-write edge function's `ALLOWED` map
--     (its writable columns + pk) — that is the write-authorization boundary.
--   * Set TIGHT RLS. Never ship a blanket `anon` read/write policy in production.
--     The website should read via scoped policies; writes go through auth or an edge
--     function. The examples below are a STARTING POINT, not production policy.
--   * Never mirror secret/PII columns (enforce this in the vox_dbmirror `columns`
--     whitelist AND by not creating those columns here if the table is mirror-only).

-- ── 1. reusable updated_at trigger function ──────────────────────────────────
create or replace function vox_set_updated_at()
returns trigger
language plpgsql
as $$
begin
    new.updated_at = now();
    return new;
end;
$$;

-- ── 2. per-table block — COPY + rename `jobs` for each mirrored table ─────────
-- Example: a `jobs` reference table (twoway). Adjust columns to your schema.
create table if not exists public.jobs (
    name       text primary key,
    label      text,
    salary     integer,
    grades     jsonb,
    updated_at timestamptz not null default now()
);

-- If the table already exists, just add the column instead of the create above:
-- alter table public.jobs add column if not exists updated_at timestamptz not null default now();

-- the trigger (fires on every insert/update)
drop trigger if exists jobs_set_updated_at on public.jobs;
create trigger jobs_set_updated_at
    before insert or update on public.jobs
    for each row execute function vox_set_updated_at();

-- index the cursor column (the pull filters/sorts on it)
create index if not exists jobs_updated_at_idx on public.jobs (updated_at);

-- RLS: enable and scope. Example below allows READ to the anon role (for a public
-- dashboard) and NO anon writes (writes come from the game via the edge function,
-- which uses the service_role key and bypasses RLS). Tighten to your needs.
alter table public.jobs enable row level security;
drop policy if exists jobs_read on public.jobs;
create policy jobs_read on public.jobs for select to anon using (true);
-- (intentionally NO anon insert/update/delete policy — external writes are edge-fn only)

-- ── repeat block for the next table (e.g. mdt_reports) ────────────────────────
-- create table if not exists public.mdt_reports ( id bigint primary key, title text,
--   officer text, status text, notes text, updated_at timestamptz not null default now() );
-- drop trigger if exists mdt_reports_set_updated_at on public.mdt_reports;
-- create trigger mdt_reports_set_updated_at before insert or update on public.mdt_reports
--   for each row execute function vox_set_updated_at();
-- create index if not exists mdt_reports_updated_at_idx on public.mdt_reports (updated_at);
-- alter table public.mdt_reports enable row level security;
-- create policy mdt_reports_read on public.mdt_reports for select to anon using (true);
