--[[--
This plugin sends selected Sanskrit text to the Dharmamitra grammar
analysis API (https://dharmamitra.org) and displays the result.

@module koplugin.SVyakarana
--]]--

local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local NetworkMgr = require("ui/network/manager")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local http = require("socket.http")
local socket = require("socket")
local socketutil = require("socketutil")
local ltn12 = require("ltn12")
local JSON = require("json")
local logger = require("logger")
local util = require("util")
local ffiUtil = require("ffi/util")
local RichViewer = require("richviewer")
local T = ffiUtil.template
local _ = require("gettext")

-- NOTE ON THE API:
-- This plugin calls the same internal endpoint the dharmamitra.org/translate
-- page itself uses (captured from the browser's Network tab), since the old
-- standalone grammar-tagging endpoint from the public PyPI package has been
-- retired. This is a private frontend-support ("bff") route, not a
-- documented public API, so it may change without notice.
--
-- The response is a Server-Sent-Events (SSE) stream in the Vercel AI SDK
-- format ("data: {...}" lines with "text-delta" chunks), not a single JSON
-- object, so it's parsed line-by-line below.
local API_URL = "https://dharmamitra.org/bff/api/translation"

-- Only these two mode values have been captured and confirmed from real
-- browser requests: "normal" (plain translation) and "explain-grammar"
-- (grammar breakdown). "deep-research" is also confirmed as a value, but
-- Deep Research is designed for short passages (a few verses) and returns
-- much richer, longer output than a single-word/phrase lookup typically
-- needs, so it's included but not the default.
local MODES = {
    { label = _("Grammar"), value = "explain-grammar" },
    { label = _("Translation"), value = "normal" },
    { label = _("Deep Research"), value = "deep-research" },
}

local TARGET_LANGUAGES = {
    { label = _("Hindi"), value = "hindi" },       -- confirmed from captured request
    { label = _("English"), value = "english" },   -- confirmed from captured request
    { label = _("German"), value = "german" },     -- inferred by analogy, please verify
    { label = _("French"), value = "french" },     -- inferred by analogy, please verify
}

local ENCODINGS = {
    { label = _("Auto"), value = "auto" },         -- confirmed from captured request
    { label = _("Devanagari"), value = "deva" },   -- inferred, please verify
    { label = _("IAST"), value = "iast" },         -- inferred, please verify
    { label = _("Harvard-Kyoto"), value = "hk" },  -- inferred, please verify
}

math.randomseed(os.time())

-- Builds a random-ish id in the same shape as the one seen in the captured
-- browser request (e.g. "bAZGKpeRsI7EfUFj").
local function generateMessageId()
    local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
    local id_parts = {}
    for _ = 1, 16 do
        local idx = math.random(1, #chars)
        table.insert(id_parts, chars:sub(idx, idx))
    end
    return table.concat(id_parts)
end

local SVyakarana = WidgetContainer:extend{
    name = "svyakarana",
    is_doc_only = true,
}

function SVyakarana:init()
    if self.ui and self.ui.highlight then
        self:addToHighlightDialog()
    end
end

function SVyakarana:addToHighlightDialog()
    -- "13_" sorts after the built-in "12_..." entries (Highlight, Dictionary,
    -- Wikipedia, Translate, Search) so this shows up near the end of the menu.
    self.ui.highlight:addToHighlightDialog("13_svyakarana_sanskrit", function(this)
        return {
            text = _("Sanskrit Vyakarana"),
            callback = function()
                local selected_text = this.selected_text and this.selected_text.text or ""
                selected_text = util.cleanupSelectedText(selected_text)
                this:onClose()
                self:showOptionsDialog(selected_text)
            end,
        }
    end)
end

-- Shows the editable text + Mode/Language/Script pickers.
-- opts.text_value / opts.mode_idx / opts.lang_idx / opts.enc_idx let us
-- rebuild the dialog (e.g. after cycling an option) while preserving what
-- the user has typed.
function SVyakarana:showOptionsDialog(selected_text, opts)
    opts = opts or {}
    local mode_idx = opts.mode_idx or 1
    local lang_idx = opts.lang_idx or 1
    local enc_idx = opts.enc_idx or 1
    local text_value = opts.text_value or selected_text or ""

    local function nextIndex(list, idx)
        idx = idx + 1
        if idx > #list then
            idx = 1
        end
        return idx
    end

    local dialog
    dialog = InputDialog:new{
        title = _("Sanskrit Vyakarana"),
        description = _("Edit the text if needed, choose options, then Submit."),
        input = text_value,
        input_hint = _("Sanskrit text to analyze"),
        allow_newline = false,
        buttons = {
            {
                {
                    text = T(_("Mode: %1"), MODES[mode_idx].label),
                    callback = function()
                        local current_text = dialog:getInputText()
                        UIManager:close(dialog)
                        self:showOptionsDialog(selected_text, {
                            mode_idx = nextIndex(MODES, mode_idx),
                            lang_idx = lang_idx,
                            enc_idx = enc_idx,
                            text_value = current_text,
                        })
                    end,
                },
            },
            {
                {
                    text = T(_("Explain in: %1"), TARGET_LANGUAGES[lang_idx].label),
                    callback = function()
                        local current_text = dialog:getInputText()
                        UIManager:close(dialog)
                        self:showOptionsDialog(selected_text, {
                            mode_idx = mode_idx,
                            lang_idx = nextIndex(TARGET_LANGUAGES, lang_idx),
                            enc_idx = enc_idx,
                            text_value = current_text,
                        })
                    end,
                },
            },
            {
                {
                    text = T(_("Input script: %1"), ENCODINGS[enc_idx].label),
                    callback = function()
                        local current_text = dialog:getInputText()
                        UIManager:close(dialog)
                        self:showOptionsDialog(selected_text, {
                            mode_idx = mode_idx,
                            lang_idx = lang_idx,
                            enc_idx = nextIndex(ENCODINGS, enc_idx),
                            text_value = current_text,
                        })
                    end,
                },
            },
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Submit"),
                    is_enter_default = true,
                    callback = function()
                        local input_text = dialog:getInputText()
                        UIManager:close(dialog)
                        if not input_text or input_text:gsub("%s+", "") == "" then
                            UIManager:show(InfoMessage:new{
                                text = _("Please enter some Sanskrit text first."),
                            })
                            return
                        end
                        self:runAnalysis(
                            input_text,
                            MODES[mode_idx].value,
                            TARGET_LANGUAGES[lang_idx].value,
                            ENCODINGS[enc_idx].value
                        )
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function SVyakarana:runAnalysis(input_text, mode, target_lang, input_encoding)
    NetworkMgr:runWhenOnline(function()
        self:callDharmamitra(input_text, mode, target_lang, input_encoding)
    end)
end

function SVyakarana:callDharmamitra(input_text, mode, target_lang, input_encoding)
    local loading = InfoMessage:new{
        text = _("Analyzing with Dharmamitra…"),
    }
    UIManager:show(loading)
    UIManager:forceRePaint()

    local request_body = JSON.encode({
        input_sentence = input_text,
        input_encoding = input_encoding,
        target_lang = target_lang,
        do_grammar = false, -- sent as false in every captured request; "mode" below is what actually matters
        mode = mode,
        messages = {
            {
                id = generateMessageId(),
                role = "user",
                parts = {
                    { type = "text", text = input_text },
                },
            },
        },
    })

    local sink = {}
    socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    local request = {
        url = API_URL,
        method = "POST",
        sink = ltn12.sink.table(sink),
        source = ltn12.source.string(request_body),
        headers = {
            ["Content-Type"] = "application/json",
            ["Content-Length"] = tostring(#request_body),
            ["Accept"] = "text/event-stream",
            ["Origin"] = "https://dharmamitra.org",
            ["Referer"] = "https://dharmamitra.org/translate",
        },
    }
    local code, headers, status = socket.skip(1, http.request(request))
    socketutil:reset_timeout()

    UIManager:close(loading)

    if headers == nil then
        logger.warn("SVyakarana: network error", status or code)
        UIManager:show(InfoMessage:new{
            text = T(_("Network error: %1"), tostring(status or code or _("unknown"))),
            icon = "notice-warning",
        })
        return
    end

    if code ~= 200 then
        logger.warn("SVyakarana: API returned", code)
        UIManager:show(InfoMessage:new{
            text = T(_("Dharmamitra API returned an error (HTTP %1)."), tostring(code)),
            icon = "notice-warning",
        })
        return
    end

    local raw = table.concat(sink)
    if not raw or raw == "" then
        UIManager:show(InfoMessage:new{
            text = _("Empty response from Dharmamitra."),
            icon = "notice-warning",
        })
        return
    end

    local text = self:parseStreamedResponse(raw)
    if not text or text == "" then
        logger.warn("SVyakarana: could not extract text from response", raw)
        UIManager:show(InfoMessage:new{
            text = _("Could not parse the response from Dharmamitra."),
            icon = "notice-warning",
        })
        return
    end

    self:showResult(text, mode)
end

-- The response is a Server-Sent-Events stream where each event line looks
-- like: data: {"type":"text-delta","id":"txt-0","delta":"some text"}
-- and ends with a literal "data: [DONE]" line. We just concatenate every
-- "delta" field, in order, from "text-delta" events.
function SVyakarana:parseStreamedResponse(raw)
    local parts = {}
    for line in raw:gmatch("[^\r\n]+") do
        local json_str = line:match("^data:%s*(.+)$")
        if json_str and json_str ~= "[DONE]" then
            local ok, event = pcall(JSON.decode, json_str)
            if ok and type(event) == "table" and event.type == "text-delta" and event.delta then
                table.insert(parts, event.delta)
            end
        end
    end
    return table.concat(parts)
end

local MODE_TITLES = {
    ["explain-grammar"] = _("Grammar"),
    ["normal"] = _("Translation"),
    ["deep-research"] = _("Deep Research"),
}

function SVyakarana:showResult(text, mode)
    if not text or text == "" then
        text = _("No analysis returned.")
    end

    local title = T(_("Sanskrit Vyakarana — %1"), MODE_TITLES[mode] or _("Result"))

    -- Preferred path: render as rich HTML (real bold/headers/lists, and
    -- MuPDF's broad Unicode font fallback so Devanagari/IAST no longer
    -- shows up as "?"). Wrapped in pcall per richviewer's own contract, so
    -- any unexpected KOReader API mismatch falls back to the old plain
    -- TextViewer instead of losing the result entirely.
    local ok = pcall(RichViewer.show, title, text)
    if ok then
        return
    end

    logger.warn("SVyakarana: rich viewer failed, falling back to plain TextViewer")

    local buttons_table
    if Device:hasClipboard() then
        buttons_table = {
            {
                {
                    text = _("Copy result"),
                    callback = function()
                        Device.input.setClipboardText(text)
                    end,
                },
            },
        }
    end

    UIManager:show(TextViewer:new{
        title = title,
        text = text,
        text_type = "lookup",
        buttons_table = buttons_table,
    })
end

return SVyakarana
