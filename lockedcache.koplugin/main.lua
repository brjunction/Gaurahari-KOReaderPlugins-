--[[--
Permanent Cache plugin for KOReader.

PROBLEM
    KOReader (via crengine) has to fully parse+render a reflowable document
    (EPUB/FB2/MOBI/etc.) before it can display it. For large files this can
    take minutes. The render result is written to a cache file under
    <koreader_data_dir>/cache/cr3cache/ so the *next* open is fast -- but
    crengine's own cache cleaner will delete old cache files once the
    cache folder passes the size limit (default 64MB, see
    "cre_disk_cache_max_size" in G_reader_settings), so a rarely-opened big
    book eventually loses its fast-loading cache again.

WHY THIS DOES NOT CALL initCache() PER BOOK
    A commonly repeated idea (including in an earlier draft of this spec)
    is to call an "initCache(path, size)" method on the *document* every
    time a locked book is opened, pointing it at a private folder. That
    method does not exist on document instances. The real API is
    `cre.initCache(path, max_mem_size, compress, storage_factor)` -- a
    MODULE-LEVEL call made exactly ONCE per process, when the CRE engine
    is first spun up (see frontend/document/credocument.lua). It is not
    meant to be re-invoked while the app is running, and doing so is
    exactly the kind of repeated engine re-init that the KOReader
    developers have flagged as leak-prone. So this plugin never touches
    cre.initCache at all.

WHAT THIS PLUGIN ACTUALLY DOES INSTEAD
    It leaves crengine's single shared cache folder alone, and instead
    treats the on-disk cache file for a "locked" book like a backup:

      * On CLOSE of a locked book, it copies whichever cache files were
        touched during this session out of cr3cache/ into a private,
        never-auto-cleaned folder (.koreader/locked_cache/<key>/).
      * On OPEN of any book (hooked once, globally, via
        DocumentRegistry.openDocument), if that book is flagged as
        locked and its cache file is missing from cr3cache/ (i.e. the
        cleaner deleted it, or you're on a fresh cache folder), the
        backup copy is restored into cr3cache/ *before* the document is
        opened, so crengine finds it already there and loads fast.

    This is a pure filesystem operation. It never re-initializes the
    render engine mid-session, so there is no re-init/leak risk. The
    trade-off: the plugin does not know crengine's internal cache-file
    hashing scheme, so instead of predicting the exact filename it
    fingerprints "whatever changed in cr3cache/ during this session" --
    reliable in practice because only the book you have open is being
    rendered into that folder at the time.

    The "lock" flag itself is stored the standard KOReader way, in the
    book's own docsettings (the .sdr/metadata.lua file next to the book),
    via doc_settings:saveSetting()/readSetting() -- so it travels with the
    book if you back up or sync your .sdr folders.
--]]--

local DataStorage = require("datastorage")
local DocSettings = require("docsettings")
local DocumentRegistry = require("document/documentregistry")
local FFIUtil = require("ffi/util")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local md5 = require("ffi/sha2").md5
local _ = require("gettext")
local T = require("ffi/util").template

local CACHE_DIR = DataStorage:getDataDir() .. "/cache/cr3cache"
local BACKUP_ROOT = DataStorage:getDataDir() .. "/locked_cache"
local SETTING_KEY = "permanent_cache_locked"

-- Only reflowable-document extensions actually use crengine/cr3cache.
local CRENGINE_EXTS = {
    epub = true, fb2 = true, fb3 = true, mobi = true, azw = true,
    azw3 = true, chm = true, doc = true, docx = true, rtf = true,
    txt = true, html = true, htm = true, zip = true,
}

local function isCrengineDoc(file)
    local ext = file and file:match("%.([^./]+)$")
    return ext ~= nil and CRENGINE_EXTS[ext:lower()] == true
end

local function ensureDir(path)
    if lfs.attributes(path, "mode") ~= "directory" then
        util.makePath(path)
    end
end

-- Stable per-book key for the backup folder. We key on absolute path
-- (fast: no need to hash file contents). Caveat documented in README:
-- if you rename/move the book file you'll need to re-lock it once.
local function backupKeyFor(file)
    return md5(file)
end

local function backupDirFor(file)
    return BACKUP_ROOT .. "/" .. backupKeyFor(file)
end

local function listDir(path)
    local files = {}
    if lfs.attributes(path, "mode") ~= "directory" then
        return files
    end
    for name in lfs.dir(path) do
        if name ~= "." and name ~= ".." then
            local full = path .. "/" .. name
            local attr = lfs.attributes(full)
            if attr and attr.mode == "file" then
                files[name] = attr
            end
        end
    end
    return files
end

local function dirSize(path)
    local total = 0
    for _, attr in pairs(listDir(path)) do
        total = total + (attr.size or 0)
    end
    return total
end

local function humanSize(bytes)
    if bytes >= 1024 * 1024 then
        return string.format("%.1f MB", bytes / (1024 * 1024))
    elseif bytes >= 1024 then
        return string.format("%.1f KB", bytes / 1024)
    end
    return string.format("%d B", bytes)
end

local LockedCache = WidgetContainer:extend{
    name = "lockedcache",
    is_doc_only = false,
}

-- Monkey-patch DocumentRegistry.openDocument exactly once per process so
-- restoration happens no matter how the book is opened (file browser,
-- history, search results, etc.). Guarded so re-loading the plugin
-- (e.g. during development) doesn't stack multiple wrappers.
local function patchOpenDocument()
    if DocumentRegistry._locked_cache_patched then
        return
    end
    DocumentRegistry._locked_cache_patched = true
    local orig_openDocument = DocumentRegistry.openDocument
    DocumentRegistry.openDocument = function(self, file, provider)
        local ok, err = pcall(LockedCache.restoreCacheForFile, LockedCache, file)
        if not ok then
            logger.warn("lockedcache: restore failed:", err)
        end
        return orig_openDocument(self, file, provider)
    end
end

function LockedCache:init()
    patchOpenDocument()
    ensureDir(BACKUP_ROOT)
    self.ui.menu:registerToMainMenu(self)
end

--- Returns true/false, reading the flag from the book's own docsettings.
--
-- IMPORTANT: if the book we're asking about is the one currently open in
-- the reader, we must read/write through self.ui.doc_settings -- the same
-- in-memory settings object ReaderUI itself is holding for this session --
-- rather than opening a second, independent DocSettings instance for the
-- same file. ReaderUI flushes its own in-memory copy back to disk when
-- the book closes (to save progress, bookmarks, etc.), and that flush
-- would silently overwrite anything written by a separate instance,
-- which is exactly why a freshly-set lock flag was disappearing.
function LockedCache:isLocked(file)
    if self.ui and self.ui.document and self.ui.document.file == file
       and self.ui.doc_settings then
        return self.ui.doc_settings:readSetting(SETTING_KEY) or false
    end
    local doc_settings = DocSettings:open(file)
    local locked = doc_settings:readSetting(SETTING_KEY) or false
    doc_settings:close()
    return locked
end

function LockedCache:setLocked(file, value)
    if self.ui and self.ui.document and self.ui.document.file == file
       and self.ui.doc_settings then
        self.ui.doc_settings:saveSetting(SETTING_KEY, value)
        -- Flush now too (in addition to ReaderUI's own eventual flush on
        -- close) so the flag is safely on disk even if KOReader crashes
        -- or is killed before a normal close happens.
        self.ui.doc_settings:flush()
        return
    end
    local doc_settings = DocSettings:open(file)
    doc_settings:saveSetting(SETTING_KEY, value)
    doc_settings:flush()
    doc_settings:close()
end

--- Called (via the DocumentRegistry patch) right before any book opens.
-- If the book is locked and its cache is currently missing from
-- cr3cache/, copy the backed-up cache files back in.
function LockedCache:restoreCacheForFile(file)
    if not file or not isCrengineDoc(file) then
        return
    end
    if not self:isLocked(file) then
        return
    end
    local backup_dir = backupDirFor(file)
    local backup_files = listDir(backup_dir)
    if next(backup_files) == nil then
        -- Nothing backed up yet (book has never been closed while locked).
        return
    end
    ensureDir(CACHE_DIR)
    local cache_files = listDir(CACHE_DIR)
    local restored = 0
    for name, attr in pairs(backup_files) do
        local existing = cache_files[name]
        -- Only restore if missing, or the cache cleaner truncated/replaced
        -- it with something older/smaller than our backup.
        if not existing or existing.size ~= attr.size then
            local ok = FFIUtil.copyFile(backup_dir .. "/" .. name, CACHE_DIR .. "/" .. name)
            if ok then
                restored = restored + 1
            else
                logger.warn("lockedcache: failed to restore", name)
            end
        end
    end
    if restored > 0 then
        logger.info("lockedcache: restored", restored, "cache file(s) for", file)
    end
    -- Remember when we handed control back to crengine, so onCloseDocument
    -- knows which cache files in cr3cache/ were touched *this session*.
    self._session_start = os.time() - 2 -- small safety margin for clock skew
end

--- Called when the currently open document is being torn down. If it's
-- locked, snapshot whatever in cr3cache/ was modified since we restored
-- it (or since open, if nothing needed restoring) and copy it into the
-- private backup folder.
function LockedCache:onCloseDocument()
    local file = self.ui and self.ui.document and self.ui.document.file
    if not file or not isCrengineDoc(file) then
        return
    end
    if not self:isLocked(file) then
        return
    end
    local since = self._session_start or (os.time() - 3600)
    local cache_files = listDir(CACHE_DIR)
    local backup_dir = backupDirFor(file)
    ensureDir(backup_dir)
    local saved = 0
    for name, attr in pairs(cache_files) do
        if attr.modification and attr.modification >= since then
            local ok = FFIUtil.copyFile(CACHE_DIR .. "/" .. name, backup_dir .. "/" .. name)
            if ok then
                saved = saved + 1
            else
                logger.warn("lockedcache: failed to back up", name)
            end
        end
    end
    if saved > 0 then
        logger.info("lockedcache: backed up", saved, "cache file(s) for", file)
    end
    self._session_start = nil
    -- Light, one-shot GC nudge on close, as suggested for cache-heavy
    -- sessions. This does not touch the render engine's own cache state.
    collectgarbage("collect")
end

function LockedCache:toggleCurrentBook()
    if not (self.ui and self.ui.document) then
        return
    end
    local file = self.ui.document.file
    local new_state = not self:isLocked(file)
    self:setLocked(file, new_state)
    if new_state then
        UIManager:show(InfoMessage:new{
            text = _("Cache lock enabled.\nThis book's render cache will be backed up when you close it, and restored automatically if KOReader's cache cleaner ever removes it."),
            timeout = 4,
        })
    else
        UIManager:show(InfoMessage:new{
            text = _("Cache lock disabled for this book."),
            timeout = 2,
        })
    end
end

function LockedCache:showStatus()
    local lines = {}
    if self.ui and self.ui.document then
        local file = self.ui.document.file
        local locked = self:isLocked(file)
        table.insert(lines, locked and _("This book: LOCKED") or _("This book: not locked"))
        if locked then
            local size = dirSize(backupDirFor(file))
            table.insert(lines, T(_("Backed-up cache size: %1"), humanSize(size)))
        end
        table.insert(lines, "")
    end
    local total = 0
    local count = 0
    if lfs.attributes(BACKUP_ROOT, "mode") == "directory" then
        for name in lfs.dir(BACKUP_ROOT) do
            if name ~= "." and name ~= ".." then
                count = count + 1
                total = total + dirSize(BACKUP_ROOT .. "/" .. name)
            end
        end
    end
    table.insert(lines, T(_("Locked books: %1"), count))
    table.insert(lines, T(_("Total locked-cache size: %1"), humanSize(total)))
    UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
end

function LockedCache:clearAllLockedCaches()
    UIManager:show(ConfirmBox:new{
        text = _("Delete all backed-up caches? Locked books will re-render from scratch next time they're opened, but the lock flag itself is kept, so they'll be backed up again on next close."),
        ok_text = _("Delete"),
        ok_callback = function()
            if lfs.attributes(BACKUP_ROOT, "mode") == "directory" then
                for name in lfs.dir(BACKUP_ROOT) do
                    if name ~= "." and name ~= ".." then
                        FFIUtil.purgeDir(BACKUP_ROOT .. "/" .. name)
                    end
                end
            end
            UIManager:show(InfoMessage:new{ text = _("Locked caches cleared."), timeout = 2 })
        end,
    })
end

function LockedCache:addToMainMenu(menu_items)
    menu_items.permanent_cache = {
        text = _("Permanent cache"),
        sorting_hint = "tools",
        sub_item_table_func = function()
            local items = {}
            if self.ui and self.ui.document then
                local file = self.ui.document.file
                table.insert(items, {
                    text = _("Lock cache for this book"),
                    checked_func = function() return self:isLocked(file) end,
                    callback = function() self:toggleCurrentBook() end,
                })
            end
            table.insert(items, {
                text = _("Cache status"),
                keep_menu_open = true,
                callback = function() self:showStatus() end,
            })
            table.insert(items, {
                text = _("Clear all locked caches"),
                keep_menu_open = true,
                callback = function() self:clearAllLockedCaches() end,
            })
            return items
        end,
    }
end

return LockedCache
