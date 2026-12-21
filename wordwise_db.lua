-- Word Wise data layer.
--
-- The plugin is dictionary-agnostic: it reads a single canonical SQLite schema
-- and does not care how the database was produced. Ship nothing; the user
-- supplies a database at <data>/wordwise/ (see build_wordwise_db.py, which can
-- derive one from a Kindle WordWise.kll dictionary for personal use, or any
-- other source rebuilt into the same shape).
--
-- Canonical schema:
--   entries(word TEXT PRIMARY KEY COLLATE NOCASE,
--           short_def TEXT NOT NULL,
--           difficulty INTEGER NOT NULL,   -- 1 rarest .. 5 most common
--           pos TEXT)
--
-- A word is glossed when its rank <= the user's chosen "word count" N, i.e.
-- among the N rarest words in the dictionary (rank 1 = rarest). We also return
-- difficulty for backwards compatibility, but filtering is by rank.
-- Databases without a rank column fall back to difficulty-derived ranks.
local SQ3 = require("lua-ljsqlite3/init")
local logger = require("logger")

local LOOKUP_SQL = "SELECT short_def, difficulty, rank FROM entries WHERE word = ?1 LIMIT 1;"
local LOOKUP_SQL_NORANK = "SELECT short_def, difficulty, 0 AS rank FROM entries WHERE word = ?1 LIMIT 1;"
-- v2.7.19: optional form->base table (merged from WordGloss's inflection map).
-- Lets us resolve inflections the suffix rules don't cover (e.g. happier->happy,
-- was->be). Resolving to the BASE keeps entry.key = base, so all lemma-keyed
-- features (known/forced/corrections/AI verdict cache) stay consistent.
local FORM_SQL = "SELECT base FROM form WHERE form = ?1 LIMIT 1;"

local WordWiseDB = {}
WordWiseDB.__index = WordWiseDB

-- Glosses are shown in full, untrimmed -- just tidy surrounding whitespace.
local function shorten(def)
    if not def or def == "" then return nil end
    def = def:gsub("^%s+", ""):gsub("%s+$", "")
    if def == "" then return nil end
    return def
end

-- Common nouns/adjectives that happen to end in a stripped suffix but are NOT
-- inflected forms of something else -- de-inflecting them risks landing on an
-- unrelated real dictionary word (e.g. morning -> morn, an archaic word that
-- happens to be defined as "morning", making morning look like it defines
-- itself; passing -> passe, an unrelated word meaning "no longer fashionable").
-- Over-generation is normally harmless since candidates must resolve to a real
-- entry, but these specific collisions are real entries, so it isn't.
local NO_DEINFLECT = {
    morning = true, evening = true, passing = true,
}

-- Bare -ing stems that ARE real dictionary words but are the WRONG lemma when
-- reached by de-inflection: the -ing form's true base is the stem..e variant.
-- Candidates are tried bare-stem-first, so without this the lookup stops at the
-- wrong entry: fading -> fad "时尚" (should be fade "褪色"), writing -> writ
-- "令状" (should be write), hating -> hat "帽子" (should be hate). Listing a
-- stem here skips the bare form so stem..e is tried instead. The plain word
-- itself (fad/writ/hat) and non-ing suffixes are unaffected.
local DEINFLECT_BLOCK_STEM = {
    fad  = true,   -- fading  -> fade  (褪色), not fad (时尚)
    writ = true,   -- writing -> write (书写), not writ (令状)
    hat  = true,   -- hating  -> hate  (憎恨), not hat (帽子)
}

