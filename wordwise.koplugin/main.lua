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

-- The plugin ships a built-in open dictionary (bundled beside this file), but a
-- user-supplied canonical-schema database dropped into WW_DIR overrides it — so
-- you can swap in your own (e.g. a personal Kindle-derived DB) without deleting
-- anything. Resolution order: WW_DIR/wordwise.db, first *.db in WW_DIR, bundled.
local WW_DIR = DataStorage:getDataDir() .. "/wordwise"

-- Directory this plugin was loaded from, used to find the bundled dictionary.
local PLUGIN_ROOT = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("[^/\\]+$", "")
local BUNDLED_DB = PLUGIN_ROOT .. "wordwise.db"

-- Word count N: gloss the N rarest words in the dictionary (rank <= N).
-- Five named presets mirror the pinyin plugin's rank tiers; a custom N can be
-- typed in the spin widget. Ranks come from the dictionary's `rank` column.
local WORD_COUNT_PRESETS = { 5000, 15000, 30000, 40000, 50000 }  -- rarest -> all
local DEFAULT_WORD_COUNT = 30000  -- tier 3 by default
local WORD_COUNT_MAX = 55000      -- upper bound for the custom-entry widget
-- Gloss font: use KOReader's CJK body font ("cfont") so Chinese definitions
-- render with proper glyphs; "infofont" (NotoSans) lacks full CJK coverage.
local GLOSS_FONT_FACE = "cfont"
local GLOSS_FONT_SIZE = 14        -- default hint font size (adjustable 6..28)
local GLOSS_FONT_MIN = 6          -- selectable hint font-size range (slider)
local GLOSS_FONT_MAX = 28
-- Maximum number of glosses drawn on any single text line. Lower values keep
-- the page uncluttered and easier to read; higher values show more words.
-- 0 means "no limit" (only horizontal de-overlap applies).
local DEFAULT_MAX_PER_LINE = 3
local MAX_PER_LINE_MIN = 0
local MAX_PER_LINE_MAX = 8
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
-- Marker under each annotated word: user-pickable DOT, UPWARD ARROW, or a
-- thin UNDERLINE (Kindle-native style). All share one vertical position nudge
-- (marker offset). Dot/arrow have their own size, arrow a stroke thickness;
-- all adjustable via spin widgets, like the gloss position.
local DEFAULT_MARKER_STYLE = "arrow"     -- "dot" | "arrow" | "underline"
local DEFAULT_MARKER_OFFSET = 0
local MARKER_OFFSET_MIN = -24
local MARKER_OFFSET_MAX = 24
-- Dot diameter in pixels (used when style = dot).
local DEFAULT_DOT_SIZE = 8
local DOT_SIZE_MIN = 2
local DOT_SIZE_MAX = 24
-- Arrow size = half-height (and half-width) of the upward caret, in pixels.
local DEFAULT_ARROW_SIZE = 7
local ARROW_SIZE_MIN = 3
local ARROW_SIZE_MAX = 14
-- Thickness of the arrow's two diagonal strokes, in pixels. 1 = a single
-- pixel (original caret); larger values paint a t×t square at each point.
local DEFAULT_ARROW_THICKNESS = 2
local ARROW_THICKNESS_MIN = 1
local ARROW_THICKNESS_MAX = 5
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
local MARKER_STYLE_L10N = {
    dot       = "marker_dot",
    arrow     = "marker_arrow",
    underline = "marker_underline",
}

