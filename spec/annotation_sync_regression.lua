-- Run from a KOReader folder: ./luajit <plugin>/spec/annotation_sync_regression.lua <plugin>
-- Real KOReader reader, database and sidecar files, fake Zotero server.
require("setupkoenv")
local ffi = require("ffi")
ffi.cdef("int setenv(const char *name, const char *value, int overwrite);")
ffi.C.setenv("SDL_VIDEODRIVER", "dummy", 1)
local plugin = arg[1]
package.path = plugin .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open("/tmp/zotero-test-settings.lua")
require("logger"):setLevel(require("logger").levels.err)
local JSON = require("json")
local DocSettings = require("docsettings")

local server = { version = 10, requests = 0, items = {}, deleted = {}, posts = {}, offline = false }
function server.put(key, data)
    server.version = server.version + 1
    server.items[key] = { key = key, version = server.version, data = data }
    return server.items[key]
end
package.loaded["ssl.https"] = { request = function(req)
    server.requests = server.requests + 1
    local headers = { ["last-modified-version"] = server.version, ["total-results"] = "0" }
    local function reply(code, body)
        if req.sink and body then req.sink(JSON.encode(body)) end
        return 1, code, headers
    end
    local since = tonumber(req.url:match("since=(%d+)"))
    local condition = tonumber(req.headers["If-Unmodified-Since-Version"])
    if req.method == "POST" then
        if server.reject_posts then return reply(server.reject_posts) end
        if condition and condition < server.version then return reply(412) end
        local body = {}
        for chunk in req.source do table.insert(body, chunk) end
        local items = JSON.decode(table.concat(body))
        table.insert(server.posts, #items)
        if #items > 50 then return reply(413) end
        local successful = {}
        for i, data in ipairs(items) do
            successful[tostring(i - 1)] = server.put(("NEW%05d"):format(server.version), data)
        end
        headers["last-modified-version"] = server.version
        return reply(200, { successful = successful, unchanged = {}, failed = {} })
    elseif req.method == "DELETE" then
        if server.reject_deletes then return reply(server.reject_deletes) end
        local key = req.url:match("/items/(%w+)$")
        if server.items[key].version > condition then return reply(412) end
        server.items[key] = nil
        server.version = server.version + 1
        headers["last-modified-version"] = server.version
        return reply(204)
    elseif server.offline then
        return nil, "timeout"
    elseif req.url:find("/keys/current") then
        return reply(200, { userID = 1, username = "o'test", access = { user = { write = true, notes = true } } })
    elseif req.url:find("/deleted") then
        return reply(200, { items = server.deleted, collections = {} })
    end
    local changed = {}
    if req.url:find("/items%?") then
        for _, item in pairs(server.items) do
            if item.version > since then table.insert(changed, item) end
        end
    end
    headers["total-results"] = tostring(#changed)
    return reply(200, changed)
end }

require("document/canvascontext"):init(require("device"))
local ReaderUI = require("apps/reader/readerui")
require("logger"):setLevel(require("logger").levels.err)

local Annotations = require("annotations")
Annotations.getPageDimensions = function()
    return { { width = 600, height = 800, bbox_x0 = 0, bbox_y0 = 0, bbox_x1 = 600, bbox_y1 = 800, bbox_width = 600, bbox_height = 800 } }
end
local API = require("zoteroapi")
local dir = "/tmp/zotero-test"
os.execute("rm -rf " .. dir .. " && mkdir -p " .. dir .. "/storage/PAPER")
local pdf = dir .. "/storage/PAPER/paper.pdf"
local function writePdf(path, pages)
    local f = io.open(path, "w")
    f:write("%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n",
        ("2 0 obj<</Type/Pages/Kids[%s]/Count %d>>endobj\n"):format(("3 0 R "):rep(pages or 1), pages or 1),
        "3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 600 800]>>endobj\ntrailer<</Root 1 0 R>>\n")
    f:close()
end
writePdf(pdf)
API.init(dir)
API.settings:saveSetting("user_id", "1")
API.settings:saveSetting("api_key", "test")
local batchDownload = API.batchDownload
API.batchDownload = function() return 0, {} end

-- Let KOReader load this plugin, and one of its own that stops the DocSettingsLoad event
local UIManager = require("ui/uimanager")
local PluginLoader = require("pluginloader")
local zotero = dofile(plugin .. "/main.lua")
zotero.path, zotero.initAPI = plugin, function() end
-- It also replaces the settings of new papers in this folder, with defaults copied from another paper.
G_reader_settings:saveSetting("home_dir", "/tmp")
local defaults = io.open(require("datastorage"):getSettingsDir() .. "/directory_defaults.lua", "w")
defaults:write('return { ["' .. dir .. '/storage/TWEAKED"] = { zoteroLibVersion = 999999, highlight_write_into_pdf = true, kopt_font_size = 7,',
    ' annotations = { { page = 1, text = "from another paper", drawer = "lighten", datetime = "2026-10-11 15:00:00" } } } }')
defaults:close()
local docsettingtweak = dofile("plugins/docsettingtweak.koplugin/main.lua")
docsettingtweak.path = "plugins/docsettingtweak.koplugin"
PluginLoader.enabled_plugins, PluginLoader.disabled_plugins, PluginLoader.loaded_plugins = { docsettingtweak, zotero }, {}, {}
local function open(file)
    ReaderUI:doShowReader(file or pdf)
    return ReaderUI.instance
end
local function close(file)
    ReaderUI.instance:onClose()
    os.execute(("touch -d '+5 seconds' '%s'"):format(DocSettings:findSidecarFile(file or pdf)))
end
local function openFromBrowser(key)
    if not ReaderUI.instance then open(dir .. "/storage-other.pdf") end
    ReaderUI.instance.zotero.browser:openAttachment(key)
    UIManager:_checkTasks()
    UIManager:_checkTasks()
    return ReaderUI.instance
end
local function find(annotations, text)
    for i, annotation in ipairs(annotations) do
        if annotation.text == text then return annotation, i end
    end
end
local function saved(text, file) return find(DocSettings:open(file or pdf):readSetting("annotations", {}), text) end

local function sync() return API.syncAllItems() end
local function openPaper() API.attachItemAnnotations(API.getItem("PAPER")) end
local function edit(change, file)
    file = file or pdf
    local doc = DocSettings:open(file)
    local annotations = doc:readSetting("annotations", {})
    change(annotations)
    doc:flush()
    -- Sync only looks at papers changed after the last sync, with a resolution of one second.
    os.execute(("touch -d '+5 seconds' '%s'"):format(DocSettings:findSidecarFile(file)))
end
local function highlight(text)
    return { drawer = "lighten", color = "yellow", text = text, datetime = "2026-10-11 15:00:00", page = 1, pageno = 1,
        pos0 = { x = 10, y = 20, page = 1 }, pos1 = { x = 40, y = 25, page = 1 }, pboxes = { { x = 10, y = 20, w = 30, h = 5 } } }
end
local function fromComputer(key, parent)
    server.put(key, { itemType = "annotation", annotationType = "highlight", parentItem = parent or "PAPER", annotationText = key,
        annotationColor = "#ffd400", annotationPageLabel = "1", annotationSortIndex = "00000|000000|00000",
        annotationPosition = '{"pageIndex":0,"rects":[[10,10,20,20]]}', dateModified = "2026-10-11T07:00:00Z", tags = {} })
end
local function onServer(text)
    local n = 0
    for _, item in pairs(server.items) do
        if item.data.annotationText == text then n = n + 1 end
    end
    return n
end

local failures = 0
local function check(name, ok, detail)
    print((ok and "ok: " or "FAIL: ") .. name .. (ok and "" or " (" .. tostring(detail) .. ")"))
    if not ok then failures = failures + 1 end
end

server.put("PAPER", { itemType = "attachment", linkMode = "imported_file", contentType = "application/pdf", filename = "paper.pdf", collections = {}, tags = {} })
fromComputer("OLDCOMP1")
sync()
API.setAttachmentVersionByKey("PAPER", 1)
openPaper()

fromComputer("COMPUTER")
edit(function(a) table.insert(a, highlight("kobo")) end)
local e = sync()
check("uploads when the library changed elsewhere", onServer("kobo") == 1, e)

edit(function(a) table.insert(a, highlight("kobo 2")) end)
e = sync()
check("keeps a highlight the Kobo has not shown yet", onServer("COMPUTER") == 1, e)

openPaper()
edit(function(a) for i = #a, 1, -1 do if a[i].text == "COMPUTER" or a[i].text == "kobo" then table.remove(a, i) end end end)
e = sync()
check("deletes highlights erased on the Kobo", onServer("COMPUTER") == 0 and onServer("kobo") == 0, e)
check("deletes nothing else", onServer("OLDCOMP1") == 1 and onServer("kobo 2") == 1)

server.posts = {}
edit(function(a) for i = 1, 120 do table.insert(a, highlight("many " .. i)) end end)
e = sync()
local once = true
for i = 1, 120 do once = once and onServer("many " .. i) == 1 end
check("uploads 120 highlights once each, 50 at a time", once and table.concat(server.posts, ",") == "50,50,20",
    table.concat(server.posts, ",") .. " " .. tostring(e))

server.reject_posts = 403
edit(function(a) table.insert(a, highlight("rejected")) end)
e = sync()
server.reject_posts = nil
check("shows why an upload failed", e and e:find("403"), e)

fromComputer("DROPOUT1")
edit(function(a) table.insert(a, highlight("before dropout")); table.remove(a, #a - 2) end)
local fetch = API.fetchZoteroCollections
API.fetchZoteroCollections = function() return nil, "timeout" end
sync()
API.fetchZoteroCollections = fetch
API.closeDB()
sync()
check("a dropped connection loses no changes from the computer", API.getItem("DROPOUT1") ~= nil)

-- An existing database from before the plugin kept track.
API.db:exec("DROP TABLE IF EXISTS annotationsOnDevice")
API.closeDB()
API.openDB()
edit(function(a) for i = #a, 1, -1 do if a[i].text == "kobo 2" then table.remove(a, i) end end end)
e = sync()
check("after upgrading, erasing an older highlight still deletes it", onServer("kobo 2") == 0, e)
check("after upgrading, unseen highlights are kept", onServer("DROPOUT1") == 1)

local sidecar = DocSettings:findSidecarFile(pdf)
os.remove(sidecar)
os.remove(sidecar .. ".old")
edit(function(a) table.insert(a, highlight("after reset")) end)
sync()
check("resetting a paper deletes nothing", onServer("OLDCOMP1") == 1 and onServer("many 1") == 1)

local cwd = require("libs/libkoreader-lfs").currentdir()
local relative_dir = cwd:gsub("[^/]+", ".."):sub(2) .. dir
edit(function(a) table.insert(a, highlight("open book")) end)
for _, case in ipairs({ { dir, pdf }, { dir, relative_dir .. "/storage/PAPER/paper.pdf" }, { relative_dir, pdf } }) do
    API.storage_dir = case[1] .. "/storage"
    ReaderUI.instance = { document = { file = case[2] } }
    local version = API.getUserLibraryVersion()
    e = API.syncAllItems(nil, true)
    check("refuses to sync or reset with " .. case[2] .. " open in " .. case[1],
        e and e:find("close it") and onServer("open book") == 0 and API.getUserLibraryVersion() == version, e)
end
API.storage_dir = dir .. "/storage"

writePdf(dir .. "/storage-other.pdf")
ReaderUI.instance.document.file = dir .. "/storage-other.pdf"
e = sync()
check("syncs while another book is open", e == nil and onServer("open book") == 1, e)
ReaderUI.instance = nil
check("no file is open when no book is open", not API.isFileOpen(nil) and not API.isFileOpen(pdf))

API.addOfflineCollection("/")
API.batchDownload = batchDownload
local downloads = 0
API.downloadAndGetPath = function() downloads = downloads + 1 end
e = API.syncAllItems(function(msg)
    if msg:find("Downloading") then ReaderUI.instance = { document = { file = pdf } } end
end)
check("stops before downloads when a Zotero book is opened during sync", downloads == 0 and e and e:find("close it"), downloads .. " " .. tostring(e))
ReaderUI.instance = nil
e = sync()
check("the next sync downloads the rest", downloads == 1 and e == nil, downloads .. " " .. tostring(e))

-- Opening a paper, however it is opened
local fakePageDimensions = Annotations.getPageDimensions
Annotations.getPageDimensions = dofile(plugin .. "/annotations.lua").getPageDimensions
openPaper()
fromComputer("HISTORY1")
sync()
local requests = server.requests
server.offline = true
local reader = open(relative_dir .. "/storage/PAPER/paper.pdf")
check("opening a paper from History shows new highlights", find(reader.annotation.annotations, "HISTORY1"))
check("opening a paper from History turns off writing into the PDF", reader.highlight.highlight_write_into_pdf == false)
check("opening a paper works offline", server.requests == requests, server.requests - requests)
server.offline = false
table.remove(reader.annotation.annotations, select(2, find(reader.annotation.annotations, "HISTORY1")))
table.insert(reader.annotation.annotations, highlight("drawn in reader"))
close()
e = sync()
check("erasing a highlight shown from History deletes it in Zotero", onServer("HISTORY1") == 0 and onServer("drawn in reader") == 1, e)

reader = open()
table.insert(reader.annotation.annotations, highlight("not saved yet"))
fromComputer("SAMEOPEN")
API.fetchZoteroItems(API.getUserLibraryVersion())
API.setUserLibraryVersion(server.version)
reader = openFromBrowser("PAPER")
check("opening the open paper from the browser keeps new highlights", find(reader.annotation.annotations, "not saved yet"))
check("opening the open paper from the browser shows new highlights", find(reader.annotation.annotations, "SAMEOPEN"))
close()
e = sync()
check("opening the open paper from the browser deletes nothing in Zotero", onServer("SAMEOPEN") == 1 and onServer("not saved yet") == 1, e)

-- Highlights with a Zotero key that Zotero doesn't have, without anyone having deleted them there
edit(function(a)
    local lost = highlight("only on the Kobo")
    lost.zoteroKey, lost.zoteroVersion = "LOSTKEY1", 5
    table.insert(a, lost)
end)
fromComputer("DELETED1")
fromComputer("DELETED2")
sync()
reader = openFromBrowser("PAPER")
find(reader.annotation.annotations, "DELETED2").note = "written on the Kobo"
find(reader.annotation.annotations, "DELETED2").datetime_updated = "2027-01-01 10:00:00"
find(reader.annotation.annotations, "OLDCOMP1").note = "written on the Kobo"
find(reader.annotation.annotations, "OLDCOMP1").datetime_updated = "2027-01-01 10:00:00"
close()
check("the sidecar has the highlights from the computer", saved("DELETED1") and saved("DELETED2"))
server.items.DELETED1, server.items.DELETED2, server.deleted = nil, nil, { "DELETED1", "DELETED2" }
fromComputer("OLDCOMP1")
sync()
server.deleted = {}
reader = openFromBrowser("PAPER")
check("a highlight that exists only on the Kobo stays", find(reader.annotation.annotations, "only on the Kobo"))
check("a highlight deleted in Zotero disappears", not find(reader.annotation.annotations, "DELETED1"))
check("a highlight edited on the Kobo stays when deleted in Zotero", find(reader.annotation.annotations, "DELETED2"))
local edited = find(reader.annotation.annotations, "OLDCOMP1")
check("a note written on the Kobo is not overwritten", edited and edited.note == "written on the Kobo")
close()

-- The Kobo dies before the new highlights are in the sidecar file
fromComputer("POWEROFF")
sync()
local flush = DocSettings.flush
DocSettings.flush = function() end
open()
close()
DocSettings.flush = flush
edit(function() end)
e = sync()
check("losing power while opening a paper deletes nothing in Zotero", onServer("POWEROFF") == 1, e)

fromComputer("ERASED")
sync()
reader = open()
table.remove(reader.annotation.annotations, select(2, find(reader.annotation.annotations, "ERASED")))
close()
server.put("UNRELATED", { itemType = "book", collections = {}, tags = {} })
server.reject_deletes = 500
sync()
server.reject_deletes = nil
reader = open()
check("an erased highlight stays erased when Zotero could not delete it yet", not find(reader.annotation.annotations, "ERASED"))
close()
e = sync()
check("the next sync deletes it", onServer("ERASED") == 0, e)

fromComputer("LINKED")
sync()
os.execute(("ln -s '%s' '%s'"):format(pdf, dir .. "/link.pdf"))
open(dir .. "/link.pdf")
close(dir .. "/link.pdf")
edit(function() end)
e = sync()
check("opening a paper through a link deletes nothing in Zotero", onServer("LINKED") == 1, e)

local solo = dir .. "/storage/SOLO/solo.pdf"
os.execute("mkdir -p " .. dir .. "/storage/SOLO")
writePdf(solo)
server.put("SOLO", { itemType = "attachment", linkMode = "imported_file", contentType = "application/pdf", filename = "solo.pdf", collections = {}, tags = {} })
fromComputer("ONLYONE", "SOLO")
sync()
API.setAttachmentVersionByKey("SOLO", 1)
open(solo)
close(solo)
server.items.ONLYONE, server.deleted = nil, { "ONLYONE" }
server.put("UNRELATED", { itemType = "book", collections = {}, tags = {} })
sync()
server.deleted = {}
reader = open(solo)
check("the last highlight of a paper disappears when deleted in Zotero", not find(reader.annotation.annotations, "ONLYONE"))
close(solo)

fromComputer("RESETONE", "SOLO")
sync()
open(solo)
close(solo)
os.remove(DocSettings:findSidecarFile(solo))
API.scanStorage()
API.checkAttachmentStatus("SOLO")
edit(function(a) table.insert(a, highlight("after a reset")) end, solo)
e = sync()
check("looking at a paper that was reset does not delete its highlights from Zotero", onServer("RESETONE") == 1, e)

-- The PDF got a second page in Zotero, with a highlight on it
server.put("SOLO", server.items.SOLO.data)
fromComputer("PAGETWO", "SOLO")
server.items.PAGETWO.data.annotationPosition = '{"pageIndex":1,"rects":[[10,10,20,20]]}'
sync()
open(solo)
close(solo)
local https = package.loaded["ssl.https"]
local request = https.request
https.request = function(req)
    if not req.url:find("/file$") then return request(req) end
    writePdf(dir .. "/two-pages.pdf", 2)
    req.sink(io.open(dir .. "/two-pages.pdf"):read("*a"))
    req.sink(nil)
    return 1, 200, {}
end
local _, download_error = API.downloadAttachment(API.getItem("SOLO"))
https.request = request
reader = open(solo)
check("a highlight on a page that only the new file has appears after the download",
    reader.document:getPageCount() == 2 and find(reader.annotation.annotations, "PAGETWO"), download_error)
close(solo)

-- The same paper, reset and with the old file again
writePdf(solo)
os.execute("touch -d '-1 hour' '" .. solo .. "'") -- KOReader caches page sizes by modification time
os.remove(DocSettings:findSidecarFile(solo))
open(solo)
close(solo)
e = sync()
check("a highlight that can't be shown any more is not deleted from Zotero", onServer("PAGETWO") == 1, e)
local DocumentRegistry = require("document/documentregistry")
for _, page in ipairs({ 0, 2 }) do Annotations.getPageDimensions(solo, { [page] = true }) end
check("a missing page does not keep the document open", DocumentRegistry:getReferenceCount(solo) == nil)

os.remove(DocSettings:findSidecarFile(solo))
local openDocument = DocumentRegistry.openDocument
DocumentRegistry.openDocument = function() return { is_locked = true, getPageCount = function() return 0 end, close = function() end } end
API.attachItemAnnotations(API.getItem("SOLO"))
DocumentRegistry.openDocument = openDocument
reader = open(solo)
check("highlights of a PDF with a password appear once it is unlocked", find(reader.annotation.annotations, "RESETONE"))
close(solo)

local tweaked = dir .. "/storage/TWEAKED/tweaked.pdf"
os.execute("mkdir -p " .. dir .. "/storage/TWEAKED")
writePdf(tweaked)
server.put("TWEAKED", { itemType = "attachment", linkMode = "imported_file", contentType = "application/pdf", filename = "tweaked.pdf", collections = {}, tags = {} })
fromComputer("TWEAKONE", "TWEAKED")
sync()
API.setAttachmentVersionByKey("TWEAKED", 1)
API.attachItemAnnotations(API.getItem("TWEAKED"))
reader = open(tweaked)
check("defaults for a folder don't replace highlights", find(reader.annotation.annotations, "TWEAKONE") and #reader.annotation.annotations == 1
    and reader.highlight.highlight_write_into_pdf == false)
check("other defaults for the folder still work", reader.doc_settings:readSetting("kopt_font_size") == 7)
close(tweaked)
e = sync()
check("defaults for a folder delete nothing in Zotero", onServer("TWEAKONE") == 1 and onServer("from another paper") == 0, e)

-- Another instance of the plugin for a book that is already open must not touch its settings
reader = open(tweaked)
fromComputer("LATER", "TWEAKED")
API.fetchZoteroItems(API.getUserLibraryVersion())
API.setUserLibraryVersion(server.version)
zotero:new{ ui = reader, document = reader.document }
close(tweaked)
e = sync()
check("loading the plugin again for an open book deletes nothing in Zotero", onServer("LATER") == 1, e)

local getPageDimensions = Annotations.getPageDimensions
Annotations.getPageDimensions = function() error("broken page") end
reader = open()
check("a paper still opens when attaching fails", reader and find(reader.annotation.annotations, "only on the Kobo"))
close()
Annotations.getPageDimensions = getPageDimensions

server.put("PAPER", server.items.PAPER.data)
sync()
open()
check("the file is not downloaded while it is open", select(2, API.downloadAttachment(API.getItem("PAPER"))) == "This book is open. Please close it first.")
close()
check("a new version of the file is still downloaded after opening the old one", select(2, API.checkAttachmentStatus("PAPER")) == 1)

os.execute("mkdir -p " .. dir .. "/storage/OLDSTYLE")
local old_pdf = dir .. "/storage/OLDSTYLE/old.pdf"
writePdf(old_pdf)
server.put("OLDSTYLE", { itemType = "attachment", contentType = "application/pdf", filename = "old.pdf", collections = {}, tags = {} })
fromComputer("FOROLD", "OLDSTYLE")
sync()
local old_settings = DocSettings:open(old_pdf)
local position = { x = 10, y = 20, page = 1 }
old_settings:saveSetting("bookmarks", { { page = 1, highlighted = true, datetime = "2023-01-01 10:00:00", notes = "old format", pos0 = position, pos1 = position } })
old_settings:saveSetting("highlight", { { { drawer = "lighten", datetime = "2023-01-01 10:00:00", text = "old format", pos0 = position, pos1 = position } } })
old_settings:saveSetting("highlights_imported", true)
old_settings:flush()
open(old_pdf)
close(old_pdf)
reader = open(old_pdf)
check("highlights in KOReader's old format are converted, then Zotero's are added",
    find(reader.annotation.annotations, "old format") and find(reader.annotation.annotations, "FOROLD"))
close(old_pdf)

for _, file in ipairs({ dir .. "/storage-other.pdf", dir .. "/storage/PAPER/other.pdf" }) do
    writePdf(file)
    reader = open(file)
    check("leaves " .. file .. " alone", #reader.annotation.annotations == 0 and reader.doc_settings:hasNot("zoteroLibVersion")
        and reader.doc_settings:hasNot("highlight_write_into_pdf"))
    reader:onClose()
end

Annotations.getPageDimensions = fakePageDimensions

local epub = dir .. "/storage/EBOOK/book.epub"
os.execute("mkdir -p " .. dir .. "/storage/EBOOK && touch " .. epub)
server.put("EBOOK", { itemType = "attachment", contentType = "application/epub+zip", filename = "book.epub", collections = {}, tags = {} })
fromComputer("EPUBNOTE", "EBOOK")
sync()
API.setAttachmentVersionByKey("EBOOK", 1)
API.rememberAnnotations({ { zoteroKey = "EPUBNOTE" } })
edit(function(a) table.insert(a, highlight("epub")) end, epub)
local doc = DocSettings:open(epub)
doc:saveSetting("zoteroLibVersion", 1)
doc:flush()
os.execute(("touch -d '+5 seconds' '%s'"):format(DocSettings:findSidecarFile(epub)))
e = sync()
check("leaves EPUB highlights alone", e == nil and onServer("epub") == 0 and onServer("EPUBNOTE") == 1
    and #DocSettings:open(epub):readSetting("annotations") == 1, e)

os.exit(failures == 0 and 0 or 1)
