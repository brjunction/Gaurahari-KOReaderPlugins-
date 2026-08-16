--[[--
Renders lightweight Markdown (as returned by the Dharmamitra API) as real
rich text, instead of dumping raw "**bold**" markers on screen.

WHY THIS EXISTS / WHAT WAS WRONG BEFORE:
KOReader's stock @{ui.widget.textviewer|TextViewer} (what this plugin used
before) is a *plain text* widget (backed by TextBoxWidget), so:
  1) It has no concept of Markdown, so "**bold**", "# Heading" etc. show up
     literally as typed by the model.
  2) It renders with KOReader's regular UI font, which (on Kindle at least)
     is not guaranteed to carry Devanagari / IAST diacritics / other Indic
     glyphs, so unsupported characters show up as "?" tofu.

This module instead builds a small HTML document and displays it with
@{ui.widget.scrollhtmlwidget|ScrollHtmlWidget}, the same widget KOReader
itself uses for dictionary definitions and footnotes. That widget is backed
by MuPDF's HTML/CSS renderer, which (a) actually understands <b>, <i>,
<h1..h6>, <ul>/<ol>, <blockquote>, <code>, <hr>, and (b) ships its own Noto
font fallback chain, so it has far broader Unicode/script coverage
(including Devanagari) than the plain UI font used by TextViewer.

@module koplugin.SVyakarana.richviewer
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local BottomContainer = require("ui/widget/container/bottomcontainer")
local Button = require("ui/widget/button")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local util = require("util")
local _ = require("gettext")

local Screen = Device.screen

local M = {}

--============================== Markdown -> HTML =========================--

local function escapeHtml(s)
    s = s:gsub("&", "&amp;")
    s = s:gsub("<", "&lt;")
    s = s:gsub(">", "&gt;")
    return s
end

-- Applies inline formatting (bold/italic/inline-code) to text that has
-- ALREADY been HTML-escaped. Lua's "-" quantifier is non-greedy, which is
-- what we want for "**a** and **b**" style repeated spans.
local function applyInline(s)
    s = s:gsub("%*%*(.-)%*%*", "<b>%1</b>")
    s = s:gsub("__(.-)__", "<b>%1</b>")
    s = s:gsub("%*(.-)%*", "<i>%1</i>")
    -- Single-underscore italics only between word boundaries, to avoid
    -- mangling_things_like_this that aren't meant as italics.
    s = s:gsub("(%f[%w_])_(.-)_(%f[^%w_])", "%1<i>%2</i>%3")
    s = s:gsub("`(.-)`", "<code>%1</code>")
    return s
end

