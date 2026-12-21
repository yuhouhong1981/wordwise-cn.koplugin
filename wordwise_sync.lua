--[[
wordwise_sync.lua -- v3.2.0
One-file export / import-merge of ALL of the reader's personal data, so several
Kindle devices can be kept in sync.

Everything lives in the single portable file wordwise_userdata.lua (WW_DIR):
  * wordwise_known_words         取消注释 / 已认识  (lemma -> true)
  * wordwise_forced_words        强制显示          (lemma -> true)
  * wordwise_corrections         更正释义(全部写法) (lemma -> gloss)
  * wordwise_corrections_surface 更正释义(单写法)   (word  -> gloss)
  * wordwise_ai_cache            AI 语境义缓存      (book+word+sentence-hash -> gloss / KEEP / SKIP)

EXPORT writes these five tables into one human-readable JSON file
(WORDWISE_SYNC_FILE) that the reader copies between devices.
IMPORT reads that file and MERGES it into the local tables:
  - set tables merge as a union (import wins on a conflicting key),
  - known/forced are kept mutually exclusive (import wins for that lemma),
  - the AI cache merges by key (import wins), so identical books/sentences
    share their cached sense and no device's work is lost.

No data is deleted on import; it is additive + import-wins. Safe to re-run
(idempotent): importing the same file twice yields the same tables.
]]

local M = {}

