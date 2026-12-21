--[[--
划词翻译接管（WordGloss live 骨架 + wordwise_translate 引擎）

调用链（已核对 KOReader 真机 frontend/ui/translator.lua 与
apps/reader/modules/readerhighlight.lua）：
  选中文字 →「Translate」→ Translator:showTranslation(text, true, ...)（模块级函数）
  词典「翻译单词」→ Translator.translate(text, target, source)

关键结论（WordGloss 前两版踩过的坑）：
  · 真正的联网在原生 loadPage，跑在 Trapper 子进程里；父进程 patch loadPage
    在子进程重载模块后会丢失 → 必须 patch 更靠前的模块级 showTranslation /
    translate，在父进程里就把联网包办掉。
  · 不要 patch ReaderHighlight.showTranslation——真机上该方法不存在，是无效代码
    （小司机多 patch 了这个，属于冗余）。
  · 关闭弹窗时无条件清选区，避免「选区残留 → 操作已关闭 widget → button.lua 崩溃」。
  · 检测到其它翻译接管插件（ai_translator / xiaosiji_translator / wordgloss）
    已加载时主动让出，避免双重 patch。
--]]
local logger = require("logger")
local _ = require("gettext")

local Live = {
    _enabled = false,
    _conflict = nil,
    _original_showTranslation = nil,
    _original_translate = nil,
}

local CONFLICTS = { "ai_translator", "xiaosiji_translator", "wordgloss" }

-- 检测到其它翻译插件已加载则返回其名字，否则 nil。只查 package.loaded，
-- 不主动 require，以免意外激活对方。
function Live.conflictPlugin()
    for _, name in ipairs(CONFLICTS) do
        local loaded = package and package.loaded and package.loaded[name]
        if loaded ~= nil then
            if type(loaded) == "table" and (loaded.name == name or loaded.fullname) then
                return name
            end
            -- 有的插件入口直接就是函数表且无 name 字段，存在即视为冲突。
            return name
        end
    end
    return nil
end

-- 调用 wordwise_translate 引擎把整段文本翻成目标语言。
-- 返回 (translation, err)；err 为结构化表 {message, code, detail}，绝不含 key。
function Live:translateText(text, target, source)
    local Tr = require("wordwise_translate")
    local ok, res, err = pcall(Tr.translate, text, source, target)
    if not ok then
        logger.warn("wordwise translate: engine exception:", tostring(res))
        return nil, { message = tostring(res) }
    end
    if res then return res end
    return nil, err
end

-- 复刻 KOReader 原生弹窗（TextViewer）：译文 + 保存翻译到笔记 / 复制翻译。
local function closeSelection(ui)
    if ui and ui.highlight then
        pcall(function()
            if ui.highlight.highlight_dialog then
                require("ui/uimanager"):close(ui.highlight.highlight_dialog)
                ui.highlight.highlight_dialog = nil
            end
            ui.highlight:clear()
        end)
    end
end