-- Converts a limited, pragmatic subset of Markdown to an HTML body string:
-- headers, bold, italic, inline code, bullet/numbered lists, blockquotes,
-- horizontal rules, and paragraphs. Not a full CommonMark implementation,
-- but covers what LLM-style analysis output typically contains.
function M.markdownToHtml(text)
    text = text or ""
    text = text:gsub("\r\n", "\n"):gsub("\r", "\n")

    local out = {}
    local para_lines = {}
    local list_stack = nil -- "ul" or "ol", currently open list tag

    local function flushParagraph()
        if #para_lines > 0 then
            table.insert(out, "<p>" .. table.concat(para_lines, "<br/>") .. "</p>")
            para_lines = {}
        end
    end
    local function closeList()
        if list_stack then
            table.insert(out, "</" .. list_stack .. ">")
            list_stack = nil
        end
    end

    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        local trimmed = line:match("^%s*(.-)%s*$")

        if trimmed == "" then
            flushParagraph()
            closeList()

        elseif trimmed:match("^%-%-%-+$") or trimmed:match("^%*%*%*+$") or trimmed:match("^___+$") then
            flushParagraph()
            closeList()
            table.insert(out, "<hr/>")

        elseif trimmed:match("^#+%s") or trimmed:match("^#+$") then
            flushParagraph()
            closeList()
            local hashes, content = trimmed:match("^(#+)%s*(.*)$")
            local level = math.min(#hashes, 6)
            content = applyInline(escapeHtml(content))
            table.insert(out, ("<h%d>%s</h%d>"):format(level, content, level))

        elseif trimmed:match("^>%s?") then
            flushParagraph()
            closeList()
            local content = trimmed:gsub("^>%s?", "")
            content = applyInline(escapeHtml(content))
            table.insert(out, "<blockquote>" .. content .. "</blockquote>")

        elseif trimmed:match("^[%-%*%+]%s+") then
            flushParagraph()
            if list_stack ~= "ul" then
                closeList()
                table.insert(out, "<ul>")
                list_stack = "ul"
            end
            local content = trimmed:gsub("^[%-%*%+]%s+", "")
            content = applyInline(escapeHtml(content))
            table.insert(out, "<li>" .. content .. "</li>")

        elseif trimmed:match("^%d+%.%s+") then
            flushParagraph()
            if list_stack ~= "ol" then
                closeList()
                table.insert(out, "<ol>")
                list_stack = "ol"
            end
            local content = trimmed:gsub("^%d+%.%s+", "")
            content = applyInline(escapeHtml(content))
            table.insert(out, "<li>" .. content .. "</li>")

        else
            closeList()
            table.insert(para_lines, applyInline(escapeHtml(trimmed)))
        end
    end
    flushParagraph()
    closeList()

    return table.concat(out, "\n")
end

-- Companion function for the "Copy result" button: strips Markdown markup
-- down to plain text (rather than copying raw "**...**" or HTML tags).
function M.markdownToPlain(text)
    text = text or ""
    text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    local lines = {}
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        local trimmed = line:match("^%s*(.-)%s*$")
        trimmed = trimmed:gsub("^#+%s*", "")
        trimmed = trimmed:gsub("^>%s?", "")
        trimmed = trimmed:gsub("^[%-%*%+]%s+", "\226\128\162 ") -- "• "
        trimmed = trimmed:gsub("^(%d+%.)%s+", "%1 ")
        trimmed = trimmed:gsub("%*%*(.-)%*%*", "%1")
        trimmed = trimmed:gsub("__(.-)__", "%1")
        trimmed = trimmed:gsub("%*(.-)%*", "%1")
        trimmed = trimmed:gsub("`(.-)`", "%1")
        table.insert(lines, trimmed)
    end
    return table.concat(lines, "\n")
end

--============================== CSS ========================================--

-- Kept intentionally simple: MuPDF's CSS support is basic (no
-- text-decoration, limited selectors), see koreader's own
-- htmlboxwidget/footnotewidget for precedent.
local CSS_TEMPLATE = [[
body {
    margin: 0;
    padding: 0;
    font-family: '%1';
    line-height: 1.35;
}
h1, h2, h3, h4, h5, h6 { margin: 0.5em 0 0.25em 0; font-weight: bold; }
p { margin: 0 0 0.6em 0; }
ul, ol { margin: 0 0 0.6em 0; padding-left: 1.3em; }
li { margin: 0 0 0.25em 0; }
blockquote {
    margin: 0 0 0.6em 0.6em;
    padding-left: 0.6em;
    border-left: 2px solid #888888;
    font-style: italic;
}
code { font-family: monospace; }
hr { border: none; border-top: 1px solid #888888; margin: 0.8em 0; }
b { font-weight: bold; }
i { font-style: italic; }
]]

--============================== Viewer widget ==============================--

-- A near-fullscreen HTML result viewer with a Copy and a Close button.
-- Modeled on koreader's own ui/widget/footnotewidget.lua (same
-- ScrollHtmlWidget backend), but sized for a full result page instead of a
-- small bottom popup, and with an explicit button row instead of
-- tap-outside-to-close (since the panel covers most of the screen).
local RichResultViewer = InputContainer:extend{
    title = nil,
    html_body = nil,
    plain_text = nil, -- used for the Copy button
    font_face = "Noto Sans",
}

