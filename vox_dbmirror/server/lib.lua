-- vox_dbmirror — shared helpers (identifier safety, ingest validation, logging).
--
-- Exposes a package-local global `VoxDbMirror` table that the other server files
-- extend and read (HELIX packages share a Lua state across their own files).

local C = VoxDbMirrorConfig or {}
local VERBOSE = C.Verbose ~= false

local M = { config = C }

function M.log(...) if VERBOSE then print('[vox_dbmirror]', ...) end end
function M.warn(...) print('[vox_dbmirror] WARN:', ...) end

-- SQL identifiers (table/column names) can never be parameterised — they are
-- interpolated. Every name that touches SQL is validated against this, so a
-- mis-configured or hostile name can't inject. VALUES are always bound as `?`.
function M.validIdent(name)
    return type(name) == 'string' and name:match('^[A-Za-z_][A-Za-z0-9_]*$') ~= nil
end

-- A value is safe to mirror only if it is a scalar. A pulled JSON value that is a
-- table (nested object/array) is rejected — we never write structured/untyped data
-- blindly, and SQLite can't bind a table as a parameter anyway.
function M.isScalar(v)
    local t = type(v)
    return t == 'string' or t == 'number' or t == 'boolean'
end

-- Validate a table config once at boot. Returns cleaned cfg or nil, reason.
function M.validateTableConfig(tbl, cfg)
    if not M.validIdent(tbl) then return nil, 'invalid table name' end
    if type(cfg) ~= 'table' then return nil, 'config not a table' end
    if not M.validIdent(cfg.pk) then return nil, 'missing/invalid pk' end
    if type(cfg.columns) ~= 'table' or #cfg.columns == 0 then return nil, 'columns must be a non-empty list' end
    for _, c in ipairs(cfg.columns) do
        if not M.validIdent(c) then return nil, 'invalid column name: ' .. tostring(c) end
    end
    local mode = cfg.mode or 'oneway'
    if mode ~= 'oneway' and mode ~= 'twoway' then return nil, 'mode must be oneway|twoway' end
    cfg.mode = mode
    return cfg
end

-- ─────────────────────── UNTRUSTED-INGEST VALIDATION ────────────────────────
-- The #1 security surface. A row PULLED from Postgres is untrusted. Reduce it to
-- ONLY { pk + whitelisted columns }, all scalar, then optionally run the caller's
-- range/enum hook. Returns cleaned data (ready for a parameter-bound upsert) or
-- nil, reason. Any extra column an attacker adds is silently dropped.
function M.cleanPulledRow(row, cfg)
    if type(row) ~= 'table' then return nil, 'row not a table' end
    local pkVal = row[cfg.pk]
    if pkVal == nil then return nil, 'missing pk' end
    if not M.isScalar(pkVal) then return nil, 'non-scalar pk' end

    local data = { [cfg.pk] = pkVal }
    for _, col in ipairs(cfg.columns) do
        local v = row[col]
        if v ~= nil then
            if not M.isScalar(v) then return nil, 'non-scalar column: ' .. col end
            data[col] = v
        end
    end

    if type(cfg.validate) == 'function' then
        local ok, res = pcall(cfg.validate, data)
        if not ok then return nil, 'validate hook errored: ' .. tostring(res) end
        if res == false then return nil, 'rejected by validate hook' end
    end
    return data
end

-- Split an array into chunks of at most n.
function M.chunk(arr, n)
    local out, cur = {}, {}
    for i = 1, #arr do
        cur[#cur + 1] = arr[i]
        if #cur >= n then out[#out + 1] = cur; cur = {} end
    end
    if #cur > 0 then out[#out + 1] = cur end
    return out
end

_G.VoxDbMirror = M
return M
