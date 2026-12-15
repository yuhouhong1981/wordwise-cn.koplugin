--[[--
wordwise_ai.lua — optional, user-configured AI glosses (OpenAI-compatible).

Design goals (lessons from pinyin.koplugin's AI module, which was ultimately
removed in v3.0):
  * OFF by default; silently no-op unless the user enables it AND configures it.
  * NEVER block the UI thread. The HTTP request runs inside a forked subprocess
    (FFIUtil.runInSubProcess); the parent only does a cheap non-blocking
    isSubProcessDone() poll. If subprocess support is unavailable, AI is
    disabled entirely -- we never fall back to a synchronous request.
  * Optional dependencies (socket.http / ssl.https / ltn12 / json) are loaded
    lazily inside the subprocess and wrapped in pcall, so a missing or broken
    SSL lib can only kill the subprocess, never the reader.
  * Results are cached to disk keyed by context, so a page revisit is instant.
  * On any failure/timeout, the caller just keeps the local dictionary gloss.
--]]--

local DataStorage = require("datastorage")
local FFIUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")

local M = {}

local DATA_DIR = DataStorage:getDataDir() .. "/wordwise"
-- v2.8.3: back to ONE global cache file -- on-demand mode stores very few words,
-- so per-book files are unnecessary. To prevent CROSS-BOOK contamination (an
-- xpointer is only unique within one book, so two books may share the same one),
-- the cache key now embeds the book name: book + word + xpointer. The reader sees
-- a single file; entries remain isolated per book inside it.
local CACHE_FILE = DATA_DIR .. "/wordwise_ai_cache.json"
local RESULT_FILE = DATA_DIR .. "/wordwise_ai_result.json"  -- subprocess -> parent
local LOG_FILE = DATA_DIR .. "/wordwise_ai_debug.log"       -- last request diagnostics
-- v2.8.3: one global file, capped at 10000 entries total. On-demand use stores
-- far fewer, so the cap is a generous safety net rather than a working limit.
local CACHE_LIMIT = 10000

-- v2.8.3: the book name is now part of each cache key, not a file selector.
local current_book = nil       -- sanitized book name (nil = no book open)

-- Last error from the most recent request, shown by the status menu so a
-- silent failure is never a mystery.
M.last_error = nil
M.last_endpoint = nil

