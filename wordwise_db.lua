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
-- v3.76: optional word->IPA table (US IPA from open-learner-dict, with
-- ECDICT phonetics normalised for the remaining words). Absent in custom DBs
-- is normal and simply means no phonetic is shown.
local PHONETIC_SQL = "SELECT ipa FROM phonetic WHERE word = ?1 LIMIT 1;"

local WordWiseDB = {}
WordWiseDB.__index = WordWiseDB

-- Glosses are shown in full, untrimmed -- just tidy surrounding whitespace.
local function shorten(def)
    if not def or def == "" then return nil end
    def = def:gsub("^%s+", ""):gsub("%s+$", "")
    if def == "" then return nil end
    return def
end

-- v3.52: when a surface word is a VERB inflection resolved through the form
-- table to a lemma that is both verb and noun/adjective (e.g. flung -> fling
-- "n.投掷 v.投;丢下;抛弃"), the lemma's noun sense would otherwise be shown
-- first and mislead the reader into thinking the past tense has a noun sense.
-- For verb inflections only, keep ONLY the verb POS group(s) and drop the
-- noun/adjective/adv senses; noun plurals (pearls -> pearl) and the base words
-- themselves are left untouched. -s/-es forms are deliberately excluded
-- because they are ambiguous between noun plurals and 3rd-person singular verbs.
local POS_TAGS = {}
for p in ("n a v adv prep pron num vt int pl interj conj abbr vi vbl aux adj art ad na pref comb sth phr"):gmatch("%S+") do
    POS_TAGS[p] = true
end
local VERB_TAGS = { v = true, vt = true, vi = true, vbl = true, aux = true }
local SENT = "\1"
-- Irregular past / past-participle verb forms from the form table whose shape
-- carries no -ed/-ing/-en suffix (foci/geese/mice are noun plurals -> excluded).
local IRREGULAR_VERB_FORMS = {
    awoke = true, borne = true, bade = true, curst = true, dealt = true,
    drank = true, dreamt = true, dript = true, fought = true, flung = true,
    flew = true, flown = true, fraid = true, girt = true, gave = true,
    hid = true, jigsawn = true, leant = true, lain = true, mistook = true,
    outlaid = true, overthrown = true, relaid = true, rode = true, rang = true,
    shewn = true, shone = true, shown = true, sank = true, slept = true,
    slid = true, slung = true, sown = true, spelt = true, sprang = true,
    stood = true, stank = true, strode = true, strid = true, tore = true,
    wove = true, wept = true, wrapt = true, wrung = true,
}

local function isVerbInflection(form)
    if form:sub(-2) == "ed" or form:sub(-3) == "ing" or form:sub(-2) == "en" then
        return true
    end
    return IRREGULAR_VERB_FORMS[form] == true
end

local function groupPos(g)
    local p = g:gsub("^[; ]+", ""):match("^([a-z]+)%.")
    return (p and POS_TAGS[p]) and p or nil
end