-- Display label key for each separator (used by the picker's title).
local GLOSS_SEP_L10N = {
    [GLOSS_SEP_NONE]    = "sep_none",
    [GLOSS_SEP_SINGLE]  = "sep_single",
    [GLOSS_SEP_DOUBLE]  = "sep_double",
    [GLOSS_SEP_HEXAGON] = "sep_hexagon",
}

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

-- Maximum glosses allowed on a single text line (0 = unlimited). Keeps dense
-- pages readable; rarer words win when the limit forces a choice.
function WordWise:getMaxPerLine()
    local v = G_reader_settings:readSetting("wordwise_max_per_line")
    if v == nil then return DEFAULT_MAX_PER_LINE end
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

-- Color of the word marker (dot/arrow/underline), independent of the gloss.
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

-- Marker style: "dot" (solid round dot), "arrow" (upward caret), or
-- "underline" (thin Kindle-style rule). Defaults to "arrow" so existing users
-- keep the current look; invalid values -> default.
function WordWise:getMarkerStyle()
    local v = G_reader_settings:readSetting("wordwise_marker_style")
    if v ~= "dot" and v ~= "arrow" and v ~= "underline" then return DEFAULT_MARKER_STYLE end
    return v
end

-- Vertical nudge of the marker, in screen pixels, shared by dot and arrow.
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

-- Dot diameter in pixels, clamped to [DOT_SIZE_MIN, DOT_SIZE_MAX].
function WordWise:getDotSize()
    local v = G_reader_settings:readSetting("wordwise_dot_size")
    if type(v) ~= "number" then return DEFAULT_DOT_SIZE end
    v = math.floor(v)
    if v < DOT_SIZE_MIN then return DOT_SIZE_MIN end
    if v > DOT_SIZE_MAX then return DOT_SIZE_MAX end
    return v
end

-- Arrow size (half-height / half-width) in pixels, clamped to range.
function WordWise:getArrowSize()
    local v = G_reader_settings:readSetting("wordwise_arrow_size")
    if type(v) ~= "number" then return DEFAULT_ARROW_SIZE end
    v = math.floor(v)
    if v < ARROW_SIZE_MIN then return ARROW_SIZE_MIN end
    if v > ARROW_SIZE_MAX then return ARROW_SIZE_MAX end
    return v
end

-- Thickness of the arrow strokes, in pixels, clamped to
-- [ARROW_THICKNESS_MIN, ARROW_THICKNESS_MAX]; invalid/missing -> default.
function WordWise:getArrowThickness()
    local v = G_reader_settings:readSetting("wordwise_arrow_thickness")
    if type(v) ~= "number" then return DEFAULT_ARROW_THICKNESS end
    v = math.floor(v)
    if v < ARROW_THICKNESS_MIN then return ARROW_THICKNESS_MIN end
    if v > ARROW_THICKNESS_MAX then return ARROW_THICKNESS_MAX end
    return v
end

-- Thickness of the underline marker, in pixels, clamped to
-- [UNDERLINE_THICKNESS_MIN, UNDERLINE_THICKNESS_MAX]; missing -> default.
function WordWise:getUnderlineThickness()
    local v = G_reader_settings:readSetting("wordwise_underline_thickness")
    if type(v) ~= "number" then return DEFAULT_UNDERLINE_THICKNESS end
    v = math.floor(v)
    if v < UNDERLINE_THICKNESS_MIN then return UNDERLINE_THICKNESS_MIN end
    if v > UNDERLINE_THICKNESS_MAX then return UNDERLINE_THICKNESS_MAX end
    return v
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
        self.known_words = G_reader_settings:readSetting("wordwise_known_words") or {}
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
    G_reader_settings:saveSetting("wordwise_known_words", kw)
end

-- v2.5.0: forced-show words. Lemmas the reader marked "显示注释" from the
-- dictionary popup; they are glossed regardless of the current word-count tier
-- (rank), a known-word suppression, an AI SKIP verdict, or the hard-exclusion
-- rules. Stored globally as a set { [lemma] = true } keyed by lemma so every
-- inflected form is covered. Forced-show and known are opposites: marking one
-- clears the other for that lemma.
function WordWise:getForcedWords()
    if self.forced_words == nil then
        self.forced_words = G_reader_settings:readSetting("wordwise_forced_words") or {}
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
    G_reader_settings:saveSetting("wordwise_forced_words", fw)
end

-- Lifecycle ----------------------------------------------------------------

function WordWise:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    -- v2.1.0/v2.2.0: load on-device gloss corrections made from the dictionary
    -- popup. Stored in G_reader_settings so they survive restarts and upgrades.
    -- Two scopes: per lemma (all forms) and per exact spelling (one form only).
    WordWiseDB.setUserCorrections(
        G_reader_settings:readSetting("wordwise_corrections") or {},
        G_reader_settings:readSetting("wordwise_corrections_surface") or {})
    -- Use the CJK body font so Chinese definitions render with full glyph
    -- coverage (infofont/NotoSans lacks many Chinese glyphs).
    self.gloss_face = Font:getFace(GLOSS_FONT_FACE, self:getGlossFontSize())
    self.hints = {}
    self.ai_seq = 0  -- invalidates AI callbacks from a page we've since left
    -- Register the overlay painter with ReaderView.
    self.overlay = { paintTo = function(_, bb, x, y) self:paintHints(bb, x, y) end }
    if self.ui.view then
        self.ui.view:registerViewModule("wordwise", self.overlay)
    end
    self:registerDictButtons()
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
    local entry = db:lookup(key)
    return entry and entry.key or nil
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
        G_reader_settings:readSetting("wordwise_corrections") or {},
        G_reader_settings:readSetting("wordwise_corrections_surface") or {})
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
        local c = G_reader_settings:readSetting("wordwise_corrections") or {}
        c[lemma] = gloss
        G_reader_settings:saveSetting("wordwise_corrections", c)
    else
        local c = G_reader_settings:readSetting("wordwise_corrections_surface") or {}
        c[word] = gloss
        G_reader_settings:saveSetting("wordwise_corrections_surface", c)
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
    local c = G_reader_settings:readSetting(setting) or {}
    if not c[key] then return end
    c[key] = nil
    G_reader_settings:saveSetting(setting, c)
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
    -- Primary action first, cancel last: 保存 / 撤销更正 / 清除 / 取消,
    -- the conventional order on these device dialogs. Cancel is always present
    -- so there is a reliable way out of the full-screen editor on a Kindle.
    local buttons = { {
        {
            text = _("保存"),
            is_enter_default = true,
            callback = function()
                local v = dlg:getInputText():gsub("^%s+", ""):gsub("%s+$", "")
                closeNoFlash()
                if v ~= "" then self:confirmGlossCorrection(word, lemma, v) end
            end,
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
    -- Order is 保存 / 撤销更正 / 清除 / 取消 (清除 immediately before 取消).
    table.insert(buttons[1], {
        text = _("清除"),
        callback = function()
            dlg:setInputText("")
        end,
    })
    table.insert(buttons[1], {
        text = _("取消"),
        callback = function() closeNoFlash() end,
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
    local initial = self:definitionForInput(def)
    self:correctionInputDialog(word, lemma, initial)
end

-- Add an "I already know this word" button to the dictionary popup. Tapping it
-- suppresses the Word Wise hint for that word everywhere; on a known word it
-- flips to "Show Word Wise hint" so the choice is reversible.
--
-- Two KOReader vintages are supported: the newer ReaderDictionary:addToDictButtons
-- API (used when present), and older builds that instead emit a DictButtonsReady
-- event -- handled by WordWise:onDictButtonsReady below. Only one path is ever
-- live on a given build, so the button is never duplicated.
function WordWise:registerDictButtons()
    if not (self.ui and self.ui.dictionary
            and self.ui.dictionary.addToDictButtons) then
        return
    end
    -- v2.6.0: "取消注释 / 恢复注释" (the former known-word button, renamed).
    -- id "wordwise_a_hide" sorts first so it sits at the LEFT of the shared
    -- row: "取消注释 / 显示注释 / 注释更正".
    self.ui.dictionary:addToDictButtons({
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
    })
    -- v2.5.0: force this word to show its hint regardless of the word-count
    -- tier. Shares a row_group with the other actions; id sorts between hide
    -- and correct, so the row reads "取消注释 / 显示注释 / 注释更正".
    self.ui.dictionary:addToDictButtons({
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
    })
    -- v2.1.0: fix a wrong gloss on-device, from the dictionary popup itself.
    self.ui.dictionary:addToDictButtons({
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
    })
end

-- Older-build hook: inject the button into the popup's button rows just before
-- the button table is built. Fires only on builds without addToDictButtons.
-- Placed directly below the VocabBuilder "Add to vocabulary builder" row when
-- present (its plugin sorts before ours, so it has already inserted its row);
-- otherwise appended.
function WordWise:onDictButtonsReady(dict_popup, buttons)
    local lemma = self:dictLemmaFor(dict_popup)
    if not lemma then return end
    local pos = #buttons + 1
    for i, row in ipairs(buttons) do
        if row[1] and row[1].id == "vocabulary" then
            pos = i + 1
            break
        end
    end
    -- v2.6.0: on older builds (no row_group), put all three actions in ONE
    -- row in order: 取消注释 / 显示注释 / 注释更正.
    table.insert(buttons, pos, {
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

function WordWise:onReaderReady()
    if not self:isSupportedDocument() then return end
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
    if self.db then
        self.db:close()
        self.db = nil
    end
end

-- Recompute per page turn / re-render.
function WordWise:onPosUpdate() self:computePageHints() end
function WordWise:onPageUpdate() self:computePageHints() end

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
        if #t > 160 then t = t:sub(1, 160) end
        return t
    end)
    if ok then return snippet end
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

-- Core: enumerate this page's words, keep glosses for the difficult ones -----

function WordWise:computePageHints()
    -- Only invalidate in-flight AI callbacks when the reader actually changed
    -- PAGE. onPosUpdate fires on every tiny re-render (scroll/highlight/dirty);
    -- bumping seq each time discarded every async result => cache stayed 0 and
    -- the page never updated even though the request succeeded.
    local doc0 = self.ui.document
    local page = (doc0 and doc0.getCurrentPage and doc0:getCurrentPage()) or 0
    if page ~= self.ai_page then
        self.ai_page = page
        self.ai_seq = (self.ai_seq or 0) + 1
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
    local ai_items = {}  -- { lemma=, snippet=, gloss=, ctx_key=, hint_index= }

    local first_xp, last_xp  -- text span actually laid out on this page
    local xp = doc:getNextVisibleWordStart(start_xp)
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
            local key = word:gsub("[^%a]", "")
            if #key >= 3 then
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
                local entry = db:lookup(key)
                local lemma = entry and entry.key or key
                local forced = self:isWordForced(lemma)
                -- v1.11: hard-exclude simple/function words before any AI
                -- request. Matching uses the lowercase key. Forced words skip
                -- this gate.
                if (contraction_head or self:isHardExcluded(word, key:lower())) and not forced then
                    -- skip: no gloss at any word-count tier
                else
                -- rank 1 = rarest .. N = most common; gloss the N rarest words
                -- (rank <= word_count). Custom DBs without rank report 0 and are
                -- shown only when the reader asks for every word. Never gloss a
                -- word the user has marked as already known — unless forced.
                local rank_ok = entry and (forced or entry.rank > 0 and entry.rank <= word_count
                    or entry.rank == 0 and word_count >= WORD_COUNT_MAX)
                if entry and rank_ok and (forced or not self:isWordKnown(entry.key)) then
                    local boxes = doc:getScreenBoxesFromPositions(xp, end_xp, true)
                    -- Use the FIRST line-segment: a word hyphenated across two
                    -- lines otherwise yields a tall multi-line bounding box and
                    -- the gloss lands a line too high / off-column.
                    local sbox = boxes and boxes[1]
                    if sbox and sbox.w > 0 and sbox.h > 0 then
                        local gloss = entry.gloss
                        local ctx_key, snippet
                        local ai_cached = false
                        local ai_skip = false  -- v1.7: AI judged this word too simple -> hide entirely
                        if ai_on then
                            snippet = self:getWordContext(doc, xp, end_xp) or ""
                            ctx_key = WordWiseAI.contextKey(lemma, snippet)
                            local cached = WordWiseAI.getCached(ctx_key)
                            if cached then
                                ai_cached = true
                                if cached == "SKIP" then
                                    if hide_simple then
                                        ai_skip = true  -- do not create a hint at all
                                    end  -- else: treat SKIP like KEEP, keep local gloss
                                elseif cached ~= "KEEP" then
                                    gloss = cached
                                end
                            end
                        end
                        -- v1.7: if AI already judged this word too simple (cached
                        -- SKIP), create no hint at all -- not even the local gloss.
                        -- v2.5.0: a forced word overrides that SKIP too.
                        if not ai_skip or forced then
                            local hint_index = #self.hints + 1
                            self.hints[hint_index] = {
                                text = gloss, box = sbox,
                                difficulty = entry.difficulty,
                                rank = entry.rank,
                                letters = #key,  -- for glyph-overflow estimate
                                lemma = lemma,
                                ctx_key = ctx_key,
                                forced = forced,  -- v2.5.0: keep first at per-line cap
                            }
                            if ai_on and not ai_cached then
                                ai_items[#ai_items + 1] = {
                                    lemma = lemma, snippet = snippet, gloss = entry.gloss,
                                    ctx_key = ctx_key, hint_index = hint_index,
                                    difficulty = entry.difficulty, rank = entry.rank,
                                }
                            end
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

    -- Fire ONE batch AI request for the uncached difficult words on this page.
    -- The request runs in a forked subprocess (non-blocking); when it returns
    -- we update only if the reader is still on the same page (ai_seq guard).
    if ai_on and #ai_items > 0 then
        local seq = self.ai_seq
        WordWiseAI.queryAsync(ai_items, function(glosses, err)
            if seq ~= self.ai_seq then return end  -- really turned to another page
            if not glosses then return end  -- keep local glosses on failure
            -- Map ctx_key -> gloss so we can update the current page's hints
            -- regardless of index shifts from intervening re-renders.
            local glosses_by_ctx = {}
            for idx, gloss in pairs(glosses) do
                local it = ai_items[idx]
                if it and gloss and gloss ~= "" then
                    glosses_by_ctx[it.ctx_key] = gloss
                    WordWiseAI.putCache(it.ctx_key, gloss)
                end
            end
            -- Update the CURRENT page's hints (self.hints may have been rebuilt
            -- by an intervening onPosUpdate, so use ctx_key, not the old index).
            -- v1.7: "SKIP" hides the hint entirely (simple/common word); KEEP
            -- leaves the local gloss; otherwise replace with the context gloss.
            local changed = false
            for _, h in ipairs(self.hints or {}) do
                local g = h.ctx_key and glosses_by_ctx[h.ctx_key]
                if g then
                    if g == "SKIP" then
                        if hide_simple then
                            if not h.hidden then h.hidden = true; changed = true end
                        end  -- else: SKIP treated as KEEP, local gloss stays
                    elseif g ~= "KEEP" and g ~= "" and h.text ~= g then
                        h.text = g
                        changed = true
                    end
                end
            end
            if changed then
                UIManager:setDirty("all", "ui")
            end
        end)
        -- 'started' is false when another request is still in flight; that's
        -- fine -- the next page render will pick these words up again.
    end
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
-- Solid round dot under a word: an English-full-stop-like marker. Uses ONLY
-- paintRect (fillCircle crashes on KOReader's FFI BlitBuffer); each row is
-- clipped to a circle by the circle equation, so it looks round at any size.
-- `size` is the diameter in pixels, supplied by the user-adjustable setting.
local function drawWordDot(bb, cx, cy, color, size)
    local r = size / 2
    local x0 = math.floor(cx) - r
    local y0 = math.floor(cy) - r
    for row = 0, size - 1 do
        local dy = row + 0.5 - r
        local half = math.floor(math.sqrt(r * r - dy * dy) + 0.5)
        if half > 0 then
            bb:paintRect(x0 + r - half, y0 + row, half * 2, 1, color)
        end
    end
end

-- Upward arrow: the VERTICAL FLIP of the original wordwise caret. The original
-- drew a downward caret -- two diagonals meeting at a tip BELOW (cx, ytop+half):
--   for i=0,half: pixel(cx-half+i, ytop+i); pixel(cx+half-i, ytop+i)
-- Flipping vertically puts the tip ABOVE at (cx, y) and opens the base below:
--   for i=0,half: pixel(cx-i, y+i); pixel(cx+i, y+i)
-- So the arrow tip points up, straight at the word (whose gloss sits above it).
-- Uses paintRect, the device-proven primitive (NOT fillCircle, which crashed
-- on KOReader's FFI BlitBuffer). At thickness 1 each point is a single pixel,
-- exactly the original caret; thicker values paint a t×t square centered on
-- the point, so the two strokes get proportionally bolder. `size` is the arrow
-- half-height/half-width, supplied by the user-adjustable setting.
local function drawWordArrow(bb, cx, tip_y, color, thickness, size)
    local half = size
    local x = math.floor(cx)
    local y = math.floor(tip_y)
    local t = thickness
    local o = math.floor((t - 1) / 2)  -- center the square on the point
    for i = 0, half do
        bb:paintRect(x - i - o, y + i - o, t, t, color)
        bb:paintRect(x + i - o, y + i - o, t, t, color)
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
--   * in-line overlap is resolved by resolveOverlap (push right, keep order).
-- We deliberately removed the old wordwise-only machinery (renderUtf8Text with
-- a hand-derived baseline, getGlossMetrics, glyph-top re-derivation, layoutBand)
-- because its font-metric conversion floated glosses away from the word and no
-- amount of the "注释位置" nudge could bring them back.
-- ============================================================================

local PY_GAP = 2  -- same as pinyin plugin: minimum gap between two annotations

-- In-line de-overlap, byte-for-byte the pinyin plugin's resolveOverlap:
-- entries = { {cx=word center x, w=annotation width, ...}, ... }. Sorted by cx
-- ascending, each entry gets .left so its left edge is at least prev_right+gap.
local function resolveOverlap(entries, gap)
    table.sort(entries, function(a, b) return a.cx < b.cx end)
    local prev_right
    for _, e in ipairs(entries) do
        local left = e.cx - e.w / 2
        if prev_right and left < prev_right + gap then
            left = prev_right + gap
        end
        e.left = left
        prev_right = left + e.w
    end
    return entries
end

function WordWise:paintHints(bb, x, y)
    if not (self:isEnabled() and self.hints and #self.hints > 0) then return end
    local gloss_color = self:getGray() and Blitbuffer.COLOR_GRAY_6 or Blitbuffer.COLOR_BLACK
    local marker_color = self:getMarkerGray() and Blitbuffer.COLOR_GRAY_6 or Blitbuffer.COLOR_BLACK
    local show_underline = self:getShowUnderline()
    local marker_style = self:getMarkerStyle()
    local marker_offset = self:getMarkerOffset()
    local dot_size = self:getDotSize()
    local arrow_size = self:getArrowSize()
    local arrow_thickness = self:getArrowThickness()
    local underline_thickness = self:getUnderlineThickness()
    local gloss_sep = self:getGlossSep()
    local sep_pair = GLOSS_SEP_PAIRS[gloss_sep]
    local face = self.gloss_face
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
            local shown = sep_pair
                and (sep_pair[1] .. h.text .. sep_pair[2])
                or h.text
            local tw = TextWidget:new{
                text = shown, face = face, bold = false, fgcolor = gloss_color,
            }
            local w = tw:getWidth()
            -- The marker sits at a FIXED fraction of the line box (glyph
            -- bottom), so every word gets the exact same distance. The
            -- user-adjustable marker_offset nudges it (negative = onto word).
            -- Dot and arrow share the same anchor; their bodies extend around
            -- it (dot centered, arrow opening downward with tip pointing up).
            local row = rows[iy]
            if not row then row = {}; rows[iy] = row end
            row[#row + 1] = {
                tw = tw, w = w, cx = box.x + box.w / 2, iy = iy,
                h = h, rank = h.rank or 0, difficulty = h.difficulty or 5,
                forced = h.forced == true,  -- v2.5.0: protected at per-line cap
                marker_y = box.y + box.h * DOT_RATIO + marker_offset,
                word_x0 = box.x, word_x1 = box.x + box.w,
            }
        end
        end  -- if not h.hidden
    end

    -- Stage 2: per visual line, keep the hardest words up to the per-line cap,
    -- de-overlap with the pinyin resolver, then paint with (x,y) view offset.
    for iy, row in pairs(rows) do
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
        resolveOverlap(chosen, PY_GAP)
        for _, e in ipairs(chosen) do
            -- pinyin paints at (left + x, iy + y); do the same, verbatim.
            e.tw:paintTo(bb, math.floor(e.left) + x, e.iy + y)
            -- The only marker under the WORD (not the gloss): a solid dot, an
            -- upward arrow, or a thin underline spanning the word's own box.
            if show_underline then
                if marker_style == "dot" then
                    drawWordDot(bb, e.cx + x, e.marker_y + y, marker_color, dot_size)
                elseif marker_style == "underline" then
                    drawWordUnderline(bb, e.word_x0 + x, e.word_x1 + x,
                        e.marker_y + y, marker_color, underline_thickness)
                else
                    drawWordArrow(bb, e.cx + x, e.marker_y + y, marker_color,
                        arrow_thickness, arrow_size)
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
    self.gloss_face = Font:getFace(GLOSS_FONT_FACE, value)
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

function WordWise:setDotSize(value)
    G_reader_settings:saveSetting("wordwise_dot_size", value)
    self:refresh()
end

function WordWise:setArrowSize(value)
    G_reader_settings:saveSetting("wordwise_arrow_size", value)
    self:refresh()
end

function WordWise:setArrowThickness(value)
    G_reader_settings:saveSetting("wordwise_arrow_thickness", value)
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
        text = _("单词释义标注"),
        -- 直接挂在"工具"一级分组下（与"更多工具"并列，更靠前、更显眼），
        -- 与汉字注音插件的位置一致。空 sorting_hint 会变成孤儿项导致不显示。
        sorting_hint = "tools",
        sub_item_table_func = function() return self:getSubMenu() end,
    }
end

-- Human label for a word-count tier, e.g. "1 - 仅最稀有的 500 词".
function WordWise:tierLabel(i)
    local count = WORD_COUNT_PRESETS[i]
    local desc = self:tr("tier_desc_" .. i)
    return T(_("%1 - %2 词：%3"), i, count, desc)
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

-- v2.6.1: "关于" entry in the plugin menu — version / author / origin, shown in
-- a scrollable text viewer so long text stays readable on a Kindle.
function WordWise:showAbout()
    local text = _([[插件名称：单词释义标注（Word Wise 中文版）
当前版本：v2.6.1
插件制作人：yuhouhong
开源许可：GPL-3.0（与 KOReader 一致）

【基于什么修改而来】
本插件基于作者在 GitHub 下载的第三方 Word Wise 插件二次开发而来，在其"单词上方叠加中文释义"的核心思路上做了大量扩展与重写：

· 内置中文释义词库：由 ECDICT（开源英汉词典，GPL/MIT 许可）生成，约 4.8 万词条。词库数据版权归 ECDICT 原作者所有。

在上述基础上新增的主要功能：TextWidget 逐字绘制、行内推挤防重叠、贴字形定位，不改书籍行距，词数分档与自定义、选词排除规则、屈折词还原与错译修正、查词即校正（本地修正表）、强制显示/取消注释、释义外观与单词标记的全面可调、AI 语境释义等。

【一句话简介】
像 Kindle 的 Word Wise 一样在英文难词上方显示简短中文释义，但几乎每一个细节都可以由读者自己调。]])
    UIManager:show(TextViewer:new{
        title = _("关于 单词释义标注"),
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
                local name = self:tr(MARKER_STYLE_L10N[style] or "marker_arrow")
                return T(self:tr("marker_style_menu"), name)
            end,
            enabled_func = doc_db,
            help_text = self:tr("marker_style_help"),
            sub_item_table = {
                {
                    text = self:tr("marker_dot"),
                    checked_func = function() return self:getMarkerStyle() == "dot" end,
                    radio = true,
                    callback = function() self:setMarkerStyle("dot") end,
                },
                {
                    text = self:tr("marker_arrow"),
                    checked_func = function() return self:getMarkerStyle() == "arrow" end,
                    radio = true,
                    callback = function() self:setMarkerStyle("arrow") end,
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
        self:spinItem("dot_size",
            function() return self:getDotSize() end,
            function(v) self:setDotSize(v) end,
            DOT_SIZE_MIN, DOT_SIZE_MAX, DEFAULT_DOT_SIZE, true),
        self:spinItem("arrow_size",
            function() return self:getArrowSize() end,
            function(v) self:setArrowSize(v) end,
            ARROW_SIZE_MIN, ARROW_SIZE_MAX, DEFAULT_ARROW_SIZE, true),
        self:spinItem("arrow_thickness",
            function() return self:getArrowThickness() end,
            function(v) self:setArrowThickness(v) end,
            ARROW_THICKNESS_MIN, ARROW_THICKNESS_MAX, DEFAULT_ARROW_THICKNESS, true),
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
        {
            text_func = function()
                local n = self:getWordCount()
                local tier = self:currentTier()
                if tier > 0 then
                    return T(self:tr("word_count_menu_tier"), tier, n)
                end
                return T(self:tr("word_count_menu_custom"), n)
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
                        return T(self:tr("word_count_custom_menu"), self:getWordCount())
                    end,
                    checked_func = function() return self:currentTier() == 0 end,
                    radio = true,
                    keep_menu_open = true,
                    callback = function(touchmenu_instance)
                        UIManager:show(SpinWidget:new{
                            title_text = self:tr("word_count_custom_title"),
                            info_text = self:tr("word_count_custom_info"),
                            value = self:getWordCount(),
                            value_min = 1,
                            value_max = WORD_COUNT_MAX,
                            value_step = 500,
                            ok_text = _("设定"),
                            callback = function(spin)
                                self:setWordCount(spin.value)
                                if touchmenu_instance then touchmenu_instance:updateItems() end
                            end,
                        })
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
        -- v2.6.1: 关于入口，紧接在 AI 释义下面。
        {
            text = _("关于（v2.6.1）"),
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
            -- v1.7: hide words the AI judges too simple (no annotation at all).
            -- Off => SKIP is treated like KEEP (local gloss shows as before).
            text = self:tr("ai_hide_simple"),
            checked_func = function() return ai.hideSimple() end,
            callback = function()
                ai.setHideSimple(not ai.hideSimple())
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

function WordWise:onWordWiseToggle()
    self:setEnabled(not self:isEnabled())
    return true
end

return WordWise
