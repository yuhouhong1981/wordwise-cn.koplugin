--[[--
划词翻译引擎（融合版）

设计来源：
  · 骨架 / 调用链 / 错误处理 —— WordGloss 的 wordgloss_live.lua + wordgloss_ai.lua
    （真机核对过 KOReader 的 Translator 调用链，重试 / 错误分类 / 结构化错误）
  · 多引擎配置菜单 —— 小司机 xiaosiji_translator
    但修正了它的三个硬伤：OpenAI 分支写死「中英互译」忽略目标语言、
    错误弹窗把 API key 前缀和完整响应贴到屏幕、没有任何重试。

本模块只负责「一段文本 → 一段译文」的纯翻译，不碰 UI 弹窗（弹窗在
wordwise_live.lua）。OpenAI 兼容引擎直接复用「AI 释义」里已经填好的
地址 / 密钥 / 模型，用户零配置即可用划词翻译。
--]]
local M = {}

local logger = require("logger")

local KEY = {
    engine        = "wordwise_tr_engine",
    deepl_key     = "wordwise_tr_deepl_key",
    deepl_server  = "wordwise_tr_deepl_server",
    deepseek_key  = "wordwise_tr_deepseek_key",
    deepseek_base = "wordwise_tr_deepseek_base",
    deepseek_model= "wordwise_tr_deepseek_model",
    openai_model  = "wordwise_tr_openai_model",  -- 划词翻译专用模型；留空则复用 AI 释义的模型
}

-- 与 WordGloss AI 一致的网络参数：45s 超时、错误分类重试、90s 总预算。
local TIMEOUT      = 45
local RETRY_TIMES  = 2
local RETRY_DELAY  = 2
local RETRY_BUDGET = 90

local LANG_NAMES = {
    ZH = "Simplified Chinese", EN = "English", JA = "Japanese", KO = "Korean",
    FR = "French", DE = "German", ES = "Spanish", RU = "Russian", IT = "Italian",
    PT = "Portuguese", AR = "Arabic", HI = "Hindi", NL = "Dutch", PL = "Polish",
    TR = "Turkish", VI = "Vietnamese", TH = "Thai", ID = "Indonesian",
}
local function lang_name(code)
    if not code or code == "" or code:lower() == "auto" then return "the original language" end
    return LANG_NAMES[code:upper()] or code
end

-- ---------------------------------------------------------------------------
-- 配置读写
-- ---------------------------------------------------------------------------
function M.getEngine()
    return G_reader_settings:readSetting(KEY.engine) or "openai"
end
function M.setEngine(v)
    G_reader_settings:saveSetting(KEY.engine, v or "openai")
end
function M.get(kind)
    local map = {
        deepl_key = KEY.deepl_key, deepl_server = KEY.deepl_server,
        deepseek_key = KEY.deepseek_key, deepseek_base = KEY.deepseek_base,
        deepseek_model = KEY.deepseek_model, openai_model = KEY.openai_model,
    }
    return G_reader_settings:readSetting(map[kind] or kind) or ""
end
function M.set(kind, v)
    local map = {
        deepl_key = KEY.deepl_key, deepl_server = KEY.deepl_server,
        deepseek_key = KEY.deepseek_key, deepseek_base = KEY.deepseek_base,
        deepseek_model = KEY.deepseek_model, openai_model = KEY.openai_model,
    }
    if map[kind] then G_reader_settings:saveSetting(map[kind], v or "") end
end

local function wwai()
    return require("wordwise_ai")
end

-- 当前引擎是否已填全必要配置。
function M.isConfigured()
    local eng = M.getEngine()
    if eng == "google" then return true end
    if eng == "deepl" then return M.get("deepl_key") ~= "" end
    if eng == "deepseek" then return M.get("deepseek_key") ~= "" end
    -- openai：复用 AI 释义配置
    return wwai().isConfigured()
end

-- 当前 OpenAI 引擎真正使用的模型：专用模型优先，留空回退 AI 释义的模型。
function M.openaiModel()
    local own = M.get("openai_model")
    if own ~= "" then return own, true end
    return wwai().getModel(), false
end

-- 供菜单显示：各引擎配置状态的一行摘要。
function M.configSummary()
    local eng = M.getEngine()
    if eng == "google" then return "内置 Google 端点，无需密钥" end
    if eng == "deepl" then
        return M.get("deepl_key") ~= "" and "DeepL 密钥：已设置" or "DeepL 密钥：未设置"
    end
    if eng == "deepseek" then
        return M.get("deepseek_key") ~= "" and "DeepSeek 密钥：已设置" or "DeepSeek 密钥：未设置"
    end
    if not wwai().isConfigured() then
        return "复用「AI 释义」地址 / 密钥 / 模型：未填写"
    end
    local model, is_own = M.openaiModel()
    if is_own then
        return "地址 / 密钥复用 AI 释义；划词专用模型：" .. model
    end
    return "复用「AI 释义」地址 / 密钥 / 模型：" .. model