-- Keep only verb POS group(s); drop noun/adjective/adv senses. No-op when
-- there is no verb group (so a weird entry can never be emptied).
local function verbOnlyGloss(gloss)
    -- Prefix a separator so the first POS group is matched uniformly; require a
    -- real separator before a POS tag so "&adj." / "(v." are not split.
    local tagged = (" " .. gloss):gsub("([; ])([a-z]+)%.", function(sep, p)
        if POS_TAGS[p] then return SENT .. sep .. p .. "." end
        return sep .. p .. "."
    end)
    local groups, start = {}, 1
    while true do
        local i = tagged:find(SENT, start, true)
        if not i then
            groups[#groups + 1] = tagged:sub(start)
            break
        end
        if i > start then groups[#groups + 1] = tagged:sub(start, i - 1) end
        start = i + 1
    end
    local function body(g) local s = g:gsub("^[; ]+", ""); return s end
    local parts = {}
    for _, g in ipairs(groups) do
        if VERB_TAGS[groupPos(g)] then
            local c = body(g)
            if c ~= "" then parts[#parts + 1] = c end
        end
    end
    if #parts == 0 then return gloss end
    return table.concat(parts, " ")
end

function WordWiseDB:_formVerbFirst(result, surface)
    if result and result.gloss and isVerbInflection(surface) then
        result.gloss = verbOnlyGloss(result.gloss)
    end
    return result
end

-- v3.55: a surface -ly adverb with no own entry and no form-table mapping is
-- resolved by stripping -ly (e.g. interrogatively -> interrogative). The lemma
-- often carries a mixed POS gloss ("n.疑问词;问号 a.疑惑的"), which makes the
-- adverb look like it has noun/adjective senses. Chinese adjective and adverb
-- senses usually differ only in 的/地, so show the adverbial reading only:
--   * if the lemma already has an adv. group, keep ONLY the adv. group(s);
--   * else if it has an a. group, keep ONLY that group, relabel a. -> adv.
--     and turn a trailing 的 into 地 on each semicolon-separated sense;
--   * otherwise leave the gloss untouched.
-- Pure display layer; the database is unchanged. Words with their own entry
-- (quickly, happily, slowly...) and form-table inflections are unaffected.
local DE, DI = "的", "地"
local SEMI_CN = "；"
local function deify(s)
    -- Match semicolons as literal strings: a Lua character class [;；] would
    -- treat each UTF-8 byte of the full-width ； as a delimiter and corrupt
    -- Chinese characters that happen to contain those bytes.
    local out, pos = {}, 1
    while true do
        local i1 = s:find(";", pos, true)
        local i2 = s:find(SEMI_CN, pos, true)
        local i = i1 or i2
        if i2 and (not i1 or i2 < i1) then i = i2 end
        local seg = s:sub(pos, (i or (#s + 1)) - 1)
        local sep = ""
        if i then sep = (i == i1) and ";" or SEMI_CN end
        local t = seg:gsub("^%s+", ""):gsub("%s+$", "")
        if t:sub(-#DE) == DE then t = t:sub(1, -#DE - 1) .. DI end
        out[#out + 1] = t .. sep
        if not i then break end
        pos = i + #sep
    end
    return table.concat(out)
end

local function adverbOnlyGloss(gloss)
    local tagged = (" " .. gloss):gsub("([; ])([a-z]+)%.", function(sep, p)
        if POS_TAGS[p] then return SENT .. sep .. p .. "." end
        return sep .. p .. "."
    end)
    local groups, start = {}, 1
    while true do
        local i = tagged:find(SENT, start, true)
        if not i then
            groups[#groups + 1] = tagged:sub(start)
            break
        end
        if i > start then groups[#groups + 1] = tagged:sub(start, i - 1) end
        start = i + 1
    end
    local function body(g) return g:gsub("^[; ]+", "") end
    local has_adv, has_a = false, false
    for _, g in ipairs(groups) do
        local p = groupPos(g)
        if p == "adv" then has_adv = true end
        if p == "a" then has_a = true end
    end
    if not (has_adv or has_a) then return gloss end
    local parts = {}
    for _, g in ipairs(groups) do
        local p, c = groupPos(g), body(g)
        if c ~= "" then
            if p == "adv" then
                parts[#parts + 1] = c
            elseif not has_adv and p == "a" then
                parts[#parts + 1] = "adv." .. deify(c:sub(3))
            end
        end
    end
    if #parts == 0 then return gloss end
    return table.concat(parts, " ")
end

function WordWiseDB:_lyAdverb(result, surface)
    if result and result.gloss and #surface >= 5 and surface:sub(-2) == "ly" then
        result.gloss = adverbOnlyGloss(result.gloss)
    end
    return result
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

-- v3.30: -ing de-inflection tries stem..e BEFORE the bare stem. When both are
-- real entries, stem..e is the true base in the overwhelming majority of cases:
-- chasing -> chase (追逐), not chas "底盘"; fading -> fade (褪色), not fad "时尚";
-- writing -> write (书写), not writ "令状"; hating -> hate (憎恨), not hat "帽子";
-- emphasising -> emphasise, not emphasis; grading -> grade, not grad.
-- The handful of exceptions where the bare stem IS the true base (and stem..e
-- is an obscure/archaic word) are listed here so they still resolve first.
-- The plain word itself (bell/form/...) and non-ing suffixes are unaffected.
local DEINFLECT_PREFER_STEM = {
    bell = true,   -- belling  -> bell  (铃), not belle (美女)
    form = true,   -- forming  -> form  (形成), not forme (形式)
    hook = true,   -- hooking  -> hook  (钩), not hooke
    pool = true,   -- pooling  -> pool  (水池), not poole
    seal = true,   -- sealing  -> seal  (密封), not seale
    sky  = true,   -- skying   -> sky   (天空), not skye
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

-- v3.9: reader notes on apostrophe contractions (don't/can't/it's...) are
-- keyed by the apostrophe-stripped form (dont/cant/its). To give such a note a
-- real word frequency — so it obeys the density tier instead of always showing
-- — map the key to the expanded root word and read that root's rank from the
-- dictionary. e.g. dont->do, cant->can, hes->he, ive->have. Roots with no
-- standalone entry (did/had/has/were) resolve through the form->base map by
-- _contractionRank() below.
local CONTRACTION_ROOTS = {
    dont="do", cant="can", wont="will", isnt="is", arent="are", wasnt="was",
    werent="were", doesnt="does", didnt="did", havent="have", hasnt="has",
    hadnt="had", couldnt="could", wouldnt="would", shouldnt="should",
    mustnt="must", neednt="need", im="i", ive="have", id="had",
    ill="will", youre="you", youve="have", youll="will", youd="had",
    hes="he", shes="she", its="it", lets="let", weve="we", well="we",
    wed="we", theyre="they", theyve="they", theyll="they", theyd="they",
    thats="that", theres="there", heres="here", wheres="where", whats="what",
    hows="how", whys="why", whos="who", whens="when", aint="ain",
    oclock="clock", shant="shall", hed="he",
}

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
        if w:sub(n - 3, n - 3) == w:sub(n - 4, n - 4) then
            add(w:sub(1, n - 4))               -- running -> run
        end
        -- v3.30: prefer stem..e over the bare stem so chasing -> chase, not
        -- chas "底盘". DEINFLECT_PREFER_STEM flips the order for the rare
        -- bare-stem bases (belling -> bell, not belle).
        if DEINFLECT_PREFER_STEM[stem] then
            add(stem)                          -- belling -> bell
            add(stem .. "e")
        else
            add(stem .. "e")                   -- making -> make, chasing -> chase
            add(stem)                          -- going -> go, forming -> form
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
    self.phonetic_stmt = nil
    pcall(function()
        local ps = conn:prepare(PHONETIC_SQL)
        if ps then self.phonetic_stmt = ps end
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

-- v3.76: optional IPA for an exact key, from the phonetic table. Returns nil
-- for custom DBs without that table or words with no recorded pronunciation.
function WordWiseDB:_phonetic(key)
    if not self.phonetic_stmt or not key then return nil end
    local ipa = nil
    local ok = pcall(function()
        local ps = self.phonetic_stmt
        ps:reset():clearbind()
        ps:bind(key)
        local row = ps:step()
        if row and row[1] and row[1] ~= "" then ipa = tostring(row[1]) end
        ps:clearbind():reset()
    end)
    if not ok then return nil end
    return ipa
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
                result = { gloss = gloss, difficulty = difficulty, rank = rank, key = key,
                           phonetic = self:_phonetic(key) }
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
    -- v3.67: resolution order is 1) exact entry, 2) form->base map, 3) suffix
    -- de-inflection candidates. An exact entry always wins over the form map so
    -- a stale form mapping can never shadow a legitimate standalone entry (and
    -- no verb-first filtering is applied to a standalone entry). The form map
    -- covers inflections the suffix rules can't derive (happier->happy, was->be,
    -- titmice->titmouse); resolving to the BASE keeps entry.key = lemma so all
    -- lemma-keyed features remain consistent.
    local result = self:_query(key)
    if not result then
        local base = self:_formBase(key)
        if base and base ~= key then
            result = self:_query(base)
            if result then self:_formVerbFirst(result, key) end
        end
    end
    if not result then
        for _, cand in ipairs(candidates(key)) do
            result = self:_query(cand)
            if result then
                -- v3.55: resolved by stripping -ly -> adverbial reading only
                if cand == key:sub(1, #key - 2) and key:sub(-2) == "ly" then
                    self:_lyAdverb(result, key)
                end
                break
            end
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
                phonetic = result.phonetic,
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

-- v3.6: look up ONLY a reader-added note for this exact surface spelling.
-- Unlike lookup(), this NEVER consults the shipped dictionary and never
-- de-inflects. Needed for apostrophe words (don't/can't/it's...): after
-- stripping the apostrophe the key collides with an unrelated real entry
-- (cant="伪善之言", wont="习惯", its="它的"), so a normal lookup would gloss
-- the contraction with that wrong word. The caller uses this to decide:
-- note present -> show that note; no note -> skip the contraction head rather
-- than mislabel it. Returns the same synthesised entry shape as lookup()'s
-- user-note branch (rank=1, user_added=true), or nil.
-- v3.9: rank of a contraction's expanded root word. Used so a reader note on
-- "don't" inherits the frequency of "do" and obeys the density tier. Falls
-- back to the form->base map for roots with no standalone entry (did->do,
-- had->have, were->be). Returns 1 (rarest, always shown) when unresolved.
function WordWiseDB:_contractionRank(key)
    local root = CONTRACTION_ROOTS[key]
    if not root then return 1 end
    local e = self:_query(root)
    if not e then
        local base = self:_formBase(root)
        if base and base ~= root then e = self:_query(base) end
    end
    if e and e.rank and e.rank > 0 then return e.rank end
    return 1
end

function WordWiseDB:lookupNoteOnly(word)
    if not word or word == "" then return nil end
    local key = word:lower()
    local note = USER_SURFACE_CORRECTIONS[key]
    if not note then return nil end
    return {
        gloss = note,
        difficulty = 1,
        rank = self:_contractionRank(key),  -- v3.9: expanded root's frequency
        key = key,
        user_added = true,
        user_corrected = true,
        contraction_note = true,  -- v3.9: let main.lua apply the density tier
    }
end

-- v3.6: look up the SHIPPED DICTIONARY ONLY — never apply any on-device note
-- or correction (neither surface nor lemma). Needed for the apostrophe
-- collision case: when the page shows a REAL word with no apostrophe (ill,
-- wont, cant, its, were, shed, well, wed...) whose key is shared with a
-- reader-added apostrophe note (I'll, won't, can't...), lookup() would let the
-- note override the dictionary and mislabel the real word. This method skips
-- ALL note overrides so the real word shows its true dictionary gloss. It
-- otherwise mirrors lookup(): same form->base map, same de-inflection
-- candidates, same DEF_CORRECTIONS, and a separate cache so it can never be
-- polluted by lookup()'s note-overridden entries for the same key.
function WordWiseDB:lookupDictOnly(word)
    if not word or word == "" then return nil end
    local key = word:lower()
    self.dict_only_cache = self.dict_only_cache or {}
    local cached = self.dict_only_cache[key]
    if cached ~= nil then return cached or nil end
    -- v3.67: an exact entry always wins over the form->base map. If the surface
    -- word has its own entry, show it directly (no verb-first filtering); only
    -- fall back to form de-inflection when there is no exact entry. This prevents
    -- a stale form mapping from shadowing a legitimate standalone entry.
    local result = self:_query(key)
    if not result then
        local base = self:_formBase(key)
        if base and base ~= key then
            result = self:_query(base)
            if result then self:_formVerbFirst(result, key) end
        end
    end
    if not result then
        for _, cand in ipairs(candidates(key)) do
            result = self:_query(cand)
            if result then
                -- v3.55: resolved by stripping -ly -> adverbial reading only
                if cand == key:sub(1, #key - 2) and key:sub(-2) == "ly" then
                    self:_lyAdverb(result, key)
                end
                break
            end
        end
    end
    self.dict_only_cache[key] = result or false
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

-- v3.18: number of dictionary entries that a density of n leaves un-glossed,
-- i.e. COUNT(*) WHERE rank > n (the exact complement of the rank <= n rule in
-- main.lua). Unlike TOTAL - n, this stays accurate even when rank values have
-- gaps (deleted entries) or duplicates (inflections inheriting their base's
-- rank). Uses idx_rank, so it is an indexed count. Returns nil for custom DBs
-- without a rank column, letting main.lua fall back to a constant.
function WordWiseDB:countAboveRank(n)
    local out
    local ok, err = pcall(function()
        local stmt = self.conn:prepare("SELECT COUNT(*) FROM entries WHERE rank > ?1;")
        if not stmt then return end
        stmt:bind(tonumber(n) or 0)
        local row = stmt:step()
        if row then out = tonumber(row[1]) end
        stmt:close()
    end)
    if not ok then
        logger.warn("WordWiseDB: countAboveRank failed", tostring(err))
    end
    return out
end

function WordWiseDB:close()
    if self.stmt then pcall(function() self.stmt:close() end) end
    if self.form_stmt then pcall(function() self.form_stmt:close() end) end
    if self.conn then pcall(function() self.conn:close() end) end
    self.stmt, self.form_stmt, self.conn = nil, nil, nil
end

return WordWiseDB
