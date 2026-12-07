-- End-to-end: the real script (short timers) against the simulated Apple TV.
local socket = require("socket")
local M = dofile("test/mock_qsys.lua")
local json = M.json
local SCRIPT, TCP, UDP, CTL = arg[1], tonumber(arg[2]), tonumber(arg[3]), tonumber(arg[4])
M.udpPortMap[5353] = UDP
os.execute("rm -rf media && mkdir -p media/AppleTV")

local cs = socket.udp() cs:setsockname("127.0.0.1", 0) cs:settimeout(3)
local function ctl(cmd)
  cs:sendto(cmd, "127.0.0.1", CTL)
  local parts = {}
  while true do local d = assert(cs:receive(), "control channel timeout: " .. cmd) if d == "\0END" then break end parts[#parts + 1] = d end
  return table.concat(parts)
end
local function dump() return json.decode(ctl("dump")) end
local function set(k, v) assert(ctl("set " .. k .. "=" .. json.encode(v)) == "ok") end

local n, fails, pairSecs = 0, 0, 0
local X
local function check(name, cond, extra)
  n = n + 1
  if not cond then
    fails = fails + 1
    M.realPrint("FAIL " .. name .. (extra and ("  | " .. tostring(extra)) or "") .. "  | status=" .. tostring(Controls and Controls.Status and Controls.Status.String))
  elseif os.getenv("ATV_VERBOSE") then M.realPrint("ok   " .. name) end
end
local function waitFor(name, secs, cond) local ok = M.run(secs, cond) check(name, ok) return ok end
local function status(pat) return function() return Controls.Status.String:find(pat) ~= nil end end
local function online() return Controls.Online.Boolean == true end
local function rx(log, id) local out = {} for _, e in ipairs(log) do if e.rx == id then out[#out + 1] = e end end return out end
local function hidSeq(log) local s = {} for _, e in ipairs(rx(log, "_hidC")) do s[#s + 1] = e.c._hBtS .. ":" .. e.c._hidC end return table.concat(s, " ") end

local OVERRIDES = { STARTUP_DELAY = "0.2", RECONNECT_MIN = "1", RECONNECT_MAX = "2", DISCOVER_TIMEOUT = "0.8", COMMAND_TIMEOUT = "1.5",
  AUTH_TIMEOUT = "3", CONNECT_TIMEOUT = "2", POLL_INTERVAL = "1", APP_REFRESH_INTERVAL = "0", APP_ICON_COUNTRY = '"ca"', APP_ICON_LOOKUP_GAP = "0.05",
  CPU_GAP = "0" }
-- Each load gets its own environment and is fully killed on the next load, like a real script restart.
local current
local function loadScript(controls, extraOverrides)
  if current then current.alive = false end
  if X then X.Link.close("test restart") end
  M.timers, M.periodic = {}, {}
  local inst = { alive = true }
  current = inst
  local src = assert(io.open(SCRIPT)):read("a")
  local ov = {} for k, v in pairs(OVERRIDES) do ov[k] = v end for k, v in pairs(extraOverrides or {}) do ov[k] = v end
  for k, v in pairs(ov) do
    local cnt src, cnt = src:gsub("\nlocal " .. k .. "%s*=[^\n]*", "\nlocal " .. k .. " = " .. v, 1)
    assert(cnt == 1, "override not applied: " .. k)
  end
  Controls = controls
  M.prints = {}
  ATV_TEST_HOOK = function(t) X = t end
  GLOBAL_WRITES, GLOBAL_NIL_READS = GLOBAL_WRITES or {}, GLOBAL_NIL_READS or {}
  local env = setmetatable({ Controls = controls }, {
    __index = function(_, k) local v = _G[k] if v == nil then GLOBAL_NIL_READS[k] = true end return v end,
    __newindex = function(t, k, v) GLOBAL_WRITES[k] = true rawset(t, k, v) end })
  env.Timer = { Now = Timer.Now,
    CallAfter = function(fn, d) Timer.CallAfter(function() if inst.alive then fn() end end, d, fn) end,
    New = function() local t = Timer.New() t.inst = inst return t end }
  env.TcpSocket = { Events = TcpSocket.Events, New = function() local x = TcpSocket.New() x.inst = inst return x end }
  env.UdpSocket = { New = function() local x = UdpSocket.New() x.inst = inst return x end }
  local function http(fn) return function(t)
    local h = t.EventHandler t.EventHandler = function(...) if inst.alive then h(...) end end
    if inst.alive then fn(t) end end end
  env.HttpClient = { Download = http(HttpClient.Download), Upload = http(HttpClient.Upload) }
  local f = assert(load(src, "=script", "t", env))
  M.guard("startup", f)
  return X
end

-- App Store lookup + artwork stand-in
M.http = function(url)
  if url:find("itunes.apple.com/lookup", 1, true) then
    local id = url:match("bundleId=([^&]+)")
    if id == "com.netflix.Netflix" or id == "ca.bellmedia.crave" then
      -- shaped like the real service's reply, plus a token no JSON decoder accepts: the script must not need one
      return 200.0, '\n\n\n{\n "resultCount":1,\n "results": [\n{"screenshotUrls":[], "oddity": NaN, "artworkUrl60":"https:\\/\\/is1-ssl.mzstatic.com\\/image\\/thumb\\/x\\/' .. id .. '\\/AppIcon.png\\/60x60bb.jpg", '
        .. '"artworkUrl512":"https://is1-ssl.mzstatic.com/image/thumb/x/' .. id .. '/AppIcon.png/512x512bb.jpg", "bundleId":"' .. id .. '", "description":"He said \\"hi\\""}]\n}\n\n\n'

    end
    return 200, '{"resultCount":0,"results":[]}'
  elseif url:find("mzstatic.com", 1, true) then
    return 200, "\137PNG\r\n\26\n" .. url
  end
  return 404, ""
end

local function main()
-- ============ 0. first start, unpaired ============
local controls = M.makeControls({ Media = 5, SendText = 2, extra = { Awake = M.ctl(), Port = M.ctl(), Volume = M.group(2) } })
controls.IP.String = "127.0.0.1"
controls.Token.String = "ozDJabcdefghijklmnopqr"      -- a Fire TV token left in the reused Token box
local stale = io.open("media/AppleTV/127_0_0_1.token.json", "w") stale:write('{"token":"ozDJabcdefghijklmnopqr","savedAt":"x"}') stale:close()
loadScript(controls)
check("0 foreign token cleared, not treated as credentials", Controls.Token.String == "" and M.grep("not Apple TV credentials") == 1)
check("0 status unpaired", Controls.Status.String == "Not paired - press Pair")
check("0 startup budget", X.Budget.value == 60000)
M.run(1.6)
check("0 first run measures the Core's limit by itself", X.Budget.limit and math.abs(X.Budget.limit - M.limit) <= M.limit * 0.05 and X.Budget.value == X.Budget.limit * 2 // 5 and #M.errors == 0, X.Budget.value)
check("0 nav legend is svg icon json", Controls.Nav[1].Legend:find('"IconData"', 1, true) ~= nil)
check("0 pairing legends", Controls.Pairing[1].Legend == "Pair" and Controls.Pairing[2].Legend == "VerifyPIN")
check("0 options legends", Controls.Options[1].Legend == "HoldRepeat" and Controls.Options[3].Legend == "KeepAwake")
check("0 loglevel default", Controls.LogLevel.String == "INFO" and #Controls.LogLevel.Choices == 5)
check("0 offline", Controls.Online.Boolean == false)
M.press(Controls.Nav[1]) M.run(0.3)
check("0 key while unpaired -> status", Controls.Status.String == "Not paired - press Pair")

-- ============ 1. diagnostics, unpaired ============
M.press(Controls.Debug[1])
waitFor("1 diag unpaired finishes", 40, status("^Diag "))
check("1 diag unpaired summary", Controls.Status.String:find("ENV:ok  LIMIT:%d+k  DISC:ok:" .. TCP .. "  TCP:ok  AUTH:not%-paired") ~= nil)
check("1 limit measured within 5%", X.Budget.limit and math.abs(X.Budget.limit - M.limit) <= M.limit * 0.05, X.Budget.limit)
check("1 budget set to 40% of the limit and remembered", X.Budget.value == X.Budget.limit * 2 // 5 and io.open("media/AppleTV/core.json") ~= nil, X.Budget.value)
check("1 probing the limit raised no script error", #M.errors == 0 and M.trips >= 1)

-- ============ 2. pairing with a wrong PIN ============
dump()
M.press(Controls.Pairing[1])
waitFor("2 PIN requested", 10, status("PIN is on the TV"))
M.set(Controls.PIN, "0000")
M.press(Controls.Pairing[2])
waitFor("2 progress shown while working", 60, status("Checking PIN %- %d+%%"))
waitFor("2 wrong PIN rejected", 120, status("PIN rejected"))
local log = dump()
local bad = false for _, e in ipairs(log) do if e.ps_result == "bad pin" then bad = true end end
check("2 device saw a bad proof", bad)
check("2 still no token", Controls.Token.String == "")
M.press(Controls.Pairing[2]) M.run(0.2)
check("2 VerifyPIN without Pair", Controls.Status.String == "Press Pair first")

-- ============ 3. pairing with the right PIN ============
M.press(Controls.Pairing[1])
waitFor("3 PIN requested", 10, status("PIN is on the TV"))
M.set(Controls.PIN, " 12 34 ")
local t0 = socket.gettime()
M.press(Controls.Pairing[2])
check("3 entering 4 digits starts the check by itself", M.grep("4 digits entered") >= 1)
waitFor("3 paired and session up", 120, online)
pairSecs = socket.gettime() - t0
M.run(1.5)
log = dump()
local paired for _, e in ipairs(log) do if e.ps_result == "paired" then paired = e end end
check("3 device accepted pairing + signature", paired ~= nil)
check("3 name shown on the Apple TV", paired and paired.info.name == "Q-SYS")
check("3 token has pyatv shape", Controls.Token.String:match("^%x+:%x+:%x+:%x+$") ~= nil and #Controls.Token.String:match("^(%x+):") == 64)
check("3 PIN box cleared", Controls.PIN.String == "")
local f = io.open("media/AppleTV/127_0_0_1.token.json") check("3 token persisted to media/", f ~= nil) if f then f:close() end
local seen = {} for _, e in ipairs(log) do if e.rx then seen[#seen + 1] = e.rx end end
local order = table.concat(seen, ",")
check("3 start-up sequence", order:find("_systemInfo,_touchStart,_sessionStart,TVRCSessionStart,_tiStart,FetchAttentionState,_interest,_interest,_interest,FetchLaunchableApplicationsEvent", 1, true) ~= nil, order)
local authX, authTy = true, true
for _, e in ipairs(log) do
  if e.ps or e.pv == 1 then authX = authX and type(e.x) == "number" end
  if e.ps then authTy = authTy and e.pwTy == 1 end
  if e.pv == 1 then authTy = authTy and e.auTy == 4 end
end
check("3 pairing frames carry _x and the pairing-type keys", authX and authTy)
local si = rx(log, "_systemInfo")[1]
check("3 _systemInfo content", si and si.c.name == "Q-SYS" and si.c._idsID.__bytes ~= nil and #si.c._pubID == 17 and si.c._sf == 256, si and json.encode(si.c))
local ts = rx(log, "_touchStart")[1]
check("3 _touchStart floats", ts and ts.c._height == 1000.0 and ts.c._tFl == 0)
check("3 awake led", Controls.Awake.Boolean == true)
check("3 status ready with device name", Controls.Status.String:find("Living Room 2.0", 1, true) ~= nil or Controls.Status.String:find("apps") ~= nil)
-- app grid
check("3 app1 pinned netflix (icon)", Controls.AppButtons[1].Legend:find("IconData", 1, true) ~= nil, Controls.AppButtons[1].Legend:sub(1, 60))
check("3 app2 pinned youtube", Controls.AppButtons[2].Legend == "YouTube")
check("3 app3 pinned disney", Controls.AppButtons[3].Legend == "Disney+")
local legends = {} for i = 4, 24 do legends[#legends + 1] = Controls.AppButtons[i].Legend:gsub("\n", "/") end
local grid = table.concat(legends, "|")
check("3 rest alphabetical, excluded dropped, long name cut, override applied",
  grid:find("AirScreen|Alpha|Beta|CBC Gem|", 1, true) == 1 and grid:find("Settings", 1, true) == nil and grid:find("App Store", 1, true) == nil and grid:find("|Apple TV|", 1, true) ~= nil, grid)
check("3 unused buttons hidden", Controls.AppButtons[17].IsInvisible == true and Controls.AppButtons[16].IsInvisible == false and Controls.AppButtons[17].Legend == "")
check("3 quicklaunch by name got icon", Controls.QuickLaunch[5].Legend:find("IconData", 1, true) ~= nil)
check("3 quicklaunch text fallback", Controls.QuickLaunch[2].Legend == "YouTube")
check("3 app cache control filled", Controls.AppCache.String:find("com.netflix.Netflix", 1, true) ~= nil)
check("3 stats line", Controls.Stats.String:find("connects") ~= nil)
M.run(3)
local lookups, tvOnly, images = 0, 0, 0
for _, h in ipairs(M.httpLog) do
  if h.url:find("itunes.apple.com/lookup", 1, true) then lookups = lookups + 1 if h.url:find("entity=tvSoftware", 1, true) then tvOnly = tvOnly + 1 end end
  if h.url:find("256x256bb.png", 1, true) then images = images + 1 end
end
check("3 icon lookups: one per app, second try for the missing ones, sized artwork", lookups == 16 + 14 and tvOnly == 14 and images == 2, lookups .. "/" .. tvOnly .. "/" .. images)
local af = io.open("media/AppleTV/127_0_0_1.apps.json") local ac = af and json.decode(af:read("a")) if af then af:close() end
check("3 icon answers remembered (found and not-found)", ac and ac.icons and ac.icons["com.netflix.Netflix"]:find("256x256bb.png", 1, true) ~= nil and ac.icons["com.apple.TVMusic"] == "")

M.run(3)
check("3 background identity check passed and a spare session key is ready", M.grep("device check") == 0 and X.S.spare ~= nil)

-- ============ 4. keys (tap mode) ============
local function keys(btn, hold) dump() M.press(btn, hold) M.run(0.5) return hidSeq(dump()) end
check("4 up", keys(Controls.Nav[1]) == "1:1 2:1")
check("4 down", keys(Controls.Nav[2]) == "1:2 2:2")
check("4 left", keys(Controls.Nav[3]) == "1:3 2:3")
check("4 right", keys(Controls.Nav[4]) == "1:4 2:4")
check("4 select", keys(Controls.Nav[5]) == "1:6 2:6")
check("4 back=menu", keys(Controls.Nav[6]) == "1:5 2:5")
check("4 home", keys(Controls.Nav[7]) == "1:7 2:7")
check("4 status after key", Controls.Status.String == "OK: Home")
dump() M.press(Controls.Nav[8]) M.run(0.5)
check("4 control center: home held", hidSeq(dump()) == "1:7")
M.run(1.0) check("4 control center: released after 1s", hidSeq(dump()) == "2:7")
check("4 volume up", keys(Controls.Volume[1]) == "1:8 2:8")
check("4 volume down", keys(Controls.Volume[2]) == "1:9 2:9")
check("4 play/pause", keys(Controls.Media[1]) == "1:14 2:14")

-- ============ 5. HoldRepeat ============
M.toggle(Controls.Options[1], true)
dump() Controls.Nav[4].Boolean = true Controls.Nav[4].EventHandler(Controls.Nav[4]) M.run(0.4)
check("5 hold: only down while held", hidSeq(dump()) == "1:4")
Controls.Nav[4].Boolean = false Controls.Nav[4].EventHandler(Controls.Nav[4]) M.run(0.4)
check("5 hold: up on release", hidSeq(dump()) == "2:4")
local function mcc(btn, down)
  dump() btn.Boolean = down btn.EventHandler(btn) M.run(0.4)
  local out = {} for _, e in ipairs(rx(dump(), "_mcc")) do out[#out + 1] = e.c._mcc .. (e.c._skpS and ("/" .. e.c._skpS) or "") end return table.concat(out, " ")
end
check("5 ff begin", mcc(Controls.Media[3], true) == "8")
check("5 ff end", mcc(Controls.Media[3], false) == "9")
check("5 rw begin", mcc(Controls.Media[2], true) == "10")
check("5 rw end", mcc(Controls.Media[2], false) == "11")
M.toggle(Controls.Options[1], false)

-- ============ 6. media taps ============
local r = mcc(Controls.Media[3], true) check("6 skip forward", r == "7/10.0" or r == "7/10", r) mcc(Controls.Media[3], false)
r = mcc(Controls.Media[2], true) check("6 skip back", r == "7/-10.0" or r == "7/-10", r) mcc(Controls.Media[2], false)
check("6 previous", mcc(Controls.Media[4], true) == "4") mcc(Controls.Media[4], false)
check("6 next", mcc(Controls.Media[5], true) == "3") mcc(Controls.Media[5], false)

-- ============ 7. power ============
check("7 wake", keys(Controls.Power[1]) == "2:13")
check("7 sleep", keys(Controls.Power[2]) == "2:12")

-- ============ 8. launching ============
local function launched(fn) dump() fn() M.run(0.5) local l = rx(dump(), "_launchApp") return l[1] and l[1].c or {} end
M.set(Controls.AppID, "com.netflix.Netflix")
check("8 launch by bundle id", launched(function() M.press(Controls.Apps[1]) end)._bundleID == "com.netflix.Netflix")
M.set(Controls.AppID, "https://tv.apple.com/show/abc")
check("8 deep link", launched(function() M.press(Controls.Apps[1]) end)._urlS == "https://tv.apple.com/show/abc")
check("8 quicklaunch pkg", launched(function() M.press(Controls.QuickLaunch[1]) end)._bundleID == "com.netflix.Netflix")
check("8 quicklaunch by name", launched(function() M.press(Controls.QuickLaunch[5]) end)._bundleID == "ca.bellmedia.crave")
check("8 quicklaunch by name 2", launched(function() M.press(Controls.QuickLaunch[6]) end)._bundleID == "ca.cbc.gem")
check("8 app button", launched(function() M.press(Controls.AppButtons[2]) end)._bundleID == "com.google.ios.youtube")
M.set(Controls.AppID, "does.not.exist") M.press(Controls.Apps[1]) M.run(0.5)
check("8 device error surfaces", Controls.Status.String == "Apple TV: kLSApplicationNotFoundErr")
check("8 device error does not drop session", online())

-- a long app list arrives as one big encrypted frame (decrypted in steps) and must not trip the limit
set("apps", (function() local t = {} for i = 1, 150 do t[string.format("com.example.bulk%03d", i)] = string.format("Bulk App Number %03d", i) end t["com.netflix.Netflix"] = "Netflix" return t end)())
M.press(Controls.Apps[2])
waitFor("8b 151-app list handled", 15, status("151 apps loaded"))
check("8b grid filled from it", Controls.AppButtons[1].Legend:find("IconData", 1, true) ~= nil and Controls.AppButtons[24].IsInvisible == false)
set("apps", (function() local t = {} for i = 1, 400 do t[string.format("com.example.huge%03d", 401 - i)] = string.format("Huge App %03d", (i * 37) % 400) end return t end)())
M.press(Controls.Apps[2])
waitFor("8c 400-app list capped at 250 and handled", 15, status("250 apps loaded"))
set("apps", (function() local t = {} for i = 1, 150 do t[string.format("com.example.bulk%03d", i)] = string.format("Bulk App Number %03d", i) end t["com.netflix.Netflix"] = "Netflix" return t end)())
M.press(Controls.Apps[2])
waitFor("8c back to 151 apps", 15, status("151 apps loaded"))

-- ============ 9. text entry ============
local function typed(text, btn)
  dump() M.set(Controls.TextEntry, text) M.press(btn or Controls.SendText[1]) M.run(0.8)
  local l = rx(dump(), "_tiC") return l
end
local t = typed("hello world")
check("9 ascii text", #t == 1 and t[1].ti.insert == "hello world" and t[1].ti.uuid_ok == true and t[1].t == 1, json.encode(t))
check("9 archive classes", t[1] and t[1].ti.archiver == "RTIKeyedArchiver" and t[1].ti.ops_class == "RTITextOperations" and t[1].ti.ko_class == "TIKeyboardOutput" and t[1].ti.tiV == 1)
t = typed("Zoë ü 日本 \240\159\152\128!")
check("9 unicode text (utf-16 path)", #t == 1 and t[1].ti.insert == "Zoë ü 日本 \240\159\152\128!" and t[1].ti.uuid_ok == true, json.encode(t))
t = typed(string.rep("long text ", 40))
check("9 long text", #t == 1 and t[1].ti.insert == string.rep("long text ", 40))
t = typed(string.rep("x", 401))
check("9 over-long text refused", #t == 0 and Controls.Status.String:find("too long") ~= nil)
t = typed("ignored", Controls.SendText[2])
check("9 clear", #t == 1 and t[1].ti.assert == "" and t[1].ti.insert == nil and t[1].ti.uuid_ok == true, json.encode(t))
set("tid_shape", "raw")
t = typed("raw shape")
check("9 session uuid stored as plain data", #t == 1 and t[1].ti.insert == "raw shape" and t[1].ti.uuid_ok == true)
set("tid_shape", "nsuuid") set("focus", false)
t = typed("nobody home")
check("9 no focused field", #t == 0 and Controls.Status.String == "No text field is active on the Apple TV")
set("focus", true)
M.set(Controls.TextEntry, "") M.press(Controls.SendText[1]) M.run(0.2)
check("9 empty text", Controls.Status.String == "Nothing to send")

-- ============ 10. power events / KeepAwake ============
ctl('event SystemStatus {"state": 1}') M.run(0.4)
check("10 asleep event -> Awake led off", Controls.Awake.Boolean == false)
ctl('event TVSystemStatus {"state": 3}') M.run(0.4)
check("10 awake event -> led on", Controls.Awake.Boolean == true)
M.toggle(Controls.Options[3], true) dump()
ctl('event SystemStatus {"state": 1}') M.run(0.6)
check("10 KeepAwake sends wake", hidSeq(dump()) == "2:13")
M.toggle(Controls.Options[3], false)
ctl('event _iMC {"_mcF": 256}') ctl('event SomethingNew {"a": [1, 2, 3]}') M.run(0.3)
check("10 unknown events are harmless", online())

-- ============ 11. connection drop -> auto reconnect ============
dump() ctl("drop")
waitFor("11 drop noticed", 3, function() return not online() end)
waitFor("11 auto reconnect", 8, online)
M.run(0.5)

-- ============ 12. Apple TV restarts on a new port ============
local newPort = tonumber(ctl("rebind"))
check("12 port really changed", newPort ~= TCP)
M.run(0.1) dump()
M.press(Controls.Nav[1])
waitFor("12 key delivered after rediscovery", 12, function() return online() and X.S.link.port == newPort end)
M.run(0.6)
check("12 the key itself arrived", hidSeq(dump()):find("1:1 2:1", 1, true) ~= nil)
local lf = io.open("media/AppleTV/127_0_0_1.link.json") local link = lf and json.decode(lf:read("a")) if lf then lf:close() end
check("12 new port persisted", link and link.port == newPort)

-- ============ 13. poll ============
M.toggle(Controls.Options[2], true) dump() M.run(2.5)
check("13 poll asks for power state", #rx(dump(), "FetchAttentionState") >= 1)
M.toggle(Controls.Options[2], false)

-- ============ 14. mDNS variants ============
local function reconnectWith(mode, secs)
  set("mdns", mode) dump() ctl("drop")
  M.run(3, function() return not online() end)
  local ok = M.run(secs or 10, online) M.run(0.3)
  return ok, dump()
end
local ok, lg = reconnectWith("ptr")
local followups = 0 for _, e in ipairs(lg) do if e.mdns_q then for _, q in ipairs(e.mdns_q) do if q[2] == 33 or q[2] == 1 then followups = followups + 1 end end end end
check("14 PTR-only responder: follow-up SRV/A queries resolve it", ok and followups >= 2, followups)
ok = reconnectWith("proxy") check("14 sleep-proxy style answer: picks our own record", ok and X.S.link.port == newPort)
ok = reconnectWith("noa") check("14 no A record: lone SRV from the device accepted", ok and M.grep("host name unconfirmed") >= 1)
ok = reconnectWith("silent") check("14 no mDNS at all: falls back to last known port", ok and M.grep("trying last known port") >= 1)
set("mdns", "full")
M.set(Controls.Port, tostring(newPort)) waitFor("14 fixed port override", 8, online) check("14 fixed port used", X.S.last.disc == "fixed:" .. newPort)
M.set(Controls.Port, "") waitFor("14 back to mDNS", 8, online)

-- ============ 15. nonce layout fallback ============
ok = reconnectWith("full") check("15 baseline", ok and X.S.nonceStyle == "le12")
set("nonce", "pad8") ctl("drop")
M.run(3, function() return not online() end)
waitFor("15 other nonce layout found automatically", 25, function() return online() and X.S.nonceStyle == "pad8" end)
lf = io.open("media/AppleTV/127_0_0_1.link.json") link = lf and json.decode(lf:read("a")) if lf then lf:close() end
check("15 working layout remembered", link and link.nonce == "pad8")
check("15 commands work with it", keys(Controls.Nav[1]) == "1:1 2:1")
set("nonce", "le12") ctl("drop")
M.run(3, function() return not online() end)
waitFor("15 and back", 25, function() return online() and X.S.nonceStyle == "le12" end)

-- a tvOS that never answers one of the optional start-up requests must not block the session
set("ignore", { "TVRCSessionStart", "_tiStart" }) ctl("drop")
M.run(3, function() return not online() end)
waitFor("15b unanswered optional start-up requests are tolerated", 15, function() return online() and X.S.nonceStyle == "le12" end)
set("ignore", {})

-- ============ 15c. a Core that allows less per call than assumed ============
do
  local realLimit, was = M.limit, X.Budget.value
  X.Budget.value = 120000 M.limit = 70000
  ctl("drop")
  M.run(3, function() return not online() end)
  waitFor("15c budget halves itself after hitting the limit, then connects", 30, function() return online() and X.Budget.value == 60000 end)
  local cf = io.open("media/AppleTV/core.json") local core = cf and json.decode(cf:read("a")) if cf then cf:close() end
  check("15c lowered budget remembered", core and core.budget == 60000)
  check("15c no stray script errors from it", #M.errors == 0, M.errors[1])
  M.limit = realLimit X.Budget.value = was X.Budget.save()
end

-- ============ 16. script restart with a blanked Token box (Save to Core & Run) ============
local savedToken = Controls.Token.String
controls = M.makeControls()
controls.IP.String = "127.0.0.1"
loadScript(controls)
check("16 token restored from media/", Controls.Token.String == savedToken)
M.run(0.15)
check("16 app grid from cache before connecting", Controls.AppButtons[2].Legend:find("^Bulk App") ~= nil and not online(), Controls.AppButtons[2].Legend)
M.httpLog = {}
dump()
waitFor("16 session without re-pairing", 10, online)
M.run(0.5) log = dump()
local pv, ps = false, false for _, e in ipairs(log) do if e.pv == "ok" then pv = true end if e.ps then ps = true end end
check("16 pair-verify only", pv and not ps)
check("16 fire tv control counts are enough (no warnings)", M.grep("needs Count") == 0)
M.run(1)
local relook = 0 for _, h in ipairs(M.httpLog) do if h.url:find("itunes.apple.com/lookup", 1, true) then relook = relook + 1 end end
check("16 no repeat lookups after a restart, icons re-downloaded from remembered URLs", relook == 0 and Controls.AppButtons[1].Legend:find("IconData", 1, true) ~= nil, relook)

-- ============ 17. credentials made elsewhere (pyatv text format) ============
local foreign = ctl("creds")
M.set(Controls.Token, foreign)
waitFor("17 foreign credentials connect", 10, online)
check("17 keys work with them", keys(Controls.Nav[5]) == "1:6 2:6")

-- ============ 18. credentials the Apple TV does not know ============
M.set(Controls.Token, ctl("creds unregistered"))
waitFor("18 rejected", 10, status("Credentials rejected"))
dump() M.run(4)
local attempts = 0 for _, e in ipairs(dump()) do if e.pv == 1 then attempts = attempts + 1 end end
check("18 no reconnect storm after a rejection", attempts == 0, attempts)
M.set(Controls.Token, "hello") M.run(0.3)
M.press(Controls.Nav[1]) M.run(0.3)
check("18 garbage token", Controls.Status.String:find("valid credentials") ~= nil)

-- ============ 19. diagnostics, paired ============
M.set(Controls.Token, savedToken)
waitFor("19 back online", 10, online)
M.press(Controls.Debug[1])
waitFor("19 diag finishes", 40, status("^Diag "))
check("19 diag summary", Controls.Status.String:find("ENV:ok  LIMIT:%d+k  DISC:ok:" .. newPort .. "  TCP:ok  AUTH:ok") ~= nil)
M.press(Controls.Debug[2]) check("19 clear log", select(2, Controls.Log.String:gsub("\n", "\n")) == 0)

-- ============ 20. Core-native SHA-512, either return encoding ============
local luaSha = X.C.sha512_lua
for _, variant in ipairs({ "native", "native-hex" }) do
  Crypto.Digest = M.native(function(alg, data)     -- stands in for a native digest: its work is not counted
    assert(alg == "sha512")
    local d = luaSha(data)
    if variant == "native-hex" then return (d:gsub(".", function(c) return string.format("%02X", c:byte()) end)) end
    return d
  end)
  Crypto.GetRandomBytes = function(k) local t = {} for i = 1, k do t[i] = string.char(math.random(0, 255)) end return table.concat(t) end
  controls = M.makeControls() controls.IP.String = "127.0.0.1" controls.Token.String = savedToken
  loadScript(controls)
  check("20 " .. variant .. " detected", X.C.shaImpl == variant)
  waitFor("20 " .. variant .. " session", 10, online)
end
M.phase = "luasha:"
Crypto.Digest = function() return "garbage" end
controls = M.makeControls() controls.IP.String = "127.0.0.1" controls.Token.String = savedToken
loadScript(controls)
check("20 unusable native digest -> lua fallback", X.C.shaImpl == "lua")
waitFor("20 session with the pure-Lua digest, still inside the limit", 15, online)
M.run(3)
Crypto.Digest, Crypto.GetRandomBytes = nil, nil

-- ============ 21. control-set edge cases ============
controls = M.makeControls({ Nav = 4 }) controls.IP.String = "127.0.0.1"
loadScript(controls)
check("21 count too low reported", Controls.Status.String:find("Nav needs Count 8 %(has 4%)") ~= nil)
controls = { IP = M.ctl(), Nav = M.group(8) } controls.IP.String = "127.0.0.1"
local okLoad, err = pcall(loadScript, controls)
check("21 minimal control set loads", okLoad, err)
if okLoad then
  -- no Token/Status/Online controls: pairing still has to work, credentials kept in memory + media/
  os.execute("rm -f media/AppleTV/*")
  M.guard("test", X.Link.pairStart)
  M.run(10, function() return X.Link.P.stage == "pin" end)
  M.guard("test", X.Link.pairVerifyPin, "1234")
  check("21 pairing without a Token control (pure-Lua digest)", M.run(180, function() return X.S.state == "ready" end))
  M.run(3)
end
end
local okMain, errMain = xpcall(main, debug.traceback)
if not okMain then M.realPrint(errMain) fails = fails + 1 end
Controls = M.makeControls() Controls.IP.String = "127.0.0.1"
M.realPrint(string.format("e2e: %d checks, %d failed | pairing after VerifyPIN took %.1f s here", n, fails, pairSecs))
check("no call into the script was stopped by the execution limit or raised an error", #M.errors == 0, M.errors[1])
M.realPrint(string.format("execution limit enforced: %d instructions per call | busiest call used %d (%s)", M.limit, M.maxSeen, M.maxWhat))
for what, tr in pairs(M.traces or {}) do M.realPrint("--- heavy call " .. what .. tr) end
do
  local rows = {} for k, v in pairs(M.top or {}) do rows[#rows + 1] = { k, v } end
  table.sort(rows, function(a, b) return a[2] > b[2] end)
  for i = 1, math.min(14, #rows) do M.realPrint(string.format("   %7d  %s", rows[i][2], rows[i][1])) end
end
local gw, gr = {}, {}
for k in pairs(GLOBAL_WRITES) do gw[#gw + 1] = k end for k in pairs(GLOBAL_NIL_READS) do gr[#gr + 1] = k end
table.sort(gw) table.sort(gr)
M.realPrint("globals written by the script: " .. table.concat(gw, " "))
M.realPrint("undefined globals read by the script: " .. table.concat(gr, " "))
pcall(ctl, "quit")
os.exit(fails == 0 and 0 or 1)
