-- vox_dbmirror — data access to both stores.
--
-- LOCAL  (vox_sqlite)  — the source of truth for the hot path. We NEVER open the .db
--                        ourselves (HELIX opens it exclusively; vox_sqlite owns the
--                        single connection) — everything goes through its exports,
--                        which are synchronous and cross the package boundary fine.
-- EXTERNAL (vox_postgres) — reached over HTTP, so it is ASYNC and cross-package: we
--                        use the begin*/poll service layer (a callback handed into an
--                        export is stripped; a blocked export never sees the HTTP
--                        completion). Every pg call here runs inside a coroutine.

local M = _G.VoxDbMirror
local EPOCH = '1970-01-01T00:00:00Z'

local function sq()  return exports['vox_sqlite'] end
local function pg()  return exports['vox_postgres'] end

local S = {}   -- assigned to M.store at the bottom

-- ── readiness ───────────────────────────────────────────────────────────────
function S.sqliteReady()
    local ok, r = pcall(function() return sq():IsReady() end)
    return ok and r == true
end
function S.pgReady()
    local ok, r = pcall(function() return pg():isReady() end)
    return ok and r == true
end

-- ── infra schema (mirror-owned; never touches user tables) ───────────────────
-- Two mirror-owned tables. Leading-underscore names pass vox_sqlite's ident guard.
function S.ensureSchema()
    sq():Execute([[CREATE TABLE IF NOT EXISTS _voxmirror_meta (
        tbl   TEXT NOT NULL,
        pkval TEXT NOT NULL,
        sig   TEXT NOT NULL,
        PRIMARY KEY (tbl, pkval)
    )]], {})
    sq():Execute([[CREATE TABLE IF NOT EXISTS _voxmirror_cursor (
        tbl       TEXT PRIMARY KEY,
        last_pull TEXT NOT NULL
    )]], {})
end

-- ── shadow signatures (change detection state) ───────────────────────────────
-- Returns { [pkvalStr] = sig } for a table (all TEXT columns — no numeric coercion needed).
function S.metaScan(tbl)
    local out = {}
    local rows = sq():Query('SELECT pkval, sig FROM _voxmirror_meta WHERE tbl = ?', { tbl })
    for _, r in ipairs(rows or {}) do out[tostring(r.pkval)] = r.sig end
    return out
end
function S.metaSet(tbl, pkval, sig)
    return sq():Upsert('_voxmirror_meta', { 'tbl', 'pkval' },
        { tbl = tbl, pkval = tostring(pkval), sig = sig })
end
function S.metaDel(tbl, pkval)
    return sq():Execute('DELETE FROM _voxmirror_meta WHERE tbl = ? AND pkval = ?', { tbl, tostring(pkval) })
end

-- ── pull cursor ──────────────────────────────────────────────────────────────
function S.cursorGet(tbl)
    local v = sq():Scalar('SELECT last_pull FROM _voxmirror_cursor WHERE tbl = ?', { tbl })
    return v or EPOCH
end
function S.cursorSet(tbl, ts)
    return sq():Upsert('_voxmirror_cursor', { 'tbl' }, { tbl = tbl, last_pull = tostring(ts) })
end

-- ── source (local user table) reads ──────────────────────────────────────────
-- Build a safe "pk, col1, col2" list. All names are validated identifiers (checked at
-- boot in validateTableConfig, re-guarded here) — values are never interpolated.
local function colList(pkcol, cols)
    local seen, parts = { [pkcol] = true }, { pkcol }
    for _, c in ipairs(cols) do
        if not seen[c] then seen[c] = true; parts[#parts + 1] = c end
    end
    return table.concat(parts, ', ')
end

-- Full-table read of pk + whitelisted columns (lowercase `query` => numerics coerced
-- back to numbers, so pushes send typed values and signatures are stable).
function S.readSource(tbl, pkcol, cols)
    return sq():query('SELECT ' .. colList(pkcol, cols) .. ' FROM ' .. tbl) or {}
end
-- Single row by pk (used to recompute a signature after a pull write — loop suppression).
function S.readSourceRow(tbl, pkcol, cols, pkval)
    return sq():single('SELECT ' .. colList(pkcol, cols) .. ' FROM ' .. tbl .. ' WHERE ' .. pkcol .. ' = ?', { pkval })
end

-- ── local write (parameter-bound upsert; injection-safe) ─────────────────────
function S.upsertLocal(tbl, pkcol, data)
    return sq():Upsert(tbl, { pkcol }, data) == true
end

-- ── external (Postgres) async access via begin*/poll ─────────────────────────
function S.pgAwait(handle)
    if type(handle) ~= 'string' then return nil, 'no handle (pg export unavailable)' end
    local r
    repeat Timer.Wait(15); r = pg():poll(handle) until r and r.done
    return r.data, r.err
end
function S.pgBeginSelect(tbl, opts) return pg():beginSelect(tbl, opts) end
function S.pgBeginUpsert(tbl, rows) return pg():beginUpsert(tbl, rows) end
function S.pgBeginDelete(tbl, filters) return pg():beginDelete(tbl, filters) end

M.store = S
M.EPOCH = EPOCH
return S
