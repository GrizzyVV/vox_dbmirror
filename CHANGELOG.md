# Changelog

All notable changes to `vox_dbmirror`. Follows [Semantic Versioning](https://semver.org/).

## [0.1.0] — 2026-07-13

Initial release — a **server-only background mirror** between vox_sqlite (local, source of
truth) and vox_postgres / Supabase (external). Built security-first.

### Added
- **Push** (local → external): each tick, locally-changed rows of flagged tables are
  detected via non-invasive **shadow signatures** (`_voxmirror_meta`, mirror-owned — user
  tables are never altered) and pushed as an idempotent **bulk upsert** through
  vox_postgres (`beginUpsert`). Optional per-table `syncDeletes` propagates local deletions.
- **Pull** (external → local, `twoway` tables only): rows changed since a per-table cursor
  (`updated_at > cursor`, `_voxmirror_cursor`) are read via vox_postgres, **validated as
  untrusted input**, and applied to vox_sqlite with a parameter-bound upsert.
- **Loop suppression:** a pulled row updates its local shadow signature so the next push
  does not echo it back out.
- **Conflict rule:** `twoway` pulls before it pushes → **external-wins** on a row changed
  both sides in one window (documented).
- **Config** (`server/config.lua`, server-only): per-table `mode` (oneway/twoway), `pk`,
  `columns` whitelist (a security control), `syncDeletes`, and a `validate` ingest hook.
- **Exports:** `getStatus()` and `syncNow()`.
- **Supabase setup** (`sql/setup_supabase.sql`): `updated_at` trigger + per-table column /
  index / starting RLS.
- Docs: `README.md`, `docs/developer.md`, `docs/tech.md`.

### Security
- Server-only, no client surface. Credentials stay in vox_postgres / the edge-function env.
- **Untrusted-ingest guard on pull:** only whitelisted, scalar columns applied; pk required;
  non-scalar values and extra columns dropped/rejected; values parameter-bound (never SQL);
  optional per-table `validate` for ranges/enums. (16 offline unit tests cover this path.)
- Two-way restricted (by guidance) to admin/reference data; live hot-state stays oneway.

### Verification status
- ✅ All six Lua files compile (lupa); core logic (signatures, diff, ingest validation,
  config validation, chunking) covered by **16 passing offline unit tests**.
- ⚠ **Owed:** an in-engine run on a booted world against real Supabase (push upsert round-trip,
  twoway pull + loop-suppression, cursor advance). Not yet validated live.

### Limitations
- Shadow-signature detection reads each flagged table fully per tick — heavier on large
  tables; a `detect="timestamp"` fast-follow is planned for large/hot tables.
- Bulk writes ride the edge-function query string (keep `BatchSize` modest).
- No real-time (poll, not websockets); external deletes do not cascade to local rows;
  field-level conflict merge is out of scope.