end

-- 归一化 chat/completions 地址（与 wordwise_ai.normalizeEndpoint 同规则）。
local function normalizeEndpoint(raw)
    local url = tostring(raw or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if url == "" then return url end
    if url:lower():find("chat/completions", 1, true) then return url end
    url = url:gsub("/+$", "")
    if url:match("/v%d+$") or url:match("/api/v%d+$") then return url .. "/chat/completions" end
    return url .. "/v1/chat/completions"
end

-- ---------------------------------------------------------------------------
-- v3.2.8: 强制 IPv4 连接（仅请求期间、可恢复）——修复 KPW6 上划词翻译卡 IPv6
-- ---------------------------------------------------------------------------
-- KPW6 把 api.siliconflow.cn 优先解析成 IPv6（2408:...）但无可用 IPv6 出口，
-- LuaSocket 用域名 connect 会先卡约 15s 才回退 IPv4。AI 语境义在 fork 子进程里
-- patch 了 connect 已修复；但划词翻译在本模块、于 KOReader 主进程同步请求，
-- 子进程的 patch 影响不到这里，所以这里单独做一份「请求前替换、请求后恢复」。
-- 只改 TCP connect 的目标为 IPv4，URL 域名不变（HTTP Host 头、TLS SNI 仍是
-- 原域名，CDN 证书校验不受影响）。socket 的 connect 是所有实例共享的元方法，
-- 请求结束后立刻恢复原函数，不污染 KOReader 其它网络请求。
local function forceIPv4Connect(host)
    local ok, socket = pcall(require, "socket")
    if not ok or not socket then return nil end
    local dns = socket.dns
    if not (dns and dns.toip) then return nil end
    local dok, ip = pcall(dns.toip, host)
    if not dok or not ip or type(ip) ~= "string" then return nil end
    local probe = socket.tcp()
    local mt = probe and getmetatable(probe)
    local idx = mt and mt.__index
    if probe then pcall(function() probe:close() end) end
    if type(idx) ~= "table" or type(idx.connect) ~= "function" then return nil end
    local orig_connect = idx.connect
    local resolved = { [host] = ip }
    idx.connect = function(self, address, port, ...)
        local target = resolved[address]
        if not target and type(address) == "string"
                and not address:match("^%d+%.%d+%.%d+%.%d+$") then
            local dok, got = pcall(dns.toip, address)
            if dok and got then target = got; resolved[address] = got end
        end
        if target then address = target end
        return orig_connect(self, address, port, ...)
    end
    -- 返回恢复函数；幂等，只恢复我们自己装的那次
    local restored = false
    return function()
        if restored then return end
        restored = true
        pcall(function()
            if idx.connect ~= orig_connect then idx.connect = orig_connect end
        end)
    end
end

-- ---------------------------------------------------------------------------
-- 同步 HTTP POST：返回 body 或 nil, err{ message, code, detail, retryable }
-- ---------------------------------------------------------------------------
local function http_post(endpoint, payload, headers, timeout)
    local socket = require("socket")
    local socketutil = require("socketutil")
    local ltn12 = require("ltn12")
    local url = require("socket.url")
    local parsed = url.parse(endpoint)
    local requester
    if parsed.scheme == "https" then
        local ok, https = pcall(require, "ssl.https")
        if not ok or not https then
            return nil, { message = "缺少 ssl.https 模块，无法访问 HTTPS 接口", retryable = false }
        end
        requester = https
    else
        requester = require("socket.http")
    end
    -- v3.2.8: 请求期间强制 IPv4，结束后无条件恢复（含异常路径）
    local restore_ipv4 = forceIPv4Connect(parsed.host)
    local sink = {}
    socketutil:set_timeout(timeout or TIMEOUT, timeout or TIMEOUT)
    local ok, code, resp_headers, status = pcall(socket.skip, 1, requester.request({
        url = endpoint, method = "POST", headers = headers,
        source = ltn12.source.string(payload),
        sink = ltn12.sink.table(sink),
    }))
    socketutil:reset_timeout()
    if restore_ipv4 then restore_ipv4() end
    local body = table.concat(sink)
    if not ok then
        return nil, { message = "网络请求异常", detail = tostring(code), retryable = true }
    end
    if not resp_headers then
        return nil, { message = "无法连接翻译服务", detail = tostring(status or code or ""), retryable = true }
    end
    if code ~= 200 then
        local msg = "HTTP " .. tostring(code)
        if code == 401 or code == 403 then msg = msg .. "（密钥或权限错误）"
        elseif code == 429 then msg = msg .. "（额度用尽或请求过快）" end
        return nil, { message = msg, code = code, detail = body:sub(1, 160),
                      retryable = (code == 429 or code >= 500) }
    end
    return body
end

-- 错误分类 + 重试 + 总预算（移植 WordGloss 的 attempt 策略）。
local function attempt(fn)
    local started = os.time()
    local last, tries = nil, 0
    while true do
        tries = tries + 1
        local body, err = fn()
        if body then return body end
        last = err
        if tries > RETRY_TIMES or not (err and err.retryable) then break end
        if os.time() - started + RETRY_DELAY > RETRY_BUDGET then break end
        logger.warn("wordwise translate: retry", tries, "/", RETRY_TIMES,
            err and err.message or "")
        require("socket").sleep(RETRY_DELAY * tries)
    end
    return nil, last
end

local function json_decode(body)
    local ok, json = pcall(require, "json")
    if not ok or not json then return nil, { message = "缺少 json 模块", retryable = false } end
    local ok2, data = pcall(json.decode, body)
    if not ok2 or type(data) ~= "table" then
        return nil, { message = "翻译服务返回的内容无法解析", detail = body:sub(1, 160), retryable = false }
    end
    return data
end

-- ---------------------------------------------------------------------------
-- 提示词策略（折中方案）：
--   · 目标为中文 / 英文（或未指定）——用中文「自动判方向」提示词：零配置、
--     方向自动，覆盖「读外文译中文 / 偶尔中译英」的绝大多数场景。
--   · 目标为其他语言（日 / 德 / 法…）——用英文显式 from X into Y 模板，
--     保证方向精确，不会把外文一律译成中文。
-- ---------------------------------------------------------------------------
local AUTO_DIRECTION_PROMPT =
    "你是一个专业的翻译助手。请翻译以下文本。如果文本是中文则翻译成英文，" ..
    "如果文本是英文或其他语言则翻译成中文，只返回翻译结果，" ..
    "不要添加任何解释或额外内容。文本是"

local function useAutoDirection(target)
    if not target or target == "" then return true end
    local t = tostring(target):upper()
    if t == "AUTO" then return true end
    return t:match("^ZH") ~= nil or t:match("^EN") ~= nil
        or t == "CHS" or t == "CHT"
end

local function buildPrompt(text, source, target)
    if useAutoDirection(target) then
        return AUTO_DIRECTION_PROMPT .. tostring(text)
    end
    return string.format(
        "Translate the following text from %s into %s. " ..
        "Reply with only the translation, no explanation, no quotes, no markdown.\n\n%s",
        lang_name(source), lang_name(target), text)
end

-- ---------------------------------------------------------------------------
-- 各引擎实现：返回 译文 或 nil, err（结构化，绝不含 key）
-- ---------------------------------------------------------------------------
local function chat_translate(text, source, target, endpoint, api_key, model)
    local json = require("json")
    local prompt = buildPrompt(text, source, target)
    local payload = json.encode({
        model = model,
        messages = { { role = "user", content = prompt } },
        temperature = 0.3,
    })
    local body, err = attempt(function()
        return http_post(endpoint, payload, {
            ["Content-Type"] = "application/json",
            ["Authorization"] = "Bearer " .. api_key,
        }, TIMEOUT)
    end)
    if not body then return nil, err end
    local data, derr = json_decode(body)
    if not data then return nil, derr end
    local c = data.choices and data.choices[1]
    local content = c and (c.message and c.message.content or c.text)
    if type(content) ~= "string" or content == "" then
        return nil, { message = "翻译服务未返回有效译文", detail = body:sub(1, 160), retryable = false }
    end
    -- 去掉模型偶尔包裹的首尾引号 / 空白。
    content = content:match("^%s*[\"']?(.-)[\"']?%s*$") or content
    return content
end

local function deepl_translate(text, source, target)
    local key = M.get("deepl_key")
    if key == "" then return nil, { message = "未设置 DeepL 密钥", retryable = false } end
    local server = M.get("deepl_server")
    if server == "" or server:lower():find("free", 1, true) then
        server = "https://api-free.deepl.com/v2/translate"
    elseif server:lower():find("pro", 1, true) or server == "default" then
        server = "https://api.deepl.com/v2/translate"
    end
    local json = require("json")
    local payload = json.encode({
        text = { text }, target_lang = target,
        source_lang = (source and source ~= "" and source:lower() ~= "auto") and source:upper() or nil,
    })
    local body, err = attempt(function()
        return http_post(server, payload, {
            ["Content-Type"] = "application/json",
            ["Authorization"] = "DeepL-Auth-Key " .. key,
        }, TIMEOUT)
    end)
    if not body then return nil, err end
    local data, derr = json_decode(body)
    if not data then return nil, derr end
    local item = data.translations and data.translations[1]
    local out = type(item) == "table" and item.text or item
    if type(out) ~= "string" or out == "" then
        return nil, { message = "DeepL 未返回有效译文", detail = body:sub(1, 160), retryable = false }
    end
    return out
end

local function google_translate(text, source, target)
    local url = require("socket.url")
    local ltn12 = require("ltn12")
    local endpoint = "https://translate.googleapis.com/translate_a/single?client=gtx&sl="
        .. ((source and source ~= "" and source:lower() ~= "auto") and source:lower() or "auto")
        .. "&tl=" .. target:lower() .. "&dt=t&q=" .. url.escape(tostring(text))
    local socketutil = require("socketutil")
    local sink = {}
    local requester = require("socket.http")
    local ok, https = pcall(require, "ssl.https")
    if ok and https then requester = https end
    -- v3.2.8: 请求期间强制 IPv4，结束后恢复
    local restore_ipv4 = forceIPv4Connect("translate.googleapis.com")
    socketutil:set_timeout(TIMEOUT, TIMEOUT)
    local pok, code, headers = pcall(socket.skip, 1, requester.request({
        url = endpoint, method = "GET", sink = ltn12.sink.table(sink),
    }))
    socketutil:reset_timeout()
    if restore_ipv4 then restore_ipv4() end
    if not pok or not headers or code ~= 200 then
        return nil, { message = "Google 翻译请求失败", detail = tostring(code or ""), retryable = true }
    end
    local body = table.concat(sink)
    local json = require("json")
    local ok2, data = pcall(json.decode, body)
    if not ok2 or type(data) ~= "table" or type(data[1]) ~= "table" then
        return nil, { message = "Google 翻译返回无法解析", retryable = false }
    end
    local parts = {}
    for _, seg in ipairs(data[1]) do
        if type(seg) == "table" and type(seg[1]) == "string" then parts[#parts+1] = seg[1] end
    end
    local out = table.concat(parts)
    if out == "" then return nil, { message = "Google 翻译无结果", retryable = false } end
    return out
end

-- ---------------------------------------------------------------------------
-- 统一入口：translate(text, source, target) -> 译文 | nil, err
-- ---------------------------------------------------------------------------
function M.translate(text, source, target)
    if type(text) ~= "string" or text == "" then
        return nil, { message = "没有可翻译的文本", retryable = false }
    end
    local eng = M.getEngine()
    if eng == "google" then return google_translate(text, source, target) end
    if eng == "deepl" then return deepl_translate(text, source, target) end
    if eng == "deepseek" then
        local key = M.get("deepseek_key")
        if key == "" then return nil, { message = "未设置 DeepSeek 密钥", retryable = false } end
        local base = M.get("deepseek_base")
        if base == "" then base = "https://api.deepseek.com" end
        local model = M.get("deepseek_model")
        if model == "" then model = "deepseek-chat" end
        return chat_translate(text, source, target, normalizeEndpoint(base), key, model)
    end
    -- openai：地址 / 密钥复用 AI 释义；模型可用划词专用模型覆盖。
    local ai = wwai()
    if not ai.isConfigured() then
        return nil, { message = "请先在「AI 释义」菜单填好地址 / 密钥 / 模型", retryable = false }
    end
    local model = M.openaiModel()
    return chat_translate(text, source, target, normalizeEndpoint(ai.getEndpoint()), ai.getKey(), model)
end

-- 目标语言：与 WordGloss live 一致，读 KOReader 的目标语言设置。
function M.getTargetLanguage()
    local store = rawget(_G, "G_reader_settings")
    local lang = store and store:readSetting("edge_to_language")
    if not lang then
        lang = store and store:readSetting("language")
        if lang and lang ~= "" then
            lang = (lang:match("(.*)-") or lang)
            if lang == "C" then lang = "ZH" else lang = lang:upper() end
        end
    end
    return lang or "ZH"
end

return M
