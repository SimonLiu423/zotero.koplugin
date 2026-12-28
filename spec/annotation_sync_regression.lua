-- Run from a KOReader folder: ./luajit <plugin>/spec/annotation_sync_regression.lua <plugin>
-- Real KOReader database and sidecar files, fake Zotero server.
require("setupkoenv")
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
API.batchDownload = function() return 0, {} end

local function sync() return API.syncAllItems() end
local function openPaper() API.attachItemAnnotations(API.getItem("PAPER")) end
local function edit(change)
    local doc = DocSettings:open(pdf)
    local annotations = doc:readSetting("annotations", {})
    change(annotations)
    doc:flush()
    -- Sync only looks at papers changed after the last sync, with a resolution of one second.
    os.execute(("touch -d '+5 seconds' '%s'"):format(DocSettings:findSidecarFile(pdf)))
end
local function highlight(text)
    return { drawer = "lighten", color = "yellow", text = text, datetime = "2026-10-11 15:00:00", page = 1, pageno = 1,
        pos0 = { x = 10, y = 20, page = 1 }, pos1 = { x = 40, y = 25, page = 1 }, pboxes = { { x = 10, y = 20, w = 30, h = 5 } } }
end
local function fromComputer(key)
    server.put(key, { itemType = "annotation", annotationType = "highlight", parentItem = "PAPER", annotationText = key,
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

os.exit(failures == 0 and 0 or 1)
