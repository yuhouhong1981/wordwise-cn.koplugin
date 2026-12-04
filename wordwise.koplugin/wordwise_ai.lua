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
local CACHE_FILE = DATA_DIR .. "/wordwise_ai_cache.json"
local RESULT_FILE = DATA_DIR .. "/wordwise_ai_result.json"  -- subprocess -> parent
local LOG_FILE = DATA_DIR .. "/wordwise_ai_debug.log"       -- last request diagnostics
local CACHE_LIMIT = 4000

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
-- Cache
-- ---------------------------------------------------------------------------
local cache = nil

local function loadCache()
    if cache then return cache end
    cache = {}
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
    local c = loadCache()
    local v = c[context_key]
    if type(v) == "string" and v ~= "" then return v end
    return nil
end

local function saveCache()
    local ok, json = pcall(require, "json")
    if not (ok and json) then return end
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
    local s = json.encode(cache)
    local f = io.open(CACHE_FILE, "w")
    if f then f:write(s); f:close() end
end

function M.putCache(context_key, gloss)
    if not context_key or not gloss or gloss == "" then return end
    local c = loadCache()
    c[context_key] = gloss
    saveCache()
end

function M.clearCache()
    cache = {}
    os.remove(CACHE_FILE)
end

function M.cacheCount()
    local c = loadCache()
    local n = 0
    for _ in pairs(c) do n = n + 1 end
    return n
end

-- Build a stable context key: word + normalized sentence snippet.
function M.contextKey(word, snippet)
    -- Keep it compact; ignore whitespace/punctuation differences.
    local norm = (snippet or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    -- string.char(31) is a unit separator; avoid \u{} escapes (Lua 5.1/LuaJIT).
    return (word or "") .. string.char(31) .. norm
end

-- ---------------------------------------------------------------------------
-- Prompt / response helpers (pure functions, also unit-testable)
-- ---------------------------------------------------------------------------

-- Build the user message. items = { {word=..., snippet=..., gloss=...}, ... }
-- We ask for a JSON object mapping 1-based index -> short Chinese gloss that
-- fits THIS context, and to write "KEEP" when the local gloss is already good.
function M.buildUserPrompt(items)
    local lines = {}
    for i, it in ipairs(items) do
        local snip = (it.snippet or ""):gsub("\n", " ")
        -- Include the local difficulty tier so the model can tell a genuinely
        -- hard word from a common one and answer KEEP for the latter.
        local d = tonumber(it.difficulty) or 0
        local tag = ({ [1]="很难", [2]="较难", [3]="中等", [4]="常见", [5]="很常见" })[d]
        -- The page pipeline passes `lemma`, the connectivity test passes `word`.
        -- Accept both (v1.5 bugfix: reading only it.word sent empty words to the
        -- model, which is why real gloss requests returned no JSON).
        local wd = it.word or it.lemma or ""
        local head = tag and string.format('%d. 单词「%s」（本地难度：%s）', i, wd, tag)
            or string.format('%d. 单词「%s」', i, wd)
        lines[#lines+1] = head .. string.format('；所在片段「%s」；本地释义「%s」', snip, it.gloss or "")
    end
    return table.concat(lines, "\n")
end

-- Keep this SHORT and mechanical: small 7B instruct models reliably follow a
-- short "output only JSON" instruction but drift on long rule lists (v1.5 fix).
-- v1.7: three-way output. "SKIP" means the word is too simple/common for a
-- Chinese reader and must show NO annotation at all (local gloss hidden too).
-- "KEEP" means keep the provided local gloss. Otherwise a short context gloss.
local SYSTEM_PROMPT = [[你是英汉词典助手。判断每个英文单词是否值得给中文读者加注释。
只输出一个 JSON 对象，格式严格为 {"1":"值","2":"值"}：键是序号字符串，每个值必须是以下三种之一：
- 需要解释的难词：给不超过12字的中文释义（贴合该片段语境）。
- "KEEP"：本地释义已准确、无需改写。
- "SKIP"：常见词、功能词或中文读者一看就懂的简单词（如 was/is/have/told/held、介词、代词、连词、基础常用词）——不要显示任何注释。
判断标准：只有真正会难住中文读者的词才给释义；简单词一律 "SKIP"。
不要输出 JSON 以外的任何文字或 Markdown 标记。每个序号都要有值。]]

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
                val = val:gsub('^["「]', ""):gsub('["」]%s*$', "")
                         :gsub("%s+", "")
                if n and n >= 1 and (not expected or n <= expected) and val ~= "" then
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
    -- Collect index -> gloss, sanity check values.
    local out = {}
    for k, v in pairs(tbl) do
        local idx = tonumber(k)
        if idx and idx >= 1 and (not expected or idx <= expected) and type(v) == "string" then
            local g = v:gsub("%s+", ""):gsub("^%s+", ""):gsub("%s+$", "")
            if g ~= "" then out[idx] = g end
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
    local function log(msg)
        if not log_file then return end
        local f = io.open(log_file, "a")
        if f then f:write(os.date("%H:%M:%S ") .. tostring(msg) .. "\n"); f:close() end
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

        local payload = json.encode({
            model = model,
            messages = {
                { role = "system", content = system_prompt },
                { role = "user", content = user_prompt },
            },
            temperature = 0.2,
            max_tokens = math.min(1024, 96 + 48 * (n or 1)),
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
        log("请求: " .. tostring(endpoint) .. " 模型=" .. tostring(model) .. " 字节=" .. tostring(#payload))
        local _, code = request.request({
            url = endpoint, method = "POST", headers = headers,
            source = ltn12.source.string(payload),
            sink = ltn12.sink.table(resp),
        })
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
