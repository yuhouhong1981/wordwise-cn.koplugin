--[[--
Word Wise: draw short definitions above difficult words (like Kindle's Word
Wise) as a per-page overlay on the ORIGINAL book — no copy, no file rewrite.

How it works:
  * A view module registered with ReaderView paints gloss strings on top of the
    page. For the current page we walk the visible words, look each up in the
    dictionary, and remember a screen box + gloss for the difficult ones.
  * Glosses are drawn in the gap above each line (like the pinyin plugin). We do
    NOT change the book's line spacing: glosses are pushed apart along a line
    and lifted above any glyph that pokes out of its line box, so the reader's
    preferred spacing is preserved and even large headings don't get covered.
  * Hints are recomputed on every page turn / re-render, so only the visible
    page is ever processed.

@module koplugin.wordwise
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local Font = require("ui/font")
local InputDialog = require("ui/widget/inputdialog")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local Menu = require("ui/widget/menu")
local SpinWidget = require("ui/widget/spinwidget")
-- TextWidget is what the pinyin plugin uses to paint each annotation: paintTo's
-- third argument is the TEXT TOP (not a baseline), so placement needs no font
-- ascent/baseline guesswork -- exactly the mechanism verified on device.
local TextWidget = require("ui/widget/textwidget")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local _ = require("gettext")
local T = require("ffi/util").template

-- v3.2.29: safe DPI scaling. The global `Screen` is not guaranteed to expose
-- `scaleBySize` in every KOReader build; a bare `Screen:scaleBySize(n)` in the
-- init() button-registration path once aborted init entirely (no glosses drawn).
-- Resolve the screen object defensively and fall back to the raw value.
local function safeScaleBySize(n)
    local screens = {}
    local okdev, Device = pcall(require, "device")
    if okdev and Device and Device.screen then screens[#screens + 1] = Device.screen end
    if rawget(_G, "Screen") then screens[#screens + 1] = rawget(_G, "Screen") end
    for _, scr in ipairs(screens) do
        if type(scr) == "table" and type(scr.scaleBySize) == "function" then
            local ok, v = pcall(scr.scaleBySize, scr, n)
            if ok and type(v) == "number" then return v end
        end
    end
    return n
end

-- v3.3: width for the "固定为默认义" button = half of the button row, so the
-- row splits 50/50 between the AI gloss button and this one. The row has two
-- buttons: AI gloss (un-sized) and 固定为默认义 (sized). ButtonTable gives the
-- un-sized button all remaining width, so setting this button's width to
-- (table_w - sep)/2 makes both buttons equal width with matching font size.
-- popup_width is the DictQuickLookup instance width; when omitted it is derived
-- from the screen. Returns nil on any failure (caller then leaves width unset).
local function wordwiseHalfRowWidth(popup_width)
    local okS, Size = pcall(require, "ui/size")
    if not okS or not Size then return nil end
    local w = popup_width
    if type(w) ~= "number" then
        local screens = {}
        local okdev, Device = pcall(require, "device")
        if okdev and Device and Device.screen then screens[#screens + 1] = Device.screen end
        if rawget(_G, "Screen") then screens[#screens + 1] = rawget(_G, "Screen") end
        for _, scr in ipairs(screens) do
            if type(scr) == "table" and type(scr.getWidth) == "function" then
                local okw, sw = pcall(scr.getWidth, scr)
                if okw and type(sw) == "number" then
                    local m = (Size.margin and Size.margin.default) or 0
                    w = sw - 2 * m
                    break
                end
            end
        end
    end
    if type(w) ~= "number" or w <= 0 then return nil end
    local frame = (Size.border and Size.border.window) or 0
    local pad = (Size.padding and Size.padding.default) or 0
    local sep = (Size.line and Size.line.medium) or 0
    local table_w = w - 2 * frame - 2 * pad
    if table_w <= 0 then return nil end
    local half = math.floor((table_w - sep) / 2)
    if half <= 0 then return nil end
    return half
end

-- ===== SINGLE SOURCE OF TRUTH FOR THE VERSION NUMBER =====
-- Every version string shown INSIDE the plugin (the "关于（vX）" menu entry and
-- the "当前版本：vX" line in the About dialog) is derived from this one value.
-- WHEN RELEASING A NEW VERSION: update PLUGIN_VERSION here, _meta.lua
-- (fullname + description) and README.md (version head + changelog). That's it
-- -- the menu and About text below follow automatically, so they can never
-- drift out of sync again.
-- VERSIONING RULE: skip any version number containing the digit four
-- (e.g. go straight from 3.53 to 3.55); the user does not want that digit
-- in version numbers.
local PLUGIN_VERSION = "3.80"

-- v2.7.14: an AI gloss that merely repeats the local dictionary gloss adds no
-- context-specific value. Treat it as KEEP: leave the local text alone and do
-- not attach the ◆ marker.
-- v2.7.33: add a CONSERVATIVE semantic approximation as a local backstop for
-- the AI's own KEEP verdict: strip common modifiers/particles and compare
-- again, so "受到鼓舞" == "鼓舞", "感到高兴" == "高兴". Deliberately do NOT do
-- arbitrary substring matching -- "苹果" vs "苹果树" must stay distinct so a
-- real context sense is not silently discarded. CJK is handled with byte-safe
-- string.sub (Lua 5.1 patterns are byte-based).
local GLOSS_MODIFIERS = {
    "受到", "得到", "感到", "觉得", "深深地", "深深地", "非常", "十分",
    "大大地", "极为", "挺", "被", "使", "令", "让", "叫", "予以",
    "一种", "那种", "这个", "那个",
}
local GLOSS_PARTICLES = { "的", "了", "着", "过" }
local function sameGloss(a, b)
    if type(a) ~= "string" or type(b) ~= "string" then return false end
    local function norm(s)
        return (s:gsub("%s+", ""):lower())
    end
    local na, nb = norm(a), norm(b)
    if na == nb then return true end
    local function strip(s)
        local changed = true
        while changed do
            changed = false
            for _, m in ipairs(GLOSS_MODIFIERS) do
                if #m <= #s and s:sub(1, #m) == m then
                    s = s:sub(#m + 1); changed = true
                end
                if #m <= #s and s:sub(-#m) == m then
                    s = s:sub(1, -#m - 1); changed = true
                end
            end
        end
        for _, p in ipairs(GLOSS_PARTICLES) do
            if #p <= #s and s:sub(-#p) == p then s = s:sub(1, -#p - 1) end
        end
        return s
    end
    local sa, sb = strip(na), strip(nb)
    return sa ~= "" and sb ~= "" and sa == sb
end

-- v2.8.8: separator is now the SAME diamond "◆" used for the AI gloss marker,
-- so the AI context sense is bracketed by two diamonds -- "◆<AI sense>◆<local
-- sense>" -- which marks it clearly and needs no font beyond the one already
-- required by the ◆ marker. CJK fonts have no mid-size solid dot, so a diamond
-- is both clearer and more consistent than the old "|"/"●"/"•" separators.
-- v2.8.7: separator was a small bullet "•" (U+2022).
-- v2.8.6: separator was a solid black dot "●" (U+25CF).
-- v2.8.5: when an AI context sense is shown for a word, keep the local
-- dictionary sense visible alongside it so the reader can still see the word's
-- other meanings. The displayed text becomes "<AI sense><sep><local sense>";
-- the leading ◆ marker is added later by paintHints from h.ai_gloss, so the final
-- gloss reads "◆<AI sense>◆<local sense>".
local AI_GLOSS_SEP = "◆"
local function combineAIGloss(ai_text, local_text)
    if not local_text or local_text == "" then return ai_text end
    if not ai_text or ai_text == "" then return local_text end
    return ai_text .. AI_GLOSS_SEP .. local_text
end

local WordWiseDB = require("wordwise_db")
local WordWiseKindle = require("wordwise_kindle")
local WordWiseL10N = require("wordwise_l10n")
-- v2.4.2: the hold-and-drag picker (wordwise_picker.lua, v2.4.0/2.4.1) is no
-- longer used — it did not render correctly on the user's Kindle. The input
-- dialog is the correction UI again. The picker file is kept in the package
-- for reference but is never required here.
-- Optional AI glosses (off by default, self-contained; loads its heavy
-- dependencies only when a request is actually made).
local WordWiseAI = require("wordwise_ai")
-- v3.0.0: 划词翻译接管（WordGloss live 骨架 + 多引擎），按需加载模块本身很轻。
local WordWiseLive = require("wordwise_live")
local WordWiseTranslate = require("wordwise_translate")
-- v3.2.0: 标注同步（多台 Kindle 之间合并个人数据，单文件导出/导入）。
local WordWiseSync = require("wordwise_sync")

-- The plugin ships a built-in open dictionary (bundled beside this file), but a
-- user-supplied canonical-schema database dropped into WW_DIR overrides it — so
-- you can swap in your own (e.g. a personal Kindle-derived DB) without deleting
-- anything. Resolution order: WW_DIR/wordwise.db, first *.db in WW_DIR, bundled.
local WW_DIR = DataStorage:getDataDir() .. "/wordwise"

-- v2.7.0: per-word user data (取消/显示注释的词、查词更正) lives in its OWN file
-- under WW_DIR instead of KOReader's shared settings.reader.lua. Benefit: the
-- accumulated per-word state is a single portable file — copy WW_DIR to another
-- device and every marking/correction comes along, without touching unrelated
-- settings. WW_DIR already holds the user DB, so migrating = copying that dir.
-- Starts empty on a fresh install (no legacy auto-migration); just re-mark the
-- few words you need on each device.
-- Keys here: wordwise_known_words, wordwise_forced_words,
-- wordwise_corrections, wordwise_corrections_surface.
local USERDATA_FILE = WW_DIR .. "/wordwise_userdata.lua"
local userdata = nil  -- lazily opened LuaSettings instance

local function getUserdata()
    if userdata then return userdata end
    -- Ensure the data dir exists (it is normally created by getDB, but a fresh
    -- install may reach user data first).
    if lfs.attributes(WW_DIR, "mode") ~= "directory" then
        lfs.mkdir(WW_DIR)
    end
    userdata = LuaSettings:open(USERDATA_FILE)
    return userdata
end

-- Read/write a per-word user-data key. All four keys now go through these two
-- helpers so no call site touches G_reader_settings for word-level state.
local function readUserData(key)
    return getUserdata():readSetting(key)
end
local function writeUserData(key, value)
    getUserdata():saveSetting(key, value):flush()
end

-- Directory this plugin was loaded from, used to find the bundled dictionary.
local PLUGIN_ROOT = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("[^/\\]+$", "")
local BUNDLED_DB = PLUGIN_ROOT .. "wordwise.db"

-- Word count N: gloss the N rarest words in the dictionary (rank <= N).
-- Four named presets mirror the pinyin plugin's rank tiers; a custom N can be
-- typed in the spin widget. Ranks come from the dictionary's `rank` column.
-- v3.2.18: tiers retuned for the frq-based rebuilt dictionary (48,372 ranked
-- words). In an ordinary novel almost every word is a high-frequency one
-- sitting at rank 40000+, so the tiers spread over the range where real
-- reading happens. DEFAULT is a custom value between tier 3 and tier 4.
local WORD_COUNT_PRESETS = { 20000, 30000, 40000, 48372 }  -- rarest -> all
local DEFAULT_WORD_COUNT = 45000  -- custom default (between tier 3 and 4)
local WORD_COUNT_MAX = 55000      -- upper bound for the custom-entry widget
-- Total number of dictionary entries (v3.21: 49031), used only as a fallback
-- for "N common words are not glossed" when the DB cannot be queried. The
-- custom spin widget normally calls WordWiseDB:countAboveRank(n) for the exact
-- count of entries with rank > n, which accounts for rank gaps and duplicates.
local WORD_COUNT_TOTAL = 49031
-- Gloss font: use KOReader's CJK body font ("cfont") so Chinese definitions
-- render with proper glyphs; "infofont" (NotoSans) lacks full CJK coverage.
local GLOSS_FONT_FACE = "cfont"
local GLOSS_FONT_SIZE = 14        -- default hint font size (adjustable 6..28)
local GLOSS_FONT_MIN = 6          -- selectable hint font-size range (slider)
local GLOSS_FONT_MAX = 28
-- v2.7.21: the gloss font face is user-selectable. When unset, it follows
-- GLOSS_FONT_FACE ("cfont", KOReader's CJK body font). A chosen value is a
-- FreeType font name (e.g. "NotoSansCJKsc-Regular.otf") that Font:getFace
-- accepts; we verify it against the installed font list before using it.
local GLOSS_FONT_FACE_SETTING = "wordwise_gloss_font_face"
local GLOSS_FONT_FACE_DEFAULT = "cfont"  -- "follow body/CJK font"
-- Maximum number of glosses drawn on any single text line. Lower values keep
-- the page uncluttered and easier to read; higher values show more words.
-- 0 means "no limit" (only horizontal de-overlap applies).
local DEFAULT_MAX_PER_LINE = 3
local MAX_PER_LINE_MIN = 0
local MAX_PER_LINE_MAX = 5
local WORD_WALK_GUARD = 4000       -- hard cap on words scanned per page

-- Layout mirrors the pinyin plugin: glosses are TextWidgets placed above the
-- line box and pushed apart along a line (resolveOverlap, never overlapping).
-- We deliberately do NOT change the book's line spacing.
local AVG_CHAR_W = 0.52            -- English average glyph width / font size
local GLYPH_HEIGHT_RATIO = 1.2     -- glyph height (ascent+descent) / font size
-- Vertical nudge of the gloss, in screen pixels. The exact glyph-top offset
-- from crengine's line-box top varies by book/font/engine version, so a
-- user-facing slider is the reliable way to make the gloss hug the word on every
-- device. Negative lifts the gloss (further above the word), positive lowers it
-- (closer to the word). Applied on top of the geometry-derived anchor.
local DEFAULT_VERT_OFFSET = 0
local VERT_OFFSET_MIN = -24
local VERT_OFFSET_MAX = 24
-- Marker under each annotated word: user-pickable WAVY line, DASHED line, or
-- a thin solid UNDERLINE (Kindle-native style). All share one vertical
-- position nudge (marker offset). Each has its own adjustable parameters via
-- spin widgets, like the gloss position.
local DEFAULT_MARKER_STYLE = "wavy"     -- "wavy" | "dashed" | "underline"
local DEFAULT_MARKER_OFFSET = 0
local MARKER_OFFSET_MIN = -24
local MARKER_OFFSET_MAX = 24
-- Wavy line parameters: stroke thickness, wave height (amplitude) and
-- half-wavelength in pixels (smaller = denser waves).
local DEFAULT_WAVY_THICKNESS = 1
local WAVY_THICKNESS_MIN = 1
local WAVY_THICKNESS_MAX = 4
local DEFAULT_WAVY_AMPLITUDE = 2
local WAVY_AMPLITUDE_MIN = 1
local WAVY_AMPLITUDE_MAX = 6
local DEFAULT_WAVY_LENGTH = 5
local WAVY_LENGTH_MIN = 3
local WAVY_LENGTH_MAX = 12
-- Dashed line parameters: stroke thickness, dash length and gap length.
local DEFAULT_DASHED_THICKNESS = 1
local DASHED_THICKNESS_MIN = 1
local DASHED_THICKNESS_MAX = 8
local DEFAULT_DASHED_LENGTH = 5
local DASHED_LENGTH_MIN = 2
local DASHED_LENGTH_MAX = 16
local DEFAULT_DASHED_GAP = 4
local DASHED_GAP_MIN = 2
local DASHED_GAP_MAX = 16
-- Thickness of the underline marker, in pixels (1 = classic thin Kindle rule).
local DEFAULT_UNDERLINE_THICKNESS = 1
local UNDERLINE_THICKNESS_MIN = 1
local UNDERLINE_THICKNESS_MAX = 8
-- Gloss separator: wrap each displayed gloss so adjacent glosses are told
-- apart. User-pickable: none | 「」 (single corner) | 『』 (double corner) |
-- 〔〕 (hexagon). Default stays 『』 (double). Applied only at paint time
-- (not stored), so it never touches AI/cache/SKIP logic. No inner spaces.
local GLOSS_SEP_NONE    = "none"
local GLOSS_SEP_SINGLE  = "single"
local GLOSS_SEP_DOUBLE  = "double"
local GLOSS_SEP_HEXAGON = "hexagon"
local DEFAULT_GLOSS_SEP = GLOSS_SEP_DOUBLE
local GLOSS_SEP_PAIRS = {
    [GLOSS_SEP_SINGLE]  = { "「", "」" },
    [GLOSS_SEP_DOUBLE]  = { "『", "』" },
    [GLOSS_SEP_HEXAGON] = { "〔", "〕" },
}
-- Display label key for each marker style (used by the picker's title).
-- v2.7.20: dot/arrow were replaced by wavy/dashed. Old persisted values are
-- migrated in getMarkerStyle so existing users keep a valid, close-looking
-- style (dot -> wavy, arrow -> dashed).
local MARKER_STYLE_L10N = {
    wavy      = "marker_wavy",
    dashed    = "marker_dashed",
    underline = "marker_underline",
}

-- Display label key for each separator (used by the picker's title).
local GLOSS_SEP_L10N = {
    [GLOSS_SEP_NONE]    = "sep_none",
    [GLOSS_SEP_SINGLE]  = "sep_single",
    [GLOSS_SEP_DOUBLE]  = "sep_double",
    [GLOSS_SEP_HEXAGON] = "sep_hexagon",
}

-- v2.7.21: enumerate the fonts installed on the device for the gloss-font
-- picker. FontList is KOReader's own registry (bundled fonts + the user's font
-- directory). Each entry is { face = <name Font:getFace accepts>, label = <ui
-- name> }. Results are cached for the session (the underlying FontList caches
-- its own scan, but we avoid building the table on every menu open).
local gloss_font_cache = nil
local function scanGlossFonts()
    if gloss_font_cache then return gloss_font_cache end
    local out = {}
    local ok, FontList = pcall(require, "fontlist")
    if ok and FontList then
        local ok2, paths = pcall(FontList.getFontList, FontList)
        if ok2 and type(paths) == "table" then
            local seen = {}
            for _, path in ipairs(paths) do
                local base = path:match("([^/\\]+)$") or path
                if base ~= "" and not seen[base] then
                    seen[base] = true
                    local label = base:gsub("%.[^.]+$", "")  -- strip extension
                    -- Prefer a readable/localized family name from font metadata.
                    local localized = nil
                    if type(FontList.getLocalizedFontName) == "function" then
                        pcall(function()
                            localized = FontList:getLocalizedFontName(path, 0)
                        end)
                    end
                    if localized and localized ~= "" then
                        label = localized
                    else
                        local info = type(FontList.fontinfo) == "table"
                            and FontList.fontinfo[path] or nil
                        local first = type(info) == "table" and info[1] or nil
                        if first and type(first.name) == "string" and first.name ~= "" then
                            label = first.name
                        end
                    end
                    out[#out + 1] = { face = base, label = label }
                end
            end
        end
    end
    table.sort(out, function(a, b) return a.label < b.label end)
    gloss_font_cache = out
    return out
end

local WordWise = WidgetContainer:extend{
    name = "wordwise",
    is_doc_only = true,
}

-- Only reflowable (crengine) documents expose the word/box APIs we need.
function WordWise:isSupportedDocument()
    return self.ui and self.ui.document and self.ui.rolling ~= nil and not self.ui.paging
end

-- Number of rarest words to gloss (rank <= N). Stored directly as an integer.
function WordWise:getWordCount()
    local v = G_reader_settings:readSetting("wordwise_word_count")
    if type(v) ~= "number" or v < 1 then return DEFAULT_WORD_COUNT end
    return math.floor(v)
end

-- Which named tier the current word count matches (1..5), or 0 for a custom N.
function WordWise:currentTier()
    local n = self:getWordCount()
    for i, preset in ipairs(WORD_COUNT_PRESETS) do
        if n == preset then return i end
    end
    return 0
end

function WordWise:getGlossFontSize()
    return G_reader_settings:readSetting("wordwise_gloss_font_size") or GLOSS_FONT_SIZE
end

-- v2.7.21: which font face the gloss text uses. Unset/"cfont" = follow the
-- body/CJK font (the historical behaviour). Any other value is a font name
-- from the installed-font list.
function WordWise:getGlossFontFace()
    local v = G_reader_settings:readSetting(GLOSS_FONT_FACE_SETTING)
    if type(v) ~= "string" or v == "" then return GLOSS_FONT_FACE_DEFAULT end
    return v
end

-- Human-readable label of the current face choice, for the menu line.
function WordWise:getGlossFontFaceLabel()
    local choice = self:getGlossFontFace()
    if choice == GLOSS_FONT_FACE_DEFAULT then return self:tr("gloss_font_follow") end
    for _, f in ipairs(scanGlossFonts()) do
        if f.face == choice then return f.label end
    end
    return choice  -- stale value: show the raw face name
end

-- Build the TextWidget face for the current font choice + size, with a safe
-- fallback to cfont if the chosen font was removed or fails to load.
function WordWise:makeGlossFace(size)
    local choice = self:getGlossFontFace()
    local ok, face = true, nil
    if choice ~= GLOSS_FONT_FACE_DEFAULT then
        ok, face = pcall(Font.getFace, Font, choice, size)
    end
    if not ok or not face then
        ok, face = pcall(Font.getFace, Font, GLOSS_FONT_FACE, size)
    end
    if not ok or not face then return nil end
    return face
end

-- Maximum glosses allowed on a single text line (0 = unlimited). Keeps dense
-- pages readable; rarer words win when the limit forces a choice.
function WordWise:getMaxPerLine()
    local v = G_reader_settings:readSetting("wordwise_max_per_line")
    if v == nil then return DEFAULT_MAX_PER_LINE end
    -- v3.2.24: clamp legacy values (old range went up to 8) into the new 0~5 range
    if v > MAX_PER_LINE_MAX then return MAX_PER_LINE_MAX end
    if v < MAX_PER_LINE_MIN then return MAX_PER_LINE_MIN end
    return v
end

-- Whether to draw a thin underline just BELOW each annotated word (pinyin-style
-- marking). On by default. Global, like the hint level.
function WordWise:getShowUnderline()
    return G_reader_settings:nilOrTrue("wordwise_show_underline")
end

-- Gloss separator style: any key in GLOSS_SEP_PAIRS, or "none".
-- Defaults to "double". Migrates the old boolean wordwise_gloss_bracket:
-- true -> double, false -> none, so existing choices survive the upgrade.
-- Validation is table-driven so adding a new separator needs no change here.
function WordWise:getGlossSep()
    local v = G_reader_settings:readSetting("wordwise_gloss_sep")
    if v == GLOSS_SEP_NONE or GLOSS_SEP_PAIRS[v] then
        return v
    end
    local old = G_reader_settings:readSetting("wordwise_gloss_bracket")
    if old == false then return GLOSS_SEP_NONE end
    return DEFAULT_GLOSS_SEP
end

-- Draw glosses in a softer dark gray instead of black, to reduce visual noise
-- (same idea as the pinyin plugin's "深灰" option). Controls the GLOSS text
-- only; the word marker has its own independent switch below.
function WordWise:getGray()
    return G_reader_settings:readSetting("wordwise_gray") == true
end

-- v2.7.4: mark reader-made gloss corrections so they are instantly
-- distinguishable from dictionary/AI glosses. The marker was a self-drawn
-- pencil through v2.7.8 and a solid dot in v2.7.9; v2.7.10 settled on the
-- simple ※ glyph. Default ON: a reader who corrects a gloss wants to see
-- which ones they touched.
function WordWise:getMarkCorrected()
    local v = G_reader_settings:readSetting("wordwise_mark_corrected")
    if type(v) == "boolean" then return v end
    return true
end

-- v2.7.16: the ★ (forced-always-show) and ◆ (AI context gloss) glyphs get
-- their own switches, independent of ※. All three default ON so the upgrade
-- keeps the exact current appearance; turning one off hides only its glyph.
function WordWise:getMarkForced()
    local v = G_reader_settings:readSetting("wordwise_mark_forced")
    if type(v) == "boolean" then return v end
    return true
end

function WordWise:getMarkAI()
    local v = G_reader_settings:readSetting("wordwise_mark_ai")
    if type(v) == "boolean" then return v end
    return true
end

-- v3.76: show US IPA before the POS tag in inline glosses, separated by one
-- half-width space, e.g. "ˈsɛkənd n.秒 a.第二的...". Default OFF so upgrades
-- keep the exact current appearance. The IPA comes from the optional
-- `phonetic` table and never modifies entry.gloss (corrections/AI stay clean).
function WordWise:getShowPhonetic()
    return G_reader_settings:readSetting("wordwise_show_phonetic") == true
end

-- Color of the word marker (wavy/dashed/underline), independent of the gloss.
-- If the user has never set it, inherit the legacy wordwise_gray value so an
-- upgrade keeps the exact same look; once toggled it becomes independent.
function WordWise:getMarkerGray()
    local v = G_reader_settings:readSetting("wordwise_marker_gray")
    if type(v) == "boolean" then return v end
    return G_reader_settings:readSetting("wordwise_gray") == true
end

-- Fine vertical nudge for the gloss, in screen pixels. Always a number;
-- missing/invalid settings fall back to DEFAULT_VERT_OFFSET.
function WordWise:getVertOffset()
    local v = G_reader_settings:readSetting("wordwise_vert_offset")
    if type(v) ~= "number" then return DEFAULT_VERT_OFFSET end
    if v < VERT_OFFSET_MIN then return VERT_OFFSET_MIN end
    if v > VERT_OFFSET_MAX then return VERT_OFFSET_MAX end
    return v
end

-- v1.11 hard-exclusion switches. All default ON (nilOrTrue). Each can be
-- turned off individually from the "选词排除规则" submenu as an escape hatch.
function WordWise:getExcludeCapitalized()
    return G_reader_settings:nilOrTrue("wordwise_exclude_capitalized")
end
function WordWise:getExcludeContractions()
    return G_reader_settings:nilOrTrue("wordwise_exclude_contractions")
end
function WordWise:getExcludeAuxiliaries()
    return G_reader_settings:nilOrTrue("wordwise_exclude_auxiliaries")
end
function WordWise:getExcludeShortWords()
    return G_reader_settings:nilOrTrue("wordwise_exclude_short_words")
end

-- Marker style: "wavy" (wavy line), "dashed" (dashed line), or "underline"
-- (thin Kindle-style rule). v2.7.20 replaced dot/arrow with wavy/dashed:
-- migrate an old persisted value so an upgrade keeps a valid, close-looking
-- style instead of falling back to the default. Invalid values -> default.
function WordWise:getMarkerStyle()
    local v = G_reader_settings:readSetting("wordwise_marker_style")
    if v == "dot" then return "wavy" end
    if v == "arrow" then return "dashed" end
    if v ~= "wavy" and v ~= "dashed" and v ~= "underline" then return DEFAULT_MARKER_STYLE end
    return v
end

-- Vertical nudge of the marker, in screen pixels, shared by all three styles.
-- Negative moves it up (closer to / onto the word), positive moves it down.
-- Migrates the old wordwise_arrow_offset key so existing settings survive.
function WordWise:getMarkerOffset()
    local v = G_reader_settings:readSetting("wordwise_marker_offset")
    if type(v) ~= "number" then
        v = G_reader_settings:readSetting("wordwise_arrow_offset")
    end
    if type(v) ~= "number" then return DEFAULT_MARKER_OFFSET end
    v = math.floor(v)
    if v < MARKER_OFFSET_MIN then return MARKER_OFFSET_MIN end
    if v > MARKER_OFFSET_MAX then return MARKER_OFFSET_MAX end
    return v
end

-- Generic clamped integer reader for a marker parameter.
local function clampedSetting(key, default, vmin, vmax)
    local v = G_reader_settings:readSetting(key)
    if type(v) ~= "number" then return default end
    v = math.floor(v)
    if v < vmin then return vmin end
    if v > vmax then return vmax end
    return v
end

-- Wavy line: stroke thickness, wave height (amplitude), half-wavelength.
function WordWise:getWavyThickness()
    return clampedSetting("wordwise_wavy_thickness", DEFAULT_WAVY_THICKNESS,
        WAVY_THICKNESS_MIN, WAVY_THICKNESS_MAX)
end
function WordWise:getWavyAmplitude()
    return clampedSetting("wordwise_wavy_amplitude", DEFAULT_WAVY_AMPLITUDE,
        WAVY_AMPLITUDE_MIN, WAVY_AMPLITUDE_MAX)
end
function WordWise:getWavyLength()
    return clampedSetting("wordwise_wavy_length", DEFAULT_WAVY_LENGTH,
        WAVY_LENGTH_MIN, WAVY_LENGTH_MAX)
end

-- Dashed line: stroke thickness, dash length and gap length.
function WordWise:getDashedThickness()
    return clampedSetting("wordwise_dashed_thickness", DEFAULT_DASHED_THICKNESS,
        DASHED_THICKNESS_MIN, DASHED_THICKNESS_MAX)
end
function WordWise:getDashedLength()
    return clampedSetting("wordwise_dashed_length", DEFAULT_DASHED_LENGTH,
        DASHED_LENGTH_MIN, DASHED_LENGTH_MAX)
end
function WordWise:getDashedGap()
    return clampedSetting("wordwise_dashed_gap", DEFAULT_DASHED_GAP,
        DASHED_GAP_MIN, DASHED_GAP_MAX)
end

-- Thickness of the underline marker, in pixels, clamped to
-- [UNDERLINE_THICKNESS_MIN, UNDERLINE_THICKNESS_MAX]; missing -> default.
function WordWise:getUnderlineThickness()
    return clampedSetting("wordwise_underline_thickness", DEFAULT_UNDERLINE_THICKNESS,
        UNDERLINE_THICKNESS_MIN, UNDERLINE_THICKNESS_MAX)
end

-- Resolve the dictionary path: a user DB in WW_DIR (wordwise.db, else the first
-- *.db found there) overrides the dictionary bundled with the plugin. If none
-- is present but this is a Kindle with its own Word Wise corpus on disk, that
-- is converted once into WW_DIR/wordwise.db and used from then on (personal
-- use only -- see wordwise_kindle.lua). Cached (nil = not yet resolved, false
-- = none).
function WordWise:getDBPath()
    if self._db_path ~= nil then
        return self._db_path or nil
    end
    self._db_path = false
    if lfs.attributes(WW_DIR, "mode") == "directory" then
        local preferred = WW_DIR .. "/wordwise.db"
        if lfs.attributes(preferred, "mode") == "file" then
            self._db_path = preferred
            return preferred
        end
        for name in lfs.dir(WW_DIR) do
            if name:match("%.db$") then
                self._db_path = WW_DIR .. "/" .. name
                return self._db_path
            end
        end
    end
    if WordWiseKindle.available() then
        if lfs.attributes(WW_DIR, "mode") ~= "directory" then
            lfs.mkdir(WW_DIR)
        end
        -- One-time conversion; on slow device storage this can take a while,
        -- so show something rather than leave the UI looking hung.
        local info = InfoMessage:new{
            text = self:tr("building"),
        }
        UIManager:show(info)
        UIManager:forceRePaint()
        local converted = WW_DIR .. "/wordwise.db"
        local ok = WordWiseKindle.convert(WordWiseKindle.KLLD_PATH, converted, BUNDLED_DB)
        UIManager:close(info)
        if ok then
            self._db_path = converted
            return converted
        end
    end
    if lfs.attributes(BUNDLED_DB, "mode") == "file" then
        self._db_path = BUNDLED_DB
        return BUNDLED_DB
    end
    return nil
end

function WordWise:getDB()
    if self.db == nil then
        local path = self:getDBPath()
        self.db = (path and WordWiseDB.open(path)) or false
    end
    return self.db or nil
end

function WordWise:hasDB()
    return self:getDBPath() ~= nil
end

-- Enabled state is per-book (stored in the book's sidecar), so each book
-- remembers whether Word Wise is on. Off by default: a book is only affected
-- once the reader turns it on there.
function WordWise:isEnabled()
    local ds = self.ui and self.ui.doc_settings
    return (ds and ds:isTrue("wordwise_enabled")) or false
end

-- Known words: lemmas the user has marked "I already know this word" from the
-- dictionary popup. Stored as a set { [lemma] = true } and suppressed from
-- hints across every book (global, like the hint level). Keyed by lemma so all
-- inflected forms of a word are hidden once it is marked known.
function WordWise:getKnownWords()
    if self.known_words == nil then
        self.known_words = readUserData("wordwise_known_words") or {}
    end
    return self.known_words
end

function WordWise:isWordKnown(lemma)
    return lemma ~= nil and self:getKnownWords()[lemma] == true
end

function WordWise:setWordKnown(lemma, known)
    if not lemma then return end
    local kw = self:getKnownWords()
    kw[lemma] = known or nil
    writeUserData("wordwise_known_words", kw)
end

-- v2.5.0: forced-show words. Lemmas the reader marked "显示注释" from the
-- dictionary popup; they are glossed regardless of the current word-count tier
-- (rank), a known-word suppression, an AI SKIP verdict, or the hard-exclusion
-- rules. Stored globally as a set { [lemma] = true } keyed by lemma so every
-- inflected form is covered. Forced-show and known are opposites: marking one
-- clears the other for that lemma.
function WordWise:getForcedWords()
    if self.forced_words == nil then
        self.forced_words = readUserData("wordwise_forced_words") or {}
    end
    return self.forced_words
end

function WordWise:isWordForced(lemma)
    return lemma ~= nil and self:getForcedWords()[lemma] == true
end

function WordWise:setWordForced(lemma, forced)
    if not lemma then return end
    local fw = self:getForcedWords()
    fw[lemma] = forced or nil
    writeUserData("wordwise_forced_words", fw)
end

-- Lifecycle ----------------------------------------------------------------

function WordWise:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    -- v3.2.0: unify ALL user data into the single portable wordwise_userdata.lua.
    -- The AI cache now lives there as the "wordwise_ai_cache" key instead of a
    -- separate JSON file, so multi-device sync only has to move ONE file. The AI
    -- module reads/writes through this backend; no old-cache migration is done.
    WordWiseAI.setCacheBackend({
        read = function() return readUserData("wordwise_ai_cache") or {} end,
        write = function(tbl) writeUserData("wordwise_ai_cache", tbl) end,
    })
    -- v2.1.0/v2.2.0: load on-device gloss corrections made from the dictionary
    -- popup. v2.7.0: stored in the portable userdata file (WW_DIR) so a device
    -- migration carries them along. Two scopes: per lemma (all forms) and per
    -- exact spelling (one form only).
    WordWiseDB.setUserCorrections(
        readUserData("wordwise_corrections") or {},
        readUserData("wordwise_corrections_surface") or {})
    -- Use the CJK body font by default so Chinese definitions render with full
    -- glyph coverage (infofont/NotoSans lacks many Chinese glyphs); v2.7.21 the
    -- reader may pick any installed font, with a safe fallback to cfont.
    self.gloss_face = self:makeGlossFace(self:getGlossFontSize())
    self.hints = {}
    self.ai_seq = 0  -- invalidates AI callbacks from a page we've since left
    -- v2.7.22: chapter-level AI prefetch state.
    self.ai_chapter_key = nil       -- chapter currently being/been prefetched
    self.ai_chapter_seq = 0         -- invalidates prefetch callbacks on chapter change
    self.ai_chapter_pending = false -- a chapter prefetch is in flight
    self.ai_chapter_total = 0       -- words queued for this chapter
    self.ai_chapter_done = 0        -- words answered for this chapter
    self.ai_chapter_status = ""     -- short status shown in the AI menu
    -- Register the overlay painter with ReaderView.
    self.overlay = { paintTo = function(_, bb, x, y) self:paintHints(bb, x, y) end }
    if self.ui.view then
        self.ui.view:registerViewModule("wordwise", self.overlay)
    end
    self:registerDictButtons()
    -- v3.0.0: 划词翻译接管。默认开启；检测到其它翻译插件已加载时 live 层会
    -- 自动让出（见 wordwise_live.conflictPlugin），不会造成双重 patch。
    self:applyLiveTranslate()
end

-- v3.0.0: 按开关启用/关闭划词翻译接管。
function WordWise:applyLiveTranslate()
    local v = G_reader_settings:readSetting("wordwise_tr_enabled")
    if v == nil then v = true end  -- 默认开启
    if v then
        WordWiseLive:enable()
    else
        WordWiseLive:disable()
    end
end

-- The lemma this dictionary popup is looking at, if it is a word Word Wise
-- knows (so the "already know" button only appears for glossed words). Returns
-- the de-inflected lemma, matching how hints are keyed.
function WordWise:dictLemmaFor(dict_popup)
    if not (dict_popup and dict_popup.word) then return nil end
    local key = dict_popup.word:gsub("[^%a]", "")
    if #key < 3 then return nil end
    local db = self:getDB()
    if not db then return nil end
    -- v3.2.16: gate on the SHIPPED dictionary only. lookup() synthesises a
    -- pseudo-entry for an out-of-dictionary word the reader added a note to,
    -- which used to make dictLemmaFor non-nil and resurrect the three
    -- 取消注释/显示注释/更正注释 buttons on such words. hasEntry() ignores user
    -- notes, so an annotated out-of-dict word still gets only AI + add-note.
    if not db:hasEntry(key) then return nil end
    local entry = db:lookup(key)
    return entry and entry.key or nil
end

-- v3.2.15: the lowercase, letters-only surface of the popup word. Unlike
-- dictLemmaFor this is non-nil for words the dictionary does NOT contain, so
-- it is the key for the two out-of-dictionary buttons (AI / add note) and for
-- the reader's own note on such a word.
function WordWise:dictFreeKey(dict_popup)
    if not (dict_popup and dict_popup.word) then return nil end
    local key = dict_popup.word:gsub("[^%a]", ""):lower()
    if #key < 3 then return nil end
    return key
end

-- v3.2.15: true when the popup word is absent from the shipped dictionary.
-- Such words show ONLY the "AI语境义" + "添加注释" buttons; in-dictionary words
-- keep the full original button set. A word the reader added a note for still
-- counts as out-of-dictionary (hasEntry ignores user notes), so the note row
-- stays visible and editable.
function WordWise:isOutOfDictWord(dict_popup)
    local key = self:dictFreeKey(dict_popup)
    if not key then return false end
    local db = self:getDB()
    if not db then return false end
    return not db:hasEntry(key)
end

-- The key an AI request/cache is filed under: the de-inflected lemma for an
-- in-dictionary word, or the lowercase surface for an out-of-dictionary word
-- (which has no lemma). The AI button and the add-note pre-fill must agree on
-- this so a freshly fetched sense is available to drop into the note box.
function WordWise:dictAIKeyFor(dict_popup)
    local lemma = self:dictLemmaFor(dict_popup)
    if lemma then return lemma end
    return self:dictFreeKey(dict_popup)
end

-- Localize one of Word Wise's own UI strings to the current UI language. These
-- strings aren't in KOReader's catalog (see wordwise_l10n.lua), so we translate
-- them ourselves: look up the key for the current language, fall back to the
-- English source (en_GB), and substitute any extra args into %1, %2, ... .
function WordWise:tr(key, ...)
    local lang = G_reader_settings:readSetting("language")
    local t = lang and WordWiseL10N[lang]
    local s = (t and t[key]) or (WordWiseL10N.en_GB and WordWiseL10N.en_GB[key]) or key
    if select("#", ...) > 0 then return T(s, ...) end
    return s
end

-- Label for the toggle button given the popup's lemma. v2.6.0: this is the
-- "取消注释 / 恢复注释" button (same known-word mechanism as before, renamed to
-- be self-explanatory): a hidden word shows "恢复注释", a visible one "取消注释".
function WordWise:knownButtonText(lemma)
    if lemma and self:isWordKnown(lemma) then
        return self:tr("restore_note")
    end
    return self:tr("hide_note")
end

-- Toggle the known state for the popup's word, hide/show its hint, and flip the
-- button's own label in place (both KOReader vintages build a button_table with
-- our button id, so this works whichever registration path added the button).
function WordWise:onKnownButtonTap(dict_popup)
    local lemma = self:dictLemmaFor(dict_popup)
    if not lemma then return end
    local new_known = not self:isWordKnown(lemma)
    self:setWordKnown(lemma, new_known)
    -- v2.6.0: hiding a word must clear any forced-show flag, otherwise the
    -- forced rule would keep it visible and "取消注释" would do nothing.
    if new_known then self:setWordForced(lemma, false) end
    self:refresh()  -- repaint the page so the hint appears/disappears now
    local bt = dict_popup.button_table
    local button = bt and bt.button_by_id and bt.button_by_id["wordwise_a_hide"]
    if button then
        button:setText(self:knownButtonText(lemma), button.width)
        UIManager:setDirty(dict_popup, function() return "ui", button.dimen end)
    end
    -- v2.5.0: known and forced-show are opposites; keep the sibling button's
    -- label in sync too.
    local fbutton = bt and bt.button_by_id and bt.button_by_id["wordwise_always"]
    if fbutton then
        fbutton:setText(self:forcedButtonText(lemma), fbutton.width)
        UIManager:setDirty(dict_popup, function() return "ui", fbutton.dimen end)
    end
end

-- v2.5.0: "显示注释" toggle from the dictionary popup ---------------------
-- Label for the forced-show button: "显示注释" when not forced, "取消显示" when
-- the word is currently being forced.
function WordWise:forcedButtonText(lemma)
    if lemma and self:isWordForced(lemma) then
        return self:tr("force_cancel")
    end
    return self:tr("force_show")
end

-- Toggle forced-show for the popup's word. Marking it forced clears any
-- known suppression (and vice versa in onKnownButtonTap), repaints the page,
-- and flips this button's label in place.
function WordWise:onForceButtonTap(dict_popup)
    local lemma = self:dictLemmaFor(dict_popup)
    if not lemma then return end
    local new_forced = not self:isWordForced(lemma)
    self:setWordForced(lemma, new_forced)
    if new_forced then self:setWordKnown(lemma, false) end
    self:refresh()
    local bt = dict_popup.button_table
    local button = bt and bt.button_by_id and bt.button_by_id["wordwise_always"]
    if button then
        button:setText(self:forcedButtonText(lemma), button.width)
        UIManager:setDirty(dict_popup, function() return "ui", button.dimen end)
    end
    -- keep the known button label in sync
    local kbutton = bt and bt.button_by_id and bt.button_by_id["wordwise_a_hide"]
    if kbutton then
        kbutton:setText(self:knownButtonText(lemma), kbutton.width)
        UIManager:setDirty(dict_popup, function() return "ui", kbutton.dimen end)
    end
end

-- Gloss correction from the dictionary popup (v2.1.0) ---------------------
--
-- A reader who spots a wrong Word Wise gloss can fix it on the device itself:
-- the dictionary popup shows the correct Chinese definition, so we extract its
-- sense candidates and let the reader tap the right one (typing Chinese on a
-- Kindle is painful), then confirm. The chosen gloss is stored by lemma in
-- G_reader_settings and applied on every lookup thereafter. This avoids
-- editing the plugin's source (which an upgrade would wipe out).

-- Prepare the dictionary's definition text for the correction input box.
-- v2.3.0: instead of auto-splitting into a long, error-prone candidate menu
-- (which also renders some glyphs as tofu on Kindle), we show the dictionary's
-- own text nearly verbatim so the reader can select/copy/edit exactly what they
-- want. Only noise is removed: HTML tags/entities, the phonetic line and the
-- trailing "（查询：…）" lookup note. Sense lines, POS markers and punctuation
-- are kept intact.
function WordWise:definitionForInput(def)
    if not def or def == "" then return "" end
    local text = def:gsub("<[^>]+>", " ")
    text = text:gsub("&nbsp;", " "):gsub("&amp;", "&"):gsub("&lt;", "<"):gsub("&gt;", ">")
    local lines = {}
    for line in text:gmatch("[^\r\n]+") do
        local s = line:gsub("^%s+", ""):gsub("%s+$", "")
        if s ~= "" then
            local skip = s:match("^%*") or s:match("^%[") or s:match("^%/")
                or s:find("查询", 1, true) or s:find("相关词组", 1, true)
                or s:find("例句", 1, true)
            -- Keep everything else verbatim (including POS markers and any
            -- example phrases) — the reader copies what they need, so we must
            -- not silently drop content they might want.
            if not skip then lines[#lines + 1] = s end
        end
    end
    return table.concat(lines, "\n")
end

-- The exact spelling the reader is looking at in the popup (letters only,
-- lowercased), e.g. "perches" when the book word is "perches". This is the key
-- for a per-form correction, which touches only this one spelling.
function WordWise:dictSurfaceFor(dict_popup)
    if not (dict_popup and dict_popup.word) then return nil end
    local s = dict_popup.word:gsub("[^%a]", ""):lower()
    if #s < 3 then return nil end
    return s
end

-- Push both correction tables from settings into the data layer (which also
-- drops every cached lookup) so edits show up on the current page at once.
function WordWise:pushCorrections()
    WordWiseDB.setUserCorrections(
        readUserData("wordwise_corrections") or {},
        readUserData("wordwise_corrections_surface") or {})
end

-- Current gloss of the exact spelling being looked up (reflects any existing
-- correction), shown in the confirmation dialog as the "from" value.
function WordWise:currentGlossFor(word)
    local db = self:getDB()
    local entry = db and db:lookup(word)
    return (entry and entry.gloss) or ""
end

-- scope: "surface" = only this spelling (word key); "all" = the whole lemma.
function WordWise:saveGlossCorrection(word, lemma, gloss, scope)
    if not word or not lemma or not gloss or gloss == "" then return end
    if scope == "all" then
        local c = readUserData("wordwise_corrections") or {}
        c[lemma] = gloss
        writeUserData("wordwise_corrections", c)
    else
        local c = readUserData("wordwise_corrections_surface") or {}
        c[word] = gloss
        writeUserData("wordwise_corrections_surface", c)
    end
    self:pushCorrections()
    self:refresh()
    UIManager:show(InfoMessage:new{
        text = T(self:tr("corr_saved"), (scope == "all" and lemma or word), gloss,
                 self:tr(scope == "all" and "corr_scope_all" or "corr_scope_surface")),
        timeout = 4,
    })
end

-- Undo one scope of correction, restoring the shipped/corpus definition.
function WordWise:resetGlossCorrection(word, lemma, scope)
    local key = (scope == "all") and lemma or word
    local setting = (scope == "all") and "wordwise_corrections" or "wordwise_corrections_surface"
    local c = readUserData(setting) or {}
    if not c[key] then return end
    c[key] = nil
    writeUserData(setting, c)
    self:pushCorrections()
    self:refresh()
    UIManager:show(InfoMessage:new{
        text = T(self:tr("corr_reset"), key,
                 self:tr(scope == "all" and "corr_scope_all" or "corr_scope_surface")),
        timeout = 4,
    })
end

-- Confirm with an explicit scope choice. The default (OK) is the safe "only
-- this spelling"; the extra button offers the whole lemma for genuine
-- dictionary errors. See ConfirmBox.other_buttons in KOReader's widget API.
function WordWise:confirmGlossCorrection(word, lemma, gloss)
    local old = self:currentGlossFor(word)
    UIManager:show(ConfirmBox:new{
        text = T(self:tr("corr_confirm"), word, old, gloss),
        ok_text = self:tr("corr_scope_surface"),
        cancel_text = _("取消"),
        ok_callback = function()
            self:saveGlossCorrection(word, lemma, gloss, "surface")
        end,
        other_buttons = { {
            {
                text = self:tr("corr_scope_all"),
                callback = function()
                    self:saveGlossCorrection(word, lemma, gloss, "all")
                end,
            },
        } },
    })
end

-- The "注释更正" button (v2.3.0): open an input box pre-filled with the
-- dictionary's own definition text. The reader selects/copies/edits the exact
-- sense they want — no auto-generated candidate list, no tofu glyphs from a
-- menu, and no Chinese typing from scratch on a Kindle keyboard.
-- An "撤销更正" button is included when this word already has a correction.
function WordWise:correctionInputDialog(word, lemma, initial)
    local dlg
    -- v2.4.4: close without the e-ink black flash. InputDialog:onCloseWidget()
    -- forces a "full" (flashing) refresh when fullscreen=true; flipping the
    -- flag just before close makes it use the non-flashing "ui" refresh over
    -- the same full-screen dialog frame — the page underneath is redrawn and
    -- stale pixels cleared, but the screen no longer blinks black. UI looks
    -- identical; only the refresh waveform changes.
    local function closeNoFlash()
        dlg.fullscreen = false
        UIManager:close(dlg)
    end
    -- v2.8.1: 取消 first, 保存 last (取消 / 撤销更正 / 清除 / 保存). The reader
    -- asked to swap 取消 and 保存 so the primary action sits at the right end,
    -- consistent with the other editing dialogs. Cancel is always present so
    -- there is a reliable way out of the full-screen editor on a Kindle.
    local buttons = { {
        {
            text = _("取消"),
            callback = function() closeNoFlash() end,
        },
    } }
    -- Undo controls, only when a correction is actually in effect. If both
    -- scopes exist, a tiny menu lets the reader pick which one to drop.
    local has_surface = WordWiseDB.getSurfaceCorrections()[word] ~= nil
    local has_lemma = WordWiseDB.getUserCorrections()[lemma] ~= nil
    if has_surface or has_lemma then
        table.insert(buttons[1], {
            text = self:tr("corr_undo_button"),
            callback = function()
                closeNoFlash()
                if has_surface and has_lemma then
                    self:undoScopeMenu(word, lemma)
                else
                    self:resetGlossCorrection(word, lemma, has_surface and "surface" or "all")
                end
            end,
        })
    end
    -- v2.4.3: 清除 wipes the whole input box but keeps the dialog open, so the
    -- reader can long-press to paste a previously copied sense right back in.
    -- v2.8.1 order: 取消 / 撤销更正 / 清除 / 保存 (保存 is now last).
    table.insert(buttons[1], {
        text = _("清除"),
        callback = function()
            dlg:setInputText("")
        end,
    })
    -- Primary action last: save (Enter still defaults to this button).
    table.insert(buttons[1], {
        text = _("保存"),
        is_enter_default = true,
        callback = function()
            local v = dlg:getInputText():gsub("^%s+", ""):gsub("%s+$", "")
            closeNoFlash()
            if v ~= "" then self:confirmGlossCorrection(word, lemma, v) end
        end,
    })
    dlg = InputDialog:new{
        title = T(self:tr("corr_input_title"), word, self:currentGlossFor(word)),
        description = self:tr("corr_input_hint"),
        input = initial or "",
        input_type = "string",
        buttons = buttons,
        -- Dictionary definitions can be long: use the full-screen editor so
        -- every sense line is visible and selectable/copyable at once.
        fullscreen = true,
        condensed = true,
        allow_newline = true,
        cursor_at_end = false,
        -- Swipe to browse long definitions; dropping the △▽ scroll buttons
        -- leaves room for the 取消/保存/撤销 buttons on a Kindle's narrow row.
        scroll_by_pan = true,
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

-- Small scope picker for undo when both surface and lemma corrections exist.
function WordWise:undoScopeMenu(word, lemma)
    local items = {}
    if WordWiseDB.getSurfaceCorrections()[word] then
        items[#items + 1] = {
            text = T(self:tr("corr_reset_item"), word, self:tr("corr_scope_surface")),
            scope = "surface",
        }
    end
    if WordWiseDB.getUserCorrections()[lemma] then
        items[#items + 1] = {
            text = T(self:tr("corr_reset_item"), lemma, self:tr("corr_scope_all")),
            scope = "all",
        }
    end
    local menu
    menu = Menu:new{
        title = self:tr("corr_undo_title"),
        item_table = items,
        onMenuSelect = function(_, item)
            UIManager:close(menu)
            self:resetGlossCorrection(word, lemma, item.scope)
        end,
    }
    UIManager:show(menu)
end

-- "注释更正" button: open the v2.3.x full-screen input box pre-filled with the
-- dictionary's own definition text, with a 清除 button to wipe it (v2.4.3).
-- v2.4.0/2.4.1 tried a hold-and-drag selection popup; the user reported it did
-- not render correctly on their Kindle, so we are back to the familiar input
-- dialog, with copy made painless instead.
function WordWise:onCorrectButtonTap(dict_popup)
    local lemma = self:dictLemmaFor(dict_popup)
    local word = self:dictSurfaceFor(dict_popup)
    if not lemma or not word then return end
    local def = dict_popup.definition
    if not def and dict_popup.results and dict_popup.dict_index then
        local r = dict_popup.results[dict_popup.dict_index]
        def = r and r.definition
    end
    -- v3.6: pre-fill BOTH the currently-shown gloss and the dictionary's own
    -- definition, as two labeled blocks, so the reader can compare them and
    -- copy the exact sense they want from either one. Whichever is empty is
    -- omitted; if both are empty the box simply starts blank (as before).
    local current = self:currentGlossFor(word)
    local dict_text = self:definitionForInput(def)
    local parts = {}
    if current ~= "" then
        parts[#parts + 1] = self:tr("corr_input_current") .. "\n" .. current
    end
    if dict_text ~= "" then
        parts[#parts + 1] = self:tr("corr_input_dict") .. "\n" .. dict_text
    end
    local initial = table.concat(parts, "\n\n")
    self:correctionInputDialog(word, lemma, initial)
end

-- ===========================================================================
-- v3.2.15: ADD NOTE for words NOT in the shipped dictionary -----------------
-- A hand-added note lives in the SAME single-file user data as dictionary
-- corrections (wordwise_corrections_surface, keyed by lowercase surface), so
-- it needs no new data key and syncs across devices for free. wordwise_db's
-- lookup() turns such a note into a rank=1 entry, so it shows at every tier.
-- ===========================================================================

-- The reader's note for an out-of-dictionary word (or "" if none).
function WordWise:userNoteFor(key)
    if not key then return "" end
    local notes = readUserData("wordwise_corrections_surface") or {}
    return notes[key] or ""
end

-- The AI context sense cached at this exact spot, if any (used to pre-fill the
-- add-note box). Mirrors aiGlossButtonText's cache lookup but returns the bare
-- gloss instead of a button label. Safe no-op when AI is off or the word can't
-- be located on the current page.
function WordWise:aiSenseFor(dict_popup, key)
    local ai = WordWiseAI
    if not (ai.isEnabled() and ai.isConfigured()) then return "" end
    local doc = self.ui and self.ui.document
    if not doc then return "" end
    self:ensureBookCache()
    local word = self:dictSurfaceFor(dict_popup) or dict_popup.word
    local xp, end_xp = self:findWordXPointer(doc, word)
    if not xp then return "" end
    local sen_hash = self:sentenceHashForWord(doc, xp, end_xp)
    local cached = ai.getCached(ai.contextKey(key, xp, sen_hash))
    if cached and cached ~= "KEEP" and cached ~= "SKIP" then return cached end
    return ""
end

-- v3.2.28: resolve the "固定为默认义" Button widget so its label can be
-- updated in place (busy -> pinned). Shares the row with the AI button; id
-- "wordwise_0_fix_default" sorts right after "wordwise_0_ai_gloss".
function WordWise:fixDefaultButton(dict_popup)
    local bt = dict_popup and dict_popup.button_table
    local by_id = bt and bt.button_by_id
    if not by_id then return nil end
    return by_id["wordwise_0_fix_default"]
end

function WordWise:setFixDefaultButtonLabel(dict_popup, text)
    local button = self:fixDefaultButton(dict_popup)
    if button then
        button:setText(text, button.width)
        UIManager:setDirty(dict_popup, function() return "ui", button.dimen end)
    end
    return button
end

-- v3.2.28: pin the currently fetched AI context sense as the word's DEFAULT
-- gloss. Writes through the SAME single-file user data as gloss corrections,
-- so it syncs for free and needs no new data key. In-dictionary words are
-- filed under the lemma (wordwise_corrections); out-of-dictionary words under
-- the lowercase surface (wordwise_corrections_surface, same as a note). We
-- also record a word-level AI verdict "KEEP" so the cached context sense is
-- not stacked back on top of the pinned gloss on future pages.
function WordWise:onFixDefaultButtonTap(dict_popup)
    local ai_key = self:dictAIKeyFor(dict_popup)
    if not ai_key then return end
    local sense = self:aiSenseFor(dict_popup, ai_key)
    if sense == "" then
        UIManager:show(InfoMessage:new{ text = self:tr("fix_default_no_ai"), timeout = 4 })
        return
    end
    local lemma = self:dictLemmaFor(dict_popup)
    local word = self:dictSurfaceFor(dict_popup)
    if lemma and word then
        -- In-dictionary word: global (lemma-scope) correction.
        self:saveGlossCorrection(word, lemma, sense, "all")
    else
        -- Out-of-dictionary word: surface-scope note (same store as add-note).
        self:saveUserNote(word or ai_key, sense)
    end
    -- Stop the cached AI sense from being layered onto the pinned gloss again.
    pcall(function()
        self:ensureBookCache()
        WordWiseAI.putVerdict(ai_key, "KEEP")
    end)
    self:setFixDefaultButtonLabel(dict_popup, self:tr("fix_default_saved", sense))
end

-- Persist / remove a reader note on an out-of-dictionary word. Writing through
-- the existing corrections_surface key means pushCorrections() (which clears
-- every DB cache) and the single-file sync both apply unchanged.
function WordWise:saveUserNote(key, gloss)
    if not key then return end
    local notes = readUserData("wordwise_corrections_surface") or {}
    if gloss and gloss ~= "" then
        notes[key] = gloss
    else
        notes[key] = nil
    end
    writeUserData("wordwise_corrections_surface", notes)
    self:pushCorrections()
    self:refresh()
end

-- Label for the add-note row, and in-place refresh after AI/save changes.
function WordWise:addNoteButtonText(dict_popup)
    local key = self:dictFreeKey(dict_popup)
    local note = self:userNoteFor(key)
    if note ~= "" then
        return T(self:tr("note_added"), note)
    end
    return self:tr("add_note")
end

function WordWise:addNoteButton(dict_popup)
    local bt = dict_popup and dict_popup.button_table
    local by_id = bt and bt.button_by_id
    if not by_id then return nil end
    return by_id["wordwise_1_add_note"]
end

function WordWise:setAddNoteButtonLabel(dict_popup, text)
    local button = self:addNoteButton(dict_popup)
    if button then
        button:setText(text, button.width)
        UIManager:setDirty(dict_popup, function() return "ui", button.dimen end)
    end
    return button
end

-- Open the add-note editor. Pre-fill priority: an existing note first; else
-- the cached AI sense (so the reader can accept/edit the AI's wording); else
-- empty. Save writes the note; a 撤销 note button appears when one exists.
function WordWise:addNoteDialog(dict_popup, key)
    local dlg
    local function closeNoFlash()
        dlg.fullscreen = false
        UIManager:close(dlg)
    end
    local existing = self:userNoteFor(key)
    local buttons = { {
        { text = _("取消"), callback = function() closeNoFlash() end },
    } }
    if existing ~= "" then
        table.insert(buttons[1], {
            text = self:tr("note_remove"),
            callback = function()
                closeNoFlash()
                self:saveUserNote(key, nil)
                self:setAddNoteButtonLabel(dict_popup, self:tr("add_note"))
            end,
        })
    end
    table.insert(buttons[1], {
        text = _("清除"),
        callback = function() dlg:setInputText("") end,
    })
    table.insert(buttons[1], {
        text = _("保存"),
        is_enter_default = true,
        callback = function()
            local v = dlg:getInputText():gsub("^%s+", ""):gsub("%s+$", "")
            closeNoFlash()
            if v ~= "" then
                self:saveUserNote(key, v)
                self:setAddNoteButtonLabel(dict_popup, T(self:tr("note_added"), v))
            end
        end,
    })
    local initial = (existing ~= "" and existing) or self:aiSenseFor(dict_popup, key)
    dlg = InputDialog:new{
        title = T(self:tr("add_note_title"), key),
        description = self:tr("add_note_hint"),
        input = initial,
        input_type = "string",
        buttons = buttons,
        fullscreen = true,
        condensed = true,
        allow_newline = true,
        cursor_at_end = false,
        scroll_by_pan = true,
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function WordWise:onAddNoteButtonTap(dict_popup)
    local key = self:dictFreeKey(dict_popup)
    if not key then return end
    self:addNoteDialog(dict_popup, key)
end

-- ===========================================================================
-- v2.8.0: ON-DEMAND AI context sense. The old design pre-translated the whole
-- chapter / page automatically, which was slow and produced many glosses that
-- merely repeated the dictionary. Now AI runs ONLY when the reader long-presses
-- a word and taps "AI注释语境义" in the dictionary popup. The result is cached
-- in the SAME per-book file under (lemma + xpointer), so revisiting the spot
-- reuses it. Nothing is requested in the background any more.
-- ===========================================================================

-- Locate the long-pressed word on the CURRENT page and return its start/end
-- xpointer. The dictionary popup only carries the surface word, so scan this
-- page's visible words for a letters-only match. Bounded by WORD_WALK_GUARD.
-- v3.2.13: compute the FIRST visible word xpointer of a page.
-- crengine's getPageXPointer(page) returns an xpointer already AT the first
-- visible word's start, so the old code's getNextVisibleWordStart(start_xp)
-- skipped it and the page's first word was never glossed / could not be
-- located by the AI button. Step back one word, then forward, so the first
-- word is included. On the document's very first page getPrevVisibleWordStart
-- returns nil -> start_xp itself is the first word.
function WordWise:pageFirstWordXP(doc, page, start_xp)
    if not doc.getPrevVisibleWordStart then
        return doc:getNextVisibleWordStart(start_xp)  -- old KOReader: original behaviour
    end
    local prev = doc:getPrevVisibleWordStart(start_xp)
    if not prev then
        return start_xp  -- document first page: start_xp IS the first word
    end
    return doc:getNextVisibleWordStart(prev) or doc:getNextVisibleWordStart(start_xp)
end

function WordWise:findWordXPointer(doc, word)
    if not doc then return nil, nil end
    local surface = (word or ""):gsub("[^%a]", ""):lower()
    if #surface == 0 then return nil, nil end
    local page = (doc.getCurrentPage and doc:getCurrentPage()) or 0
    local start_xp = (doc.getPageXPointer and doc:getPageXPointer(page)) or nil
    if not start_xp then return nil, nil end
    local xp = self:pageFirstWordXP(doc, page, start_xp)  -- v3.2.14: include page's first word
    local guard = 0
    while xp and guard < WORD_WALK_GUARD do
        guard = guard + 1
        if (doc.isXPointerInCurrentPage and not doc:isXPointerInCurrentPage(xp)) then break end
        local end_xp = doc:getNextVisibleWordEnd(xp)
        if not end_xp then break end
        local w = doc:getTextFromXPointers(xp, end_xp)
        if w then
            local k = w:gsub("[^%a]", ""):lower()
            if k == surface then return xp, end_xp end
        end
        local nxt = doc:getNextVisibleWordStart(end_xp)
        if not nxt or nxt == xp then break end
        xp = nxt
    end
    return nil, nil
end

-- Apply an AI gloss to the page hint at this exact position (if one exists),
-- giving it the ◆ marker. v2.8.5: the local dictionary sense is kept too, so
-- the hint reads "<AI sense>|<local sense>" (◆ added by paintHints). The original
-- local text is remembered in h.local_gloss so a refresh/rebuild can recompose
-- the same string instead of stacking AI senses.
function WordWise:applyOndemandGloss(ctx_key, gloss)
    local changed = false
    for _, h in ipairs(self.hints or {}) do
        if h.ctx_key == ctx_key and gloss ~= "KEEP" and gloss ~= "SKIP" then
            local local_text = h.local_gloss or h.text
            local combined = combineAIGloss(gloss, local_text)
            -- v3.76: keep the optional IPA prefix when an AI sense replaces
            -- the local text on demand.
            if self:getShowPhonetic() and h.phonetic and h.phonetic ~= "" then
                combined = h.phonetic .. " " .. combined
            end
            if h.text ~= combined then
                h.local_gloss = local_text
                h.text = combined
                h.ai_gloss = true
                changed = true
            end
        end
    end
    -- v3.2.2 fix: with the new sentence-hash cache key, the FIRST query in a
    -- book hits a mismatch. computePageHints built h.ctx_key with the xpointer
    -- (sen_hash was nil because the cache was still empty: cacheCount()==0),
    -- but this callback's ctx_key uses "H<sentence-hash>". No hint matches, so
    -- `changed` stays false and the freshly fetched sense never reaches the
    -- page -- no context sense, no ◆. The cache write (putCache) has already
    -- happened by now, so force ONE rebuild: with a non-empty cache
    -- computePageHints now also uses the sentence hash, keys line up, and the
    -- cached sense (plus ◆) shows. Later queries match directly as before.
    if not changed and gloss ~= "KEEP" and gloss ~= "SKIP"
            and WordWiseAI.getCached(ctx_key) then
        self:refresh()
        return
    end
    if changed then self:refresh() end
end

-- v2.8.4: the button lives on its own row and its label is the whole feedback
-- surface. Resolve the live Button widget from the popup so we can flip its
-- text in place (busy -> result). The registration id is "wordwise_0_ai_gloss"
-- (the "0_" sorts it onto the top row); look it up by that id. Keep the old
-- short id as a fallback for safety.
function WordWise:aiGlossButton(dict_popup)
    local bt = dict_popup and dict_popup.button_table
    local by_id = bt and bt.button_by_id
    if not by_id then return nil end
    return by_id["wordwise_0_ai_gloss"] or by_id["wordwise_ai_gloss"]
end

-- Set the AI button label, updating only that button's region.
function WordWise:setAIGlossButtonLabel(dict_popup, text)
    local button = self:aiGlossButton(dict_popup)
    if button then
        button:setText(text, button.width)
        UIManager:setDirty(dict_popup, function() return "ui", button.dimen end)
    end
    return button
end

-- Compute the button's initial label for a freshly opened dictionary popup.
-- v2.8.4: if this exact word at this exact spot already has a cached AI sense,
-- show "AI语境义：<gloss>" right on the button (no popup); otherwise the plain
-- "AI注释语境义" call to action. This is used by both registration paths.
function WordWise:aiGlossButtonText(dict_popup)
    -- v3.2.15: out-of-dictionary words have no lemma; file their AI sense
    -- under the surface key instead (dictAIKeyFor) so the AI button works for
    -- them too.
    local lemma = self:dictAIKeyFor(dict_popup)
    if not lemma then return self:tr("ai_context_button") end
    -- A request is in flight on this popup: keep the busy label even if the
    -- button table recomputes text_func while we wait.
    if dict_popup._ww_ai_busy then return self:tr("ai_ondemand_busy") end
    local ai = WordWiseAI
    if not (ai.isEnabled() and ai.isConfigured()) then
        return self:tr("ai_context_button")
    end
    self:ensureBookCache()
    local doc = self.ui and self.ui.document
    local word = self:dictSurfaceFor(dict_popup) or dict_popup.word
    -- v3.2.3 fix: do NOT write `local xp, end_xp = doc and self:findWordXPointer(...)`.
    -- In Lua, `a and f()` keeps only f()'s FIRST return value, so end_xp was
    -- always nil here. sentenceHashForWord then failed and the lookup key
    -- fell back to the old xpointer form, which never matched the hash key
    -- written by the tap callback -- so the button label reset to the default
    -- after re-opening the popup even though the gloss was cached. Resolve the
    -- two values in a plain assignment so both survive.
    local xp, end_xp
    if doc then xp, end_xp = self:findWordXPointer(doc, word) end
    if xp then
        -- v3.2.0: look up by the target sentence's hash (stable across Calibre
        -- edits / other devices), not the xpointer.
        local sen_hash = self:sentenceHashForWord(doc, xp, end_xp)
        local cached = ai.getCached(ai.contextKey(lemma, xp, sen_hash))
        if cached and cached ~= "KEEP" and cached ~= "SKIP" then
            return self:tr("ai_ondemand_value", cached)
        end
    end
    return self:tr("ai_context_button")
end

-- Button callback: fetch (or reuse) the context sense for this specific word.
-- v2.8.4: ALL feedback is on the button itself -- tap shows "正在AI查询…",
-- success shows "AI语境义：<gloss>", failure restores the default label.
-- No InfoMessage popup is shown for success/cache/failure anymore.
function WordWise:onAIGlossButtonTap(dict_popup)
    local ai = WordWiseAI
    -- v3.2.15: support out-of-dictionary words via their surface key.
    local lemma = self:dictAIKeyFor(dict_popup)
    if not lemma then return end
    self:ensureBookCache()  -- make sure the cache file points at this book
    local doc = self.ui.document
    local word = self:dictSurfaceFor(dict_popup) or dict_popup.word
    local xp, end_xp = self:findWordXPointer(doc, word)
    if not xp then
        UIManager:show(InfoMessage:new{ text = self:tr("ai_ondemand_notfound"), timeout = 4 })
        return
    end
    -- v3.2.0: key by target-sentence hash so a later Calibre edit that keeps
    -- this sentence still hits the same cached sense (and another device with
    -- the same sentence shares it after sync).
    local sen_hash = self:sentenceHashForWord(doc, xp, end_xp)
    local ctx_key = ai.contextKey(lemma, xp, sen_hash)

    -- v2.9.1: the button now shows "AI语境义：<gloss>" when this exact spot has
    -- a cached sense. Tapping it CANCELS that sense -- delete the single cache
    -- entry (so it won't resurface on reopen), restore the plain local gloss on
    -- the page, and reset the button label. This works even if AI is currently
    -- disabled or async is unavailable, since it needs no network.
    local cached = ai.getCached(ctx_key)
    if cached and cached ~= "KEEP" and cached ~= "SKIP" then
        ai.deleteCache(ctx_key)
        dict_popup._ww_ai_busy = nil
        self:setAIGlossButtonLabel(dict_popup, self:tr("ai_context_button"))
        self:refresh()  -- rebuild hints from cache -> pure local gloss (no ◆)
        return
    end

    -- No cached sense: this tap is a real query. Require a working AI setup.
    if not (ai.isEnabled() and ai.isConfigured() and ai.canAsync()) then
        UIManager:show(InfoMessage:new{ text = self:tr("ai_ondemand_notready"), timeout = 4 })
        return
    end

    -- Immediate busy feedback on the button itself, and remember it so a
    -- concurrent text_func recompute can't flash the label back to default.
    dict_popup._ww_ai_busy = true
    self:setAIGlossButtonLabel(dict_popup, self:tr("ai_ondemand_busy"))

    -- Build the single-word request: context + reference dictionary sense.
    local snippet = self:getWordContext(doc, xp, end_xp) or ""
    local db = self:getDB()
    local entry = db and db:lookup(lemma) or nil
    local item = { lemma = lemma, snippet = snippet,
                   gloss = entry and entry.gloss or "", ctx_key = ctx_key }

    local started = ai.queryAsync({ item }, function(glosses, err)
        dict_popup._ww_ai_busy = nil
        local g = glosses and glosses[1]
        if not g or g == "" then
            self:setAIGlossButtonLabel(dict_popup, self:tr("ai_context_button"))
            return
        end
        -- v2.8.0: on-demand prompt never returns KEEP/SKIP, but sanitizeGloss
        -- may still surface them from a misbehaving model -- treat as failure.
        if g == "KEEP" or g == "SKIP" then
            self:setAIGlossButtonLabel(dict_popup, self:tr("ai_context_button"))
            return
        end
        ai.putCache(ctx_key, g)  -- v2.8.2: writes straight to disk, no flush needed
        self:applyOndemandGloss(ctx_key, g)
        self:setAIGlossButtonLabel(dict_popup, self:tr("ai_ondemand_value", g))
    end, { system_prompt = ai.ondemandSystemPrompt() })
    if not started then
        dict_popup._ww_ai_busy = nil
        self:setAIGlossButtonLabel(dict_popup, self:tr("ai_context_button"))
    end
end

-- Add an "I already know this word" button to the dictionary popup. Tapping it
-- suppresses the Word Wise hint for that word everywhere; on a known word it
-- flips to "Show Word Wise hint" so the choice is reversible.
--
-- Two KOReader vintages are supported: the newer ReaderDictionary:addToDictButtons
-- API (used when present), and older builds that instead emit a DictButtonsReady
-- event -- handled by WordWise:onDictButtonsReady below. Only one path is ever
-- live on a given build, so the button is never duplicated.
-- v3.2.5: KOReader 2026.07 changed Button:init() to call text_func() with NO
-- arguments (frontend/ui/widget/button.lua: `self.text = self.text_func()`).
-- Our text_func(dict_popup) therefore received nil on the new build and every
-- button fell back to its initial label when the popup was closed and reopened
-- (the state itself was stored fine -- only the label was computed from a nil
-- popup). KOReader's OWN buttons avoid this by capturing the popup in a
-- closure; note show_func(dict_popup) is still passed the popup on both builds.
-- So: remember the popup in show_func, and make text_func fall back to that
-- remembered popup when called with no argument. On older builds where
-- text_func(dict_popup) IS passed an argument, we prefer that argument. Taps
-- (callback) always receive the popup, so they are unaffected.
function WordWise:bindPopupAwareSpec(spec)
    local last_popup = nil
    local orig_show = spec.show_func
    spec.show_func = function(dict_popup)
        last_popup = dict_popup  -- captured popup, reused by text_func below
        if orig_show then return orig_show(dict_popup) end
        return true
    end
    local orig_text = spec.text_func
    if orig_text then
        spec.text_func = function(dict_popup)
            return orig_text(dict_popup or last_popup)
        end
    end
    return spec
end

function WordWise:registerDictButtons()
    if not (self.ui and self.ui.dictionary
            and self.ui.dictionary.addToDictButtons) then
        return
    end
    -- v2.8.0: on-demand "AI注释语境义" on its OWN row ABOVE the
    -- 取消注释/显示注释/注释更正 row. Distinct row_group + an id sorting first
    -- ("wordwise_0_...") keeps it as the top row.
    self.ui.dictionary:addToDictButtons(self:bindPopupAwareSpec({
        id = "wordwise_0_ai_gloss",
        conditional = true,
        row_group = "wordwise_ai_ondemand",
        show_func = function(dict_popup)
            -- v3.2.15: show for in-dictionary words AND out-of-dictionary words
            -- (the latter have no lemma but can still be sent to AI by surface).
            return self:dictLemmaFor(dict_popup) ~= nil
                or self:isOutOfDictWord(dict_popup)
        end,
        text_func = function(dict_popup)
            return self:aiGlossButtonText(dict_popup)
        end,
        callback = function(dict_popup)
            self:onAIGlossButtonTap(dict_popup)
        end,
    }))
    -- v3.2.28: "固定为默认义" sits on the SAME row as the AI button, to its
    -- right. The popup button table is static, so this button is always present;
    -- tapping it pins the cached AI sense as the word's default gloss (or tells
    -- the reader to fetch one first). A fixed narrow width leaves the AI button
    -- most of the row for its "AI语境义：<gloss>" text.
    self.ui.dictionary:addToDictButtons(self:bindPopupAwareSpec({
        id = "wordwise_0_fix_default",
        conditional = true,
        row_group = "wordwise_ai_ondemand",
        show_func = function(dict_popup)
            return self:dictLemmaFor(dict_popup) ~= nil
                or self:isOutOfDictWord(dict_popup)
        end,
        text_func = function(dict_popup)
            return self:tr("fix_default_button")
        end,
        -- v3.2.30: width is assigned dynamically in patchDictButtonLayoutOrder
        -- to match a 3-button-row cell, so its separator aligns with the one
        -- before 更正注释 and its label keeps the same font size as its peers.
        callback = function(dict_popup)
            self:onFixDefaultButtonTap(dict_popup)
        end,
    }))
    -- v3.2.15: "添加注释 / 已添加注释：XXX" on its OWN row, for words the
    -- shipped dictionary does NOT contain. In-dictionary words keep the full
    -- action row below and never see this button. id "wordwise_1_" sorts it
    -- right after the AI row.
    self.ui.dictionary:addToDictButtons(self:bindPopupAwareSpec({
        id = "wordwise_1_add_note",
        conditional = true,
        row_group = "wordwise_add_note",
        show_func = function(dict_popup)
            return self:isOutOfDictWord(dict_popup)
        end,
        text_func = function(dict_popup)
            return self:addNoteButtonText(dict_popup)
        end,
        callback = function(dict_popup)
            self:onAddNoteButtonTap(dict_popup)
        end,
    }))
    -- v2.6.0: "取消注释 / 恢复注释" (the former known-word button, renamed).
    -- id "wordwise_a_hide" sorts first so it sits at the LEFT of the shared
    -- row: "取消注释 / 显示注释 / 注释更正".
    self.ui.dictionary:addToDictButtons(self:bindPopupAwareSpec({
        id = "wordwise_a_hide",
        conditional = true,
        row_group = "wordwise_actions",
        show_func = function(dict_popup)
            return self:dictLemmaFor(dict_popup) ~= nil
        end,
        text_func = function(dict_popup)
            return self:knownButtonText(self:dictLemmaFor(dict_popup))
        end,
        callback = function(dict_popup)
            self:onKnownButtonTap(dict_popup)
        end,
    }))
    -- v2.5.0: force this word to show its hint regardless of the word-count
    -- tier. Shares a row_group with the other actions; id sorts between hide
    -- and correct, so the row reads "取消注释 / 显示注释 / 注释更正".
    self.ui.dictionary:addToDictButtons(self:bindPopupAwareSpec({
        id = "wordwise_always",
        conditional = true,
        row_group = "wordwise_actions",
        show_func = function(dict_popup)
            return self:dictLemmaFor(dict_popup) ~= nil
        end,
        text_func = function(dict_popup)
            return self:forcedButtonText(self:dictLemmaFor(dict_popup))
        end,
        callback = function(dict_popup)
            self:onForceButtonTap(dict_popup)
        end,
    }))
    -- v2.1.0: fix a wrong gloss on-device, from the dictionary popup itself.
    self.ui.dictionary:addToDictButtons(self:bindPopupAwareSpec({
        id = "wordwise_correct",
        conditional = true,
        row_group = "wordwise_actions",
        show_func = function(dict_popup)
            return self:dictLemmaFor(dict_popup) ~= nil
        end,
        text_func = function()
            return self:tr("corr_button")
        end,
        callback = function(dict_popup)
            self:onCorrectButtonTap(dict_popup)
        end,
    }))
    -- v3.2.5: new KOReader appends all conditional plugin rows to the BOTTOM of
    -- the popup layout, whereas the add-to-vocabulary row ("vocabulary") is
    -- insert_first at the top. Our rows used to sit right below "添加到词汇本";
    -- they now land at the very bottom. Patch buildButtonLayout to move our
    -- wordwise_* rows back to just below the vocabulary row. This only runs on
    -- the new addToDictButtons build; old builds use onDictButtonsReady (below)
    -- which already inserts at the correct spot. We only reorder EXISTING rows
    -- (never add/remove buttons), so ids, callbacks and button_by_id are intact.
    self:patchDictButtonLayoutOrder()
end

-- v3.2.5: reorder the dictionary popup's assembled button rows so our two
-- conditional rows sit directly under "添加到词汇本" again. Idempotent (a class
-- flag prevents double-patching) and a no-op if buildButtonLayout is missing or
-- has an unexpected shape. Does nothing when there is no vocabulary row, so on
-- wiki pages / custom layouts without that button we leave the order untouched.
function WordWise:patchDictButtonLayoutOrder()
    local ok, DQL = pcall(require, "ui/widget/dictquicklookup")
    if not ok or not DQL or type(DQL.buildButtonLayout) ~= "function" then
        return
    end
    if DQL._wordwise_layout_order_patched then return end
    local orig_build = DQL.buildButtonLayout
    DQL.buildButtonLayout = function(self)
        local buttons = orig_build(self)
        if type(buttons) ~= "table" then return buttons end
        -- v3.3: size the "固定为默认义" button to half the row (see
        -- wordwiseHalfRowWidth) so the AI gloss and this button split 50/50
        -- with matching font size. The popup's real width is self.width;
        -- no effect if unavailable.
        local half_w = wordwiseHalfRowWidth(self.width)
        if half_w then
            for _, row in ipairs(buttons) do
                if type(row) == "table" then
                    for _, btn in ipairs(row) do
                        if type(btn) == "table" and btn.id == "wordwise_0_fix_default" then
                            btn.width = half_w
                        end
                    end
                end
            end
        end
        -- Collect indexes of our rows and of the vocabulary row.
        local ww_rows, vocab_row = {}, nil
        for i, row in ipairs(buttons) do
            if type(row) == "table" then
                local is_ww, is_vocab = false, false
                for _, btn in ipairs(row) do
                    if type(btn) == "table" and type(btn.id) == "string" then
                        if btn.id:sub(1, 9) == "wordwise_" then is_ww = true end
                        if btn.id == "vocabulary" then is_vocab = true end
                    end
                end
                if is_ww then ww_rows[#ww_rows + 1] = i end
                if is_vocab and not vocab_row then vocab_row = i end
            end
        end
        if #ww_rows == 0 or not vocab_row then return buttons end
        -- Pull our rows out (bottom-up to keep indexes valid), preserving order.
        local pulled = {}
        for k = #ww_rows, 1, -1 do
            table.insert(pulled, 1, table.remove(buttons, ww_rows[k]))
        end
        -- Recompute vocabulary row index after the removals, then insert below it.
        local target = 0
        for i, row in ipairs(buttons) do
            for _, btn in ipairs(row) do
                if type(btn) == "table" and btn.id == "vocabulary" then
                    target = i
                    break
                end
            end
            if target > 0 then break end
        end
        if target == 0 then target = #buttons end
        for j, row in ipairs(pulled) do
            table.insert(buttons, target + j, row)
        end
        return buttons
    end
    DQL._wordwise_layout_order_patched = true
end

-- Older-build hook: inject the button into the popup's button rows just before
-- the button table is built. Fires only on builds without addToDictButtons.
-- Placed directly below the VocabBuilder "Add to vocabulary builder" row when
-- present (its plugin sorts before ours, so it has already inserted its row);
-- otherwise appended.
function WordWise:onDictButtonsReady(dict_popup, buttons)
    local lemma = self:dictLemmaFor(dict_popup)
    local out_of_dict = self:isOutOfDictWord(dict_popup)
    if not lemma and not out_of_dict then return end
    local pos = #buttons + 1
    for i, row in ipairs(buttons) do
        if row[1] and row[1].id == "vocabulary" then
            pos = i + 1
            break
        end
    end
    -- v2.8.0: on-demand AI row, inserted ABOVE the action rows. v3.2.15: also
    -- shown for out-of-dictionary words.
    table.insert(buttons, pos, {
        {
            id = "wordwise_0_ai_gloss",
            text = self:aiGlossButtonText(dict_popup),
            font_bold = false,
            callback = function() self:onAIGlossButtonTap(dict_popup) end,
        },
        -- v3.2.28: pin AI sense as default, same row as the AI button.
        {
            id = "wordwise_0_fix_default",
            text = self:tr("fix_default_button"),
            font_bold = false,
            -- v3.3: half the row so AI gloss and this button split 50/50 with
            -- matching font size. Derived from screen since this older hook
            -- has no popup-width handle; nil => ButtonTable splits evenly.
            width = wordwiseHalfRowWidth(nil),
            callback = function() self:onFixDefaultButtonTap(dict_popup) end,
        },
    })
    if out_of_dict and not lemma then
        -- v3.2.15: out-of-dictionary word -> its own add-note row (one button
        -- per row on old builds, matching the "占一行" layout).
        table.insert(buttons, pos + 1, {
            {
                id = "wordwise_1_add_note",
                text = self:addNoteButtonText(dict_popup),
                font_bold = false,
                callback = function() self:onAddNoteButtonTap(dict_popup) end,
            },
        })
        return
    end
    -- v2.6.0: on older builds (no row_group), put all three actions in ONE
    -- row in order: 取消注释 / 显示注释 / 注释更正.
    table.insert(buttons, pos + 1, {
        {
            id = "wordwise_a_hide",
            text = self:knownButtonText(lemma),
            font_bold = false,
            callback = function() self:onKnownButtonTap(dict_popup) end,
        },
        {
            id = "wordwise_always",
            text = self:forcedButtonText(lemma),
            font_bold = false,
            callback = function() self:onForceButtonTap(dict_popup) end,
        },
        {
            id = "wordwise_correct",
            text = self:tr("corr_button"),
            font_bold = false,
            callback = function() self:onCorrectButtonTap(dict_popup) end,
        },
    })
end

-- The line spacing the current book is set to (crengine's configurable value,
-- the same one the Font menu edits and the sidecar persists).
function WordWise:currentLineSpacing()
    return (self.ui.font and self.ui.font.configurable
        and self.ui.font.configurable.line_spacing) or 100
end

-- Note: we intentionally never modify the book's line spacing. Glosses are
-- drawn in the gap above each line and pushed/lifted to avoid collisions, so
-- the reader keeps whatever line spacing they prefer (like the pinyin plugin).

-- v2.9.0: tell the (single-file) AI cache which book is open. The key prefix is
-- now the book's METADATA TITLE (doc:getProps().title), which does not change
-- when the file is renamed -- so renaming a file no longer invalidates cached
-- AI senses. If a book has no title metadata we fall back to the file name.
-- setBook() is idempotent: safe on every reader-ready pass.
function WordWise:ensureBookCache()
    local doc = self.ui and self.ui.document
    if not doc then return end

    -- File-name fallback (basename without extension).
    local path = doc.file or (doc.getFilePath and doc:getFilePath())
    local file_name = nil
    if path and path ~= "" then
        file_name = path:match("([^/\\]+)$") or path
        file_name = file_name:gsub("%.[^%.]+$", "")      -- drop extension
        if file_name == "" then file_name = nil end
    end

    -- Preferred identity: the book's metadata title, independent of file name.
    local title = nil
    if doc.getProps then
        local ok, props = pcall(doc.getProps, doc)
        if ok and type(props) == "table" and type(props.title) == "string" then
            local t = props.title:gsub("^%s+", ""):gsub("%s+$", "")
            if t ~= "" then title = t end
        end
    end

    local name = title or file_name
    if not name then return end
    WordWiseAI.setBook(name)
end

function WordWise:onReaderReady()
    if not self:isSupportedDocument() then return end
    self:ensureBookCache()
    if self:isEnabled() and self:hasDB() then
        -- The book was left at the raised spacing (persisted per-book) when it
        -- was turned on, so it reopens laid out correctly; just paint the hints.
        UIManager:nextTick(function() self:refresh() end)
    end
end

-- Close the dictionary DB when the document closes so the SQLite connection and
-- prepared statement are released deterministically (rather than at GC).
function WordWise:onCloseDocument()
    WordWiseAI.cancel()
    -- v2.8.2: no cache flush here -- on-demand glosses are already on disk.
    -- v2.7.22: invalidate any chapter-prefetch callback still scheduled, and
    -- reset per-chapter state so a reopened book starts a fresh prefetch.
    self.ai_chapter_seq = (self.ai_chapter_seq or 0) + 1
    self.ai_chapter_key = nil
    self.ai_chapter_pending = false
    if self.db then
        self.db:close()
        self.db = nil
    end
end

-- Recompute per page turn / re-render.
-- v3.2.4 perf: onPosUpdate and onPageUpdate can both fire for a single page
-- turn, computing the whole page twice. Coalesce into one compute per tick:
-- compute synchronously on the first event (so the hints are ready before
-- KOReader paints this page -> no paint-timing change, no extra setDirty), and
-- ignore further events until nextTick clears the flag. The next page turn
-- therefore computes again. Worst case (events in different ticks) behaves
-- exactly as before, so this is safe.
function WordWise:schedulePageHints()
    if self._page_hints_scheduled then return end
    self._page_hints_scheduled = true
    self:computePageHints()
    UIManager:nextTick(function() self._page_hints_scheduled = false end)
end
function WordWise:onPosUpdate() self:schedulePageHints() end
function WordWise:onPageUpdate() self:schedulePageHints() end

-- A KOReader "profile" switch -- or any font / margin / line-height / style
-- change -- re-renders the document, moving every word to a new position. Our
-- hints cache absolute screen boxes, so after such a reflow they would keep
-- painting glosses at the OLD positions (scattered over the new text) until the
-- reader toggled Word Wise off and on. PosUpdate / PageUpdate don't reliably
-- refresh + repaint the overlay on the delayed "partial rerendering" path,
-- which KOReader enables by default, so also key off the re-render events every
-- other position-caching module (highlights, annotations, dogear, page map,
-- ToC, thumbnails) uses. nextTick lets the new layout settle first; refresh()
-- recomputes the hints and its full setDirty repaints them against the final
-- geometry.
function WordWise:onDocumentRerendered()
    if not (self:isEnabled() and self:isSupportedDocument()) then return end
    UIManager:nextTick(function() self:refresh() end)
end
WordWise.onDocumentPartiallyRerendered = WordWise.onDocumentRerendered

-- Collect a short context snippet around a word for AI disambiguation: take a
-- few words before and after via crengine's word xpointer APIs, then read the
-- text of that span. Bounded so a stray xpointer can't run away.
-- v2.7.11: sentence-boundary positions around center. Returns the byte index
-- just AFTER the last boundary <= center and the byte index OF the first
-- boundary > center. ASCII + CJK sentence marks; plain (non-pattern) search so
-- multibyte CJK punctuation is handled byte-safely.
local function sentenceBounds(s, center)
    local marks = { ".", "!", "?", ";", "。", "！", "？", "；" }
    local last_end, first = 0, nil
    for _, m in ipairs(marks) do
        local p = 1
        while true do
            local i = s:find(m, p, true)
            if not i or i > center then break end
            local e = i + #m - 1
            if e > last_end then last_end = e end
            p = i + 1
        end
        local j = s:find(m, center + 1, true)
        if j and (not first or j < first) then first = j end
    end
    return last_end, first
end

function WordWise:getWordContext(doc, xp, end_xp)
    local ok, snippet = pcall(function()
        local n = 8
        local a = xp
        for _ = 1, n do
            local prev = doc:getPrevVisibleWordStart(a)
            if not prev or prev == a then break end
            a = prev
        end
        local b = end_xp
        for _ = 1, n do
            local nxt = doc:getNextVisibleWordEnd(b)
            if not nxt or nxt == b then break end
            b = nxt
        end
        local t = doc:getTextFromXPointers(a, b)
        if not t then return nil end
        t = t:gsub("%s+", " ")
        -- v2.7.33: send the target sentence PLUS one sentence on each side.
        -- v2.7.11 had cut it to the single sentence for cache-fingerprint
        -- stability, but since v2.7.28 the cache key is (word + xpointer), not
        -- this text -- so a wider context no longer causes cache churn. The
        -- extra sentences materially improve polysemy / rarer-sense accuracy.
        local target = doc:getTextFromXPointers(xp, end_xp)
        target = target and target:gsub("%s+", " ") or ""
        if target ~= "" then
            local at = t:find(target, 1, true)
            if at then
                local center = at + math.floor(#target / 2)
                local s, first = sentenceBounds(t, center)
                local e = first and (first - 1) or #t
                -- previous sentence: boundaries before s
                local ps, _ = sentenceBounds(t, math.max(0, s - 1))
                local prev = (ps > 0) and t:sub(ps + 1, s):gsub("^%s+", ""):gsub("%s+$", "") or ""
                -- target sentence
                local cur = t:sub(s + 1, e):gsub("^%s+", ""):gsub("%s+$", "")
                -- next sentence: from e+1 to the boundary after it
                local nxt = ""
                if first then
                    local _, nf = sentenceBounds(t, math.min(#t, e + 2))
                    local ne = nf and (nf - 1) or #t
                    nxt = t:sub(e + 1, ne):gsub("^%s+", ""):gsub("%s+$", "")
                end
                local parts = {}
                if prev ~= "" then parts[#parts+1] = prev end
                if cur ~= "" then parts[#parts+1] = cur end
                if nxt ~= "" then parts[#parts+1] = nxt end
                if #parts > 0 then t = table.concat(parts, " ") end
            end
        end
        if #t > 320 then t = t:sub(1, 320) end
        return t
    end)
    if ok then return snippet end
    return nil
end

-- v3.2.0: compact, stable fingerprint of the sentence containing [xp,end_xp].
-- Used as the AI-cache key segment instead of the xpointer so that editing the
-- book in Calibre (which shifts xpointers) does NOT invalidate cached senses as
-- long as this one sentence is unchanged. Extracts a bounded window around the
-- target word, isolates the target sentence with sentenceBounds(), normalizes
-- whitespace and hashes it via WordWiseAI.hashSentence (cross-device stable).
-- Cheaper than getWordContext(): no three-sentence assembly, capped window.
function WordWise:sentenceHashForWord(doc, xp, end_xp)
    if not (doc and xp and end_xp) then return nil end
    local ok, hash = pcall(function()
        local n = 12  -- bounded: enough to reach sentence punctuation
        local a = xp
        for _ = 1, n do
            local prev = doc:getPrevVisibleWordStart(a)
            if not prev or prev == a then break end
            a = prev
        end
        local b = end_xp
        for _ = 1, n do
            local nxt = doc:getNextVisibleWordEnd(b)
            if not nxt or nxt == b then break end
            b = nxt
        end
        local t = doc:getTextFromXPointers(a, b)
        if not t then return nil end
        t = t:gsub("%s+", " ")
        local target = doc:getTextFromXPointers(xp, end_xp)
        target = target and target:gsub("%s+", " ") or ""
        local cur = t
        if target ~= "" then
            local at = t:find(target, 1, true)
            if at then
                local center = at + math.floor(#target / 2)
                local s, first = sentenceBounds(t, center)
                local e = first and (first - 1) or #t
                cur = t:sub(s + 1, e)
            end
        end
        cur = cur:gsub("^%s+", ""):gsub("%s+$", "")
        if cur == "" then return nil end
        return WordWiseAI.hashSentence(cur)
    end)
    if ok then return hash end
    return nil
end

-- v1.11: hard exclusion lists. These words are NEVER glossed, regardless of
-- the chosen word-count tier. Matched against the LOWERCASE letters-only key
-- (so "Don't" -> "dont"). Lists are deliberately complete for closed classes.
local EXCLUDE_PRONOUNS = {
    -- personal (subject/object)
    "i","you","he","she","it","we","they","me","him","her","us","them",
    -- possessive
    "my","your","his","its","our","their","mine","yours","hers","ours","theirs",
    -- reflexive
    "myself","yourself","himself","herself","itself","ourselves","yourselves","themselves",
    -- demonstrative
    "this","that","these","those",
    -- indefinite/relative/interrogative (also closed-class, no gloss value)
    "some","any","all","each","every","both","either","neither","one","ones",
    "who","whom","whose","which","what","where","when","why","how",
}
local EXCLUDE_AUXILIARIES = {
    -- be
    "am","is","are","was","were","be","been","being","art",
    -- do / have
    "do","does","did","done","doing","have","has","had","having",
    -- modal / semi-modal
    "can","could","will","would","shall","should","may","might","must","ought",
    "need","dare","used",
}
local EXCLUDE_SHORT_WORDS = {
    "of","to","in","on","at","as","by","for","with","and","or","but",
}
local EXCLUDE_CONTRACTIONS = {
    "dont","cant","wont","isnt","arent","wasnt","werent","dont","doesnt",
    "didnt","havent","hasnt","hadnt","couldnt","wouldnt","shouldnt","mustnt",
    "im","ive","id","ill","idve","youre","youve","youll","youd","hes","shes",
    "its","lets","weve","well","wed","theyre","theyve","theyll","theyd",
    "thats","theres","heres","wheres","whats","hows","whys","whos",
    -- v1.11.6 fallback: when crengine strips the apostrophe entirely, the
    -- contraction HEAD can itself be a real dictionary entry with a wrong
    -- gloss (don't -> don = "Spanish nobleman"). These heads are excluded too.
    -- The peek check above handles the general case; this catches builds that
    -- drop the apostrophe before we ever see it.
    "don","shan","ain",
}
local EXCLUDE_SETS = {}
local function build_exclude_set(list)
    local set = {}
    for _, w in ipairs(list) do set[w] = true end
    return set
end
EXCLUDE_SETS.pronoun = build_exclude_set(EXCLUDE_PRONOUNS)
EXCLUDE_SETS.aux = build_exclude_set(EXCLUDE_AUXILIARIES)
EXCLUDE_SETS.short = build_exclude_set(EXCLUDE_SHORT_WORDS)
EXCLUDE_SETS.contraction = build_exclude_set(EXCLUDE_CONTRACTIONS)

-- Decide whether a word is hard-excluded. `word` is the raw text (keeps case
-- and apostrophes), `key` is the lowercase letters-only form. Returns true to
-- skip the word entirely. Every sub-rule is gated by its own settings switch
-- (all on by default) so any of them can be turned back off from the menu.
function WordWise:isHardExcluded(word, key)
    if not key or key == "" then return true end
    -- 1. capitalized initial (raw word's first byte A-Z). All caps words count
    --    too. Applies to sentence-initial The/In/But by design (user's choice).
    if self:getExcludeCapitalized() then
        local c = word:sub(1, 1)
        if c >= "A" and c <= "Z" then return true end
    end
    -- 2. contractions: raw word contains an apostrophe (straight or curly).
    --    Plain (non-pattern) searches are used so multibyte UTF-8 quotes work
    --    identically across KOReader's Lua 5.1/LuaJIT builds.
    if self:getExcludeContractions() then
        if word:find("'", 1, true) or word:find("’", 1, true)
            or word:find("‘", 1, true) or word:find("`", 1, true) then
            return true
        end
    end
    -- 3. closed-class word lists (matched on lowercase letters-only key).
    if EXCLUDE_SETS.pronoun[key] then return true end
    if self:getExcludeAuxiliaries() and EXCLUDE_SETS.aux[key] then return true end
    if self:getExcludeShortWords() and EXCLUDE_SETS.short[key] then return true end
    if self:getExcludeContractions() and EXCLUDE_SETS.contraction[key] then return true end
    return false
end

-- v1.11.6: crengine sometimes splits a contraction AT the apostrophe, so the
-- first token of "don't" arrives as the bare word "don" (no apostrophe in it).
-- That bypasses the apostrophe check above, and db:lookup("don") then hits the
-- real dictionary entry "don" = "Spanish nobleman" -- the wrong gloss the user
-- saw. Peek the NEXT visible word: if it begins with an apostrophe
-- ('t/'s/'ll/'ve/'re/'d/'m...), the current word is the head of a contraction
-- and must be skipped. Wrapped in pcall so an API difference on some KOReader
-- builds can never crash the reader (lesson from the fillCircle incident).
local function isContractionHead(doc, end_xp)
    local ok, result = pcall(function()
        local nx = doc:getNextVisibleWordStart(end_xp)
        if not nx or nx == end_xp then return false end
        local ne = doc:getNextVisibleWordEnd(nx)
        if not ne then return false end
        local nw = doc:getTextFromXPointers(nx, ne)
        if not nw or nw == "" then return false end
        local c = nw:sub(1, 1)
        return c == "'" or c == "’" or c == "‘" or c == "`"
    end)
    return ok and result or false
end

-- v3.6: crengine splits hyphenated compounds inconsistently across builds:
--   "flat-out" -> "flat"+"-out", OR "flat-"+"out", OR "flat"+"-"+"out", OR one token.
-- The dictionary popup sees the whole word, so a reader-added note (or a dict
-- entry) is keyed by the letters-only form "flatout". Re-join during the page
-- walk whatever way crengine split it, so the key matches and the annotation
-- shows above the compound. Absorb the next visible token whenever a hyphen is
-- involved — trailing the current token, leading the next one, or sitting in
-- the gap between them. A real space between tokens (list bullet "- item")
-- never joins. Wrapped in pcall so an API difference can never crash the reader.
-- Returns the merged word and the end_xp covering the whole compound.
local function mergeHyphenatedWord(doc, end_xp, word)
    local function isHyphenChar(c)
        return c == "-" or c == "\194" or c == "\173"  -- '-' or UTF-8 soft hyphen (C2 AD)
    end
    local function hyphenTail(s) return isHyphenChar(s:sub(-1)) end
    local function hyphenHead(s) return isHyphenChar(s:sub(1, 1)) end
    local function onlyHyphens(s) return s:gsub("[\194\173%-]", "") == "" end
    local ok, w_out, e_out = pcall(function()
        local w = word
        local e = end_xp
        local guard = 0
        while guard < 8 do
            guard = guard + 1
            local nx = doc:getNextVisibleWordStart(e)
            if not nx or nx == e then break end
            local ne = doc:getNextVisibleWordEnd(nx)
            if not ne then break end
            local nw = doc:getTextFromXPointers(nx, ne)
            if not nw or nw == "" then break end
            local gap = doc:getTextFromXPointers(e, nx) or ""
            local gap_hyphen = gap ~= "" and onlyHyphens(gap)
            if gap ~= "" and not gap_hyphen then break end  -- real whitespace: don't join
            if not (hyphenTail(w) or hyphenHead(nw) or gap_hyphen) then break end
            w = w .. gap .. nw
            e = ne
            -- A bare hyphen token (or a trailing hyphen): absorb the word part after it.
            if nw:gsub("[\194\173%-]", "") == "" and hyphenTail(w) then
                local n2 = doc:getNextVisibleWordStart(e)
                if not n2 or n2 == e then break end
                local e2 = doc:getNextVisibleWordEnd(n2)
                if not e2 then break end
                local w2 = doc:getTextFromXPointers(n2, e2)
                if not w2 or w2 == "" then break end
                local gap2 = doc:getTextFromXPointers(e, n2) or ""
                if gap2 ~= "" and not onlyHyphens(gap2) then break end
                w = w .. gap2 .. w2
                e = e2
            end
        end
        return w, e
    end)
    if ok then return w_out, e_out end
    return word, end_xp
end

-- v3.6: apostrophe words (don't / can't / it's / John's ...) are split by
-- crengine in the same inconsistent way as hyphenated compounds: "don"+"'t",
-- "don'"+"t", "don"+"'"+"t", or one token. Unlike hyphens, an apostrophe word
-- after stripping punctuation collides with a REAL dictionary entry in several
-- cases (cant="伪善之言", wont="习惯", its="它的", id, ill...). So the caller must
-- NEVER gloss such a word from the dictionary: it either shows a reader-added
-- note keyed by the whole (letters-only) word, or skips the word entirely.
-- This helper only re-joins the split pieces and reports whether an apostrophe
-- is involved at all. Wrapped in pcall so an API difference can never crash.
-- Returns merged word, merged end_xp, and has_apos flag.
local APOSTROPHES = { "'", "`", "\226\128\153", "\226\128\152" }  -- ' ` ’ ‘
local function isAposChar(c)
    for _, q in ipairs(APOSTROPHES) do if c == q then return true end end
    return false
end
local function aposHead(s)
    for _, q in ipairs(APOSTROPHES) do if s:sub(1, #q) == q then return true end end
    return false
end
local function aposTail(s)
    for _, q in ipairs(APOSTROPHES) do if #s >= #q and s:sub(-#q) == q then return true end end
    return false
end
local function containsApos(s)
    for _, q in ipairs(APOSTROPHES) do if s:find(q, 1, true) then return true end end
    return false
end
local function onlyApos(s)
    local t = s
    for _, q in ipairs(APOSTROPHES) do t = t:gsub(q, "") end
    return t == ""
end
-- v3.6: keys that are real words AFTER stripping an apostrophe
-- (I'll->ill, won't->wont, we're->were, can't->cant, it's->its, she'd->shed,
--  we'll->well, we'd->wed, I'd->id, he'll->hell, she'll->shell). When such a
-- word appears WITHOUT an apostrophe in the book, it is the genuine word and
-- must NOT be mislabeled by a reader note meant for the contraction
-- (e.g. ill="我将" for I'll). For these keys on the no-apostrophe path we call
-- lookupDictOnly() so no note is applied. Note: some of these (e.g. "were")
-- have no shipped-dictionary entry at all, so the genuine word simply shows
-- no annotation rather than being mislabeled — still the correct outcome.
local APOSTROPHE_COLLISION_KEYS = {
    ill = true, wont = true, well = true, wed = true, its = true,
    shed = true, cant = true, id = true, hell = true, shell = true,
    were = true,
}

-- v3.6: tell a possessive "'s" (superior's, John's, the king's) apart from a
-- contraction "'s" (it's=it is, he's=he is, that's=that is...). A possessive
-- uses a normal noun as its head and should be glossed at the ROOT word
-- (superior) via the normal lookup; a contraction is handled by the switch
-- logic. Heads that form real "'s" contractions are pronouns / function words
-- — they are already listed (letters-only) in EXCLUDE_CONTRACTIONS, so we
-- reuse that set. Returns the letters-only root key for a possessive, else nil.
local CONTRACTION_S_HEADS = {
    it=true, he=true, she=true, that=true, who=true, there=true, here=true,
    let=true, what=true, which=true, whos=true, whats=true, wheres=true,
    hows=true, whys=true, one=true, somebody=true, someone=true, anybody=true,
    anyone=true, everybody=true, everyone=true, nobody=true, noone=true,
    everything=true, something=true, anything=true, nothing=true,
}
local function possessiveRootKey(word)
    if not word then return nil end
    -- strip a trailing 's (straight or curly apostrophe), case-insensitive
    local head = word:match("^(.-)['’`]s$")
    if not head or head == "" then return nil end
    local key = head:gsub("[^%a]", ""):lower()
    if key == "" then return nil end
    if CONTRACTION_S_HEADS[key] then return nil end  -- it's/he's/etc: a contraction
    return key, head
end

local function mergeApostropheWord(doc, end_xp, word)
    local has_apos = containsApos(word)
    local ok, w_out, e_out = pcall(function()
        local w = word
        local e = end_xp
        local guard = 0
        while guard < 8 do
            guard = guard + 1
            local nx = doc:getNextVisibleWordStart(e)
            if not nx or nx == e then break end
            local ne = doc:getNextVisibleWordEnd(nx)
            if not ne then break end
            local nw = doc:getTextFromXPointers(nx, ne)
            if not nw or nw == "" then break end
            local gap = doc:getTextFromXPointers(e, nx) or ""
            local gap_apos = gap ~= "" and onlyApos(gap)
            if gap ~= "" and not gap_apos then break end  -- real whitespace: don't join
            if not (aposTail(w) or aposHead(nw) or gap_apos) then break end
            w = w .. gap .. nw
            e = ne
            has_apos = true
            -- A bare apostrophe token (or a trailing apostrophe): absorb the part after it.
            if onlyApos(nw) and aposTail(w) then
                local n2 = doc:getNextVisibleWordStart(e)
                if not n2 or n2 == e then break end
                local e2 = doc:getNextVisibleWordEnd(n2)
                if not e2 then break end
                local w2 = doc:getTextFromXPointers(n2, e2)
                if not w2 or w2 == "" then break end
                local gap2 = doc:getTextFromXPointers(e, n2) or ""
                if gap2 ~= "" and not onlyApos(gap2) then break end
                w = w .. gap2 .. w2
                e = e2
            end
        end
        return w, e
    end)
    if ok then return w_out, e_out, has_apos end
    return word, end_xp, containsApos(word)
end

-- v2.7.22 -------------------------------------------------------------------
-- Chapter-level AI pre-translation. The classic path translates the page you
-- are standing on, one page at a time. Here we instead scan EVERY difficult
-- word of the current chapter (bounded by the TOC) and translate them in the
-- background before/while the reader moves through it. Results go into the
-- very same AI cache the page path reads, so from then on each page shows its
-- AI glosses (◆) instantly. Only the CURRENT chapter is prefetched, never the
-- whole book, and no screen boxes are cached (a future page may not be laid
-- out yet) -- the normal per-page pass still owns geometry and painting.

-- Scan a whole chapter's worth of difficult words that have no AI answer yet.
-- Uses xpointer word navigation, which works across page boundaries, so we can
-- walk the entire [start_page, end_page] span from a single starting xpointer.
-- Returns a flat item list (word/lemma/snippet/gloss/ctx_key + page), with the
-- CURRENT page's words moved to the front so the reader sees results first.
-- v2.8.0: scanChapterItems/prefetchChapter removed -- AI is now on-demand
-- from the dictionary popup; no background whole-chapter scanning.

-- Core: enumerate this page's words, keep glosses for the difficult ones -----

function WordWise:computePageHints()
    -- v2.7.25: ensure the AI cache points at the current book's own file.
    self:ensureBookCache()
    -- Only invalidate in-flight AI callbacks when the reader actually changed
    -- PAGE. onPosUpdate fires on every tiny re-render (scroll/highlight/dirty);
    -- bumping seq each time discarded every async result => cache stayed 0 and
    -- the page never updated even though the request succeeded.
    local doc0 = self.ui.document
    local page = (doc0 and doc0.getCurrentPage and doc0:getCurrentPage()) or 0
    if page ~= self.ai_page then
        self.ai_page = page
        self.ai_seq = (self.ai_seq or 0) + 1
        -- v2.8.0: on a real page turn, cancel any in-flight on-demand request
        -- from the page we just left (its gloss belongs to a different spot).
    end
    self.hints = {}
    self.text_col = nil
    if not (self:isEnabled() and self:isSupportedDocument()) then return end
    local db = self:getDB()
    if not db then return end
    local doc = self.ui.document
    local page = doc:getCurrentPage()
    local start_xp = doc:getPageXPointer(page)
    if not start_xp then return end
    local word_count = self:getWordCount()
    -- AI glosses are optional: only gather context / build requests when it is
    -- on, configured, and this KOReader supports non-blocking subprocesses.
    local ai_on = WordWiseAI.isEnabled() and WordWiseAI.isConfigured()
        and WordWiseAI.canAsync()
    local hide_simple = ai_on and WordWiseAI.hideSimple()  -- v1.7: hide AI-judged simple words
    -- v3.2.4 perf: whether the cache has any entries is constant for the whole
    -- page. Count once here instead of once per word -- cacheCount() walks the
    -- entire table, so per-word counting was O(words x cache_size).
    local cache_has_entries = ai_on and WordWiseAI.cacheCount() > 0
    local ai_items = {}  -- { lemma=, snippet=, gloss=, ctx_key=, hint_index= }

    local first_xp, last_xp  -- text span actually laid out on this page
    local xp = self:pageFirstWordXP(doc, page, start_xp)  -- v3.2.14: include page's first word
    local guard = 0
    while xp and guard < WORD_WALK_GUARD do
        guard = guard + 1
        if not doc:isXPointerInCurrentPage(xp) then break end
        local end_xp = doc:getNextVisibleWordEnd(xp)
        if not end_xp then break end
        first_xp = first_xp or xp
        last_xp = end_xp
        local word = doc:getTextFromXPointers(xp, end_xp)
        if word then
            -- v3.12: for a possessive "'s", restrict the painted box to the
            -- root word (wand's -> wand), so letters (#key = root letters),
            -- the glyph-overflow lift, the underline and gloss centering all
            -- naturally use the root with no letter-count fudge anywhere.
            -- poss_root_end_xp is the root's exact end xpointer when crengine's
            -- first token is the bare root; poss_root_ratio is the fallback
            -- root/whole width share when crengine hands us one whole token.
            local is_possessive = false
            local poss_root_end_xp, poss_root_ratio = nil, nil
            -- v3.6: re-join hyphen-split compounds (e.g. flat-out -> flatout)
            -- ONLY when the WHOLE compound actually carries an annotation — a
            -- reader note or a dictionary entry keyed by the whole word. In that
            -- case end_xp is extended to cover the compound so the box spans it.
            -- When the whole has NO annotation, do NOT merge: keep crengine's
            -- own split tokens so each part (flat, out, ...) is looked up and
            -- glossed independently by the normal density/exclusion rules —
            -- i.e. a compound with no whole note behaves exactly as if its
            -- parts appeared as separate words. This also covers chains with
            -- several hyphens (state-of-the-art -> each part considered).
            local merged_word, merged_end = mergeHyphenatedWord(doc, end_xp, word)
            local whole_key = merged_word:gsub("[^%a]", "")
            local whole_entry = db:lookup(whole_key)
            if whole_entry then
                word, end_xp = merged_word, merged_end
            end

            -- v3.6: apostrophe words (don't/can't/it's/...) NEVER consult the
            -- dictionary, in either switch state. Stripping the apostrophe makes
            -- the key collide with an unrelated real entry (cant="伪善之言",
            -- wont="习惯", its="它的", ill...), so a dict lookup would always
            -- mislabel the contraction with that wrong word.
            --   * switch ON (default): suppress the contraction completely —
            --     neither note nor dictionary may gloss it.
            --   * switch OFF: consult ONLY reader-added notes (lookupNoteOnly);
            --     a whole-word note shows that gloss, no note -> skip entirely.
            -- In both cases advance end_xp past the whole contraction so no
            -- fragment ('t/'s/...) is visited on its own.
            local apos_note_entry = nil
            local apos_skip = false
            local apos_word, apos_end, has_apos = mergeApostropheWord(doc, end_xp, word)
            if has_apos then
                -- v3.6: a possessive "'s" (superior's / John's / the king's) is
                -- NOT a contraction. Fall back to the root noun and gloss it
                -- through the normal lookup (dictionary + reader notes), so
                -- superior's shows "上级的" just like superior. Genuine 's
                -- contractions (it's/he's/that's...) keep the switch logic below.
                local poss_key, poss_head = possessiveRootKey(apos_word)
                if poss_key then
                    is_possessive = true
                    -- v3.12: before word/end_xp are rewritten to the whole
                    -- possessive, capture crengine's first token end. If that
                    -- token is the bare root (no apostrophe, e.g. "wand" out of
                    -- "wand's"), end_xp marks the root's exact right edge.
                    if word and not containsApos(word)
                        and word:gsub("[^%a]", ""):lower() == poss_key then
                        poss_root_end_xp = end_xp
                    end
                    word = poss_head
                    end_xp = apos_end
                    has_apos = false
                    -- Fallback width share when crengine hands us one whole
                    -- token: root letters / whole-word letters (+0.5/apostrophe).
                    local box_apos = #(apos_word:gsub("[^'’`]", ""))
                    local whole_equiv = #(apos_word:gsub("[^%a]", "")) + box_apos * 0.5
                    poss_root_ratio = (#poss_key) / whole_equiv
                elseif self:getExcludeContractions() then
                    -- switch ON: no gloss at all — skip note AND dictionary.
                    end_xp = apos_end
                    apos_skip = true
                else
                    -- switch OFF: notes ONLY, never the dictionary.
                    local apos_key = apos_word:gsub("[^%a]", ""):lower()
                    local note = db:lookupNoteOnly(apos_key)
                    if note then
                        word, end_xp = apos_word, apos_end
                        apos_note_entry = note
                    else
                        end_xp = apos_end
                        apos_skip = true
                    end
                end
            end

            local key = word:gsub("[^%a]", "")
            if #key >= 3 and not apos_skip then
                -- v1.11.6: crengine may split don't/can't at the apostrophe;
                -- peek the next token so the head word ("don") is not glossed
                -- as an unrelated real entry ("Spanish nobleman"). Controlled
                -- by the same contraction switch as the rest of the rule.
                local contraction_head = self:getExcludeContractions()
                    and isContractionHead(doc, end_xp)
                -- v2.5.0: look up first so we can know this word's lemma and
                -- whether the reader forced it to show. A forced word bypasses
                -- the hard-exclusion rules, the word-count (rank) tier and the
                -- known-word suppression — it is glossed no matter what.
                -- v3.6: an apostrophe word with the switch OFF may reach here
                -- only with a reader note (apos_note_entry, looked up via
                -- lookupNoteOnly) — it NEVER consults the dictionary. Switch ON
                -- and note-less contractions are skipped above (apos_skip). For
                -- a REAL word (no apostrophe) whose key collides with an
                -- apostrophe note (ill/wont/its...), read the dictionary ONLY so
                -- a note meant for I'll can't mislabel the genuine word ill.
                -- v3.6: a no-apostrophe word whose key is in the collision set
                -- (ill/were/its/wont/shed/well/wed/cant/id/hell/shell) is a
                -- genuine real word, already resolved to its dictionary gloss
                -- via lookupDictOnly above. It must be EXEMPT from hard-exclusion
                -- — in particular the contraction rule, which lists these same
                -- keys to catch I'll/it's with the apostrophe stripped. Without
                -- this exemption the "exclude contractions" switch would hide the
                -- very real words the collision table exists to protect.
                local collision_real = not has_apos and APOSTROPHE_COLLISION_KEYS[key:lower()] ~= nil
                local entry
                if apos_note_entry then
                    entry = apos_note_entry
                elseif collision_real then
                    entry = db:lookupDictOnly(key)
                else
                    entry = db:lookup(key)
                end
                local lemma = entry and entry.key or key
                local forced = self:isWordForced(lemma)
                -- v3.2.15: a reader-added note on an out-of-dictionary word is
                -- synthesised by lookup() with user_added=true. Treat it like
                -- forced: bypass hard-exclusion and rank tier so the note the
                -- reader deliberately added always shows.
                local user_added = entry and entry.user_added == true
                -- v1.11: hard-exclude simple/function words before any AI
                -- request. Matching uses the lowercase key. Forced words and
                -- reader-added notes skip this gate. v3.6: genuine real words
                -- from the collision set also skip this gate (the contraction
                -- rule would otherwise hide ill/were/its... when the switch is
                -- on); they show their dictionary gloss via lookupDictOnly.
                if (not collision_real and (contraction_head or self:isHardExcluded(word, key:lower()))) and not forced and not user_added then
                    -- skip: no gloss at any word-count tier
                else
                -- rank 1 = rarest .. N = most common; gloss the N rarest words
                -- (rank <= word_count). Custom DBs without rank report 0 and are
                -- shown only when the reader asks for every word. Never gloss a
                -- word the user has marked as already known — unless forced.
                -- v3.9: a reader note on an apostrophe contraction (contraction_note)
                -- now carries the expanded root's rank and must obey the density
                -- tier — it is no longer exempt just because user_added is set.
                -- Other reader notes (ordinary added words) keep the exemption.
                local density_exempt = user_added and not entry.contraction_note
                local rank_ok = entry and (forced or density_exempt or entry.rank > 0 and entry.rank <= word_count
                    or entry.rank == 0 and word_count >= WORD_COUNT_MAX)
                if entry and rank_ok and (forced or user_added or not self:isWordKnown(entry.key)) then
                    local boxes = doc:getScreenBoxesFromPositions(xp, end_xp, true)
                    -- Use the FIRST line-segment: a word hyphenated across two
                    -- lines otherwise yields a tall multi-line bounding box and
                    -- the gloss lands a line too high / off-column.
                    local sbox = boxes and boxes[1]
                    -- v3.12: for a possessive "'s", narrow the box itself to the
                    -- root word (wand's -> wand). Then letters (#key = root
                    -- letters), glyph-overflow lift, underline and gloss centering
                    -- all naturally use the root — no letter-count fudge and no
                    -- separate underline endpoint anywhere. Prefer crengine's
                    -- exact root box; fall back to scaling the whole-word box.
                    if is_possessive and sbox and sbox.w > 0 and sbox.h > 0 then
                        local rbox = nil
                        if poss_root_end_xp then
                            local rboxes = doc:getScreenBoxesFromPositions(xp, poss_root_end_xp, true)
                            rbox = rboxes and rboxes[1]
                        end
                        if rbox and rbox.w > 0 and rbox.h > 0 then
                            sbox = rbox
                        else
                            sbox = {
                                x = sbox.x, y = sbox.y, h = sbox.h,
                                w = sbox.w * poss_root_ratio,
                            }
                        end
                    end
                    if sbox and sbox.w > 0 and sbox.h > 0 then
                        -- v3.51: a hyphenated compound broken across two lines
                        -- (e.g. "all-" at line end, "consuming" at next line start)
                        -- yields one screen box per line segment. The gloss stays
                        -- on the FIRST segment (sbox) so it never duplicates or
                        -- drifts, but the word marker must span EVERY segment so
                        -- the part after the hyphen also gets underlined.
                        local marker_boxes = { sbox }
                        for bi = 2, #(boxes or {}) do
                            local b = boxes[bi]
                            if b and b.w > 0 and b.h > 0 then
                                marker_boxes[#marker_boxes + 1] = b
                            end
                        end
                        local gloss = entry.gloss
                        local phonetic = entry.phonetic
                        local ctx_key, snippet
                        local ai_cached = false
                        local ai_skip = false  -- v1.7: AI judged this word too simple -> hide entirely
                        -- v2.7.12: true once the displayed gloss came from AI
                        -- (a real context gloss, not KEEP/SKIP) -- drives the
                        -- ◆ marker so AI glosses are distinguishable at a glance.
                        local ai_gloss = false
                        -- v3.2.15: a reader-added note is the final, confirmed
                        -- text — do NOT stack a cached AI sense on top of it.
                        -- (AI was only offered as a pre-fill in the note box.)
                        if ai_on and not user_added then
                            -- v2.8.0: computePageHints only READS the cache. The
                            -- expensive getWordContext() snippet is no longer
                            -- built here -- it is only needed when the reader
                            -- actively requests an AI sense (onAIGlossButtonTap).
                            -- v3.2.0: key by the target sentence's hash (stable
                            -- across Calibre edits / font / re-pagination / other
                            -- devices). Computing the hash is skipped entirely
                            -- when this book has no cached senses yet, so opening
                            -- a fresh book stays as fast as before.
                            local sen_hash = nil
                            if cache_has_entries then
                                sen_hash = self:sentenceHashForWord(doc, xp, end_xp)
                            end
                            ctx_key = WordWiseAI.contextKey(lemma, xp, sen_hash)
                            -- v2.7.11 two-level cache: a word-level verdict
                            -- (SKIP/KEEP) applies in EVERY sentence, so check it
                            -- first. Only fall back to the sentence-level gloss
                            -- when there is no verdict for this word yet.
                            local verdict = WordWiseAI.getVerdict(lemma)
                            if verdict then
                                ai_cached = true
                                if verdict == "SKIP" then
                                    if hide_simple then
                                        ai_skip = true  -- do not create a hint at all
                                    end  -- else: treat SKIP like KEEP, keep local gloss
                                end  -- KEEP: local gloss stays
                            else
                                local cached = WordWiseAI.getCached(ctx_key)
                                if cached then
                                    ai_cached = true
                                    if cached == "SKIP" then
                                        if hide_simple then
                                            ai_skip = true
                                        end  -- else: treat SKIP like KEEP
                                    elseif cached ~= "KEEP" then
                                        -- v2.7.14: if the cached AI answer just
                                        -- repeats the local gloss, it is not a
                                        -- context-specific improvement -> keep
                                        -- the local text and no ◆ marker.
                                        if sameGloss(cached, entry.gloss) then
                                            WordWiseAI.putVerdict(lemma, "KEEP")
                                        else
                                            -- v2.8.5: show both senses -- the
                                            -- AI context sense first, then the
                                            -- local dictionary sense after a
                                            -- "|" -- so the reader still sees
                                            -- the word's other meanings.
                                            gloss = combineAIGloss(cached, entry.gloss)
                                            ai_gloss = true  -- real AI gloss
                                        end
                                    end
                                end
                            end
                        end
                        -- v1.7: if AI already judged this word too simple (cached
                        -- SKIP), create no hint at all -- not even the local gloss.
                        -- v2.5.0: a forced word overrides that SKIP too.
                        if not ai_skip or forced then
                            local hint_index = #self.hints + 1
                            local shown = gloss
                            if self:getShowPhonetic() and phonetic and phonetic ~= "" then
                                shown = phonetic .. " " .. gloss
                            end
                            self.hints[hint_index] = {
                                text = shown, box = sbox,
                                difficulty = entry.difficulty,
                                rank = entry.rank,
                                letters = #key,  -- for glyph-overflow estimate
                                lemma = lemma,
                                ctx_key = ctx_key,
                                -- v2.8.5: pristine local sense, so an AI gloss
                                -- can be (re)composed as "<AI>|<local>" without
                                -- stacking on repeated refresh/applies.
                                local_gloss = entry.gloss,
                                -- v3.2.17: original surface spelling (lowercased)
                                -- for same-line duplicate suppression. Kept
                                -- separate from lemma so inflections
                                -- (make / makes) remain distinct words.
                                surface = key:lower(),
                                forced = forced,  -- v2.5.0: keep first at per-line cap
                                -- v2.7.4: only flag when the text shown is the
                                -- reader's own correction (not overridden by AI).
                                corrected = entry.user_corrected == true and gloss == entry.gloss,
                                -- v2.7.12: the shown gloss came from AI (cached
                                -- or fresh) -> gets a ◆ marker inside the brackets.
                                ai_gloss = ai_gloss,
                                -- v3.76: optional US IPA for the phonetic toggle.
                                phonetic = phonetic,
                                -- v3.51: all line-segment boxes of this word,
                                -- so the marker spans hyphen-broken compounds.
                                marker_boxes = marker_boxes,
                            }
                        end
                    end
                end
                end -- v1.11: close the isHardExcluded else-branch
            end
        end
        local nxt = doc:getNextVisibleWordStart(end_xp)
        if not nxt or nxt == xp then break end
        xp = nxt
    end

    -- The text column glosses must stay inside: the actual rendered extent of
    -- this page's lines, not the page-margin setting. The book's CSS/block
    -- margin insets the text further than getPageMargins() reports, so clamping
    -- to the page margin still leaves glosses drifting into the blank margin.
    -- One call returns a box per line segment; the min/max spans the real column
    -- (justified lines reach both edges). paintHints falls back to page margins
    -- / screen edges when this is unavailable.
    if first_xp and last_xp then
        local line_boxes = doc:getScreenBoxesFromPositions(first_xp, last_xp, true)
        local lo, hi
        for _, b in ipairs(line_boxes or {}) do
            if b.w > 0 then
                if not lo or b.x < lo then lo = b.x end
                if not hi or b.x + b.w > hi then hi = b.x + b.w end
            end
        end
        if lo and hi and hi > lo then
            self.text_col = { left = lo, right = hi }
        end
    end

    -- v2.8.0: ON-DEMAND ONLY. No chapter prefetch, no per-page background
    -- request. computePageHints only READS the cache (see the ai_cached branch
    -- above): words the reader previously asked about still show their ◆ sense.
    -- AI is contacted exclusively from the dictionary popup's "AI注释语境义"
    -- button (onAIGlossButtonTap). This removes the whole-page/whole-chapter
    -- scans that made opening a book and jumping to search results stutter.
end

-- Pinyin-style annotation: no caret and no rule above the word. The gloss sits
-- directly above the word (see paintHints); the only marker is a small solid
-- dot drawn just BELOW the word, like an English full stop. A dot (instead of a
-- long underline) reads cleanly even when it slightly overlaps the glyph, so it
-- can be placed right against the word.
-- v1.8: the dot's vertical position depends ONLY on the line box (box.y/box.h),
-- never on a per-word letter-count glyph estimate. Because every word on a page
-- shares the same line-box geometry, this makes the distance identical for all
-- words -- the old underline drifted because its per-word estimate differed.
local DOT_RATIO = 0.78   -- fraction down the line box; lands at the glyph bottom
-- Wavy line under a word: a small sine-like ripple spanning the word's own box.
-- Uses ONLY paintRect (fillCircle crashes on KOReader's FFI BlitBuffer). For
-- each screen column we place a t×t square at y + amplitude*sin(phase); the
-- sine is sampled once per column so the wave is smooth at any size. Parameters:
--   thickness  = stroke width in pixels (square side)
--   amplitude  = wave height in pixels (peak-to-centre)
--   half_len   = half wavelength in pixels (smaller = denser ripples)
local function drawWordWavy(bb, x0, x1, y, color, thickness, amplitude, half_len)
    if x1 <= x0 then return end
    local t = thickness
    local o = math.floor((t - 1) / 2)  -- center the square on the wave line
    local ybase = math.floor(y)
    local xa = math.floor(x0)
    local xb = math.floor(x1)
    for x = xa, xb - 1 do
        local phase = (x - xa) * math.pi / half_len
        local dy = math.floor(amplitude * math.sin(phase) + 0.5)
        bb:paintRect(x - o, ybase + dy - o, t, t, color)
    end
end

-- Dashed line under a word: alternating on/off horizontal runs spanning the
-- word's own box. Uses paintRect (device-proven). Parameters:
--   thickness = stroke height in pixels
--   dash_len  = length of a drawn segment in pixels
--   gap_len   = length of the blank between segments in pixels
local function drawWordDashed(bb, x0, x1, y, color, thickness, dash_len, gap_len)
    if x1 <= x0 then return end
    local period = dash_len + gap_len
    local xa = math.floor(x0)
    local xb = math.floor(x1)
    local x = xa
    while x < xb do
        local run = math.min(dash_len, xb - x)
        bb:paintRect(x, math.floor(y), run, thickness, color)
        x = x + period
    end
end

-- Underline: the Kindle-native style -- a rule spanning the word's own box,
-- drawn at the glyph bottom. Uses paintRect (device-proven, unlike fillCircle).
-- x0/x1 are the screen-space left/right edges; `thickness` is the rule height
-- in pixels (1 = classic thin rule), growing downward so the top stays put.
local function drawWordUnderline(bb, x0, x1, y, color, thickness)
    if x1 > x0 then
        bb:paintRect(math.floor(x0), math.floor(y),
            math.floor(x1 - x0), thickness, color)
    end
end

-- ============================================================================
-- Layout & painting: EXACTLY the pinyin plugin's mechanism (v3.9, device-tested).
-- The pinyin plugin is the reference the user asked us to copy verbatim:
--   * each annotation is a TextWidget; paintTo(bb, left+x, iy+y) takes the TEXT
--     TOP, so there is no ascent/baseline conversion that can drift;
--   * iy = box.y - rise, rise = annotation height (+ overflow for big headings);
--   * in-line overlap is resolved by resolveOverlap (v3.24: balanced two-way
--     push, keep order, then clamp to screen edges).
-- We deliberately removed the old wordwise-only machinery (renderUtf8Text with
-- a hand-derived baseline, getGlossMetrics, glyph-top re-derivation, layoutBand)
-- because its font-metric conversion floated glosses away from the word and no
-- amount of the "注释位置" nudge could bring them back.
-- ============================================================================

local PY_GAP = 2  -- same as pinyin plugin: minimum gap between two annotations

-- In-line de-overlap WITH on-screen clamping. entries = { {cx=word center x,
-- w=annotation width, ...}, ... }, sorted by cx. Each gloss is centered on its
-- word when there is room, then squeezed so that BOTH constraints hold:
--   (a) no two glosses overlap (gap pixels between neighbours),
--   (b) every gloss stays inside [screen_left, screen_right].
-- Solving them together matters: clamping only at paint time (v2.7.1) pushed a
-- right-edge gloss onto its left neighbour and broke de-overlap (v2.7.2 fix).
-- screen_left/right are in the SAME x-free coordinate as e.left (paint adds x).
-- v3.24: the starting layout is now the least-squares balanced solution
-- (isotonic regression / PAVA) instead of plain centering. When two glosses
-- collide, BOTH shift toward their own words (the left one left, the right one
-- right) so the right gloss no longer runs far away from its word; the screen
-- clamping passes below still guarantee (a) and (b) identically to before.
local function resolveOverlap(entries, gap, screen_left, screen_right)
    table.sort(entries, function(a, b) return a.cx < b.cx end)
    local n = #entries
    if n == 0 then return entries end
    -- Minimum cumulative offset s[i] = sum_{j<i}(w[j]+gap); then
    -- left[i+1] >= left[i]+w[i]+gap  <=>  y[i] = left[i]-s[i] non-decreasing.
    -- Minimising sum (left[i]-center[i])^2 becomes isotonic regression on
    -- y[i] with target center[i]-s[i], solved exactly by pool-adjacent-violators.
    local s, acc = {}, 0
    for i = 1, n do
        s[i] = acc
        acc = acc + entries[i].w + gap
    end
    local blocks = {}
    for i = 1, n do
        local target = (entries[i].cx - entries[i].w / 2) - s[i]
        blocks[#blocks + 1] = { first = i, last = i, sum = target, count = 1 }
        while #blocks > 1 do
            local b2, b1 = blocks[#blocks], blocks[#blocks - 1]
            if b1.sum / b1.count <= b2.sum / b2.count then break end
            b1.sum = b1.sum + b2.sum
            b1.count = b1.count + b2.count
            b1.last = b2.last
            blocks[#blocks] = nil
        end
    end
    for _, b in ipairs(blocks) do
        local mean = b.sum / b.count
        for i = b.first, b.last do entries[i].left = mean + s[i] end
    end
    if screen_left == nil or screen_right == nil then
        -- Fallback: original push-right-only behaviour (no screen knowledge).
        local prev_right
        for _, e in ipairs(entries) do
            if prev_right and e.left < prev_right + gap then
                e.left = prev_right + gap
            end
            prev_right = e.left + e.w
        end
        return entries
    end
    local bound = n + 2
    if bound > 24 then bound = 24 end
    for _ = 1, bound do
        local changed = false
        -- Forward: left edge + no overlap with the left neighbour.
        for i = 1, n do
            local e = entries[i]
            local lo = screen_left
            if i > 1 then
                local p = entries[i - 1]
                lo = math.max(lo, p.left + p.w + gap)
            end
            if e.left < lo then e.left = lo; changed = true end
        end
        -- Backward: right edge + no overlap with the right neighbour.
        for i = n, 1, -1 do
            local e = entries[i]
            local hi = screen_right - e.w
            if i < n then
                local nx = entries[i + 1]
                hi = math.min(hi, nx.left - e.w - gap)
            end
            if e.left > hi then e.left = hi; changed = true end
        end
        if not changed then break end
    end
    -- Final forward pass: never allow overlap (prioritised over the right
    -- edge if a line simply cannot fit).
    local prev_right
    for i = 1, n do
        local e = entries[i]
        local lo = screen_left
        if i > 1 then lo = math.max(lo, prev_right + gap) end
        if e.left < lo then e.left = lo end
        prev_right = e.left + e.w
    end
    return entries
end

-- v3.2.22: proportionally shrink a gloss so a whole visual line fits on screen.
-- Split the DISPLAY text into sense segments (separated by ';' or a space),
-- drop whole trailing segments until it fits; if one segment is still too wide,
-- trim it by UTF-8 characters and append an ellipsis. Returns a new text only;
-- h.text (the stored annotation) is never modified -- paint layer only.
-- v3.78: `ipa` (optional) is the US IPA prefix currently prepended to `text`.
-- Gloss comes first: if the full "IPA + POS + sense" cannot fit at target_w,
-- drop the IPA prefix entirely and spend the whole width on Chinese senses.
-- This guarantees narrowing never leaves "IPA + half a POS tag" with no sense.
local function fitGlossText(text, target_w, face, gloss_color, ipa)
    local function measure(t)
        if not t or t == "" then return 0 end
        local tw = TextWidget:new{ text = t, face = face, bold = false, fgcolor = gloss_color }
        local width = tw:getWidth()
        tw:free()
        return width
    end
    if measure(text) <= target_w then return text end
    if ipa and ipa ~= "" then
        local prefix = ipa .. " "
        if text:sub(1, #prefix) == prefix then
            return fitGlossText(text:sub(#prefix + 1), target_w, face, gloss_color)
        end
    end
    -- Keep the separator attached to the segment that follows it.
    local segs = {}
    local first = true
    for sep, body in text:gmatch("([; ]*)([^; ]+)") do
        segs[#segs + 1] = { sep = first and "" or sep, body = body }
        first = false
    end
    if #segs == 0 then return text end
    local function build()
        local parts = {}
        for _, s in ipairs(segs) do parts[#parts + 1] = s.sep .. s.body end
        return table.concat(parts)
    end
    while #segs > 1 do
        table.remove(segs)
        local built = build()
        if measure(built) <= target_w then return built end
    end
    -- Single sense still too wide: trim by UTF-8 chars + ellipsis.
    local s = segs[1]
    local body = s.body
    local ell = "…"
    local w = measure(s.sep .. ell)
    if w > target_w then return s.sep end
    local out = {}
    local pos = 1
    while pos <= #body do
        local b = string.byte(body, pos)
        local nbytes = 1
        if b >= 0xF0 then nbytes = 4
        elseif b >= 0xE0 then nbytes = 3
        elseif b >= 0xC0 then nbytes = 2 end
        local ch = body:sub(pos, pos + nbytes - 1)
        local cw = measure(ch)
        if w + cw > target_w then break end
        out[#out + 1] = ch
        w = w + cw
        pos = pos + nbytes
    end
    return s.sep .. table.concat(out) .. ell
end

function WordWise:paintHints(bb, x, y)
    if not (self:isEnabled() and self.hints and #self.hints > 0) then return end
    local gloss_color = self:getGray() and Blitbuffer.COLOR_GRAY_6 or Blitbuffer.COLOR_BLACK
    local marker_color = self:getMarkerGray() and Blitbuffer.COLOR_GRAY_6 or Blitbuffer.COLOR_BLACK
    local show_underline = self:getShowUnderline()
    local marker_style = self:getMarkerStyle()
    local marker_offset = self:getMarkerOffset()
    local wavy_thickness = self:getWavyThickness()
    local wavy_amplitude = self:getWavyAmplitude()
    local wavy_length = self:getWavyLength()
    local dashed_thickness = self:getDashedThickness()
    local dashed_length = self:getDashedLength()
    local dashed_gap = self:getDashedGap()
    local underline_thickness = self:getUnderlineThickness()
    local gloss_sep = self:getGlossSep()
    local sep_pair = GLOSS_SEP_PAIRS[gloss_sep]
    local face = self.gloss_face
    -- Gloss-source marks: plain Unicode glyphs placed INSIDE the separator
    -- brackets right before the gloss. ※ = your own correction, ◆ = AI gloss,
    -- ★ = a word you forced to always show. Each follows the gloss font and
    -- color, and each has its OWN switch (v2.7.16). Marks can combine, e.g.
    -- 『★◆释义』. Turning a switch off hides only that glyph, not the feature.
    local mark_corrected = self:getMarkCorrected()
    local mark_forced = self:getMarkForced()
    local mark_ai = self:getMarkAI()
    -- EXACTLY the pinyin plugin's height model: pinyin_h = floor(font_size*1.55).
    -- A TextWidget painted at iy has its TOP at iy; 1.55*font_size lifts its ink
    -- just above the line box so it hugs the word without pressing onto it. No
    -- baseline / ascent / descent conversion at all -- that conversion was the
    -- source of the gloss floating away from the word.
    local font_size = self:getGlossFontSize()
    local rise_base = math.floor(font_size * 1.55)
    local GLYPH_RATIO = 1.2  -- same constant the pinyin plugin uses
    local vert_offset = self:getVertOffset()
    local max_per_line = self:getMaxPerLine()

    -- Stage 1: build one TextWidget per gloss (measure real width), compute its
    -- drawing row iy, and group by iy (same iy == same visual line).
    local rows = {}  -- iy -> entries
    for _, h in ipairs(self.hints) do
        if not h.hidden then  -- v1.7: AI-judged simple words show no annotation
        local box = h.box
        local rise = rise_base
        -- Infer the BODY font size using the pinyin plugin's own idea: pinyin
        -- takes CJK char width == font size (char_h = item.w / item.n). English
        -- glyphs average ~0.52em wide, so body_size = word_w / (letters*0.52).
        -- This only feeds the anti-press correction for the gloss; the marker
        -- dot no longer uses it (v1.8: fixed line-box fraction for all words).
        local letters = tonumber(h.letters) or 0
        local body_size = (letters > 0 and box.w and box.w > 0)
            and (box.w / (letters * AVG_CHAR_W)) or nil
        local glyph_h = body_size and (body_size * GLYPH_RATIO) or box.h
        if box.h > 0 then
            -- Big/tight heading: glyphs poke above the line box -> lift gloss.
            local overflow = (glyph_h - box.h) / 2
            if overflow > 0 then
                local cap = math.floor(rise_base * 2)
                if overflow > cap then overflow = cap end
                rise = rise + math.floor(overflow)
            end
        end
        local iy = box.y - rise + vert_offset
        if iy < 0 then iy = box.y + box.h end  -- no room above -> put below
        if iy >= 0 then
            -- Wrap only the DISPLAYED text in the chosen separator so adjacent
            -- glosses are told apart. The stored h.text is untouched (AI/cache/
            -- SKIP all keep working), and the separator width feeds
            -- resolveOverlap. "none" leaves the gloss bare.
            -- Each mark is gated by its own switch (v2.7.16): turning one off
            -- hides ONLY the glyph, the underlying behaviour (correction, AI
            -- replacement, forced display) is untouched. Marks combine:
            -- 『★释义』, 『★※释义』, 『★◆释义』.
            local mark = (mark_forced and h.forced) and "★" or ""
            if mark_corrected and h.corrected then
                mark = mark .. "※"
            elseif mark_ai and h.ai_gloss then
                mark = mark .. "◆"
            end
            local lead = sep_pair and sep_pair[1] or nil
            local tail = sep_pair and sep_pair[2] or nil
            local inner_text = (lead or "")
                .. mark
                .. h.text .. (tail or "")
            local tw = TextWidget:new{
                text = inner_text, face = face, bold = false, fgcolor = gloss_color,
            }
            local w = tw:getWidth()
            -- The marker sits at a FIXED fraction of the line box (glyph
            -- bottom), so every word gets the exact same distance. The
            -- user-adjustable marker_offset nudges it (negative = onto word).
            -- Dot and arrow share the same anchor; their bodies extend around
            -- it (dot centered, arrow opening downward with tip pointing up).
            local row = rows[iy]
            if not row then row = {}; rows[iy] = row end
            -- v3.51: one marker geometry per line segment. For a normal word
            -- this is just {box}; for a hyphenated compound broken across two
            -- lines it covers both "all-" and "consuming" so the whole compound
            -- is underlined. The gloss itself stays on the first segment only.
            local markers = {}
            for _, mb in ipairs(h.marker_boxes or { box }) do
                if mb and mb.w > 0 and mb.h > 0 then
                    markers[#markers + 1] = {
                        x0 = mb.x, x1 = mb.x + mb.w,
                        y = mb.y + mb.h * DOT_RATIO + marker_offset,
                    }
                end
            end
            if #markers == 0 then
                markers[1] = {
                    x0 = box.x, x1 = box.x + box.w,
                    y = box.y + box.h * DOT_RATIO + marker_offset,
                }
            end
            row[#row + 1] = {
                tw = tw, w = w,
                cx = box.x + box.w / 2, iy = iy,
                h = h, rank = h.rank or 0, difficulty = h.difficulty or 5,
                forced = h.forced == true,  -- v2.5.0: protected at per-line cap
                markers = markers,
                marker_y = box.y + box.h * DOT_RATIO + marker_offset,
                word_x0 = box.x, word_x1 = box.x + box.w,
                -- v3.2.22: parts needed to rebuild a shrunk TextWidget in Stage 2
                -- v3.79: cur_text tracks the currently displayed text for IPA restore
                lead = lead, mark = mark, tail = tail, face = face, fgcolor = gloss_color,
                cur_text = inner_text,
            }
        end
        end  -- if not h.hidden
    end

    -- Stage 2: per visual line, keep the hardest words up to the per-line cap,
    -- de-overlap with the pinyin resolver, then paint with (x,y) view offset.
    for iy, row in pairs(rows) do
        -- v3.2.17: same-line duplicate suppression. Rows preserve the text
        -- (reading) order, so for repeated surface spellings keep the FIRST
        -- occurrence and drop the rest. De-dupe by original spelling (lowercased)
        -- NOT by lemma: "make" and "makes" are different words and both stay.
        -- This lives in the paint layer only, so hints data, click-to-lookup,
        -- AI cache and sync are all untouched. Free the dropped widgets to
        -- avoid leaking the TextWidgets built in Stage 1.
        local seen_surface = {}
        local deduped = {}
        for _, e in ipairs(row) do
            local s = e.h.surface
            if s and seen_surface[s] then
                e.tw:free()
            else
                if s then seen_surface[s] = true end
                deduped[#deduped + 1] = e
            end
        end
        row = deduped
        -- Per-line cap (wordwise-only feature): pick hardest (smallest rank) first.
        local chosen = row
        if max_per_line > 0 and #row > max_per_line then
            local sorted = {}
            for _, e in ipairs(row) do sorted[#sorted + 1] = e end
            table.sort(sorted, function(a, b)
                -- v2.5.0: reader-forced words are kept first, so a per-line
                -- cap can never trim the very word the reader asked to see.
                if a.forced ~= b.forced then return a.forced end
                if a.rank ~= b.rank then return a.rank < b.rank end
                if a.difficulty ~= b.difficulty then return a.difficulty < b.difficulty end
                return a.cx < b.cx
            end)
            while #sorted > max_per_line do table.remove(sorted) end
            chosen = sorted
        end
        -- v3.2.22: if the glosses of this line cannot all fit above their own
        -- words (overlapping or running off the screen edge), shrink EVERY
        -- gloss by the same ratio k (drop trailing whole senses) so all stay
        -- visible instead of the last one being pushed off the right edge.
        -- k is the largest ratio keeping each gloss centered on its word with
        -- no overlap and inside the screen; works for 2,3,4,5+ words alike.
        -- Only paint widgets are rebuilt -- hints data, click lookup, AI cache
        -- and sync are untouched.
        local sw = bb:getWidth() or 0
        if sw > 0 then
            local screen_left, screen_right = -x, sw - x
            local n = #chosen
            if n > 0 then
                table.sort(chosen, function(a, b) return a.cx < b.cx end)
                -- v3.2.26: TRY the natural layout first at full width. Only if
                -- resolveOverlap shows a gloss genuinely pushed off a screen edge
                -- do we shrink. A line whose glosses merely have a large combined
                -- width but sit spread out never overlaps/overflows, so it must
                -- stay untouched -- this fixes "sparse line still got ellipses".
                local function tryLayout()
                    -- Real dry-run: reuse resolveOverlap itself on a light probe
                    -- copy. It slides/clamps glosses exactly as painting will.
                    -- Only if a gloss is STILL pushed past the screen edge after
                    -- that layout does the line genuinely need shrinking. This
                    -- avoids cutting glosses on a line that merely has a large
                    -- combined width but actually fits (the "sparse line" case).
                    local probe = {}
                    for _, e in ipairs(chosen) do
                        probe[#probe + 1] = { cx = e.cx, w = e.w, left = e.cx - e.w / 2 }
                    end
                    resolveOverlap(probe, PY_GAP, screen_left, screen_right)
                    local over = 0
                    local TOL = 3  -- v3.2.27: tolerate a few px past the edge; a
                    -- line that is visibly "still has room" must not be cut.
                    for _, e in ipairs(probe) do
                        if e.left < screen_left - TOL then
                            over = math.max(over, screen_left - e.left - TOL)
                        end
                        if e.left + e.w > screen_right + TOL then
                            over = math.max(over, e.left + e.w - screen_right - TOL)
                        end
                    end
                    return over
                end
                local overflow = tryLayout()
                if overflow > 0.5 then
                    -- v3.25: spend the cut ONLY as much as this line actually
                    -- overflows, and take whole trailing senses from the EASIEST
                    -- words first (largest rank), easiest -> hardest in rounds.
                    -- Previously every gloss was scaled by the same ratio k and
                    -- fitGlossText dropped a whole sense as soon as target_w fell
                    -- just below e.w, so a 3% overflow cost each word 30-40% of
                    -- its gloss (e.g. "tattoo" lost "v.连续有节奏地敲"). Now the
                    -- hard words keep their full gloss and only the easy ones
                    -- give up senses, stopping the moment the line fits.
                    local function measureW(t)
                        if not t or t == "" then return 0 end
                        local mw = TextWidget:new{ text = t, face = face, bold = false, fgcolor = gloss_color }
                        local width = mw:getWidth(); mw:free(); return width
                    end
                    local sum_w = 0
                    for _, e in ipairs(chosen) do sum_w = sum_w + e.w end
                    local gaps = (n - 1) * PY_GAP
                    local avail = screen_right - screen_left
                    local need = sum_w + gaps - avail
                    if need > 0.5 then
                        -- v3.29: candidate levels per gloss. Split into
                        -- ';'/space-separated senses and group them by POS tag,
                        -- keeping at least ONE sense in every POS group.
                        -- v3.53: WITHIN a word, delete ONE trailing sense per
                        -- POS group per round, round-robin across POS groups
                        -- starting at the LAST group and walking backwards to
                        -- the first, then wrapping back to the last group
                        -- (e.g. "a.甲1;甲2 n.名1;名2;名3 v.动1;动2;动3;动4" ->
                        -- 动4, 名3, 甲2, 动3, 名2, 动2), never deleting all of
                        -- any POS group. Word-to-word ordering (rank desc,
                        -- cx asc, one step per word per round) is unchanged.
                        local POS_TAGS = {}
                        for p in ("n a v adv prep pron num vt int pl interj conj abbr vi vbl aux adj art ad na pref comb sth phr"):gmatch("%S+") do
                            POS_TAGS[p] = true
                        end
                        local function posOf(seg)
                            local body = seg:match("^[; ]*(.*)$") or seg
                            local w = body:match("^([a-z]+)%.")
                            return w and POS_TAGS[w] and w or nil
                        end
                        local states = {}
                        for _, e in ipairs(chosen) do
                            local head = (e.lead or "") .. (e.mark or "")
                            local tail = (e.tail or "")
                            local segs = {}
                            local first = true
                            for sep, body in e.h.text:gmatch("([; ]*)([^; ]+)") do
                                segs[#segs + 1] = first and body or (sep .. body)
                                first = false
                            end
                            if #segs == 0 then segs[1] = e.h.text end
                            -- group segment indices by POS (a POS-tagged sense
                            -- starts a new group; untagged senses join current).
                            local groups = {}
                            for i, seg in ipairs(segs) do
                                local p = posOf(seg)
                                if p or #groups == 0 then
                                    groups[#groups + 1] = { pos = p, segs = { i } }
                                else
                                    local g = groups[#groups]
                                    g.segs[#g.segs + 1] = i
                                end
                            end
                            -- v3.53 deletion order: round-robin across POS
                            -- groups, from the LAST group backwards to the first
                            -- and wrapping back to the last, deleting ONE
                            -- trailing sense per group per round. Every group
                            -- keeps at least one sense (never delete g.segs[1]).
                            local del = {}
                            local remain = {}
                            for gi, g in ipairs(groups) do remain[gi] = #g.segs end
                            local ng = #groups
                            local gi = ng
                            local guard = 0
                            while guard < 1000 do
                                guard = guard + 1
                                if remain[gi] > 1 then
                                    del[#del + 1] = groups[gi].segs[remain[gi]]
                                    remain[gi] = remain[gi] - 1
                                end
                                gi = gi - 1
                                if gi < 1 then gi = ng end
                                local done = true
                                for k = 1, ng do
                                    if remain[k] > 1 then done = false; break end
                                end
                                if done then break end
                            end
                            local removed = {}
                            local function render()
                                local parts = {}
                                for i, seg in ipairs(segs) do
                                    if not removed[i] then parts[#parts + 1] = seg end
                                end
                                local txt = head .. table.concat(parts) .. tail
                                return { text = txt, w = measureW(txt) }
                            end
                            local cands = { render() }
                            for _, idx in ipairs(del) do
                                removed[idx] = true
                                cands[#cands + 1] = render()
                            end
                            states[#states + 1] = { e = e, cands = cands, idx = 1 }
                        end
                        -- v3.26: tie-break equal ranks by cx so the choice of
                        -- which easy word yields a sense is deterministic (Lua's
                        -- table.sort is unstable; equal ranks are common because
                        -- inflected forms inherit their base rank).
                        table.sort(states, function(a, b)
                            if a.e.rank ~= b.e.rank then return a.e.rank > b.e.rank end
                            return a.e.cx < b.e.cx
                        end)
                        local saved = 0
                        for round = 1, 20 do
                            local progress = false
                            for _, st in ipairs(states) do
                                if saved >= need then break end
                                if st.idx < #st.cands then
                                    saved = saved + (st.cands[st.idx].w - st.cands[st.idx + 1].w)
                                    st.idx = st.idx + 1
                                    progress = true
                                end
                            end
                            if not progress or saved >= need then break end
                        end
                        for _, st in ipairs(states) do
                            local c = st.cands[st.idx]
                            st.e.tw:free()
                            st.e.tw = TextWidget:new{ text = c.text, face = st.e.face, bold = false, fgcolor = st.e.fgcolor }
                            st.e.w = c.w
                            st.e.cur_text = c.text
                        end
                        -- Last resort: even the first senses cannot fit on screen;
                        -- fall back to proportional character-level trimming.
                        if tryLayout() > 0.5 then
                            local sum2 = 0
                            for _, e in ipairs(chosen) do sum2 = sum2 + e.w end
                            local k2 = sum2 > 0 and (avail - gaps) / sum2 or 1
                            if k2 < 0.15 then k2 = 0.15 end
                            local min_sense = math.floor(font_size * 2.5)
                            for _, e in ipairs(chosen) do
                                local target_w = math.floor(e.w * k2)
                                if target_w < e.w then
                                    local head = (e.lead or "") .. (e.mark or "")
                                    local tail = (e.tail or "")
                                    local sense_target = target_w - measureW(head) - measureW(tail)
                                    -- v3.78: exclude the optional IPA prefix so the
                                    -- minimum-width guarantee protects the Chinese sense,
                                    -- not the pronunciation. fitGlossText drops the IPA
                                    -- prefix first whenever it cannot fit with a sense.
                                    local ipa = e.h.phonetic
                                    local plain = e.h.text
                                    if ipa and ipa ~= "" then
                                        local prefix = ipa .. " "
                                        if plain:sub(1, #prefix) == prefix then
                                            plain = plain:sub(#prefix + 1)
                                        end
                                    end
                                    local first_sense = plain:match("^([^; ]+)") or plain
                                    local first_sense_w = measureW(first_sense)
                                    if sense_target < min_sense then sense_target = min_sense end
                                    if sense_target < first_sense_w then sense_target = first_sense_w end
                                    local new_sense = fitGlossText(e.h.text, sense_target, e.face, e.fgcolor, ipa)
                                    local body_check = new_sense:gsub("^%a+%.", ""):gsub("…", ""):gsub("%s", "")
                                    if body_check == "" then new_sense = first_sense end
                                    local new_text = head .. new_sense .. tail
                                    e.tw:free()
                                    e.tw = TextWidget:new{ text = new_text, face = e.face, bold = false, fgcolor = e.fgcolor }
                                    e.w = e.tw:getWidth()
                                    e.cur_text = new_text
                                end
                            end
                        end
                    end
                end
            -- v3.79: restore IPA prefixes that sense trimming / fitGlossText had
            -- to drop, hardest words first. Each candidate is accepted only if
            -- the whole line still passes the real resolveOverlap dry-run, so a
            -- line with spare room gets its phonetics back without ever clipping
            -- Chinese senses or pushing any gloss past a screen edge.
            if sw > 0 and #chosen > 0 then
                local restore = {}
                for _, e in ipairs(chosen) do
                    local ipa = e.h.phonetic
                    if ipa and ipa ~= "" then
                        local prefix = ipa .. " "
                        if e.h.text:sub(1, #prefix) == prefix then
                            local head = (e.lead or "") .. (e.mark or "")
                            local tail = e.tail or ""
                            local body = e.cur_text or ""
                            if head ~= "" and body:sub(1, #head) == head then
                                body = body:sub(#head + 1)
                            end
                            if tail ~= "" and #tail <= #body and body:sub(-#tail) == tail then
                                body = body:sub(1, #body - #tail)
                            end
                            -- A body trimmed down to an ellipsis is too tight to
                            -- carry an IPA without starving the Chinese sense.
                            if body ~= "" and body:sub(1, #prefix) ~= prefix
                                and not body:find("…", 1, true) then
                                restore[#restore + 1] = {
                                    e = e, head = head, prefix = prefix, body = body, tail = tail,
                                }
                            end
                        end
                    end
                end
                if #restore > 0 then
                    table.sort(restore, function(a, b)
                        if a.e.rank ~= b.e.rank then return a.e.rank < b.e.rank end
                        return a.e.cx < b.e.cx
                    end)
                    for _, r in ipairs(restore) do
                        local e = r.e
                        local old_text, old_w = e.cur_text, e.w
                        local new_text = r.head .. r.prefix .. r.body .. r.tail
                        local tw = TextWidget:new{
                            text = new_text, face = e.face, bold = false, fgcolor = e.fgcolor,
                        }
                        e.tw, e.w, e.cur_text = tw, tw:getWidth(), new_text
                        if tryLayout() > 0.5 then
                            tw:free()
                            e.tw = TextWidget:new{
                                text = old_text, face = e.face, bold = false, fgcolor = e.fgcolor,
                            }
                            e.w = old_w
                            e.cur_text = old_text
                        end
                    end
                end
            end
            end  -- if n > 0 (tryLayout / restore scoped here)
            -- v2.7.2: solve de-overlap AND screen clamping together inside
            -- resolveOverlap. Screen edges in this x-free coordinate: the paint
            -- step adds x, so visible range is [-x, sw-x].
            resolveOverlap(chosen, PY_GAP, screen_left, screen_right)
        else
            resolveOverlap(chosen, PY_GAP)
        end
        for _, e in ipairs(chosen) do
            -- pinyin paints at (left + x, iy + y); do the same, verbatim.
            -- e.left is already clamped in resolveOverlap; no paint-time
            -- adjustment, so de-overlap stays intact.
            -- v2.7.15: the mark(s) (if any, ★/※/◆) are baked into the single TextWidget text,
            -- so there is one paintTo -- exactly the plain-gloss path.
            -- e.left is the left edge of the whole box (already clamped).
            local px = math.floor(e.left) + x
            local py = e.iy + y
            e.tw:paintTo(bb, px, py)
            -- The only marker under the WORD (not the gloss): a wavy line, a
            -- dashed line, or a thin solid underline -- all spanning the word's
            -- own box (v2.7.20 replaced the old dot/arrow point markers).
            if show_underline then
                -- v3.51: draw the marker on every line segment of the word so
                -- hyphen-broken compounds (all- / consuming) are underlined in
                -- full, not just the first fragment.
                for _, m in ipairs(e.markers) do
                    if marker_style == "wavy" then
                        drawWordWavy(bb, m.x0 + x, m.x1 + x,
                            m.y + y, marker_color,
                            wavy_thickness, wavy_amplitude, wavy_length)
                    elseif marker_style == "underline" then
                        drawWordUnderline(bb, m.x0 + x, m.x1 + x,
                            m.y + y, marker_color, underline_thickness)
                    else  -- dashed
                        drawWordDashed(bb, m.x0 + x, m.x1 + x,
                            m.y + y, marker_color,
                            dashed_thickness, dashed_length, dashed_gap)
                    end
                end
            end
            e.tw:free()
        end
    end
end

-- Recompute + repaint (interline change already repaints; this is for the
-- difficulty/enable toggles that don't relayout).
function WordWise:refresh()
    self:computePageHints()
    UIManager:setDirty("all", "ui")
end

function WordWise:setWordCount(value)
    G_reader_settings:saveSetting("wordwise_word_count", value)
    self:refresh()
end

function WordWise:setMarkCorrected(on)
    G_reader_settings:saveSetting("wordwise_mark_corrected", on)
    self:refresh()
end

function WordWise:setMarkForced(on)
    G_reader_settings:saveSetting("wordwise_mark_forced", on)
    self:refresh()
end

function WordWise:setMarkAI(on)
    G_reader_settings:saveSetting("wordwise_mark_ai", on)
    self:refresh()
end

function WordWise:setGray(on)
    -- v2.5.1: getMarkerGray() falls back to wordwise_gray while the marker
    -- switch has never been set. If we changed wordwise_gray first, the marker
    -- (still inheriting) would silently change too. So freeze its current
    -- inherited value into wordwise_marker_gray BEFORE changing the gloss
    -- color: existing look is preserved, but from now on the two are
    -- independent and changing the gloss color no longer touches the marker.
    local marker = G_reader_settings:readSetting("wordwise_marker_gray")
    if type(marker) ~= "boolean" then
        G_reader_settings:saveSetting("wordwise_marker_gray",
            G_reader_settings:readSetting("wordwise_gray") == true)
    end
    G_reader_settings:saveSetting("wordwise_gray", on)
    self:refresh()
end

function WordWise:setMarkerGray(on)
    G_reader_settings:saveSetting("wordwise_marker_gray", on)
    self:refresh()
end

function WordWise:setGlossFontSize(value)
    G_reader_settings:saveSetting("wordwise_gloss_font_size", value)
    -- rebuild the cached face; paintHints re-measures gloss widths from it
    self.gloss_face = self:makeGlossFace(value)
    self:refresh()
end

-- v2.7.21: persist the chosen gloss font face and rebuild the cached face.
function WordWise:setGlossFontFace(value)
    G_reader_settings:saveSetting(GLOSS_FONT_FACE_SETTING, value)
    self.gloss_face = self:makeGlossFace(self:getGlossFontSize())
    self:refresh()
end

function WordWise:setShowUnderline(on)
    G_reader_settings:saveSetting("wordwise_show_underline", on)
    self:refresh()
end

function WordWise:setGlossSep(value)
    G_reader_settings:saveSetting("wordwise_gloss_sep", value)
    self:refresh()
end

-- v1.11: generic setter for a hard-exclusion boolean switch.
function WordWise:setExcludeFlag(key, on)
    G_reader_settings:saveSetting(key, on)
    self:refresh()
end

function WordWise:setMarkerStyle(value)
    G_reader_settings:saveSetting("wordwise_marker_style", value)
    self:refresh()
end

function WordWise:setMarkerOffset(value)
    -- Write the NEW key; getMarkerOffset falls back to the old arrow key only
    -- until the user touches this slider, then migration is complete.
    G_reader_settings:saveSetting("wordwise_marker_offset", value)
    self:refresh()
end

function WordWise:setWavyThickness(value)
    G_reader_settings:saveSetting("wordwise_wavy_thickness", value)
    self:refresh()
end

function WordWise:setWavyAmplitude(value)
    G_reader_settings:saveSetting("wordwise_wavy_amplitude", value)
    self:refresh()
end

function WordWise:setWavyLength(value)
    G_reader_settings:saveSetting("wordwise_wavy_length", value)
    self:refresh()
end

function WordWise:setDashedThickness(value)
    G_reader_settings:saveSetting("wordwise_dashed_thickness", value)
    self:refresh()
end

function WordWise:setDashedLength(value)
    G_reader_settings:saveSetting("wordwise_dashed_length", value)
    self:refresh()
end

function WordWise:setDashedGap(value)
    G_reader_settings:saveSetting("wordwise_dashed_gap", value)
    self:refresh()
end

function WordWise:setUnderlineThickness(value)
    G_reader_settings:saveSetting("wordwise_underline_thickness", value)
    self:refresh()
end

function WordWise:setMaxPerLine(value)
    G_reader_settings:saveSetting("wordwise_max_per_line", value)
    self:refresh()
end

function WordWise:setEnabled(on)
    if on and not self:hasDB() then
        UIManager:show(InfoMessage:new{
            text = self:tr("no_db") .. WW_DIR,
        })
        return
    end
    self.ui.doc_settings:saveSetting("wordwise_enabled", on) -- per-book
    -- We deliberately do NOT touch the book's line spacing: glosses live in the
    -- gap above each line and are pushed/lifted to avoid collisions (like the
    -- pinyin plugin). Repaint immediately so the change is visible.
    UIManager:setDirty("all", "ui")
    if not on then
        self.hints = {}
    end
end

-- Menu ----------------------------------------------------------------------

function WordWise:onDispatcherRegisterActions()
    Dispatcher:registerAction("wordwise_toggle", {
        category = "none", event = "WordWiseToggle",
        title = self:tr("toggle"), reader = true,
    })
end

function WordWise:addToMainMenu(menu_items)
    menu_items.wordwise = {
        text = _("语言释义标注"),
        -- 直接挂在"工具"一级分组下（与"更多工具"并列，更靠前、更显眼），
        -- 与汉字注音插件的位置一致。空 sorting_hint 会变成孤儿项导致不显示。
        sorting_hint = "tools",
        sub_item_table_func = function() return self:getSubMenu() end,
    }
end

-- Human label for a word-count tier, e.g. "1 - 极少：只标最生僻的词".
-- v3.2.12: show the plain-language density label only; the raw word count is
-- deliberately hidden here (it used to read "最难的 N 词" and made readers
-- think N was how many words get glossed on the page).
function WordWise:tierLabel(i)
    local desc = self:tr("tier_desc_" .. i)
    return T(_("%1 - %2"), i, desc)
end

-- v3.2.12: plain-language hint for a custom count N. A high N glosses more
-- words; equivalently, the most common words with rank > N are left un-glossed.
-- Showing THAT small number is far more intuitive on a novel than the large N.
-- v3.18: query the DB for the exact count of entries with rank > N (the real
-- complement of "rank <= N"), instead of TOTAL - N which drifts once rank has
-- gaps (926 deleted abbreviations) or duplicates (1474 inflections inheriting
-- their base's rank). e.g. N=45000 -> "不标注最常见的 3535 个词". Falls back to
-- TOTAL - n for custom DBs without a rank column.
function WordWise:customSkippedHint(n)
    local db = self:getDB()
    local skipped = db and db:countAboveRank(n or 0)
    if not skipped then
        skipped = math.max(0, WORD_COUNT_TOTAL - (n or 0))
    end
    return T(self:tr("word_count_skipped"), skipped)
end

-- Build a live-preview SpinWidget menu item. Centralizes the spin boilerplate
-- so the grouped submenus below stay readable. `get`/`set` are bound methods.
function WordWise:spinItem(key, get, set, vmin, vmax, default, need_marker)
    return {
        text_func = function()
            return self:tr(key .. "_menu", get())
        end,
        enabled_func = function()
            local base = self:isSupportedDocument() and self:hasDB()
            if not base then return false end
            if need_marker then return self:getShowUnderline() end
            return true
        end,
        keep_menu_open = true,
        help_text = self:tr(key .. "_help"),
        callback = function(touchmenu_instance)
            UIManager:show(SpinWidget:new{
                title_text = self:tr(key .. "_title"),
                info_text = self:tr(key .. "_info"),
                value = get(),
                value_min = vmin,
                value_max = vmax,
                value_step = 1,
                default_value = default,
                keep_shown_on_apply = true, -- live preview as you slide/apply
                callback = function(spin)
                    set(spin.value)
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end,
            })
        end,
    }
end

-- v2.7.0: "关于" entry in the plugin menu — version / author / origin, shown in
-- a scrollable text viewer so long text stays readable on a Kindle.
function WordWise:showAbout()
    local text = T(_([[插件名称：语言释义标注（LanguageWise）
当前版本：v%1
插件制作人：yuhouhong
开源许可：GPL-3.0（与 KOReader 一致）

【基于什么修改而来】
本插件基于作者在 GitHub 下载的第三方 Word Wise 插件二次开发而来，在其"单词上方叠加中文释义"的核心思路上做了大量扩展与重写：

· 内置中文释义词库：由 ECDICT（开源英汉词典，GPL/MIT 许可）生成，约 4.8 万词条。词库数据版权归 ECDICT 原作者所有。

在上述基础上新增的主要功能：TextWidget 逐字绘制、行内推挤防重叠、贴字形定位，不改书籍行距；内置词库全面审查重制——以 ECDICT 真实词频排序、屈折词继承原型词频，使各注释密度档位的取词有明显区别；多词性各取首义、短词优先补动词义项；词数分档与自定义、选词排除、屈折还原与错译修正、查词即校正、强制显示/取消注释、释义外观与单词标记全面可调；AI 语境释义及「固定为默认义」，词库外的词也能用 AI 语境义或自填注释标注；所有个人数据集中于单文件、支持多设备导出导入同步；以及划词翻译（多引擎）等。

【一句话简介】
像 Kindle 的 Word Wise 一样在英文难词上方显示简短中文释义、并支持选中整段文字翻译，但几乎每一个细节都可以由读者自己调。]]), PLUGIN_VERSION)
    UIManager:show(TextViewer:new{
        title = _("关于 语言释义标注"),
        text = text,
    })
end

function WordWise:getSubMenu()
    local doc_db = function() return self:isSupportedDocument() and self:hasDB() end
    -- Group 1: how glosses look and where they sit.
    local gloss_group = {
        {
            text_func = function()
                return self:tr("font_size_menu", self:getGlossFontSize())
            end,
            enabled_func = doc_db,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                UIManager:show(SpinWidget:new{
                    title_text = self:tr("font_size_title"),
                    value = self:getGlossFontSize(),
                    value_min = GLOSS_FONT_MIN,
                    value_max = GLOSS_FONT_MAX,
                    default_value = GLOSS_FONT_SIZE,
                    keep_shown_on_apply = true,
                    callback = function(spin)
                        self:setGlossFontSize(spin.value)
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                })
            end,
        },
        -- v2.7.21: gloss font face picker (installed fonts + "follow body font").
        {
            text_func = function()
                return T(self:tr("gloss_font_menu"), self:getGlossFontFaceLabel())
            end,
            enabled_func = doc_db,
            help_text = self:tr("gloss_font_help"),
            sub_item_table_func = function()
                local items = {}
                -- Default: follow KOReader's CJK body font (the old behaviour).
                items[#items + 1] = {
                    text = self:tr("gloss_font_follow"),
                    checked_func = function()
                        return self:getGlossFontFace() == GLOSS_FONT_FACE_DEFAULT
                    end,
                    radio = true,
                    callback = function() self:setGlossFontFace(GLOSS_FONT_FACE_DEFAULT) end,
                }
                for _, f in ipairs(scanGlossFonts()) do
                    items[#items + 1] = {
                        text = f.label,
                        checked_func = function()
                            return self:getGlossFontFace() == f.face
                        end,
                        radio = true,
                        callback = function() self:setGlossFontFace(f.face) end,
                    }
                end
                return items
            end,
        },
        self:spinItem("vert_offset",
            function() return self:getVertOffset() end,
            function(v) G_reader_settings:saveSetting("wordwise_vert_offset", v); self:refresh() end,
            VERT_OFFSET_MIN, VERT_OFFSET_MAX, DEFAULT_VERT_OFFSET, false),
        {
            text_func = function()
                local v = self:getMaxPerLine()
                return self:tr("max_per_line_menu", v == 0 and self:tr("no_limit") or v)
            end,
            enabled_func = doc_db,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                UIManager:show(SpinWidget:new{
                    title_text = self:tr("max_per_line_title"),
                    value = self:getMaxPerLine(),
                    value_min = MAX_PER_LINE_MIN,
                    value_max = MAX_PER_LINE_MAX,
                    default_value = DEFAULT_MAX_PER_LINE,
                    keep_shown_on_apply = true,
                    callback = function(spin)
                        self:setMaxPerLine(spin.value)
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                })
            end,
        },
        {
            text = self:tr("gray"),
            checked_func = function() return self:getGray() end,
            enabled_func = doc_db,
            help_text = self:tr("gray_help"),
            callback = function() self:setGray(not self:getGray()) end,
        },
        -- v3.76: inline US IPA toggle (default OFF).
        {
            text = self:tr("show_phonetic"),
            checked_func = function() return self:getShowPhonetic() end,
            enabled_func = doc_db,
            help_text = self:tr("show_phonetic_help"),
            callback = function()
                G_reader_settings:saveSetting("wordwise_show_phonetic", not self:getShowPhonetic())
                self:refresh()
            end,
        },
        {
            text = self:tr("mark_corrected"),
            checked_func = function() return self:getMarkCorrected() end,
            enabled_func = doc_db,
            help_text = self:tr("mark_corrected_help"),
            callback = function() self:setMarkCorrected(not self:getMarkCorrected()) end,
        },
        {
            text = self:tr("mark_forced"),
            checked_func = function() return self:getMarkForced() end,
            enabled_func = doc_db,
            help_text = self:tr("mark_forced_help"),
            callback = function() self:setMarkForced(not self:getMarkForced()) end,
        },
        {
            text = self:tr("mark_ai"),
            checked_func = function() return self:getMarkAI() end,
            enabled_func = doc_db,
            help_text = self:tr("mark_ai_help"),
            callback = function() self:setMarkAI(not self:getMarkAI()) end,
        },
        {
            text_func = function()
                local sep = self:getGlossSep()
                local name = self:tr(GLOSS_SEP_L10N[sep] or "sep_none")
                return T(self:tr("gloss_sep_menu"), name)
            end,
            enabled_func = doc_db,
            help_text = self:tr("gloss_sep_help"),
            sub_item_table = {
                {
                    text = self:tr("sep_none"),
                    checked_func = function() return self:getGlossSep() == GLOSS_SEP_NONE end,
                    radio = true,
                    callback = function() self:setGlossSep(GLOSS_SEP_NONE) end,
                },
                {
                    text = self:tr("sep_single"),
                    checked_func = function() return self:getGlossSep() == GLOSS_SEP_SINGLE end,
                    radio = true,
                    callback = function() self:setGlossSep(GLOSS_SEP_SINGLE) end,
                },
                {
                    text = self:tr("sep_double"),
                    checked_func = function() return self:getGlossSep() == GLOSS_SEP_DOUBLE end,
                    radio = true,
                    callback = function() self:setGlossSep(GLOSS_SEP_DOUBLE) end,
                },
                {
                    text = self:tr("sep_hexagon"),
                    checked_func = function() return self:getGlossSep() == GLOSS_SEP_HEXAGON end,
                    radio = true,
                    callback = function() self:setGlossSep(GLOSS_SEP_HEXAGON) end,
                },
            },
        },
    }
    -- Group 2: the marker drawn under each annotated word.
    local marker_group = {
        {
            text = self:tr("underline"),
            checked_func = function() return self:getShowUnderline() end,
            enabled_func = doc_db,
            callback = function() self:setShowUnderline(not self:getShowUnderline()) end,
        },
        {
            text = self:tr("marker_gray"),
            checked_func = function() return self:getMarkerGray() end,
            enabled_func = doc_db,
            help_text = self:tr("marker_gray_help"),
            callback = function() self:setMarkerGray(not self:getMarkerGray()) end,
        },
        {
            text_func = function()
                local style = self:getMarkerStyle()
                local name = self:tr(MARKER_STYLE_L10N[style] or "marker_wavy")
                return T(self:tr("marker_style_menu"), name)
            end,
            enabled_func = doc_db,
            help_text = self:tr("marker_style_help"),
            sub_item_table = {
                {
                    text = self:tr("marker_wavy"),
                    checked_func = function() return self:getMarkerStyle() == "wavy" end,
                    radio = true,
                    callback = function() self:setMarkerStyle("wavy") end,
                },
                {
                    text = self:tr("marker_dashed"),
                    checked_func = function() return self:getMarkerStyle() == "dashed" end,
                    radio = true,
                    callback = function() self:setMarkerStyle("dashed") end,
                },
                {
                    text = self:tr("marker_underline"),
                    checked_func = function() return self:getMarkerStyle() == "underline" end,
                    radio = true,
                    callback = function() self:setMarkerStyle("underline") end,
                },
            },
        },
        self:spinItem("marker_offset",
            function() return self:getMarkerOffset() end,
            function(v) self:setMarkerOffset(v) end,
            MARKER_OFFSET_MIN, MARKER_OFFSET_MAX, DEFAULT_MARKER_OFFSET, true),
        self:spinItem("wavy_thickness",
            function() return self:getWavyThickness() end,
            function(v) self:setWavyThickness(v) end,
            WAVY_THICKNESS_MIN, WAVY_THICKNESS_MAX, DEFAULT_WAVY_THICKNESS, true),
        self:spinItem("wavy_amplitude",
            function() return self:getWavyAmplitude() end,
            function(v) self:setWavyAmplitude(v) end,
            WAVY_AMPLITUDE_MIN, WAVY_AMPLITUDE_MAX, DEFAULT_WAVY_AMPLITUDE, true),
        self:spinItem("wavy_length",
            function() return self:getWavyLength() end,
            function(v) self:setWavyLength(v) end,
            WAVY_LENGTH_MIN, WAVY_LENGTH_MAX, DEFAULT_WAVY_LENGTH, true),
        self:spinItem("dashed_thickness",
            function() return self:getDashedThickness() end,
            function(v) self:setDashedThickness(v) end,
            DASHED_THICKNESS_MIN, DASHED_THICKNESS_MAX, DEFAULT_DASHED_THICKNESS, true),
        self:spinItem("dashed_length",
            function() return self:getDashedLength() end,
            function(v) self:setDashedLength(v) end,
            DASHED_LENGTH_MIN, DASHED_LENGTH_MAX, DEFAULT_DASHED_LENGTH, true),
        self:spinItem("dashed_gap",
            function() return self:getDashedGap() end,
            function(v) self:setDashedGap(v) end,
            DASHED_GAP_MIN, DASHED_GAP_MAX, DEFAULT_DASHED_GAP, true),
        self:spinItem("underline_thickness",
            function() return self:getUnderlineThickness() end,
            function(v) self:setUnderlineThickness(v) end,
            UNDERLINE_THICKNESS_MIN, UNDERLINE_THICKNESS_MAX, DEFAULT_UNDERLINE_THICKNESS, true),
    }
    return {
        {
            text = self:tr("show_inline"),
            checked_func = function() return self:isEnabled() end,
            enabled_func = doc_db,
            callback = function() self:setEnabled(not self:isEnabled()) end,
        },
        -- v3.1.1: 划词翻译开关提到一级菜单，与「开启单词注释」平级。两者互不依赖。
        -- 显示实际接管状态（冲突时会让出、显示未开启）；冲突时置灰，原因见划词翻译子菜单。
        {
            text = self:tr("tr_enable_main"),
            checked_func = function() return WordWiseLive:enabled() end,
            enabled_func = function() return not WordWiseLive:conflict() end,
            help_text = self:tr("tr_enable_main_help"),
            callback = function()
                local v = G_reader_settings:readSetting("wordwise_tr_enabled")
                if v == nil then v = true end
                G_reader_settings:saveSetting("wordwise_tr_enabled", not v)
                self:applyLiveTranslate()
            end,
        },
        {
            text_func = function()
                local n = self:getWordCount()
                local tier = self:currentTier()
                if tier > 0 then
                    -- v3.2.12: name the tier in plain language, not "最难的 N 词".
                    return T(self:tr("word_count_menu_tier"), self:tr("tier_desc_" .. tier))
                end
                -- v3.2.12: custom count keeps the number, but adds how many
                -- of the most common words are skipped (the intuitive measure).
                return T(self:tr("word_count_menu_custom"), n, self:customSkippedHint(n))
            end,
            enabled_func = doc_db,
            help_text = self:tr("word_count_help"),
            sub_item_table_func = function()
                local items = {}
                for i = 1, #WORD_COUNT_PRESETS do
                    items[i] = {
                        text = self:tierLabel(i),
                        checked_func = function() return self:getWordCount() == WORD_COUNT_PRESETS[i] end,
                        radio = true,
                        callback = function() self:setWordCount(WORD_COUNT_PRESETS[i]) end,
                    }
                end
                items[#items + 1] = {
                    text_func = function()
                        local n = self:getWordCount()
                        return T(self:tr("word_count_custom_menu"), n, self:customSkippedHint(n))
                    end,
                    checked_func = function() return self:currentTier() == 0 end,
                    radio = true,
                    keep_menu_open = true,
                    callback = function(touchmenu_instance)
                        -- v3.2.12: the info line explains in plain language what
                        -- the number means, and updates live as the value is spun:
                        -- "标注最稀有的 45000 个词；不标注最常见的 3535 个词。"
                        -- SpinWidget.info_text is a static string, and its update()
                        -- rebuilds the title bar from self.info_text on every
                        -- value change, so wrap update() to recompute it first.
                        local spin = SpinWidget:new{
                            title_text = self:tr("word_count_custom_title"),
                            value = self:getWordCount(),
                            value_min = 1,
                            value_max = WORD_COUNT_MAX,
                            value_step = 500,
                            ok_text = _("设定"),
                            callback = function(sw)
                                self:setWordCount(sw.value)
                                if touchmenu_instance then touchmenu_instance:updateItems() end
                            end,
                        }
                        local base_update = spin.update
                        spin.update = function(sw, pv, pvi)
                            local v = pv or sw.value
                            sw.info_text = T(self:tr("word_count_custom_info"), v, self:customSkippedHint(v))
                            return base_update(sw, pv, pvi)
                        end
                        -- Set the initial info line before the widget first draws.
                        spin.info_text = T(self:tr("word_count_custom_info"),
                            spin.value, self:customSkippedHint(spin.value))
                        UIManager:show(spin)
                    end,
                }
                return items
            end,
        },
        {
            text = self:tr("group_exclude"),
            help_text = self:tr("group_exclude_help"),
            sub_item_table = {
                {
                    text = self:tr("exclude_capitalized"),
                    checked_func = function() return self:getExcludeCapitalized() end,
                    enabled_func = doc_db,
                    callback = function()
                        self:setExcludeFlag("wordwise_exclude_capitalized", not self:getExcludeCapitalized())
                    end,
                },
                {
                    text = self:tr("exclude_contractions"),
                    checked_func = function() return self:getExcludeContractions() end,
                    enabled_func = doc_db,
                    callback = function()
                        self:setExcludeFlag("wordwise_exclude_contractions", not self:getExcludeContractions())
                    end,
                },
                {
                    text = self:tr("exclude_auxiliaries"),
                    checked_func = function() return self:getExcludeAuxiliaries() end,
                    enabled_func = doc_db,
                    callback = function()
                        self:setExcludeFlag("wordwise_exclude_auxiliaries", not self:getExcludeAuxiliaries())
                    end,
                },
                {
                    text = self:tr("exclude_short_words"),
                    checked_func = function() return self:getExcludeShortWords() end,
                    enabled_func = doc_db,
                    callback = function()
                        self:setExcludeFlag("wordwise_exclude_short_words", not self:getExcludeShortWords())
                    end,
                },
            },
        },
        {
            text = self:tr("group_gloss"),
            sub_item_table = gloss_group,
        },
        {
            text = self:tr("group_marker"),
            sub_item_table = marker_group,
        },
        {
            text = self:tr("ai_menu"),
            sub_item_table_func = function() return self:getAISubMenu() end,
        },
        -- v3.0.0: 划词翻译（接管 KOReader 的「翻译」菜单，多引擎）。
        {
            text = self:tr("tr_menu"),
            sub_item_table_func = function() return self:getTranslateSubMenu() end,
        },
        -- v3.2.0: 标注同步——多台设备之间合并个人数据（单文件）。
        {
            text = self:tr("sync_menu"),
            sub_item_table_func = function() return self:getSyncSubMenu() end,
        },
        -- 关于入口，紧接在 AI 释义下面。版本号取 PLUGIN_VERSION 单一来源。
        {
            text = T(_("关于（v%1）"), PLUGIN_VERSION),
            callback = function() self:showAbout() end,
        },
    }
end

-- AI gloss settings. Everything is optional and off by default; the three
-- text fields are edited with InputDialog. NOTE: "local dlg" must be declared
-- on its own line before InputDialog:new{}, otherwise the callback closure
-- captures a nil global and crashes the reader (pinyin plugin v2.7.2 lesson).
function WordWise:aiInputDialog(title, current, on_save)
    local dlg
    dlg = InputDialog:new{
        title = title,
        input = current or "",
        input_type = "string",
        buttons = { {
            {
                text = _("保存"),
                is_enter_default = true,
                callback = function()
                    on_save(dlg:getInputText())
                    UIManager:close(dlg)
                end,
            },
        } },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function WordWise:getAISubMenu()
    local ai = WordWiseAI
    return {
        {
            text = self:tr("ai_enable"),
            checked_func = function() return ai.isEnabled() end,
            callback = function()
                ai.setEnabled(not ai.isEnabled())
                if not ai.isEnabled() then ai.cancel() end
                self:refresh()
            end,
        },
        {
            text_func = function()
                return self:tr("ai_endpoint", ai.getEndpoint() ~= "" and ai.getEndpoint() or self:tr("ai_notset"))
            end,
            keep_menu_open = true,
            callback = function() self:aiInputDialog(self:tr("ai_endpoint_title"), ai.getEndpoint(), function(v) ai.setEndpoint(v) end) end,
        },
        {
            text_func = function()
                local k = ai.getKey()
                local masked = k ~= "" and (k:sub(1, 4) .. "..." .. k:sub(-4)) or self:tr("ai_notset")
                return self:tr("ai_key", masked)
            end,
            keep_menu_open = true,
            callback = function() self:aiInputDialog(self:tr("ai_key_title"), ai.getKey(), function(v) ai.setKey(v) end) end,
        },
        {
            text_func = function()
                return self:tr("ai_model", ai.getModel() ~= "" and ai.getModel() or self:tr("ai_notset"))
            end,
            keep_menu_open = true,
            callback = function() self:aiInputDialog(self:tr("ai_model_title"), ai.getModel(), function(v) ai.setModel(v) end) end,
        },
        {
            text = self:tr("ai_clear_cache"),
            keep_menu_open = true,
            callback = function()
                ai.clearCache()
                UIManager:show(InfoMessage:new{ text = self:tr("ai_cache_cleared"), timeout = 2 })
            end,
        },
        {
            text = self:tr("ai_status"),
            keep_menu_open = true,
            callback = function()
                local can = ai.canAsync()
                local status = ai.isEnabled() and self:tr("ai_on") or self:tr("ai_off")
                local cfg = ai.isConfigured() and self:tr("ai_yes") or self:tr("ai_no")
                local async = can and self:tr("ai_yes") or self:tr("ai_no")
                local msg = T(self:tr("ai_status_text"), status, cfg, async, ai.cacheCount())
                if ai.getEndpoint() ~= "" then
                    msg = msg .. "\n" .. T(self:tr("ai_effective_endpoint"), ai.normalizeEndpoint(ai.getEndpoint()))
                end
                if ai.last_error and ai.last_error ~= "" then
                    msg = msg .. "\n" .. T(self:tr("ai_last_error"), ai.last_error)
                end
                UIManager:show(InfoMessage:new{ text = msg, timeout = 10 })
            end,
        },
        {
            text = self:tr("ai_test"),
            keep_menu_open = true,
            callback = function()
                UIManager:show(InfoMessage:new{ text = self:tr("ai_testing"), timeout = 2 })
                ai.testAsync(function(glosses, err, diag)
                    local lines = {}
                    local ep = (diag and diag.endpoint) or ai.last_endpoint or ""
                    lines[#lines + 1] = T(self:tr("ai_test_endpoint"), ep)
                    if err and err ~= "" then
                        lines[#lines + 1] = self:tr("ai_test_fail") .. ": " .. err
                    elseif glosses then
                        lines[#lines + 1] = self:tr("ai_test_ok")
                    else
                        lines[#lines + 1] = self:tr("ai_test_fail") .. ": " .. self:tr("ai_test_nogloss")
                    end
                    if diag and diag.code then
                        lines[#lines + 1] = T(self:tr("ai_test_http"), tostring(diag.code))
                    end
                    if diag and diag.body and diag.body ~= "" then
                        local b = diag.body:gsub("%s+", " ")
                        if #b > 260 then b = b:sub(1, 260) .. "…" end
                        lines[#lines + 1] = self:tr("ai_test_body") .. ": " .. b
                    end
                    UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n"), timeout = 20 })
                end)
            end,
        },
        {
            text = self:tr("ai_help"),
            keep_menu_open = true,
            callback = function()
                UIManager:show(InfoMessage:new{ text = self:tr("ai_help_text"), timeout = 12 })
            end,
        },
    }
end

-- v3.0.0: 划词翻译设置（多引擎）。默认复用「AI 释义」已填的 endpoint/key/model，
-- 用户无需重复配置即可用 OpenAI 兼容引擎做划词翻译；另可选 DeepL / DeepSeek /
-- Google 端点。
function WordWise:getTranslateSubMenu()
    local live = WordWiseLive
    local tr = WordWiseTranslate
    local conflict = live:conflict()
    local items = {}

    -- v3.1.1: 启用开关已移到一级菜单（与「开启单词注释」平级），此处只保留冲突提示。
    if conflict then
        items[#items+1] = {
            text = self:tr("tr_conflict", conflict),
            enabled_func = function() return false end,
        }
    end

    -- 引擎选择：单选。切换后用 applyLiveTranslate 确保 patch 仍在（引擎是运行时读取）。
    items[#items+1] = {
        text_func = function()
            return self:tr("tr_engine", self:tr("tr_engine_" .. tr.getEngine()))
        end,
        help_text = self:tr("tr_engine_help"),
        sub_item_table_func = function()
            local engs = { "openai", "deepseek", "deepl", "google" }
            local out = {}
            for _, e in ipairs(engs) do
                out[#out+1] = {
                    text = self:tr("tr_engine_" .. e),
                    checked_func = function() return tr.getEngine() == e end,
                    radio = true,
                    callback = function() tr.setEngine(e) end,
                }
            end
            return out
        end,
    }

    -- 当前引擎的配置状态 + 引擎专属设置（仅显示当前引擎相关项）。
    items[#items+1] = {
        text_func = function() return self:tr("tr_status", tr.configSummary()) end,
        enabled_func = function() return false end,
    }

    local eng_items = {}
    if tr.getEngine() == "deepl" then
        eng_items = {
            {
                text_func = function()
                    local k = tr.get("deepl_key")
                    return self:tr("tr_deepl_key", k ~= "" and (k:sub(1,4).."..."..k:sub(-4)) or self:tr("tr_notset"))
                end,
                keep_menu_open = true,
                callback = function() self:aiInputDialog(self:tr("tr_deepl_key_title"), tr.get("deepl_key"), function(v) tr.set("deepl_key", v) end) end,
            },
            {
                text_func = function() return self:tr("tr_deepl_server", tr.get("deepl_server") ~= "" and tr.get("deepl_server") or self:tr("tr_deepl_server_default")) end,
                help_text = self:tr("tr_deepl_server_help"),
                keep_menu_open = true,
                callback = function() self:aiInputDialog(self:tr("tr_deepl_server_title"), tr.get("deepl_server"), function(v) tr.set("deepl_server", v) end) end,
            },
        }
    elseif tr.getEngine() == "deepseek" then
        eng_items = {
            {
                text_func = function()
                    local k = tr.get("deepseek_key")
                    return self:tr("tr_deepseek_key", k ~= "" and (k:sub(1,4).."..."..k:sub(-4)) or self:tr("tr_notset"))
                end,
                keep_menu_open = true,
                callback = function() self:aiInputDialog(self:tr("tr_deepseek_key_title"), tr.get("deepseek_key"), function(v) tr.set("deepseek_key", v) end) end,
            },
            {
                text_func = function() return self:tr("tr_deepseek_base", tr.get("deepseek_base") ~= "" and tr.get("deepseek_base") or "https://api.deepseek.com") end,
                keep_menu_open = true,
                callback = function() self:aiInputDialog(self:tr("tr_deepseek_base_title"), tr.get("deepseek_base"), function(v) tr.set("deepseek_base", v) end) end,
            },
            {
                text_func = function() return self:tr("tr_deepseek_model", tr.get("deepseek_model") ~= "" and tr.get("deepseek_model") or "deepseek-chat") end,
                keep_menu_open = true,
                callback = function() self:aiInputDialog(self:tr("tr_deepseek_model_title"), tr.get("deepseek_model"), function(v) tr.set("deepseek_model", v) end) end,
            },
        }
    elseif tr.getEngine() == "openai" then
        eng_items = {
            {
                text = self:tr("tr_openai_reuse"),
                enabled_func = function() return false end,
            },
            {
                text_func = function()
                    local m = tr.get("openai_model")
                    return self:tr("tr_openai_model", m ~= "" and m or self:tr("tr_openai_model_follow"))
                end,
                help_text = self:tr("tr_openai_model_help"),
                keep_menu_open = true,
                callback = function()
                    self:aiInputDialog(self:tr("tr_openai_model_title"), tr.get("openai_model"),
                        function(v) tr.set("openai_model", v) end)
                end,
            },
        }
    else
        eng_items = {
            { text = self:tr("tr_google_note"), enabled_func = function() return false end },
        }
    end
    for _, it in ipairs(eng_items) do items[#items+1] = it end

    -- 目标语言 + 测试翻译（复用已配置引擎，真正发一次请求）。
    items[#items+1] = {
        text_func = function() return self:tr("tr_target_lang", tr.getTargetLanguage()) end,
        enabled_func = function() return false end,
    }
    items[#items+1] = {
        text = self:tr("tr_test"),
        keep_menu_open = true,
        callback = function()
            if not tr.isConfigured() then
                UIManager:show(InfoMessage:new{ text = self:tr("tr_not_configured"), timeout = 4 })
                return
            end
            UIManager:show(InfoMessage:new{ text = self:tr("tr_testing"), timeout = 2 })
            local translated, err = live:translateText("The quick brown fox jumps over the lazy dog.", tr.getTargetLanguage(), "en")
            if translated then
                UIManager:show(InfoMessage:new{ text = T(self:tr("tr_test_ok"), translated), timeout = 8 })
            else
                local msg = (err and err.message) or self:tr("tr_test_fail")
                UIManager:show(InfoMessage:new{ text = self:tr("tr_test_fail") .. ": " .. msg, timeout = 8 })
            end
        end,
    }
    items[#items+1] = {
        text = self:tr("tr_help"),
        keep_menu_open = true,
        callback = function() UIManager:show(InfoMessage:new{ text = self:tr("tr_help_text"), timeout = 12 }) end,
    }
    return items
end

-- v3.2.0: 标注同步子菜单——多台 Kindle 之间合并个人数据，只需搬运一个文件。
function WordWise:getSyncSubMenu()
    local sync = WordWiseSync
    local items = {}

    -- 状态：本机各类数据条数 + 同步文件是否存在。
    items[#items+1] = {
        text_func = function()
            local c = sync.localCounts()
            return self:tr("sync_status",
                c.wordwise_known_words or 0, c.wordwise_forced_words or 0,
                (c.wordwise_corrections or 0) + (c.wordwise_corrections_surface or 0),
                c.wordwise_ai_cache or 0)
        end,
        enabled_func = function() return false end,
    }

    -- 导出：把全部数据写进一个 JSON 文件，用户拷到其它设备。
    items[#items+1] = {
        text = self:tr("sync_export"),
        keep_menu_open = true,
        callback = function()
            local ok, total_or_err = sync.export()
            if ok then
                UIManager:show(InfoMessage:new{
                    text = self:tr("sync_exported", total_or_err, sync.syncFilePath()), timeout = 8 })
            else
                UIManager:show(InfoMessage:new{ text = self:tr("sync_error", tostring(total_or_err)), timeout = 8 })
            end
        end,
    }

    -- 导入并合并：先看文件内容摘要，确认后合并（只增不删、冲突以文件为准）。
    items[#items+1] = {
        text = self:tr("sync_import"),
        keep_menu_open = true,
        callback = function()
            local ok, info = sync.inspect()
            if not ok then
                UIManager:show(InfoMessage:new{ text = self:tr("sync_no_file", tostring(info)), timeout = 8 })
                return
            end
            local summary = self:tr("sync_import_summary",
                info.wordwise_known_words or 0, info.wordwise_forced_words or 0,
                (info.wordwise_corrections or 0) + (info.wordwise_corrections_surface or 0),
                info.wordwise_ai_cache or 0, tostring(info.exported_at or ""))
            UIManager:show(ConfirmBox:new{
                text = summary .. "\n\n" .. self:tr("sync_confirm"),
                ok_text = self:tr("sync_do_import"),
                cancel_text = self:tr("sync_cancel"),
                ok_callback = function()
                    local iok, res = sync.importMerge()
                    if not iok then
                        UIManager:show(InfoMessage:new{ text = self:tr("sync_error", tostring(res)), timeout = 8 })
                        return
                    end
                    -- 让所有内存态立即反映合并结果。
                    self.known_words = nil
                    self.forced_words = nil
                    self:pushCorrections()
                    -- AI 缓存：后端数据已变，强制 AI 模块下次重新读取。
                    WordWiseAI.setCacheBackend({
                        read = function() return readUserData("wordwise_ai_cache") or {} end,
                        write = function(tbl) writeUserData("wordwise_ai_cache", tbl) end,
                    })
                    self:refresh()
                    UIManager:show(InfoMessage:new{
                        text = self:tr("sync_imported", res.total or 0), timeout = 6 })
                end,
            })
        end,
    }

    -- 用法说明。
    items[#items+1] = {
        text = self:tr("sync_help"),
        keep_menu_open = true,
        callback = function() UIManager:show(InfoMessage:new{ text = self:tr("sync_help_text"), timeout = 15 }) end,
    }

    return items
end

function WordWise:onWordWiseToggle()
    self:setEnabled(not self:isEnabled())
    return true
end

return WordWise
