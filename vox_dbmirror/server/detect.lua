-- vox_dbmirror — change detection (v1: shadow-signature).
--
-- STRATEGY (v1): non-invasive shadow signatures. We NEVER alter a user's table
-- (no added columns, no triggers). Each tick we read the whitelisted columns of a
-- flagged table and compare a per-row signature to the last-synced signature stored
-- in the mirror-owned `_voxmirror_meta`. Changed/new rows are pushed; rows that
-- vanished are (optionally) deleted. Cost: a full read of each flagged table per
-- tick — cheap for admin/reference data (the two-way core), heavier for large
-- tables. A future `detect="timestamp"` mode (updated_at column + trigger, cursor
-- read) is the scale path for large/hot tables; this module is written behind a
-- small interface so that slots in without touching mirror.lua.
--
-- Interface consumed by mirror.lua:
--   detect.rowSignature(row, cfg)            -> string
--   detect.diff(sourceRows, metaMap, cfg)    -> { upserts = {{pkval,row,sig}}, deletes = {pkval} }

local M = _G.VoxDbMirror
local D = {}

-- Canonical, collision-safe signature of a row's WHITELISTED column values, in
-- config order. Length-prefixed + type-tagged so no value can forge a field
-- boundary and a string "1" never matches a number 1.
function D.rowSignature(row, cfg)
    local parts = {}
    for i, c in ipairs(cfg.columns) do
        local v = row[c]
        local tag
        if v == nil then
            tag = 'N'
        elseif type(v) == 'boolean' then
            tag = v and 'B1' or 'B0'
        else
            local s = tostring(v)
            tag = (type(v) == 'number' and 'n' or 's') .. #s .. ':' .. s
        end
        parts[i] = tag
    end
    return table.concat(parts, '\30')
end

-- Compare a full source read against the stored signatures.
function D.diff(sourceRows, metaMap, cfg)
    local present, upserts, deletes = {}, {}, {}
    for _, row in ipairs(sourceRows or {}) do
        local pkval = tostring(row[cfg.pk])
        present[pkval] = true
        local sig = D.rowSignature(row, cfg)
        if metaMap[pkval] ~= sig then
            upserts[#upserts + 1] = { pkval = pkval, row = row, sig = sig }
        end
    end
    for pkval in pairs(metaMap) do
        if not present[pkval] then deletes[#deletes + 1] = pkval end
    end
    return { upserts = upserts, deletes = deletes }
end

M.detect = D
return D
