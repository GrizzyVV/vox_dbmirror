-- vox_dbmirror — boot: validate config, wait for deps, schedule the sync loop.
--
-- Depends on vox_sqlite (local, source of truth) and vox_postgres (external I/O).
-- Both MUST load before vox_dbmirror in config.json.

local M = _G.VoxDbMirror
local S, Mir = M.store, M.mirror
local C = M.config

-- ── validate the table configs once, up front ────────────────────────────────
M.tables = {}
local count = 0
for tbl, cfg in pairs((C and C.Tables) or {}) do
    local clean, reason = M.validateTableConfig(tbl, cfg)
    if clean then M.tables[tbl] = clean; count = count + 1
    else M.warn(('ignoring table "%s": %s'):format(tostring(tbl), reason)) end
end

-- ── status / manual-trigger exports (read-only surface; no client side) ───────
exports('vox_dbmirror', 'getStatus', function()
    local tbls = {}
    for t, cfg in pairs(M.tables) do tbls[t] = { mode = cfg.mode, syncDeletes = cfg.syncDeletes == true } end
    return { enabled = C.Enabled == true, interval = C.Interval, tables = tbls, stats = Mir.stats }
end)
exports('vox_dbmirror', 'syncNow', function()
    if not (C and C.Enabled) then return false end
    Timer.CreateThread(function() Mir.runOnce() end)   -- async: pg I/O needs a coroutine
    return true
end)

-- ── main loop ─────────────────────────────────────────────────────────────────
if not (C and C.Enabled) then
    M.log('disabled (VoxDbMirrorConfig.Enabled = false)')
    return
end
if count == 0 then
    M.log('no tables configured — idle. Add tables to VoxDbMirrorConfig.Tables to start mirroring.')
    return
end

Timer.CreateThread(function()
    -- wait for both stores (vox_postgres may still be configuring on boot)
    local waited = 0
    while not (S.sqliteReady() and S.pgReady()) do
        if waited == 0 then M.log('waiting for vox_sqlite + vox_postgres to be ready...') end
        waited = waited + 1
        if waited > 120 then   -- ~2 min
            M.warn('vox_sqlite / vox_postgres not ready after 2 min — mirror NOT started. Check both are loaded + configured.')
            return
        end
        Timer.Wait(1000)
    end

    S.ensureSchema()
    M.log(('started — %d table(s), every %ds'):format(count, C.Interval or 15))

    local interval = math.max(1, tonumber(C.Interval) or 15) * 1000
    while true do
        local ok, err = pcall(Mir.runOnce)
        if not ok then M.warn('tick errored: ' .. tostring(err)) end
        Timer.Wait(interval)
    end
end)