-- ---------------------------------------------------------------------------
-- Config (persisted in KOReader's global settings)
-- ---------------------------------------------------------------------------
local KEY = {
    enabled     = "wordwise_ai_enabled",
    endpoint    = "wordwise_ai_endpoint",
    api_key     = "wordwise_ai_key",
    model       = "wordwise_ai_model",
    hide_simple = "wordwise_ai_hide_simple",
    -- v2.7.22: when true (default), difficult words of the WHOLE chapter are
    -- translated in the background ahead of reading, instead of one page at a
    -- time. Results land in the same cache the page path reads, so once the
    -- background job finishes, every page of the chapter shows AI glosses (◆)
    -- instantly. Only the current chapter is prefetched, never the whole book.
    chapter_prefetch = "wordwise_ai_chapter_prefetch",
}

function M.isEnabled()
    return G_reader_settings:readSetting(KEY.enabled) == true
end
function M.setEnabled(on)
    G_reader_settings:saveSetting(KEY.enabled, on == true)
end
-- v1.7: when true (default), a word the AI marks SKIP (too simple) is hidden
-- entirely. When false, SKIP is treated like KEEP (keep the local gloss).
function M.hideSimple()
    local v = G_reader_settings:readSetting(KEY.hide_simple)
    if v == nil then return true end  -- default on
    return v == true
end
function M.setHideSimple(on)
    G_reader_settings:saveSetting(KEY.hide_simple, on == true)
end
-- v2.7.22: per-chapter background prefetch. Default ON. When off, falls back
-- to the classic "translate the page you are on" behaviour.
function M.chapterPrefetch()
    local v = G_reader_settings:readSetting(KEY.chapter_prefetch)
    if v == nil then return true end
    return v == true
end
function M.setChapterPrefetch(on)
    G_reader_settings:saveSetting(KEY.chapter_prefetch, on == true)
end
function M.getEndpoint()
    return G_reader_settings:readSetting(KEY.endpoint) or ""
end
function M.setEndpoint(v)
    G_reader_settings:saveSetting(KEY.endpoint, v or "")
end
function M.getKey()
    return G_reader_settings:readSetting(KEY.api_key) or ""
end
function M.setKey(v)
    G_reader_settings:saveSetting(KEY.api_key, v or "")
end
function M.getModel()
    return G_reader_settings:readSetting(KEY.model) or ""
end
function M.setModel(v)
    G_reader_settings:saveSetting(KEY.model, v or "")
end

function M.isConfigured()
    return M.getEndpoint() ~= "" and M.getKey() ~= "" and M.getModel() ~= ""
end

-- Many users paste just the provider's domain (or the .../v1 base) instead of
-- the full chat/completions URL. Normalize it so the common case just works.
-- Already-complete URLs (containing "chat/completions") are left untouched.
function M.normalizeEndpoint(raw)
    local url = tostring(raw or "")
    url = url:gsub("^%s+", ""):gsub("%s+$", "")
    if url == "" then return url end
    if url:lower():find("chat/completions", 1, true) then return url end
    url = url:gsub("/+$", "")
    -- Ends in an API version segment: append the chat path directly.
    if url:match("/v%d+$") or url:match("/api/v%d+$") then
        return url .. "/chat/completions"
    end
    return url .. "/v1/chat/completions"
end

-- Subprocess support is what makes non-blocking requests possible.
function M.canAsync()
    return type(FFIUtil.runInSubProcess) == "function"
        and type(FFIUtil.isSubProcessDone) == "function"
end

-- ---------------------------------------------------------------------------
-- Gloss sanitizing (v2.7.13)
-- ---------------------------------------------------------------------------
-- Small instruction-tuned models sometimes echo the prompt's OWN rule labels
-- ("需要解释的难词", "中文释义", ...) into the JSON value instead of returning
-- a bare translation, e.g. {"1":"需要解释的难词：苹果"}. Strip those echoes and
-- reject values that are clearly prompt leftovers, so a reader never sees meta
-- text as a gloss. Verdicts KEEP/SKIP are preserved as-is.
local ECHO_LABELS = {
    "需要解释的难词", "贴合该片段语境", "不超过12字", "中文读者",
    "难住中文读者", "不要显示任何注释", "中文释义", "中文翻译",
    "本地释义", "不需要解释", "JSON", "序号", "难词", "释义",
    "翻译", "值",
}
-- Meta words that must never survive INSIDE a displayed gloss. Kept separate
-- from ECHO_LABELS: short words like 翻译/值 are legitimate glosses for
-- "translation"/"value", so they may only be stripped as a PREFIX, never
-- rejected as a substring.
local RESIDUAL_META = {
    "需要解释的难词", "贴合该片段语境", "不超过12字", "中文读者",
    "难住中文读者", "不要显示任何注释", "中文释义", "中文翻译",
    "本地释义", "不需要解释", "JSON", "序号",
}

-- Strip one leading label plus an optional ASCII/full-width colon. Returns
-- the remainder and whether a label was actually removed.
local function stripLeadingLabel(g, label)
    if g:sub(1, #label) ~= label then return g, false end
    local rest = g:sub(#label + 1)
    if rest:sub(1, 1) == ":" then
        rest = rest:sub(2)
    elseif rest:sub(1, 3) == "：" then
        rest = rest:sub(4)
    end
    return rest:gsub("^%s*", ""), true
end

local function sanitizeGloss(v)
    if type(v) ~= "string" then return nil end
    local g = v:gsub("%s+", "")
    if g == "" then return nil end
    -- Verdicts: accept either case, normalize to upper. A verdict followed by
    -- extra text (e.g. "KEEP：本地释义已准确") is an echo -> reject.
    local up = g:upper()
    if up == "KEEP" or up == "SKIP" then return up end
    if up:sub(1, 4) == "KEEP" or up:sub(1, 4) == "SKIP" then return nil end
    -- Drop wrapper quotes / list markers. NOTE: Lua 5.1 patterns are
    -- byte-based, so multi-byte CJK punctuation must be compared with
    -- string.sub -- putting it in a character class strips only ONE byte and
    -- leaves mojibake behind.
    local function dropPrefix(s, p)
        if s:sub(1, #p) == p then return s:sub(#p + 1) end
        return s
    end
    local function dropSuffix(s, p)
        if s:sub(-#p) == p then return s:sub(1, -#p - 1) end
        return s
    end
    for _, w in ipairs({ '"', "'", "「", "『", "《" }) do g = dropPrefix(g, w) end
    for _, w in ipairs({ '"', "'", "」", "』", "》" }) do g = dropSuffix(g, w) end
    local num = g:match("^(%d+)")
    if num then
        local rest = g:sub(#num + 1):gsub("^%s*", "")
        local c = rest:sub(1, 1)
        if c == "." or c == "," or c == ":" or c == ";" or c == ")" or c == "-" then
            g = rest:sub(2):gsub("^%s*", "")
        elseif rest:sub(1, 3) == "、" or rest:sub(1, 3) == "）"
            or rest:sub(1, 3) == "：" then
            g = rest:sub(4):gsub("^%s*", "")
        end
    end
    for _, b in ipairs({ "-", "*", "•", "·" }) do g = dropPrefix(g, b) end
    g = g:gsub("^%s+", ""):gsub("%s+$", "")
    -- Repeatedly peel echoed labels. IMPORTANT: only accept a peel when the
    -- remainder is non-empty, otherwise a legitimate one-word gloss such as
    -- "翻译" (translation) or "值" (value) would be erased.
    local changed = true
    while changed do
        changed = false
        for _, label in ipairs(ECHO_LABELS) do
            local ng, hit = stripLeadingLabel(g, label)
            if hit and ng ~= "" then g = ng; changed = true end
        end
    end
    if g:sub(1, 1) == ":" then g = g:sub(2)
    elseif g:sub(1, 3) == "：" then g = g:sub(4) end
    g = g:gsub("^%s+", ""):gsub("%s+$", "")
    if g == "" then return nil end
    -- Any surviving prompt meta-word means this is an echo, not a translation:
    -- reject it so the caller falls back to the local dictionary gloss.
    for _, m in ipairs(RESIDUAL_META) do
        if g:find(m, 1, true) then return nil end
    end
    -- A real gloss is <= 12 CJK chars; 60 bytes (~20 CJK chars) is safe slack.
    if #g > 60 then return nil end
    return g
end

-- ---------------------------------------------------------------------------
-- Cache
-- ---------------------------------------------------------------------------
local cache = nil

-- v3.2.0: the cache can be backed by an external key/value store (the plugin's
-- single portable wordwise_userdata.lua). When a backend is injected, all reads
-- and writes go through it instead of the legacy standalone JSON file. This
-- unifies "my data" into ONE file so multi-device sync only has to move one
-- file. The legacy JSON path stays as a fallback for callers that never inject
-- (e.g. isolated unit tests); no migration is performed.
local cache_backend = nil  -- { read = function() -> table, write = function(tbl) end }
function M.setCacheBackend(backend)
    cache_backend = backend
    cache = nil  -- force reload from the new backend on next access
end
function M.hasCacheBackend()
    return cache_backend ~= nil
end

-- v2.8.2: AI is now strictly on-demand (one word per button tap), so every
-- cache write is written straight to disk. The old 100-word write-threshold /
-- flush-on-suspend machinery belonged to the automatic whole-chapter mode and
-- has been removed; no dirty flag or counter is needed any more.

-- v2.8.3: a single global json file (CACHE_FILE). No per-book directory, no
-- legacy files, no migration. Book isolation is in the key, not the file path.
-- v3.2.0: when a backend is injected (the normal in-plugin path), this file is
-- not used at all -- entries live in the portable userdata file instead.
local function activeCacheFile()
    return CACHE_FILE
end

-- Ensure the data directory exists before writing the global file.
local function ensureCacheDir()
    if lfs and not lfs.attributes(DATA_DIR) then
        pcall(lfs.mkdir, DATA_DIR)
    end
end

-- Turn a book name into a safe, reasonably short file name.
local function sanitizeBookName(name)
    local s = tostring(name or "")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    -- Filesystem-hostile chars -> underscore; keep CJK letters intact.
    s = s:gsub("[%/\\:%*%?\"<>|]", "_")
    s = s:gsub("%s+", " ")
    if s == "" then s = "book" end
    if #s > 120 then s = s:sub(1, 120) end
    return s
end

local function loadCache()
    if cache then return cache end
    cache = {}
    -- v3.2.0: read from the injected portable backend when present.
    if cache_backend and cache_backend.read then
        local ok, tbl = pcall(cache_backend.read)
        if ok and type(tbl) == "table" then cache = tbl end
        return cache
    end
    -- legacy standalone JSON file (fallback only).
    local f = io.open(CACHE_FILE, "r")
    if f then
        local s = f:read("*a")
        f:close()
        local ok, json = pcall(require, "json")
        if ok and json and s and s ~= "" then
            local ok2, tbl = pcall(json.decode, s)
            if ok2 and type(tbl) == "table" then cache = tbl end
        end
    end
    return cache
end

function M.getCached(context_key)
    if not context_key then return nil end
    local v = loadCache()[context_key]
    if type(v) == "string" and v ~= "" then
        -- v2.7.13: sanitize on read too, so glosses poisoned by an older build
        -- (e.g. "需要解释的难词：苹果") are cleaned without clearing the cache.
        return sanitizeGloss(v)
    end
    return nil
end

local function saveCache()
    -- Enforce a simple cap: drop arbitrary oldest-ish entries when over limit.
    local n = 0
    for _ in pairs(cache) do n = n + 1 end
    if n > CACHE_LIMIT then
        local kept = {}
        for k, v in pairs(cache) do
            if kept.__n and kept.__n >= CACHE_LIMIT * 0.8 then break end
            kept[k] = v
            kept.__n = (kept.__n or 0) + 1
        end
        kept.__n = nil
        cache = kept
    end
    -- v3.2.0: persist through the injected portable backend when present.
    if cache_backend and cache_backend.write then
        pcall(cache_backend.write, cache)
        return
    end
    -- legacy standalone JSON file (fallback only).
    local ok, json = pcall(require, "json")
    if not (ok and json) then return end
    ensureCacheDir()
    local s = json.encode(cache)
    local f = io.open(CACHE_FILE, "w")
    if f then f:write(s); f:close() end
end

-- v2.8.2: on-demand writes go straight to disk. No flushCache / dirty flag /
-- WRITE_EVERY counter: those only made sense for the old automatic batch mode.
function M.putCache(context_key, gloss)
    if not context_key or not gloss or gloss == "" then return end
    local c = loadCache()
    c[context_key] = gloss
    saveCache()
end

-- v2.9.1: remove a single cache entry (used when the user taps the button while
-- it shows "AI语境义：..." to cancel that context sense). Deleting the entry
-- means a later reopen won't resurface it. Writes straight to disk.
function M.deleteCache(context_key)
    if not context_key then return end
    local c = loadCache()
    if c[context_key] == nil then return end
    c[context_key] = nil
    saveCache()
end

function M.clearCache()
    cache = {}
    if cache_backend and cache_backend.write then
        pcall(cache_backend.write, cache)
        return
    end
    os.remove(CACHE_FILE)
end

function M.cacheCount()
    local c = loadCache()
    local n = 0
    for _ in pairs(c) do n = n + 1 end
    return n
end

-- v3.2.0: expose the raw cache table for the sync module (export/import merge).
-- Returns the live table; the sync module must NOT hold onto it across writes.
function M.rawCache()
    return loadCache()
end
-- v3.2.0: replace the whole cache table (used by sync import), then persist.
function M.replaceCache(tbl)
    cache = (type(tbl) == "table") and tbl or {}
    saveCache()
end

-- v2.9.0: the key prefix is now the book's METADATA TITLE (stable across file
-- renames), not the file name. The caller (ensureBookCache) resolves the title
-- and passes it here; setBook() is idempotent and safe to call on every
-- reader-ready pass.
function M.setBook(name)
    current_book = sanitizeBookName(name)
end

function M.currentBookFile()
    return CACHE_FILE
end

-- Build a compact, stable cache key: word + xpointer (the word's position).
-- v2.7.28: switched from word + full sentence to word + xpointer. The sentence
-- is only needed by the AI prompt (for translation), never by the cache; storing
-- it made the cache file balloon. An xpointer is a document-structure coordinate
-- that is stable across reopens, font size and re-pagination, so the same spot in
-- the same book always hits the same entry.
-- The caller passes the xpointer as the second argument. We keep this generic
-- ("position") so the function does not depend on any document API.
-- v2.8.3: prefix the book name -- with one global file, books share the table,
-- and xpointers are only unique WITHIN a book; the prefix prevents cross-book
-- hits. string.char(31) is a unit separator (avoid \u{} escapes on Lua 5.1).
local US = string.char(31)
-- v3.2.0: optional third arg `sentence_hash`. When supplied, the position
-- segment becomes "H"..sentence_hash so the key is tied to the WORD'S OWN
-- SENTENCE TEXT instead of a document-structure coordinate. That makes the
-- cache survive Calibre content edits, re-pagination, font changes and other
-- devices: as long as that one sentence is unchanged, the key is unchanged.
-- Old two-arg calls (xpointer as position) still work for backward safety.
function M.contextKey(word, position, sentence_hash)
    local pos = position or ""
    if sentence_hash and sentence_hash ~= "" then pos = "H" .. sentence_hash end
    return (current_book or "") .. US .. (word or "") .. US .. pos
end

-- djb2-style 32-bit hash -> 8 hex digits. Turns a sentence of text into a
-- compact, stable key segment (avoids storing the whole sentence in the cache).
-- IMPORTANT: uses only small-integer arithmetic (h*33 + byte, then mod 2^32).
-- The largest intermediate value is ~1.4e11, far below the 2^53 exact-integer
-- limit of Lua 5.1's double, so the result is bit-for-bit identical across
-- devices / architectures -- essential for cross-device cache sync. No bit
-- library needed.
function M.hashSentence(s)
    s = tostring(s or "")
    local h = 5381
    local MOD = 4294967296  -- 2^32
    for i = 1, #s do
        h = (h * 33 + s:byte(i)) % MOD
    end
    return string.format("%08x", h)
end

-- v2.7.11: two-level cache.
--   * Context cache (above): key = word + sentence -> a context-specific gloss.
--     A word in a DIFFERENT sentence is a different key, so the exact gloss is
--     not reused -- but that is correct, the gloss is context-specific.
--   * Verdict cache (below): key = word alone -> "SKIP" / "KEEP". Whether a
--     word is worth annotating at all for a Chinese reader is essentially a
--     property of the WORD, not of the sentence. Caching this at word level
--     means a simple word judged SKIP once is never asked about again, no
--     matter which sentence it appears in -- the single biggest win of v2.7.11.
-- The verdict is stored in the SAME cache table under a book+"V"+word key, so
-- it survives restarts with zero migration and counts toward CACHE_LIMIT.
-- v2.8.3: book-prefixed too, for the same per-book isolation inside one file.
function M.verdictKey(word)
    return (current_book or "") .. US .. "V" .. US .. (word or "")
end
function M.getVerdict(word)
    return M.getCached(M.verdictKey(word))
end
function M.putVerdict(word, verdict)
    if not word or not verdict then return end
    M.putCache(M.verdictKey(word), verdict)
end

-- ---------------------------------------------------------------------------
-- Prompt / response helpers (pure functions, also unit-testable)
-- ---------------------------------------------------------------------------

-- Build the user message. items = { {word=..., snippet=..., gloss=...}, ... }
-- v2.7.33: send the local dictionary gloss BACK as a REFERENCE, but the system
-- prompt now forces a three-step chain so the model cannot just echo it:
--   (1) translate the WHOLE sentence, (2) independently derive the word's
--   contextual sense, (3) only THEN compare with the dictionary gloss and
--   answer KEEP if it already fits. This fixes BOTH complaints: wrong glosses
--   (the dictionary gloss is a correct anchor) and needless replacements of
--   "almost the same" senses (KEEP is the default when the sense already fits).
-- v2.7.23 had WITHHELD the gloss entirely because the old bare "KEEP if
-- accurate" prompt made the model echo it. The mandatory step-1/step-2 output
-- ("t" = full sentence translation, "g" = independently derived sense) is the
-- anchor that makes showing the gloss safe now.
function M.buildUserPrompt(items)
    local lines = {}
    for i, it in ipairs(items) do
        local snip = (it.snippet or ""):gsub("\n", " ")
        -- The page pipeline passes `lemma`, the connectivity test passes `word`.
        -- Accept both (v1.5 bugfix: reading only it.word sent empty words to the
        -- model, which is why real gloss requests returned no JSON).
        local wd = it.word or it.lemma or ""
        local lg = it.gloss or ""
        if lg ~= "" then
            lines[#lines+1] = string.format(
                '%d. 句子：%s\n   目标词：%s\n   词典释义（仅供参考，可能不准）：%s',
                i, snip, wd, lg)
        else
            lines[#lines+1] = string.format('%d. 句子：%s\n   目标词：%s', i, snip, wd)
        end
    end
    return table.concat(lines, "\n")
end

-- v2.7.33: three-step, accuracy-first prompt. Two reader complaints to fix:
--  (a) some AI senses are wrong; (b) senses "almost the same" as the local
--  dictionary still overwrite it. Old v2.7.23 prompt hid the dictionary gloss
--  entirely -> model guessed, producing wrong/awkward senses. Merely showing
--  the gloss (pre-v2.7.23) made the model echo it. This version gets both:
--  show the gloss as a REFERENCE but force a three-step chain:
--   1) translate the WHOLE sentence (auditable "t", must be non-empty);
--   2) derive the word's contextual sense INDEPENDENTLY from the sentence;
--   3) compare with the reference gloss: if it already fits this sentence,
--      return "KEEP"; only when it is clearly WRONG give a better sense.
--  Step 2 before step 3 is the anchor that prevents blind echoing. KEEP is
--  now the DEFAULT when the dictionary gloss is adequate, so "almost same"
--  no longer produces a needless replacement + ◆ marker.
--  Few-shot examples cover: correct gloss -> KEEP, wrong gloss -> new sense,
--  common/function word -> SKIP.
local SYSTEM_PROMPT = [[你是英汉翻译助手。下面每条给出一个英文句子、一个目标词，以及该词的一条词典释义（仅供参考，可能不准确）。请逐条严格按三步处理：
第一步：把整条句子翻译成自然、通顺的中文，务必结合上下文，还原它在这段话里的实际意思。
第二步：先不看词典释义，仅根据句子判断目标词"在这句话里"的确切意思——要的是语境义，不是词典第一条通用义。
第三步：把你得到的语境义与给出的词典释义作比较：
  - 若词典释义在这句话里正确、或意思基本一致（如"鼓舞"与"受到鼓舞"），则 "g" 写 "KEEP"，表示沿用词典释义、不必替换；
  - 若该词是常见词、功能词或中文读者一看就懂的词（如 was/is/have、介词、代词、连词），"g" 写 "SKIP"；
  - 只有当词典释义在这句话里明显错误、或词不达意时，"g" 才写你判断的正确释义（不超过12个汉字）。

只输出一个 JSON 对象，格式严格为 {"1":{"t":"整句译文","g":"判定"},"2":{...}}，键是序号字符串。
"t"：该句的中文译文，不能为空，不要照搬英文原句。
"g"：只能是 "KEEP"、"SKIP" 或一句不超过12个汉字的正确释义；只写意思本身，不要写「意思是」「指」「释义」等字样。
每条都要有 "t" 和 "g"。不要输出 JSON 以外的任何文字或 Markdown。
示例：
输入 句子 "He was buoyed by the news." 目标词 buoyed 词典释义"使漂浮"
输出 {"1":{"t":"他被这则消息鼓舞了。","g":"受到鼓舞"}}（词典释义在此明显错误）
输入 句子 "She smiled, buoyed by the praise." 目标词 buoyed 词典释义"受到鼓舞"
输出 {"1":{"t":"她笑了，因这番赞扬而受到鼓舞。","g":"KEEP"}}（词典释义正确）
输入 句子 "He is a teacher." 目标词 is 词典释义"是"
输出 {"1":{"t":"他是一名老师。","g":"SKIP"}}（功能词）]]

-- v2.8.0: on-demand prompt. The reader long-pressed a single word because the
-- dictionary sense did not clarify it, and tapped "AI注释语境义". This is a
-- one-word request and must ALWAYS produce a concrete, context-specific sense
-- (no KEEP/SKIP escape -- the reader explicitly wants an AI explanation). The
-- reference dictionary sense is shown only so the model can avoid repeating a
-- wrong/stale one. Same {"1":{"t":..,"g":..}} shape so parseResponse is reused.
local SYSTEM_PROMPT_ONDEMAND = [[你是英汉翻译助手。用户读英文书时遇到一个词，查了词典仍不清楚它在这句话里的确切意思，于是请求 AI 解释。请按两步处理：
第一步：把整条句子翻译成自然、通顺的中文，结合上下文。
第二步：给出目标词"在这句话里"的确切意思——要贴合语境、通俗易懂，用中文，不要照搬词典的第一条通用义；如果词典释义在此明显不对，给出正确的语境义。

只输出一个 JSON 对象，格式严格为 {"1":{"t":"整句译文","g":"词在句中的意思"}}。
"t"：该句的中文译文，不能为空。
"g"：目标词在这句话中的意思，不超过16个汉字；只写意思本身，不要写「意思是」「指」「释义」等字样，也不要写 KEEP/SKIP。
不要输出 JSON 以外的任何文字或 Markdown。
示例：输入句子 "He was buoyed by the news." 目标词 buoyed 词典释义"使漂浮"，输出 {"1":{"t":"他被这则消息鼓舞了。","g":"受到鼓舞"}}。]]
function M.ondemandSystemPrompt() return SYSTEM_PROMPT_ONDEMAND end

-- Extract the model's text from a Chat Completions response envelope, then
-- decode the JSON object of index -> gloss. Tolerates ```json fences, leading
--/trailing text, delta.content, and content arrays.
function M.parseResponse(body, expected)
    if type(body) ~= "string" or body == "" then return nil, "空响应" end
    -- If the server returned {"error": {...}} report it.
    local ok, json = pcall(require, "json")
    if not (ok and json) then return nil, "缺少 json 模块" end
    local okd, outer = pcall(json.decode, body)
    if okd and type(outer) == "table" then
        if type(outer.error) == "table" then
            return nil, "接口返回错误: " .. tostring(outer.error.message or outer.error)
        end
    end
    -- Find the content text (choices[1].message.content / delta.content).
    local content = nil
    if okd and type(outer) == "table" and type(outer.choices) == "table" then
        local c1 = outer.choices[1]
        if type(c1) == "table" then
            local msg = c1.message or c1.delta
            if type(msg) == "table" then
                content = msg.content
                if type(content) == "table" then
                    -- Some gateways split content into [{type="text",text=...}]
                    local parts = {}
                    for _, p in ipairs(content) do
                        if type(p) == "table" and type(p.text) == "string" then
                            parts[#parts+1] = p.text
                        end
                    end
                    content = table.concat(parts, "")
                end
            end
        end
    end
    if type(content) ~= "string" or content == "" then
        -- Maybe the body itself is the bare JSON object.
        content = body
    end
    -- Strip ```json ... ``` fences.
    content = content:gsub("^%s*```[jJ][sS][oO][nN]%s*", "")
    content = content:gsub("^%s*```%s*", "")
    content = content:gsub("%s*```%s*$", "")
    -- Isolate the {...} object. Lua '.' does not match newlines and LuaJIT has
    -- no %b, so locate first '{' and last '}' by plain substring search.
    local s, e = content:find("{", 1, true), nil
    if s then
        local i = #content
        while i >= s do
            if content:sub(i, i) == "}" then e = i; break end
            i = i - 1
        end
    end
    if not (s and e and e > s) then
        -- Fallback: small models sometimes ignore the JSON instruction and emit
        -- a plain numbered list ("1. 释义", "1、释义", "1:释义", "1) 释义").
        -- Parse those lines so a well-formed answer is still usable.
        local out = {}
        for line in (content .. "\n"):gmatch("([^\n]*)\n") do
            local idx, val = line:match("^%s*(%d+)%s*[%.%、:%）)%-]%s*(.-)%s*$")
            if idx and val then
                local n = tonumber(idx)
                -- v2.7.13: run the same echo-cleaning as the JSON branch.
                val = sanitizeGloss(val)
                if n and n >= 1 and (not expected or n <= expected) and val then
                    out[n] = val
                end
            end
        end
        if next(out) then return out end
        return nil, "响应中无 JSON 对象"
    end
    local js = content:sub(s, e)
    local ok2, tbl = pcall(json.decode, js)
    if not ok2 or type(tbl) ~= "table" then return nil, "JSON 解析失败" end
    -- v2.7.23: support the two-step nested form
    -- {"1":{"t":"整句译文","g":"词在句中的意思"}} while staying backward
    -- compatible with the old flat form {"1":"释义"}.
    -- "t" (sentence translation) exists to force step-1 reasoning and is
    -- intentionally NOT consumed here; only "g" (the context sense) is the
    -- displayed gloss. Keeping out[idx] a STRING preserves the whole downstream
    -- pipeline (storeBatch / verdict cache) unchanged.
    local out = {}
    for k, v in pairs(tbl) do
        local idx = tonumber(k)
        if idx and idx >= 1 and (not expected or idx <= expected) then
            local raw
            if type(v) == "table" then
                raw = v.g or v["释义"] or v["意思"]
            elseif type(v) == "string" then
                raw = v  -- legacy flat form
            end
            if type(raw) == "string" then
                -- v2.7.13: strip prompt echoes such as "需要解释的难词：苹果";
                -- nil means it was a pure echo and is dropped (local gloss kept).
                local g = sanitizeGloss(raw)
                if g then out[idx] = g end
            end
        end
    end
    if next(out) == nil then return nil, "响应中无有效释义" end
    return out
end

-- ---------------------------------------------------------------------------
-- Subprocess HTTP query. The child writes a JSON result to RESULT_FILE.
-- ---------------------------------------------------------------------------

local active = nil  -- { pid=..., started_t=... }

local function ensureDir()
    if lfs and not lfs.attributes(DATA_DIR) then
        pcall(lfs.mkdir, DataStorage:getDataDir() .. "/wordwise")
    end
end

-- This function body runs in the forked child. It must be self-contained:
-- capture only plain values, load deps lazily, write result to a file.
local function childQuery(endpoint, api_key, model, user_prompt, n, system_prompt, result_file, log_file)
    local result = { ok = false, err = "" }
    -- v3.2.6-diag: high-resolution relative clock for stage timing.
    local function hi_now()
        local ok, s = pcall(require, "socket")
        if ok and s and s.gettime then return s.gettime() end
        return os.clock()
    end
    local DIAG_T0 = hi_now()
    local function log(msg)
        if not log_file then return end
        local f = io.open(log_file, "a")
        if f then f:write(os.date("%H:%M:%S ")
            .. string.format("[+%.3fs] ", hi_now() - DIAG_T0)
            .. tostring(msg) .. "\n"); f:close() end
    end
    local function finish()
        local ok, json = pcall(require, "json")
        if ok and json then
            local f = io.open(result_file, "w")
            if f then f:write(json.encode(result)); f:close() end
        end
    end
    log("子进程启动")
    local ok, err = pcall(function()
        local socket_ok, http = pcall(require, "socket.http")
        local ltn_ok, ltn12 = pcall(require, "ltn12")
        local ssl_ok, https = pcall(require, "ssl.https")
        log(string.format("依赖: socket.http=%s ltn12=%s ssl.https=%s",
            tostring(socket_ok), tostring(ltn_ok), tostring(ssl_ok)))
        if not (socket_ok and ltn_ok) then error("缺少 socket.http/ltn12") end
        local scheme = endpoint:match("^(%a+)://")
        local request = (scheme == "https" and ssl_ok and https) or http
        if scheme == "https" and not ssl_ok then error("缺少 ssl.https（HTTPS 接口必需）") end
        local json_ok, json = pcall(require, "json")
        if not json_ok then error("缺少 json 模块") end

        -- v2.7.32 FIX: the two-step prompt (v2.7.23) asks the model to emit a
        -- FULL sentence translation "t" plus the word sense "g" for EVERY item.
        -- That is far more output than the old one-word gloss. The old budget
        -- min(1024, 96+48*n) clamp was tuned for short glosses: a whole-page
        -- first batch (30-50 words) got clamped to 1024 and its JSON was cut
        -- off mid-way -> parseResponse returned nil -> glosses=nil -> the
        -- chapter progress stayed at 0/N forever. Budget ~90 output tokens per
        -- item (sentence translation + sense + JSON), generous slack, capped
        -- at 4096. The 1-word connectivity test still gets a big enough budget.
        local budget = math.min(4096, 160 + 90 * (n or 1))
        local payload = json.encode({
            model = model,
            messages = {
                { role = "system", content = system_prompt },
                { role = "user", content = user_prompt },
            },
            -- v2.7.33: 0.2 -> 0.1 for more stable, less random glosses.
            temperature = 0.1,
            max_tokens = budget,
        })
        local resp = {}
        local headers = {
            ["Content-Type"] = "application/json",
            ["Accept"] = "application/json",
            ["Authorization"] = "Bearer " .. api_key,
            ["Content-Length"] = tostring(#payload),
        }
        -- Keep the child's timeout SHORTER than the parent's poll window so the
        -- parent never kills a request that is still legitimately in flight.
        http.TIMEOUT = 15
        if https then https.TIMEOUT = 15 end

        -- v3.2.7 FIX: force the TCP connect onto IPv4 to dodge KPW6's ~15s
        -- IPv6 timeout. KPW6 resolves api.siliconflow.cn to AAAA (2408:...) first
        -- and LuaSocket tries those before IPv4; with no usable IPv6 route the
        -- first connect blocks ~15s before falling back to IPv4. The identical
        -- request over IPv4 takes 0.05s (confirmed by the v3.2.6 diagnostic log).
        -- IMPORTANT: we do NOT rewrite the URL -- the HTTP Host header and TLS
        -- SNI must stay as the real domain, or the CDN serves the wrong cert.
        -- We only override the socket object's connect() so a hostname dials
        -- its IPv4 address; LuaSec still calls sni(original_domain) itself.
        local pok, perr = pcall(function()
            local socket = require("socket")
            -- KOReader exposes DNS helpers as the `dns` FIELD of the socket
            -- module, NOT as a standalone require("socket.dns") module.
            -- (The v3.2.7 diagnostic used socket.dns.* successfully.)
            local dns = socket and socket.dns
            if not (dns and dns.toip) then
                log("强制IPv4: socket.dns 不可用，回退默认连接")
                return
            end
            local api_host = endpoint:match("^%a+://([^/:]+)")
            if not api_host then
                log("强制IPv4: 无法从 URL 取主机名")
                return
            end
            local ipv4 = dns.toip(api_host)
            if not ipv4 then
                log("强制IPv4: DNS 未返回 IPv4，回退默认连接")
                return
            end
            local probe = socket.tcp()
            local mt = probe and getmetatable(probe)
            local idx = mt and mt.__index
            if type(idx) == "table" and type(idx.connect) == "function" then
                local orig_connect = idx.connect
                local resolved = { [api_host] = ipv4 }
                idx.connect = function(self, address, port, ...)
                    local ip = resolved[address]
                    if not ip and type(address) == "string"
                            and not address:match("^%d+%.%d+%.%d+%.%d+$") then
                        local ok, got = pcall(dns.toip, address)
                        if ok and got then
                            ip = got
                            resolved[address] = got
                        end
                    end
                    if ip then address = ip end
                    return orig_connect(self, address, port, ...)
                end
                log(string.format("强制IPv4: %s -> %s（SNI/Host 保留域名）", api_host, ipv4))
            else
                log("强制IPv4: 未能定位 socket connect，回退默认连接")
            end
            if probe then pcall(function() probe:close() end) end
        end)
        if not pok then log("强制IPv4: 异常 " .. tostring(perr)) end

        log("请求: " .. tostring(endpoint) .. " 模型=" .. tostring(model) .. " 字节=" .. tostring(#payload))
        local treq = hi_now()
        local _, code = request.request({
            url = endpoint, method = "POST", headers = headers,
            source = ltn12.source.string(payload),
            sink = ltn12.sink.table(resp),
        })
        log(string.format("请求总耗时: %.3fs", hi_now() - treq))
        local text = table.concat(resp)
        result.code = code
        result.body = text
        log("响应: HTTP " .. tostring(code) .. " 字节=" .. tostring(#text))
        if code ~= 200 then
            result.err = "HTTP " .. tostring(code) .. (text ~= "" and (": " .. text:sub(1, 160)) or "")
            log("失败: " .. result.err)
            return
        end
        result.ok = true
    end)
    if not ok then
        result.err = tostring(err)
        log("异常: " .. result.err)
    end
    finish()
end

-- Start an async query. items = {{word, snippet, gloss}, ...}.
-- opts (optional): endpoint, system_prompt -- used by the connectivity test.
-- Returns true if a subprocess was launched, false otherwise.
function M.queryAsync(items, on_done, opts)
    opts = opts or {}
    if not (M.isEnabled() and M.isConfigured() and M.canAsync()) then return false end
    if active then return false end  -- still one in flight
    ensureDir()
    os.remove(RESULT_FILE)
    os.remove(LOG_FILE)

    local endpoint = opts.endpoint or M.normalizeEndpoint(M.getEndpoint())
    local key, model = M.getKey(), M.getModel()
    local system_prompt = opts.system_prompt or SYSTEM_PROMPT
    M.last_endpoint = endpoint
    M.last_error = nil
    local user_prompt = M.buildUserPrompt(items)
    local n = #items

    local pid = FFIUtil.runInSubProcess(function()
        childQuery(endpoint, key, model, user_prompt, n, system_prompt, RESULT_FILE, LOG_FILE)
    end)
    if not pid then
        M.last_error = "无法启动后台子进程（当前 KOReader 不支持）"
        return false
    end
    active = { pid = pid, on_done = on_done, expected = n, polls = 0, max_polls = 70 }
    -- Non-blocking poll every 0.3s (70 * 0.3 = 21s wall-clock cap). The child
    -- gives up at 15s, so we never terminate a request that is still alive.
    local UIManager = require("ui/uimanager")
    local function poll()
        if not active then return end
        active.polls = active.polls + 1
        local done = FFIUtil.isSubProcessDone(active.pid, false)
        if not done and active.polls < active.max_polls then
            UIManager:scheduleIn(0.3, poll)
            return
        end
        if not done then
            pcall(FFIUtil.terminateSubProcess, active.pid)
        end
        local cur = active
        active = nil
        local result = { ok = false, err = done and "子进程无结果输出" or "请求超时（>21 秒）" }
        local f = io.open(RESULT_FILE, "r")
        if f then
            local s = f:read("*a"); f:close()
            local ok, json = pcall(require, "json")
            if ok and json and s and s ~= "" then
                local ok2, tbl = pcall(json.decode, s)
                if ok2 and type(tbl) == "table" then result = tbl end
            end
        end
        os.remove(RESULT_FILE)
        local glosses
        if result.ok and result.body then
            local g, err = M.parseResponse(result.body, cur.expected)
            if g then glosses = g else result.err = err end
        end
        M.last_error = (result.err ~= "" and result.err) or nil
        local diag = { code = result.code, body = result.body, endpoint = endpoint }
        if cur.on_done then cur.on_done(glosses, result.err, diag) end
    end
    UIManager:scheduleIn(0.3, poll)
    return true
end

-- One-click connectivity test: run a tiny request through the exact same
-- subprocess path, then report HTTP status / raw body so a bad address, key
-- or model name becomes immediately visible instead of silently failing.
function M.testAsync(on_done)
    local problems = {}
    if not M.isEnabled() then
        problems[#problems+1] = "未启用：请先在 AI 菜单打开「启用 AI 释义」开关"
    end
    if not M.isConfigured() then
        problems[#problems+1] = "未填全：API 地址、密钥、模型名三项都必须填写"
    end
    if not M.canAsync() then
        problems[#problems+1] = "当前 KOReader 不支持后台子进程，无法发起请求"
    end
    if M.isBusy() then
        problems[#problems+1] = "已有一个请求在进行中，请稍后再试"
    end
    if #problems > 0 then
        on_done(nil, table.concat(problems, "\n"), { test = true })
        return
    end
    local item = { word = "test", snippet = "Connectivity check.", gloss = "测试" }
    local started = M.queryAsync({ item }, function(glosses, err, diag)
        if diag then diag.test = true end
        on_done(glosses, err, diag)
    end, {
        endpoint = M.normalizeEndpoint(M.getEndpoint()),
        system_prompt = '你是连接测试助手。只输出一个 JSON 对象：{"1":"OK"}，不要任何其他文字。',
    })
    if not started then
        on_done(nil, M.last_error or "无法启动请求", { test = true })
    end
end

function M.cancel()
    if active then
        pcall(FFIUtil.terminateSubProcess, active.pid)
        active = nil
    end
end

function M.isBusy()
    return active ~= nil
end

return M
