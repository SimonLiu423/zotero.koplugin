-- Run from a KOReader folder: ./luajit <plugin>/spec/annotation_sync_regression.lua <plugin>
-- Real KOReader database and sidecar files, fake Zotero server.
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

local server = { version = 10, items = {}, posts = {}, offline = false }
function server.put(key, data)
    server.version = server.version + 1
    server.items[key] = { key = key, version = server.version, data = data }
    return server.items[key]
end
package.loaded["ssl.https"] = { request = function(req)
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
    elseif req.url:find("/file$") then
        req.sink(server.file)
        if server.file_error then return nil, server.file_error end
        req.sink(nil)
        return 1, 200, headers
    elseif req.url:find("/deleted") then
        return reply(200, { items = {}, collections = {} })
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
io.open(pdf, "w"):close()
API.init(dir)
API.settings:saveSetting("user_id", "1")
API.settings:saveSetting("api_key", "test")
local batchDownload = API.batchDownload
API.batchDownload = function() return 0, {} end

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

server.put("PAPER", { itemType = "attachment", contentType = "application/pdf", filename = "paper.pdf", collections = {}, tags = {} })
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

io.open(dir .. "/storage-other.pdf", "w"):close()
ReaderUI.instance.document.file = dir .. "/storage-other.pdf"
e = sync()
check("syncs while another book is open", e == nil and onServer("open book") == 1, e)
ReaderUI.instance = nil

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

-- Attachments renamed in Zotero
local lfs = require("libs/libkoreader-lfs")
local ReadHistory = require("readhistory")
local ReadCollection = require("readcollection")
local function read(path)
    local f = io.open(path)
    return f and f:read("*a"), f and f:close()
end
local function write(path, text)
    local f = io.open(path, "w")
    f:write(text)
    f:close()
end
local function rename(key, name)
    server.put(key, { itemType = "attachment", linkMode = "imported_file", contentType = "application/pdf", filename = name, collections = {}, tags = {} })
end
-- A paper with a highlight, handwriting, and a place in History and Favorites
local function newPaper(key)
    local folder = dir .. "/storage/" .. key .. "/"
    rename(key, "old.name.pdf")
    sync()
    os.execute("mkdir -p " .. folder)
    write(folder .. "old.name.pdf", "book")
    API.setAttachmentVersionByKey(key, 1)
    API.attachItemAnnotations(API.getItem(key))
    edit(function(a) table.insert(a, highlight("in " .. key)) end, folder .. "old.name.pdf")
    write(DocSettings:getSidecarDir(folder .. "old.name.pdf") .. "/pencil_strokes.lua", "ink")
    ReadHistory:addItem(folder .. "old.name.pdf")
    ReadCollection:addItem(folder .. "old.name.pdf", "favorites")
    return folder
end
local function isAt(folder, name)
    local file = folder .. name
    local annotations = DocSettings:open(file):readSetting("annotations", {})
    return read(file) == "book" and #annotations == 1 and read(DocSettings:getSidecarDir(file) .. "/pencil_strokes.lua") == "ink"
        and ReadHistory:getIndexByFile(file) ~= nil and ReadCollection:isFileInCollection(file, "favorites")
        and G_reader_settings:readSetting("lastfile") == file
end

for _, location in ipairs({ "doc", "dir" }) do
    G_reader_settings:saveSetting("document_metadata_folder", location)
    local key = "RENAME" .. location:upper()
    local folder = newPaper(key)
    sync()
    rename(key, "new.name.pdf")
    edit(function(a) a[1].note = "changed" end, folder .. "old.name.pdf")
    e = sync()
    check("a renamed file moves with its highlights, ink, History and Favorites (" .. location .. ")", isAt(folder, "new.name.pdf"), e)
    check("nothing is left under the old name (" .. location .. ")", not lfs.attributes(folder .. "old.name.pdf")
        and not lfs.attributes(DocSettings:getSidecarDir(folder .. "old.name.pdf")))
    edit(function(a) table.insert(a, highlight("after " .. key)) end, folder .. "new.name.pdf")
    e = sync()
    check("sync goes on after the rename (" .. location .. ")", onServer("in " .. key) == 1 and onServer("after " .. key) == 1, e)
    edit(function(a) table.remove(a, 1) end, folder .. "new.name.pdf")
    e = sync()
    check("erasing still works after the rename (" .. location .. ")", onServer("in " .. key) == 0 and onServer("after " .. key) == 1, e)
end
G_reader_settings:delSetting("document_metadata_folder")

local folder = newPaper("ISOPEN")
rename("ISOPEN", "new.name.pdf")
API.fetchZoteroItems(API.getUserLibraryVersion())
ReaderUI.instance = { document = { file = folder .. "old.name.pdf" } }
local _, status, open_error = API.checkAttachmentStatus("ISOPEN")
check("a renamed file does not move while it is open", isAt(folder, "old.name.pdf") and not lfs.attributes(folder .. "new.name.pdf"))
check("a second copy is not downloaded while it is open", status == 0 and open_error and open_error:find("close it"), open_error)
ReaderUI.instance = nil
e = sync()
check("it moves once it is closed, and its highlights are uploaded", isAt(folder, "new.name.pdf") and onServer("in ISOPEN") == 1, e)

-- Back to a name that an older copy still has
folder = newPaper("TARGET")
sync()
write(folder .. "new.name.pdf", "other copy")
local function leaveSidecar(file)
    local leftover = DocSettings:open(file)
    leftover:saveSetting("zoteroLibVersion", 1)
    leftover:flush()
    os.execute(("touch -d '+5 seconds' '%s'"):format(DocSettings:findSidecarFile(file)))
end
leaveSidecar(folder .. "new.name.pdf")
rename("TARGET", "new.name.pdf")
sync()
e = sync()
check("an existing file with the new name is not overwritten", isAt(folder, "old.name.pdf") and read(folder .. "new.name.pdf") == "other copy"
    and select(3, API.checkAttachmentStatus("TARGET")) ~= nil)
check("the sidecar of that file deletes nothing in Zotero", onServer("in TARGET") == 1)
check("sync says that there are two copies", e and e:find("already exists"), e)
os.execute("rm -r '" .. folder .. "new.name.pdf' '" .. folder .. "new.name.sdr'")
sync()
check("it moves once the other copy is gone", isAt(folder, "new.name.pdf"))

-- The leftover sidecar is next to the file, the real one in docsettings
folder = newPaper("CROSSED")
G_reader_settings:saveSetting("document_metadata_folder", "dir")
edit(function() end, folder .. "old.name.pdf")
os.execute("rm -r '" .. folder .. "old.name.sdr'")
sync()
G_reader_settings:delSetting("document_metadata_folder")
leaveSidecar(folder .. "new.name.pdf")
rename("CROSSED", "new.name.pdf")
sync()
sync()
check("a leftover sidecar in another location deletes nothing in Zotero", onServer("in CROSSED") == 1 and lfs.attributes(folder .. "old.name.pdf"))
os.execute("rm -r '" .. folder .. "new.name.sdr'")
API.storage_dir = dir .. "//storage"
G_reader_settings:saveSetting("document_metadata_folder", "dir")
e = sync()
API.storage_dir = dir .. "/storage"
check("a double slash in the storage path does not stop the move", e == nil and lfs.attributes(folder .. "new.name.pdf")
    and #DocSettings:open(folder .. "new.name.pdf"):readSetting("annotations", {}) == 1, e)
G_reader_settings:delSetting("document_metadata_folder")

folder = newPaper("TARGETSDR")
os.execute("mkdir -p " .. folder .. "new.name.sdr")
write(folder .. "new.name.sdr/pencil_strokes.lua", "other ink")
sync()
leaveSidecar(folder .. "new.name.pdf")
rename("TARGETSDR", "new.name.pdf")
sync()
e = sync()
check("a leftover sidecar under the new name deletes nothing in Zotero", onServer("in TARGETSDR") == 1)
check("sync says that a file could not be renamed", e and e:find("already exists"), e)
check("no second copy is downloaded when the new name is taken", select(3, API.checkAttachmentStatus("TARGETSDR")) ~= nil)
check("existing ink under the new name is not overwritten", isAt(folder, "old.name.pdf") and read(folder .. "new.name.sdr/pencil_strokes.lua") == "other ink")

folder = newPaper("KNOWN")
sync()
write(folder .. "another.pdf", "another")
rename("KNOWN", "new.name.pdf")
sync()
check("another file in the folder does not matter when the old name is known", isAt(folder, "new.name.pdf") and read(folder .. "another.pdf") == "another")

folder = newPaper("TWOFILES")
write(folder .. "another.pdf", "another")
rename("TWOFILES", "new.name.pdf")
API.fetchZoteroItems(API.getUserLibraryVersion())
API.db:exec("DELETE FROM fileNames") -- as if an older version of the plugin had seen the rename
sync()
check("nothing moves when it is unclear which file was renamed", isAt(folder, "old.name.pdf") and not lfs.attributes(folder .. "new.name.pdf")
    and select(3, API.checkAttachmentStatus("TWOFILES")) ~= nil)
os.remove(folder .. "another.pdf")
sync()
check("it moves once only the right file is left", isAt(folder, "new.name.pdf"))
-- This one can't move, and would keep the next syncs from reporting success
os.execute("rm -r '" .. dir .. "/storage/TARGETSDR/new.name.sdr'")
rename("TWOFILES", "Third Name.PDF")
sync()
check("a new name with an extension in capitals works", isAt(folder, "Third Name.PDF"))
rename("TWOFILES", "fourth.pdf")
sync()
check("so does the way back", isAt(folder, "fourth.pdf"))

folder = newPaper("HALFWAY")
rename("HALFWAY", "new.name.pdf")
local os_rename = os.rename
os.rename = function(from, to)
    if to == folder .. "new.name.pdf" then return nil, "disk error" end
    return os_rename(from, to)
end
sync()
check("a failed move is undone", isAt(folder, "old.name.pdf"))
check("a failed move does not lead to a second copy", select(3, API.checkAttachmentStatus("HALFWAY")) ~= nil)
os.rename = function(from, to)
    if to == folder .. "new.name.pdf" then error("power off") end
    return os_rename(from, to)
end
pcall(sync)
os.rename = os_rename
check("the interrupted move stopped halfway", lfs.attributes(folder .. "old.name.pdf") and lfs.attributes(folder .. "new.name.sdr"))
sync()
check("an interrupted move is finished by the next sync", isAt(folder, "new.name.pdf"))

folder = newPaper("CHANGED")
rename("CHANGED", "new.name.pdf")
sync()
server.file, server.file_error = "half a fi", "closed"
API.downloadAttachment(API.getItem("CHANGED"))
check("a failed download leaves the renamed file alone", isAt(folder, "new.name.pdf"))
server.file, server.file_error = "new edition", nil
local _, file_status = API.checkAttachmentStatus("CHANGED")
local path = API.downloadAttachment(API.getItem("CHANGED"))
check("a file that was renamed and changed gets the new content and keeps highlights and ink", file_status == 1
    and path == folder .. "new.name.pdf" and read(path) == "new edition"
    and #DocSettings:open(path):readSetting("annotations", {}) == 1 and read(folder .. "new.name.sdr/pencil_strokes.lua") == "ink", file_status)

os.exit(failures == 0 and 0 or 1)