function RichResultViewer:init()
    self.width = Screen:getWidth()
    self.height = Screen:getHeight()

    if Device:hasKeys() then
        self.key_events = { Close = { { "Back" }, doc = "cancel" } }
    end

    -- MuPDF quirk workarounds, same as koreader's own footnotewidget.lua:
    -- normalize <br> variants, and defuse id= attributes (we don't need
    -- in-page navigation, and MuPDF adds unwanted spacing around them).
    local html = self.html_body or ""
    html = html:gsub([[<br[^>]*>]], [[<br/>]])
    html = html:gsub([[(<[^>]* )[iI][dD]=]], [[%1disabledID=]])

    local font_size = Screen:scaleBySize(20)
    local doc_margin = Screen:scaleBySize(16)

    local css = CSS_TEMPLATE:gsub("%%1", self.font_face)

    local top_border_size = Size.line.thick
    local padding_top = Size.padding.large
    local padding_bottom = Size.padding.large
    local button_row_height = Screen:scaleBySize(60)

    local scroll_bar_width = Screen:scaleBySize(10)
    local padding_right = scroll_bar_width
    local text_scroll_span = math.max(doc_margin - scroll_bar_width, Screen:scaleBySize(4))

    local htmlwidget_width = self.width - doc_margin - padding_right
    local htmlwidget_height = self.height - top_border_size - padding_top - padding_bottom
        - button_row_height - Size.line.thin - doc_margin

    -- Bake the title into the document itself (as a heading) instead of a
    -- separate title-bar widget, to keep this widget self-contained.
    local title_html = ""
    if self.title and self.title ~= "" then
        title_html = "<h2>" .. escapeHtml(self.title) .. "</h2>"
    end

    self.htmlwidget = ScrollHtmlWidget:new{
        html_body = title_html .. html,
        css = css,
        default_font_size = font_size,
        width = htmlwidget_width,
        height = htmlwidget_height,
        scroll_bar_width = scroll_bar_width,
        text_scroll_span = text_scroll_span,
        dialog = self,
    }

    local close_button = Button:new{
        text = _("Close"),
        callback = function() self:onClose() end,
    }

    local buttons_row = { close_button }
    if Device:hasClipboard() then
        local copy_button = Button:new{
            text = _("Copy result"),
            callback = function()
                Device.input.setClipboardText(self.plain_text or "")
            end,
        }
        buttons_row = { copy_button, HorizontalSpan:new{ width = Screen:scaleBySize(20) }, close_button }
    end

    local vgroup = VerticalGroup:new{
        LineWidget:new{
            dimen = Geom:new{ w = self.width, h = top_border_size },
        },
        VerticalSpan:new{ width = padding_top },
        HorizontalGroup:new{
            HorizontalSpan:new{ width = math.floor(doc_margin / 2) },
            self.htmlwidget,
            HorizontalSpan:new{ width = padding_right },
        },
        VerticalSpan:new{ width = padding_top },
        LineWidget:new{
            dimen = Geom:new{ w = self.width, h = Size.line.thin },
        },
        VerticalSpan:new{ width = padding_top },
        HorizontalGroup:new(buttons_row),
        VerticalSpan:new{ width = padding_bottom },
    }

    self.container = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        margin = 0,
        padding = 0,
        vgroup,
    }
    self[1] = BottomContainer:new{
        dimen = Screen:getSize(),
        self.container,
    }
end

function RichResultViewer:onShow()
    UIManager:setDirty(self, function()
        return "ui", self.container.dimen
    end)
    return true
end

function RichResultViewer:onCloseWidget()
    UIManager:setDirty(nil, function()
        return "partial", self.container.dimen
    end)
    return true
end

function RichResultViewer:onClose()
    UIManager:close(self)
    return true
end

--============================== Public entry point =========================--

-- Shows `text` (Markdown from Dharmamitra) as a rich, near-fullscreen
-- result page. Wrapped by callers in a pcall so that any unexpected runtime
-- issue (e.g. a KOReader version where an internal widget API differs)
-- falls back to the plain-text viewer rather than losing the result.
function M.show(title, text)
    local safe_text = util.fixUtf8(text or "", "")
    local html = M.markdownToHtml(safe_text)
    local plain = M.markdownToPlain(safe_text)
    UIManager:show(RichResultViewer:new{
        title = title,
        html_body = html,
        plain_text = plain,
    })
end

return M