-- A handful of shipped-DB entries carry a WRONG Chinese gloss: the sense was
-- mis-associated at dictionary-build time (e.g. bursting was glossed with
-- eager's "充满的；渴望的", competing with conflicting's "相互矛盾的").
-- Correct them at lookup time by matching the lemma key. Easy to extend: just
-- add more `key = "correct gloss"` lines. Rank/difficulty are left untouched.
local DEF_CORRECTIONS = {
    bursting = "爆裂；突发",      -- was 充满的；渴望的 (belongs to eager)
    competing = "竞争；对抗",     -- was 相互矛盾的；抵触的 (belongs to conflicting)
    scooped = "舀取；舀出",       -- was 抢先报道 (a different sense of scoop)
    bounced = "弹起；反弹",      -- was 空头支票 (that's "bounced check", the phrase)
}

-- On-device corrections (v2.1.0, refined in v2.2.0): the reader can fix a wrong
-- gloss right from the dictionary popup. Kept in G_reader_settings by main.lua
-- and injected here, so they survive restarts AND plugin upgrades (unlike
-- editing DEF_CORRECTIONS above). Two independent tables, because the correct
-- sense often depends on the exact spelling in the book, not just the root:
--   * USER_SURFACE_CORRECTIONS: keyed by the exact word form (e.g. "perches").
--     Fixes only that one spelling; "perch"/"perched" stay untouched. This is
--     the default and safe choice.
--   * USER_CORRECTIONS: keyed by lemma (e.g. "perch"). Fixes every inflected
--     form; for genuine dictionary errors (e.g. bounced = "空头支票") where
--     the whole entry is wrong.
-- Lookup priority: surface > lemma > DEF_CORRECTIONS > raw dictionary gloss.
local USER_CORRECTIONS = {}
local USER_SURFACE_CORRECTIONS = {}

-- Track open instances so a correction edit can drop every cache at once:
-- lookup() caches per surface word (including negative results), so without
-- this the just-corrected word would keep showing its old gloss on the page.
local instances = setmetatable({}, { __mode = "k" })

function WordWiseDB.setUserCorrections(lemma_tbl, surface_tbl)
    USER_CORRECTIONS = (type(lemma_tbl) == "table" and lemma_tbl) or {}
    USER_SURFACE_CORRECTIONS = (type(surface_tbl) == "table" and surface_tbl) or {}
    for inst in pairs(instances) do
        inst.cache = {}
    end
end

function WordWiseDB.getUserCorrections()
    return USER_CORRECTIONS
end

function WordWiseDB.getSurfaceCorrections()
    return USER_SURFACE_CORRECTIONS
end

-- The dictionary is keyed by lemma (base form). Book text carries inflected
-- forms, so on a miss we try a few cheap English de-inflections. Order matters:
-- more specific rules first. Candidates are only accepted if they resolve to a
-- real entry, so over-generation is normally harmless (see NO_DEINFLECT above
-- for the exceptions).
local function candidates(w)
    if NO_DEINFLECT[w] then return { w } end
    local out = { w }
    local n = #w
    local function add(s) if s and #s >= 3 then out[#out + 1] = s end end
    if n >= 5 and w:sub(-3) == "ies" then
        add(w:sub(1, n - 3) .. "y")            -- studies -> study
    end
    -- Try -s BEFORE -es: for plain plurals like lines/roses/cases the -s form
    -- (line/rose/case) is the real base, while stripping -es yields a
    -- different word (lin=林, ros=ROM, cas=Chinese Academy of Sciences).
    -- True -es plurals (boxes->box, watches->watch) still resolve via the -es
    -- candidate because their -s form (boxe, watche) is not a dictionary word.
    if n >= 4 and w:sub(-1) == "s" then
        add(w:sub(1, n - 1))                   -- lines -> line, roses -> rose
    end
    if n >= 5 and w:sub(-2) == "es" then
        add(w:sub(1, n - 2))                   -- boxes -> box
    end
    if n >= 5 and w:sub(-2) == "ly" then
        add(w:sub(1, n - 2))                   -- splendidly -> splendid
    end
    if n >= 5 and w:sub(-2) == "ed" then
        add(w:sub(1, n - 1))                   -- glimpsed -> glimpse
        add(w:sub(1, n - 2))                   -- walked -> walk
        if w:sub(n - 2, n - 2) == w:sub(n - 3, n - 3) then
            add(w:sub(1, n - 3))               -- stopped -> stop
        end
    end
    if n >= 6 and w:sub(-3) == "ing" then
        local stem = w:sub(1, n - 3)
        -- Skip bare stems that are known collision words (fad/writ/hat): those
        -- would wrongly win over the intended stem..e base (fade/write/hate).
        if not DEINFLECT_BLOCK_STEM[stem] then
            add(stem)                          -- hurrying -> hurry, going -> go
        end
        add(stem .. "e")                       -- making -> make, fading -> fade
        if w:sub(n - 3, n - 3) == w:sub(n - 4, n - 4) then
            add(w:sub(1, n - 4))               -- running -> run
        end
    end
    return out
end

function WordWiseDB.open(path)
    local ok, conn = pcall(SQ3.open, path)
    if not ok or not conn then
        logger.warn("WordWiseDB: cannot open", path, tostring(conn))
        return nil
    end
    local self = setmetatable({ conn = conn, cache = {} }, WordWiseDB)
    instances[self] = true
    -- Prefer the schema with a rank column; fall back for custom DBs that only
    -- have the original four columns (their rank is treated as 0 = "unknown",
    -- meaning they are shown only when the reader asks for all words).
    local ok2, stmt = pcall(function() return conn:prepare(LOOKUP_SQL) end)
    if not ok2 or not stmt then
        ok2, stmt = pcall(function() return conn:prepare(LOOKUP_SQL_NORANK) end)
    end
    if not ok2 or not stmt then
        logger.warn("WordWiseDB: prepare failed", tostring(stmt))
        pcall(function() conn:close() end)
        return nil
    end
    self.stmt = stmt
    -- Prepare the form->base lookup if this DB carries that table. Absence is
    -- normal (older/custom DBs), so a failure here is not fatal.
    self.form_stmt = nil
    pcall(function()
        local fs = conn:prepare(FORM_SQL)
        if fs then self.form_stmt = fs end
    end)
    return self
end

-- v2.7.19: resolve an inflected surface to its base via the form table.
-- Returns the base string or nil. Does NOT touch entry.key semantics — the
-- caller feeds the base back into _query, which reports key = base.
function WordWiseDB:_formBase(key)
    if not self.form_stmt then return nil end
    local base = nil
    local ok = pcall(function()
        local fs = self.form_stmt
        fs:reset():clearbind()
        fs:bind(key)
        local row = fs:step()
        if row and row[1] and row[1] ~= "" then base = tostring(row[1]) end
        fs:clearbind():reset()
    end)
    if not ok then return nil end
    return base
end

-- One raw lookup of an exact key. Returns {gloss, difficulty, rank} or nil.
function WordWiseDB:_query(key)
    local result = nil
    local ok, err = pcall(function()
        self.stmt:reset():clearbind()
        self.stmt:bind(key)
        local row = self.stmt:step()
        if row then
            local gloss = shorten(row[1])
            local difficulty = tonumber(row[2]) or 5
            local rank = tonumber(row[3]) or 0
            if gloss then
                -- Apply the shipped known-bad-gloss correction, if this entry
                -- has one. On-device corrections (per-form and per-lemma) are
                -- applied later in lookup(), so they override this too.
                local correction = DEF_CORRECTIONS[key]
                if correction then gloss = correction end
                -- key is the lemma that actually matched (a de-inflected
                -- candidate), so callers can suppress every surface form of it.
                result = { gloss = gloss, difficulty = difficulty, rank = rank, key = key }
            end
        end
        self.stmt:clearbind():reset()
    end)
    if not ok then
        logger.warn("WordWiseDB: lookup failed for", key, tostring(err))
    end
    return result
end

-- Return { gloss = <string>, difficulty = <int>, rank = <int> } or nil. Cached
-- per surface word (including negative results). Tries the word, then de-inflected forms.
function WordWiseDB:lookup(word)
    local key = word:lower()
    local cached = self.cache[key]
    if cached ~= nil then
        return cached or nil
    end
    -- v2.7.19: if the DB carries a form->base map, try it first. This covers
    -- inflections the suffix rules can't derive (happier->happy, was->be,
    -- titmice->titmouse). It resolves to the BASE, so entry.key stays the
    -- lemma and all lemma-keyed features remain consistent. The suffix rules
    -- below still run as a fallback for forms the map doesn't list.
    local result = nil
    local base = self:_formBase(key)
    if base and base ~= key then
        result = self:_query(base)
    end
    if not result then
        for _, cand in ipairs(candidates(key)) do
            result = self:_query(cand)
            if result then break end
        end
    end
    -- v2.2.0: apply on-device corrections at the surface level, AFTER the raw
    -- lookup, in priority order:
    --   1. USER_SURFACE_CORRECTIONS[key] -- this exact spelling (safe default)
    --   2. USER_CORRECTIONS[cand] for any de-inflection candidate -- the whole
    --      word family. Checking the candidate list here (rather than only in
    --      _query) matters: a form like "perched" has its OWN entry, so the raw
    --      lookup stops there and never reaches "perch"; matching candidates
    --      here still lets a 全部写法 edit cover it.
    -- Copy the result before changing its gloss: _query builds a fresh table
    -- per call, but stay explicit so a future cache change can't bleed across
    -- forms sharing a lemma.
    if result then
        local fix = USER_SURFACE_CORRECTIONS[key]
        if not fix then
            for _, cand in ipairs(candidates(key)) do
                if USER_CORRECTIONS[cand] then
                    fix = USER_CORRECTIONS[cand]
                    break
                end
            end
        end
        if fix then
            result = {
                gloss = fix,
                difficulty = result.difficulty,
                rank = result.rank,
                key = result.key,   -- lemma kept, so "known word" hiding still works
                -- v2.7.4: flag reader-made corrections so main.lua can prefix
                -- them with a pencil (✎). DEF_CORRECTIONS (built-in fixes) and
                -- AI glosses deliberately carry no flag.
                user_corrected = true,
            }
        end
    elseif USER_SURFACE_CORRECTIONS[key] then
        -- v3.2.15: word the shipped dictionary does NOT contain, but the reader
        -- added a note for via the popup's "添加注释" button. Synthesise an
        -- entry from that surface note so it flows through the exact same hint
        -- pipeline as a dictionary word. rank=1 => shown at every word-count
        -- tier (a hand-added note is always wanted). user_added tells main.lua
        -- to bypass the hard-exclusion gates and NOT stack a cached AI sense
        -- on top (the note is the reader's final, confirmed text).
        result = {
            gloss = USER_SURFACE_CORRECTIONS[key],
            difficulty = 1,
            rank = 1,
            key = key,
            user_added = true,
            user_corrected = true,
        }
    end
    self.cache[key] = result or false
    return result
end

-- v3.2.15: is this surface word present in the SHIPPED dictionary (ignoring
-- any reader-added note)? Used by main.lua to decide which popup buttons to
-- show: in-dictionary words keep the full button set, out-of-dictionary words
-- get the AI + add-note buttons only. Tries the exact form and the same
-- de-inflection candidates as lookup(), but never consults user corrections.
function WordWiseDB:hasEntry(word)
    if not word or word == "" then return false end
    local key = word:lower()
    if self:_query(key) then return true end
    local base = self:_formBase(key)
    if base and base ~= key and self:_query(base) then return true end
    for _, cand in ipairs(candidates(key)) do
        if self:_query(cand) then return true end
    end
    return false
end

function WordWiseDB:close()
    if self.stmt then pcall(function() self.stmt:close() end) end
    if self.form_stmt then pcall(function() self.form_stmt:close() end) end
    if self.conn then pcall(function() self.conn:close() end) end
    self.stmt, self.form_stmt, self.conn = nil, nil, nil
end

return WordWiseDB
