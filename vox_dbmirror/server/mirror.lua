-- vox_dbmirror — sync orchestration (push local->external, pull external->local).
--
-- Ordering per table each tick:
--   1. PULL first (twoway only) — external edits land locally and update the shadow
--      signature, so step 2 won't re-push them. This is what makes the documented
--      conflict rule "external-wins on a twoway row" hold.
--   2. PUSH — genuinely local-only changes go out (idempotent upsert on the pk).
--
-- vox_sqlite calls are synchronous. vox_postgres calls are async and MUST run inside
-- a coroutine (the tick runs inside Timer.CreateThread — see main.lua).

local M = _G.VoxDbMirror
local S = M.store
local D = M.detect
local Mir = { stats = {} }

-- ── PUSH: local changes -> external (upsert), plus optional delete propagation ──
local function pushTable(tbl, cfg)
    local rows = S.readSource(tbl, cfg.pk, cfg.columns)
    local meta = S.metaScan(tbl)
    local d = D.diff(rows, meta, cfg)

    local pushed, deleted, failed = 0, 0, 0
    local batchSize = M.config.BatchSize or 50

    -- upserts (batched; only mark synced on a successful batch so a failure retries)
    for _, batch in ipairs(M.chunk(d.upserts, batchSize)) do
        local payloads = {}
        for i, e in ipairs(batch) do payloads[i] = e.row end
        local res, err = S.pgAwait(S.pgBeginUpsert(tbl, payloads))
        if err or (type(res) == 'table' and res.ok == false) then
            failed = failed + #batch
            M.warn(('push %s: upsert batch failed (%s)'):format(tbl, tostring(err or (res and res.error))))
        else
            for _, e in ipairs(batch) do S.metaSet(tbl, e.pkval, e.sig); pushed = pushed + 1 end
        end
    end

    -- deletes (opt-in per table; a local delete removes the external row too)
    if cfg.syncDeletes then
        for _, pkval in ipairs(d.deletes) do
            local res, err = S.pgAwait(S.pgBeginDelete(tbl, { { 'eq', cfg.pk, pkval } }))
            if err or (type(res) == 'table' and res.ok == false) then
                M.warn(('push %s: delete %s failed (%s)'):format(tbl, pkval, tostring(err or (res and res.error))))
            else
                S.metaDel(tbl, pkval); deleted = deleted + 1
            end
        end
    end

    return pushed, deleted, failed
end

-- ── PULL: external changes -> local (twoway only). UNTRUSTED INGEST. ───────────
local function pullTable(tbl, cfg)
    local cursor = S.cursorGet(tbl)

    -- select pk + whitelisted columns + updated_at (the pull cursor column)
    local selParts, seen = { cfg.pk }, { [cfg.pk] = true }
    for _, c in ipairs(cfg.columns) do if not seen[c] then seen[c] = true; selParts[#selParts + 1] = c end end
    selParts[#selParts + 1] = 'updated_at'
    local opts = {
        select  = table.concat(selParts, ','),
        filters = { { 'gt', 'updated_at', cursor } },
        order   = { 'updated_at', 'asc' },
        limit   = M.config.BatchSize or 50,
    }

    local rows, err = S.pgAwait(S.pgBeginSelect(tbl, opts))
    if err then M.warn(('pull %s: select failed (%s)'):format(tbl, tostring(err))); return 0, 0 end
    if type(rows) ~= 'table' then return 0, 0 end

    local applied, rejected, maxTs = 0, 0, cursor
    for _, row in ipairs(rows) do
        local ts = row.updated_at
        local data, reason = M.cleanPulledRow(row, cfg)   -- whitelist + scalar + validate hook
        if data then
            if S.upsertLocal(tbl, cfg.pk, data) then
                applied = applied + 1
                -- loop suppression: store the signature of what now sits locally so the
                -- next push sees "unchanged" and does not echo this row back out.
                local reread = S.readSourceRow(tbl, cfg.pk, cfg.columns, data[cfg.pk])
                if reread then S.metaSet(tbl, tostring(data[cfg.pk]), D.rowSignature(reread, cfg)) end
            else
                M.warn(('pull %s: local write failed for pk=%s'):format(tbl, tostring(data[cfg.pk])))
            end
        else
            rejected = rejected + 1
            M.warn(('pull %s: rejected a row (%s)'):format(tbl, tostring(reason)))
        end
        -- advance the cursor past every processed row (incl. rejected) so a bad row
        -- can't spin the puller forever; ISO-8601 UTC compares correctly as strings.
        if type(ts) == 'string' and ts > maxTs then maxTs = ts end
    end
    if maxTs ~= cursor then S.cursorSet(tbl, maxTs) end
    return applied, rejected
end

-- ── one full pass over all configured tables ──────────────────────────────────
function Mir.runOnce()
    for tbl, cfg in pairs(M.tables or {}) do
        local ok, err = pcall(function()
            local st = { pushed = 0, deleted = 0, failed = 0, pulled = 0, rejected = 0 }
            if cfg.mode == 'twoway' then
                st.pulled, st.rejected = pullTable(tbl, cfg)
            end
            st.pushed, st.deleted, st.failed = pushTable(tbl, cfg)
            Mir.stats[tbl] = st
            if st.pushed + st.deleted + st.pulled + st.rejected + st.failed > 0 then
                M.log(('%s: +%d ~%d(pull) -%d del %d rejected %d failed')
                    :format(tbl, st.pushed, st.pulled, st.deleted, st.rejected, st.failed))
            end
        end)
        if not ok then M.warn(('table %s tick errored: %s'):format(tbl, tostring(err))) end
    end
end

M.mirror = Mir
return Mir