function Live:showResult(text, translation, detailed_view, source, target, from_highlight, index)
    local UIManager = require("ui/uimanager")
    local TextViewer = require("ui/widget/textviewer")
    local Device = require("device")
    local Screen = Device.screen
    local T = require("ffi/util").template
    local Tr = require("wordwise_translate")

    local output = {}
    if detailed_view then
        output[#output+1] = "▣ " .. text
        output[#output+1] = ""
        output[#output+1] = "● " .. translation
    else
        output[#output+1] = translation
    end

    local buttons_table, height, close_callback = {}, nil, nil
    if detailed_view then
        height = math.floor(Screen:getHeight() * 0.8)
        local ui = require("apps/reader/readerui").instance
        if from_highlight then
            table.insert(buttons_table, {
                {
                    text = _("保存翻译到笔记"),
                    callback = function()
                        UIManager:close(textviewer)
                        closeSelection(ui)
                        if index then
                            ui.highlight:editNote(index, false, translation)
                        else
                            ui.highlight:addNote(translation)
                        end
                    end,
                },
            })
        end
        -- 无条件清选区：先关 highlight_dialog 再 clear，避免选区残留导致的崩溃。
        close_callback = function() closeSelection(ui) end
        if Device:hasClipboard() then
            table.insert(buttons_table, {
                {
                    text = _("复制翻译"),
                    callback = function() Device.input.setClipboardText(translation) end,
                },
            })
        end
    end

    local textviewer = TextViewer:new{
        title = T(_("翻译至 %1"), Tr.getTargetLanguage()),
        title_multilines = true,
        text = table.concat(output, "\n"),
        text_type = "lookup",
        height = height,
        add_default_buttons = true,
        buttons_table = buttons_table,
        close_callback = close_callback,
    }
    UIManager:show(textviewer)
end

-- 错误弹窗：只显示结构化错误信息，不 dump 请求体 / 密钥（小司机把 key 前缀
-- 和完整响应贴到屏幕上的做法已弃用）。失败时同样清选区，避免「卡在选中」。
function Live:showError(text, err, source, target, from_highlight)
    local UIManager = require("ui/uimanager")
    local TextViewer = require("ui/widget/textviewer")
    local Screen = require("device").screen
    local T = require("ffi/util").template
    local Tr = require("wordwise_translate")

    local out = { _("划词翻译失败"), "" }
    if err and type(err) == "table" then
        if err.message then out[#out+1] = tostring(err.message) end
        if err.code then out[#out+1] = _("HTTP 状态码: ") .. tostring(err.code) end
    elseif err then
        out[#out+1] = tostring(err)
    else
        out[#out+1] = _("未知错误")
    end
    out[#out+1] = ""
    out[#out+1] = _("原文: ") .. tostring(text):sub(1, 200)

    if from_highlight then
        local ok_ui, ui = pcall(require, "apps/reader/readerui")
        if ok_ui and ui and ui.instance then closeSelection(ui.instance) end
    end

    UIManager:show(TextViewer:new{
        title = T(_("翻译至 %1 失败"), Tr.getTargetLanguage()),
        title_multilines = true,
        text = table.concat(out, "\n"),
        text_type = "lookup",
        height = math.floor(Screen:getHeight() * 0.6),
        add_default_buttons = true,
    })
end

function Live:_showTranslation(text, detailed_view, source_lang, target_lang, from_highlight, index)
    local Tr = require("wordwise_translate")
    local target = target_lang or Tr.getTargetLanguage()
    local translated, err = self:translateText(text, target, source_lang)
    if translated then
        self:showResult(text, translated, detailed_view, source_lang, target, from_highlight, index)
    else
        self:showError(text, err, source_lang, target, from_highlight)
    end
end

function Live:enable()
    if self._enabled then return end
    local conflict = self.conflictPlugin()
    if conflict then
        self._conflict = conflict
        logger.warn("wordwise: 检测到", conflict, "已加载，跳过划词翻译接管以免冲突")
        return
    end

    local ok, Translator = pcall(require, "ui/translator")
    if not ok or not Translator or not Translator.showTranslation then
        logger.warn("wordwise: 找不到 ui/translator.showTranslation，划词翻译接管跳过")
        return
    end
    if not self._original_showTranslation then
        self._original_showTranslation = Translator.showTranslation
    end
    if not self._original_translate then
        self._original_translate = Translator.translate
    end

    Translator.showTranslation = function(self_mod, text, detailed_view, source_lang, target_lang, from_highlight, index)
        local ok_dev, Device = pcall(require, "device")
        if ok_dev and Device and Device.hasClipboard and Device.input then
            pcall(Device.input.setClipboardText, text)
        end
        local ok_net, NetworkMgr = pcall(require, "ui/network/manager")
        if ok_net and NetworkMgr and NetworkMgr.willRerunWhenOnline then
            if NetworkMgr:willRerunWhenOnline(function()
                    Live:_showTranslation(text, detailed_view, source_lang, target_lang, from_highlight, index)
                end) then return end
        end
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            Live:_showTranslation(text, detailed_view, source_lang, target_lang, from_highlight, index)
        end)
    end

    Translator.translate = function(self_mod, text, target_lang, source_lang)
        local Tr = require("wordwise_translate")
        local translated = Live:translateText(text, target_lang or Tr.getTargetLanguage(), source_lang)
        return translated
    end

    self._enabled = true
    logger.warn("wordwise: 划词翻译接管已启用（patch showTranslation + translate）")
end

function Live:disable()
    if not self._enabled then return end
    local ok, Translator = pcall(require, "ui/translator")
    if ok and Translator then
        if self._original_showTranslation then Translator.showTranslation = self._original_showTranslation end
        if self._original_translate then Translator.translate = self._original_translate end
    end
    self._original_showTranslation = nil
    self._original_translate = nil
    self._enabled = false
    self._conflict = nil
    logger.dbg("wordwise: 划词翻译接管已关闭")
end

function Live:enabled() return self._enabled end
function Live:conflict() return self._conflict end

return Live