-- v3.2.1 fix: DataStorage must be required in THIS module's own scope. Lua
-- modules do not share locals with main.lua, so relying on main's require here
-- made `require("wordwise_sync")` throw at load time ("attempt to index a nil
-- value (global 'DataStorage')") and the whole plugin failed to register.
local DataStorage = require("datastorage")

local DATA_DIR = DataStorage:getDataDir() .. "/wordwise"
local USERDATA_FILE = DATA_DIR .. "/wordwise_userdata.lua"
local SYNC_FILE = DATA_DIR .. "/wordwise_sync.json"
local FORMAT_VERSION = 1

local lfs = require("libs/libkoreader-lfs")
local LuaSettings = require("luasettings")

-- Which userdata keys participate in sync, and their kind.
local KEYS = {
    { key = "wordwise_known_words",          kind = "set" },
    { key = "wordwise_forced_words",         kind = "set" },
    { key = "wordwise_corrections",          kind = "map" },
    { key = "wordwise_corrections_surface",  kind = "map" },
    { key = "wordwise_ai_cache",             kind = "map" },
}

local function ensureDir()
    if lfs and not lfs.attributes(DATA_DIR) then pcall(lfs.mkdir, DATA_DIR) end
end

local function openUserdata()
    ensureDir()
    return LuaSettings:open(USERDATA_FILE)
end

function M.syncFilePath()
    return SYNC_FILE
end

local function asTable(v)
    return (type(v) == "table") and v or {}
end

-- Count entries in a table (pairs).
local function count(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

-- Snapshot the five local tables into a plain table.
function M.collect()
    local ud = openUserdata()
    local out = {}
    for _, spec in ipairs(KEYS) do
        out[spec.key] = asTable(ud:readSetting(spec.key))
    end
    return out
end

-- How many local records, per key (for the menu status line).
function M.localCounts()
    local data = M.collect()
    local counts = {}
    for _, spec in ipairs(KEYS) do
        counts[spec.key] = count(data[spec.key])
    end
    return counts
end

-- EXPORT: write the five tables to the single portable JSON file.
-- Returns ok, message (message is user-facing, already localized by caller
-- where possible -- here it is a neutral status string).
function M.export()
    local ok_json, json = pcall(require, "json")
    if not (ok_json and json) then return false, "json module unavailable" end
    local data = M.collect()
    local payload = {
        format = "wordwise_sync",
        version = FORMAT_VERSION,
        exported_at = os.date("%Y-%m-%d %H:%M:%S"),
        plugin = "LanguageWise / 语言释义标注",
        data = data,
    }
    local ok_enc, s = pcall(json.encode, payload)
    if not ok_enc then return false, "encode failed: " .. tostring(s) end
    ensureDir()
    local f = io.open(SYNC_FILE, "w")
    if not f then return false, "cannot write " .. SYNC_FILE end
    f:write(s)
    f:close()
    local total = 0
    for _, spec in ipairs(KEYS) do total = total + count(data[spec.key]) end
    return true, total
end

-- Read + decode the export file. Returns ok, payload_or_error.
function M.readFile()
    local f = io.open(SYNC_FILE, "r")
    if not f then return false, "no file: " .. SYNC_FILE end
    local s = f:read("*a")
    f:close()
    if not s or s == "" then return false, "empty file" end
    local ok_json, json = pcall(require, "json")
    if not (ok_json and json) then return false, "json module unavailable" end
    local ok_dec, payload = pcall(json.decode, s)
    if not ok_dec or type(payload) ~= "table" then return false, "bad json" end
    if payload.format ~= "wordwise_sync" then return false, "not a wordwise sync file" end
    if type(payload.data) ~= "table" then return false, "no data section" end
    return true, payload
end

-- Inspect a file WITHOUT importing (for a pre-import summary).
-- Returns ok, per-key incoming counts table (or error string).
function M.inspect()
    local ok, payload = M.readFile()
    if not ok then return false, payload end
    local counts = {}
    for _, spec in ipairs(KEYS) do
        counts[spec.key] = count(asTable(payload.data[spec.key]))
    end
    counts.exported_at = payload.exported_at or ""
    counts.version = payload.version or 0
    return true, counts
end

-- Map merge: union, import wins on a conflicting key.
local function mergeMap(local_t, incoming_t)
    local out = {}
    for k, v in pairs(local_t) do out[k] = v end
    for k, v in pairs(incoming_t) do out[k] = v end  -- import wins
    return out
end

-- IMPORT + MERGE. Returns ok, summary_table (per-key incoming counts) or error.
-- Never deletes local data. known/forced kept mutually exclusive, import wins.
function M.importMerge()
    local ok, payload = M.readFile()
    if not ok then return false, payload end

    local ud = openUserdata()
    local incoming = payload.data
    local added = {}
    local total = 0

    -- Load all five local tables first.
    local loc = {}
    for _, spec in ipairs(KEYS) do
        loc[spec.key] = asTable(ud:readSetting(spec.key))
    end

    -- Maps first (corrections, ai cache): union, import wins.
    for _, spec in ipairs(KEYS) do
        if spec.kind == "map" then
            local inc = asTable(incoming[spec.key])
            local merged = mergeMap(loc[spec.key], inc)
            ud:saveSetting(spec.key, merged)
            added[spec.key] = count(inc)
            total = total + count(inc)
        end
    end

    -- Sets: known / forced, union with import wins + mutual exclusion.
    local known_inc = asTable(incoming["wordwise_known_words"])
    local forced_inc = asTable(incoming["wordwise_forced_words"])
    local known_loc = loc["wordwise_known_words"]
    local forced_loc = loc["wordwise_forced_words"]

    local known = {}
    for k, v in pairs(known_loc) do if v then known[k] = true end end
    local forced = {}
    for k, v in pairs(forced_loc) do if v then forced[k] = true end end
    for k, v in pairs(known_inc) do if v then known[k] = true end end
    for k, v in pairs(forced_inc) do if v then forced[k] = true end end

    -- Resolve conflicts, import wins: for each lemma, decide by the incoming
    -- file. If the file says known -> forced off; says forced -> known off.
    -- If it says neither, keep whatever the local state was (already unioned).
    for k in pairs(known) do
        if forced[k] then
            if forced_inc[k] and not known_inc[k] then
                known[k] = nil          -- incoming says forced
            elseif known_inc[k] and not forced_inc[k] then
                forced[k] = nil         -- incoming says known
            else
                -- both or neither in incoming: local had both (rare) -> known wins
                forced[k] = nil
            end
        end
    end

    ud:saveSetting("wordwise_known_words", known)
    ud:saveSetting("wordwise_forced_words", forced)
    added["wordwise_known_words"] = count(known_inc)
    added["wordwise_forced_words"] = count(forced_inc)
    total = total + count(known_inc) + count(forced_inc)

    ud:flush()
    added.total = total
    added.exported_at = payload.exported_at or ""
    return true, added
end

return M
