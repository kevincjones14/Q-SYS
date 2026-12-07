--[[
================================================================================
  Apple TV controller for Q-SYS  (Text Controller script)
  Speaks Apple's "Companion Link" protocol directly from the Core - the same
  local protocol the Apple TV Remote in an iPhone's Control Center uses.
  No proxy, no bridge computer, no cloud. Pair once with a PIN.

  Sister script to the Fire TV "Lightning" controller: same control names and
  layout, so the same Text Controller / UCI page can be reused.

  Transport:  TCP, port chosen by the Apple TV (found by mDNS on every connect,
              service _companion-link._tcp). One long-lived encrypted session.
  Crypto:     HomeKit-style pairing (SRP-3072 + Ed25519), per-session X25519,
              ChaCha20-Poly1305 frames. Q-SYS has none of these built in, so
              they are implemented below in plain Lua 5.3.
              Q-SYS aborts any single call into a script that runs too long
              ("Max execution limits exceeded"), so the heavy maths is cut
              into small steps run from timer ticks (CPU_BUDGET per tick).
                connect  : about 5 million Lua instructions - a second or so
                pairing  : about 120 million after the PIN is entered -
                           7 s measured on one Core; Status counts up in percent
              The Apple TV drops a pairing attempt some 35-50 s after it
              shows the PIN, so type the PIN and press VerifyPIN promptly.
              Too slow on your Core? Pair with pyatv on a laptop instead
              ("atvremote --protocol companion pair") and paste the result
              into Token.
  Needs:      Q-SYS 9.x or later (Lua 5.3), tvOS 15 or later, Core and Apple TV
              on the same subnet.

  Apple publishes no control API. This follows the open-source pyatv project's
  documentation of the protocol; a tvOS update can change it without notice.

  Test status: the crypto matches published RFC vectors and an independent
  reference library, and the whole script passes an end-to-end run against a
  simulated Apple TV under a simulated Q-SYS execution limit. On a real Core
  and Apple TV (December 2026) pairing, reconnecting, keys, app launch,
  Wake / Sleep, power feedback, icons and text entry have all been run.

  --------------------------------------------------------------------------
  CONTROLS TO CREATE ON THE TEXT CONTROLLER  (Properties > Controls)
  Identical to the Fire TV script unless marked NEW (all NEW ones are
  optional). Names are case-sensitive. Grouped buttons are ONE control with a
  Count; the script writes each button's legend at startup (LEGEND_MODE).
  Missing controls are skipped. Button type: Momentary unless noted.
  --------------------------------------------------------------------------
  Buttons (Momentary)              Count   Legends (index order)
    Nav                              8     Up Down Left Right Select Back
                                           Home ControlCenter
                                           (Back = the remote's "<" / Menu key,
                                            Home = the TV key,
                                            ControlCenter = Home held 1 s)
    Media                            3     Play/Pause Rewind FastFwd
                                    (+2)   NEW optional: Previous Next
    Power                            2     Wake Sleep
    Pairing                          2     Pair VerifyPIN
    QuickLaunch                      6     edit QUICK_LAUNCH below
    Apps                             2     LaunchApp RefreshApps
    AppButtons                      24     (any Count) one per installed app,
                                           APP_PIN first, then A-Z
    SendText                         1     SendText
                                    (+1)   NEW optional: ClearText
    Debug                            2     Diagnostics ClearLog
    Volume              NEW          2     VolUp VolDown  (whatever the Apple
                                           TV itself controls: CEC / IR / HomePod)

  Buttons (Toggle)
    Options                          3     HoldRepeat Poll KeepAwake
        HoldRepeat: every Nav / Volume key sends button-down on press and
                    button-up on release, exactly like the Siri remote, so a
                    held arrow scrolls and a held Select opens context menus.
                    Rewind / FastFwd scan while held. Off = one tap per press
                    (Rewind / FastFwd then skip SKIP_SECONDS).
        Poll:       every POLL_INTERVAL s check the session is alive.
        KeepAwake:  if the Apple TV reports it went to sleep, wake it.

  Text boxes (Count 1)
    IP          Apple TV IP address (give it a DHCP reservation)  (required)
    Token       pairing credentials (auto-filled by pairing)      (required)
                Same text format as pyatv, so credentials made with
                "atvremote --protocol companion pair" can be pasted here.
    PIN         type the 4-digit PIN shown on the TV here         (pairing)
                Entering 4 digits starts the check by itself (AUTO_VERIFY_PIN).
    Status      one-line, user-facing: last result / last error
    TextEntry   text to type into the focused field on the TV
    AppID       bundle ID for Apps[1] LaunchApp, e.g. com.netflix.Netflix
                A value containing "://" is opened as a deep-link URL.
    Log         rolling log, newest line at the top
    Stats       counters
    AppCache    optional; last good app list as JSON
    Port        NEW optional. Blank = find the port by mDNS (normal).
                Type a number to force it (Diagnostics logs the real one).

  Combo box (Count 1)
    LogLevel    ERROR | WARN | INFO | DEBUG | TRACE   (default INFO)

  LED / Indicator (Count 1)
    Online      true while the encrypted session is up
    Awake       NEW optional. true when the Apple TV reports it is not asleep

  --------------------------------------------------------------------------
  FIRST-TIME PAIRING
    1. Set IP, press Pairing[1] (Pair). A 4-digit PIN appears on the TV.
       No PIN? On the Apple TV check Settings > AirPlay and HomeKit >
       Allow Access is "Anyone on the Same Network", then press Pair again.
    2. Type it into PIN, press Pairing[2] (VerifyPIN). Status counts up in
       percent (this is the slow part); the Token box fills in when done.
    3. The credentials are also saved to the Core's media/ folder, keyed by
       IP, so a "Save to Core & Run" that blanks the Token box restores it.
    The credentials are the only secret. Anyone who has them can drive the
    Apple TV from the LAN. The log never prints them in full.
    To un-pair: Apple TV Settings > Remotes and Devices > Remote App and
    Devices, remove the entry named FRIENDLY_NAME.

  GOOD TO KNOW
    * One pairing = one controller. Two scripts (or two Cores) sharing the
      same credentials knock each other off; pair each one separately.
    * A sleeping Apple TV normally stays reachable and Wake works. In deep
      sleep it can go quiet on the network for a while; the script keeps
      retrying (RECONNECT_MIN..RECONNECT_MAX) and Wake goes through as soon
      as it answers again.
    * Text entry needs a text field in focus on the TV (keyboard showing).

  IF PAIRING OR CONNECTING FAILS
    Press Debug[1] (Diagnostics). It checks, in order: the Lua crypto against
    published test vectors (ENV), how much this Core lets one call run (LIMIT -
    it also sets the maths budget from that), mDNS discovery (DISC), the TCP
    port (TCP) and the stored credentials (AUTH), and prints one summary line.
================================================================================
]]

json = require("json")

if not (math.type and math.type(1) == "integer" and string.pack) then
  error("Apple TV script needs Lua 5.3 (Q-SYS 9.x or later). This Core reports " .. tostring(_VERSION))
end

-- ===================== USER SETTINGS ========================================
local FRIENDLY_NAME    = "Q-SYS"        -- name the Apple TV lists this controller under
local TOKEN_FALLBACK   = ""             -- optional: hard-code paired credentials
local PERSIST_ENABLE   = true           -- mirror credentials + app cache to the Core's media/ folder
local PERSIST_FOLDER   = "AppleTV"      -- media/<this>/<ip>.token.json etc.
local COMPANION_PORT   = 0              -- 0 = discover by mDNS (recommended). Port control overrides.
local DISCOVER_TIMEOUT = 2.0            -- seconds to wait for an mDNS answer
local CONNECT_TIMEOUT  = 4              -- seconds for the TCP connect
local AUTH_TIMEOUT     = 8              -- seconds for each pairing / verify reply
local AUTO_VERIFY_PIN  = true           -- start verifying as soon as 4 digits are entered in PIN (no button press needed)
local COMMAND_TIMEOUT  = 5              -- seconds for a command reply
local AUTO_RECONNECT   = true           -- keep the session up; reconnect after a drop
local RECONNECT_MIN    = 5              -- seconds; doubles after each failure...
local RECONNECT_MAX    = 30             -- ...up to this
local POLL_INTERVAL    = 60             -- seconds between liveness polls (Options Poll)
local APP_REFRESH_INTERVAL = 300        -- seconds between automatic app-list re-reads (0 = off)
local STARTUP_DELAY    = 5              -- s after script start before the first connect (network settle)
local SKIP_SECONDS     = 10             -- Rewind / FastFwd tap, when HoldRepeat is off
local TEXT_REPLACE     = false          -- SendText: true = replace the field's contents, false = append
local VERIFY_DEVICE_SIGNATURE = true    -- check the Apple TV's identity on every connect (adds ~1 s of maths)
local NONCE_STYLE      = "auto"         -- frame nonce layout: "le12" | "pad8" | "auto" (try le12, fall back)
local CPU_BUDGET       = 60000          -- Lua instructions of maths per timer tick. Q-SYS aborts a call that
                                        -- runs too long ("Max execution limits exceeded"); this must stay well
                                        -- under that limit. Diagnostics measures the limit and tunes this.
local CPU_AUTO_TUNE    = true           -- on first run, measure that limit once and set the budget from it
                                        -- (the result is kept in media/<folder>/core.json)
local CPU_GAP          = 0.001          -- seconds handed back to the Core between ticks
local DEFAULT_LOG_LEVEL = "INFO"        -- used when LogLevel control is absent
local LOG_LINES        = 60             -- lines kept in the Log text box
local TRACE_BODY_MAX   = 300            -- chars of a message shown at TRACE
local LOG_PREFIX       = "[AppleTV]"    -- debug-window tag

-- How Nav / Media / Power / Volume button legends are written at startup:
--   "svg"   vector icons drawn by the script (ICONS table), via IconData
--   "icon"  Unicode glyphs
--   "text"  words
--   "keep"  do not touch legends (you set Designer's own icons on the buttons)
-- Other groups (Pairing, Apps, Debug...) always get text.
local LEGEND_MODE      = "svg"
local ICON_COLOR       = "#F2F2F2"      -- stroke colour of the SVG icons
local ICON_CHROME      = true           -- true: normal button with the icon inset. false: icon fills the control

-- ----- AppButtons (dynamic app grid) ---------------------------------------
local HIDE_UNUSED_APP_BUTTONS = true    -- hide buttons beyond the installed count
-- Bundle IDs to leave off the grid (plain substring match).
local APP_EXCLUDE = {
  "com.apple.TVSettings",
  "com.apple.TVAppStore",
  "com.apple.TVSearch",
}
-- Bundle IDs to place first, in this order; everything else follows A-Z.
local APP_PIN = {
  "com.netflix.Netflix",
  "com.google.ios.youtube",
  "com.disney.disneyplus",
}
-- ----- App icons on AppButtons ----------------------------------------------
-- The Apple TV reports only {bundle ID -> name}; it does not hand out artwork.
-- With APP_ICONS on, the Core asks Apple's public iTunes lookup service for
-- each bundle ID's App Store icon, downloads the PNG and writes it into the
-- button's Legend as IconData. Needs internet from the Core
-- (itunes.apple.com and *.mzstatic.com). The lookups are paced (Apple allows
-- about 20 a minute), so a full grid fills in over a minute or two the first
-- time; the answers are remembered in the app cache. Apple's own built-in
-- apps are not in the App Store, so those keep a text legend, as does anything
-- that fails. RefreshApps retries.
local APP_ICONS           = true   -- master switch
local APP_ICON_SIZE       = 256    -- px, square
local APP_ICON_COUNTRY    = "ca"   -- App Store storefront used for the lookup
local APP_ICON_LOOKUP_GAP = 3.5    -- seconds between lookups (rate limit)
local APP_ICON_CHROME     = false  -- false: image fills the control. true: inset in a normal button
local APP_ICON_PARALLEL   = 2      -- concurrent image downloads
local APP_ICON_TIMEOUT    = 10     -- seconds per request
local APP_ICON_MAX_BYTES  = 400000 -- skip anything bigger
-- Button legends (same rules as the Fire TV script).
local APP_LEGEND_LINE  = 10   -- characters per line that fit your button width
local APP_LEGEND_LINES = 2    -- max lines on a button
local APP_NAME_OVERRIDES = {
  ["com.apple.TVWatchList"]   = "Apple TV",
  ["com.apple.TVMusic"]       = "Music",
  ["com.apple.TVPhotos"]      = "Photos",
  ["com.apple.TVHomeSharing"] = "Computers",
}
local APP_NAME_STRIP = { " for Apple TV", " - Apple TV" }  -- suffixes to drop

-- Quick-launch list: edit freely. Order = button index. Legend = label.
-- Each entry needs ONE of:
--   pkg  = "bundle.id"      exact bundle ID
--   name = "text"           first installed app whose name contains this
--                           (case-insensitive) - handy when you do not know the
--                           bundle ID; RefreshApps logs every ID at DEBUG
--   url  = "scheme://..."   deep link
-- Optional: icon = "https://.../x.png" to supply artwork yourself.
local QUICK_LAUNCH = {
  { legend = "Netflix", pkg = "com.netflix.Netflix" },
  { legend = "YouTube", pkg = "com.google.ios.youtube" },
  { legend = "Prime",   pkg = "com.amazon.aiv.AIVApp" },
  { legend = "Disney+", pkg = "com.disney.disneyplus" },
  { legend = "Crave",   name = "Crave" },
  { legend = "CBC Gem", name = "CBC Gem" },
}

-- ===================== LOGGER ===============================================
local LEVELS = { ERROR = 1, WARN = 2, INFO = 3, DEBUG = 4, TRACE = 5 }
local LEVEL_NAMES = { "ERROR", "WARN", "INFO", "DEBUG", "TRACE" }
local logLines = {}
Options = {}  -- Options.HoldRepeat / Poll / KeepAwake -> control

local function currentLevel()
  local name = Controls.LogLevel and Controls.LogLevel.String or ""
  return LEVELS[name] or LEVELS[DEFAULT_LOG_LEVEL] or 3
end

local function now() return Timer.Now() end  -- seconds, float
local SOON = 0.001                           -- "on the next pass of the event loop"

local function stamp()
  return os.date("%H:%M:%S")
end

local function emit(level, fmt, ...)
  if LEVELS[level] > currentLevel() then return end
  local ok, msg = pcall(string.format, fmt, ...)
  if not ok then msg = tostring(fmt) end
  local line = string.format("%s %-5s %s", stamp(), level, msg)
  print(LOG_PREFIX .. " " .. line)
  if Controls.Log then
    table.insert(logLines, 1, line)
    while #logLines > LOG_LINES do table.remove(logLines) end
    Controls.Log.String = table.concat(logLines, "\n")
  end
end

local L = {
  error = function(fmt, ...) emit("ERROR", fmt, ...) end,
  warn  = function(fmt, ...) emit("WARN",  fmt, ...) end,
  info  = function(fmt, ...) emit("INFO",  fmt, ...) end,
  debug = function(fmt, ...) emit("DEBUG", fmt, ...) end,
  trace = function(fmt, ...) emit("TRACE", fmt, ...) end,
}

local function clearLog()
  logLines = {}
  if Controls.Log then Controls.Log.String = "" end
end

-- ----- counters -------------------------------------------------------------
local stats = { req = 0, ok = 0, fail = 0, retry = 0, conn = 0, lastRtt = 0, lastOk = "-", discover = "-" }
local function updateStats()
  if not Controls.Stats then return end
  Controls.Stats.String = string.format(
    "req %d  ok %d  fail %d  retry %d  connects %d  rtt %dms  lastOK %s  apps %s",
    stats.req, stats.ok, stats.fail, stats.retry, stats.conn, stats.lastRtt, stats.lastOk, stats.discover)
end

-- ===================== HELPERS ==============================================
local function trim(s) return (tostring(s or "")):match("^%s*(.-)%s*$") end

local function ip() return Controls.IP and trim(Controls.IP.String) or "" end

local memToken = ""   -- holds the credentials when there is no Token control
local function token()
  local t = Controls.Token and trim(Controls.Token.String) or ""
  if t == "" then t = memToken end
  if t == "" then t = trim(TOKEN_FALLBACK) end
  return t
end

local function storeToken(t)
  memToken = t
  if Controls.Token then Controls.Token.String = t end
end

local function maskToken(t)
  if t == nil or t == "" then return "(none)" end
  if #t <= 8 then return "***" end
  return t:sub(1, 4) .. "..." .. "(" .. #t .. " chars)"
end

local function setStatus(s)
  if Controls.Status then Controls.Status.String = s end
end

local function setOnline(b)
  if Controls.Online then Controls.Online.Boolean = b and true or false end
end

local function truncate(s, n)
  s = tostring(s or "")
  s = s:gsub("[\r\n]+", " ")
  if #s > n then return s:sub(1, n) .. "...(" .. #s .. " chars)" end
  return s
end

local function tohex(s)
  return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function unhex(h)
  return (h:gsub("%x%x", function(b) return string.char(tonumber(b, 16)) end))
end

-- A control with Count 1 is the control itself; Count > 1 is a 1-based
-- table of controls. Normalise to a table either way.
local function asArray(c)
  if c == nil then return {} end
  local ok, first = pcall(function() return c[1] end)
  if ok and first ~= nil then return c end
  return { c }
end

-- ===================== PERSISTENCE (media/ folder on the Core) =============
-- The Token control is part of the design: a "Save to Core & Run" from
-- Designer pushes the design's saved value and can blank it. The Core's
-- media/ folder survives reboots and pushes, so the credentials, the last
-- good port and the app cache are mirrored there, keyed by the Apple TV's IP.
local PERSIST_DIR = "media/" .. PERSIST_FOLDER

-- kind "core" is about this Core, not one Apple TV, so it is not keyed by IP
local function persistPath(kind)
  if kind == "core" then return PERSIST_DIR .. "/core.json" end
  local key = ip():gsub("[^%w]", "_")
  return string.format("%s/%s.%s.json", PERSIST_DIR, key, kind)
end

local persistWarned = false
local function persistWrite(kind, tbl)
  if not PERSIST_ENABLE or (ip() == "" and kind ~= "core") then return false end
  local ok, err = pcall(function()
    if dir and dir.get and dir.get(PERSIST_DIR) == nil then dir.create(PERSIST_DIR) end
    local f = assert(io.open(persistPath(kind), "w"))
    f:write(json.encode(tbl))
    f:close()
  end)
  if ok then
    L.debug("persist: wrote %s", persistPath(kind))
  elseif not persistWarned then
    persistWarned = true
    L.warn("persist: cannot write %s (%s) - create folder '%s' in Core Manager > Files, or set PERSIST_ENABLE=false", persistPath(kind), tostring(err), PERSIST_FOLDER)
  end
  return ok
end

local function persistRead(kind)
  if not PERSIST_ENABLE or (ip() == "" and kind ~= "core") then return nil end
  local ok, result = pcall(function()
    local f = io.open(persistPath(kind), "r")
    if not f then return nil end
    local s = f:read("*a"); f:close()
    if not s or s == "" then return nil end
    local t = json.decode(s)
    return type(t) == "table" and t or nil
  end)
  if ok then return result end
  L.debug("persist: read %s failed (%s)", persistPath(kind), tostring(result))
  return nil
end

-- Apple TV credentials are four hex fields separated by ':' (the first two are
-- 32-byte keys). Anything else in the Token box - a Fire TV token left over
-- from the sister script, say - is not ours and is never saved or restored.
local function looksLikeCreds(t)
  local a, b, c, d = trim(t):match("^(%x+):(%x+):(%x+):(%x+)$")
  return a ~= nil and #a == 64 and #b == 64 and #c % 2 == 0 and #d % 2 == 0
end

local function saveToken(tok)
  if looksLikeCreds(tok) then persistWrite("token", { token = tok, savedAt = os.date("%Y-%m-%d %H:%M:%S") }) end
end

local function loadToken()
  local t = persistRead("token")
  if t and type(t.token) == "string" and looksLikeCreds(t.token) then return t.token, t.savedAt end
  return nil
end

local function restoreToken()
  local ctl = Controls.Token and trim(Controls.Token.String) or ""
  local saved, when = loadToken()
  if looksLikeCreds(ctl) then
    if saved ~= ctl then
      saveToken(ctl)
      L.info("token: control value %s saved to %s", maskToken(ctl), persistPath("token"))
    end
    return
  end
  if ctl ~= "" then
    L.warn("token: the Token box held %d characters that are not Apple TV credentials (left over from another script?) - cleared", #ctl)
    storeToken("")
  end
  if saved then
    storeToken(saved)
    L.info("token: restored %s from %s (saved %s)", maskToken(saved), persistPath("token"), tostring(when))
  elseif looksLikeCreds(TOKEN_FALLBACK) then
    storeToken(trim(TOKEN_FALLBACK))
    L.info("token: using TOKEN_FALLBACK %s", maskToken(TOKEN_FALLBACK))
  end
end

-- ===================== BACKGROUND MATHS (small steps) =======================
-- Q-SYS stops any single call into a script - one EventHandler, one timer
-- tick, one socket event - after a fixed number of Lua instructions and logs
-- "Max execution limits exceeded". The public-key maths below needs tens of
-- millions of instructions, so it is cut into steps of known cost. runTask()
-- runs as many steps per timer tick as fit in the budget, then hands control
-- back to the Core and continues on the next tick.
--
--   runTask(name, build, done, alive)
--     build(add, finish)
--       add(cost, fn)   queue a step; cost = Lua instructions it may use.
--                       If fn returns true it is run again (that is a loop).
--       finish(...)     end the task; done(true, ...) receives the values.
--     done(ok, ... | errorText)
--     alive()           optional; when it returns false the task is dropped.
--
-- A helper that queues steps (the ...Steps functions) must be the LAST thing
-- its caller does, because steps run strictly in the order they were queued.
local Budget = { value = math.max(4000, math.floor(CPU_BUDGET)), limit = nil, rate = nil }
local LIMIT_TEXT = "execution limit"

local function runTask(name, build, done, alive)
  local fns, costs, head, tail = {}, {}, 1, 0
  local finished, results = false, nil
  local over, inTick, stepError = false, false, nil
  local t0, ticks = Timer.Now(), 0
  local stat = { ticks = 0 }      -- returned to the caller: how many ticks the task has used so far
  local function add(cost, fn) tail = tail + 1; fns[tail] = fn; costs[tail] = cost end
  local function finish(...) finished = true; results = table.pack(...) end

  local function fail(err)
    over = true
    err = tostring(err)
    L.error("task %s failed: %s", name, err)
    if err:lower():find(LIMIT_TEXT, 1, true) and Budget.value > 4000 then
      -- This Core allows less per call than assumed: halve the budget and remember it.
      Budget.value = math.max(4000, Budget.value // 2)
      L.warn("this Core's execution limit is lower than assumed - maths budget is now %d instructions per tick (remembered)", Budget.value)
      if Budget.save then Budget.save() end
    end
    done(false, err)
  end

  -- When the Core stops a call for running too long, nothing more in that
  -- call can be relied on - not even reporting the failure. So a tick that
  -- goes wrong simply stops, and this watchdog (always a fresh call) notices
  -- that the tick never finished.
  local function watchdog()
    if over then return end
    if alive and not alive() then over = true; return end
    if inTick then return fail(stepError or "a step was stopped by the Core's execution limit") end
    Timer.CallAfter(watchdog, 1.0)
  end

  local function tick()
    if over then return end
    if alive and not alive() then over = true; return end
    inTick = true
    ticks = ticks + 1
    stat.ticks = ticks
    local spent = 0
    while head <= tail and not finished do
      local cost = costs[head]
      if spent > 0 and spent + cost > Budget.value then break end
      spent = spent + cost
      local ok, again = pcall(fns[head])
      if not ok then stepError = again; return end       -- leave inTick set: the watchdog reports it
      if again ~= true then fns[head] = nil; head = head + 1 end
    end
    inTick = false
    if finished then
      over = true
      -- results are delivered on a fresh call, so whatever done() does starts with a full allowance
      return Timer.CallAfter(function()
        if alive and not alive() then return end
        L.debug("task %s: %dms in %d ticks", name, math.floor((Timer.Now() - t0) * 1000), ticks)
        done(true, table.unpack(results, 1, results.n))
      end, SOON)
    end
    if head > tail then stepError = "ended without a result"; inTick = true; return end
    Timer.CallAfter(tick, CPU_GAP)
  end

  local ok, err = pcall(build, add, finish)
  if not ok then stepError, inTick = err, true end
  Timer.CallAfter(watchdog, 1.0)
  if ok then Timer.CallAfter(tick, SOON) end
  return stat
end

-- Step costs in Lua 5.3 instructions. Measured with an instruction counter and
-- rounded up; the test suite fails if any step uses more than it declares.
local COST = {
  TAIL   = 6500,    -- glue between phases (a few field operations, a pack)
  INV    = 6000,    -- four passes of a field inversion / square-root chain
  LADDER = 8500,    -- one X25519 ladder rung
  PADD   = 10000,   -- one Edwards point addition
  MODL   = 28500,   -- a scalar reduction, or the scalar product of a signature
  ROWS   = 8000,    -- SRP_ROWS rows of one Montgomery multiplication
  HASH   = 13500,   -- SHA-512 of up to ~1 kB plus big-number glue
  HKDF   = 7000,    -- one key derivation (four hashes)
  PLAN   = 40000,   -- laying out the big SRP exponentiation
  CHACHA = 21500,   -- CHACHA_CHUNK bytes of ChaCha20
  POLY   = 16000,   -- POLY_CHUNK bytes of Poly1305
}

-- ===================== CRYPTO (plain Lua 5.3) ===============================
-- Direct (cheap enough for one call):
--   C.sha512 / C.hmac / C.hkdf / C.random
--   C.aeadEncrypt / C.aeadDecrypt          ChaCha20-Poly1305 (RFC 8439), small messages
-- In steps (queue with runTask):
--   C.aeadDecryptSteps                      the same for large frames
--   C.x25519Steps                           RFC 7748
--   C.edPublicSteps / edSignSteps / edVerifySteps      Ed25519 (RFC 8032)
--   C.srpPublicSteps / C.srpProofSteps      SRP-6a, 3072-bit group, SHA-512 (HAP flavour)
local C = { COST = COST }

-- Run a build function to completion in one go. For tests and tools only:
-- on a Core this would hit the execution limit.
function C.sync(build, meter)
  local q, head, results = {}, 1, nil
  local function add(cost, fn) q[#q + 1] = { cost, fn } end
  local function finish(...) results = table.pack(...) end
  build(add, finish)
  while head <= #q and not results do
    local s = q[head]
    local again
    if meter then again = meter(s[1], s[2]) else again = s[2]() end
    if again ~= true then head = head + 1 end
  end
  if not results then error("task ended without a result") end
  return table.unpack(results, 1, results.n)
end

-- ----- SHA-512 ---------------------------------------------------------------
do
  local K = { 
    0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
    0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
    0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
    0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
    0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
    0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
    0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
    0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
    0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
    0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
    0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
    0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
    0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
    0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
    0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
    0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
    0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
    0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
    0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
    0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817
   }
  local function sha512_lua(msg)
    local h0, h1, h2, h3 = 0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1
    local h4, h5, h6, h7 = 0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179
    local len = #msg
    msg = msg .. "\128" .. string.rep("\0", (111 - len) % 128) .. string.pack(">i8i8", 0, len * 8)
    local w = {}
    for off = 1, #msg, 128 do
      for i = 0, 15 do w[i] = string.unpack(">i8", msg, off + i * 8) end
      for i = 16, 79 do
        local a, b = w[i - 15], w[i - 2]
        local s0 = ((a >> 1) | (a << 63)) ~ ((a >> 8) | (a << 56)) ~ (a >> 7)
        local s1 = ((b >> 19) | (b << 45)) ~ ((b >> 61) | (b << 3)) ~ (b >> 6)
        w[i] = w[i - 16] + s0 + w[i - 7] + s1
      end
      local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
      for i = 0, 79 do
        local S1 = ((e >> 14) | (e << 50)) ~ ((e >> 18) | (e << 46)) ~ ((e >> 41) | (e << 23))
        local t1 = h + S1 + ((e & f) ~ (~e & g)) + K[i + 1] + w[i]
        local S0 = ((a >> 28) | (a << 36)) ~ ((a >> 34) | (a << 30)) ~ ((a >> 39) | (a << 25))
        local t2 = S0 + ((a & b) ~ (a & c) ~ (b & c))
        h = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2
      end
      h0 = h0 + a; h1 = h1 + b; h2 = h2 + c; h3 = h3 + d
      h4 = h4 + e; h5 = h5 + f; h6 = h6 + g; h7 = h7 + h
    end
    return string.pack(">i8i8i8i8i8i8i8i8", h0, h1, h2, h3, h4, h5, h6, h7)
  end
  C.sha512_lua = sha512_lua

  -- Prefer the Core's native SHA-512 when it is there and returns what we
  -- expect (the help does not say whether Crypto.Digest returns raw bytes or
  -- hex, so check against a known answer and adapt).
  local ABC = "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
  C.sha512, C.shaImpl = sha512_lua, "lua"
  if Crypto and Crypto.Digest then
    local ok, out = pcall(Crypto.Digest, "sha512", "abc")
    if ok and type(out) == "string" then
      if #out == 64 and tohex(out) == ABC then
        C.sha512 = function(m) return Crypto.Digest("sha512", m) end; C.shaImpl = "native"
      elseif #out == 128 and out:lower() == ABC then
        C.sha512 = function(m) return unhex(Crypto.Digest("sha512", m)) end; C.shaImpl = "native-hex"
      end
    end
  end

  function C.hmac(key, msg)
    if #key > 128 then key = C.sha512(key) end
    key = key .. string.rep("\0", 128 - #key)
    local ipad, opad = {}, {}
    for i = 1, 128 do
      local b = key:byte(i)
      ipad[i] = string.char(b ~ 0x36); opad[i] = string.char(b ~ 0x5c)
    end
    return C.sha512(table.concat(opad) .. C.sha512(table.concat(ipad) .. msg))
  end

  -- HKDF-SHA512, one 32-byte block (all HomeKit-style pairing ever asks for)
  function C.hkdf(salt, info, ikm)
    local prk = C.hmac(salt, ikm)
    return C.hmac(prk, info .. "\1"):sub(1, 32)
  end
end

-- Without a native digest every hash costs about 6,000 instructions per 128 bytes.
if C.shaImpl == "lua" then COST.MODL, COST.HASH, COST.HKDF = 52000, 54000, 60000 end

-- ----- random bytes ----------------------------------------------------------
-- The Core's Crypto.GetRandomBytes when present, always mixed through a
-- SHA-512 pool that also soaks up clocks, addresses and network traffic, so a
-- weak or missing system source never leaves keys predictable.
do
  local pool, counter, pending = "", 0, {}
  -- cheap: only notes the material; it is hashed in when bytes are next drawn
  function C.stir(extra)
    if extra ~= nil and #pending < 4 then pending[#pending + 1] = tostring(extra):sub(1, 40) end
  end
  local function mix(extra)
    counter = counter + 1
    pool = C.sha512(table.concat({ pool, tostring(os.time()), tostring(os.clock and os.clock() or 0), tostring(Timer.Now()),
      tostring({}), tostring(math.random(0, 0x7fffffff)), tostring(counter), table.concat(pending), extra or "" }, "|"))
    pending = {}
  end
  function C.random(n)
    local sys = ""
    if Crypto and Crypto.GetRandomBytes then
      local ok, r = pcall(Crypto.GetRandomBytes, 32)
      if ok and type(r) == "string" then sys = r:sub(1, 64) end
    end
    mix(sys)
    local out = {}
    for i = 1, math.ceil(n / 64) do out[i] = C.sha512(pool .. "emit" .. i) end
    mix("after")     -- the pool moves on, so earlier output cannot be recomputed from it
    return table.concat(out):sub(1, n)
  end
  -- initial seed: anything that differs between Cores / boots
  local seed = {}
  pcall(function() seed[#seed + 1] = tostring(System.LockingId) end)
  pcall(function() seed[#seed + 1] = tostring(System.Version) end)
  pcall(function() for _, itf in pairs(Network.Interfaces()) do seed[#seed + 1] = tostring(itf.Address) .. tostring(itf.MACAddress) end end)
  pcall(function() seed[#seed + 1] = os.date("%c") end)
  mix(table.concat(seed, ","):sub(1, 200))
end

-- ----- ChaCha20-Poly1305 -----------------------------------------------------
do
  local M32 = 0xffffffff
  local FMT16 = "<I4I4I4I4I4I4I4I4I4I4I4I4I4I4I4I4"
  local CHACHA_CHUNK, POLY_CHUNK = 512, 2048

  -- XOR `data` (a multiple of 64 bytes, or the final short piece) with the
  -- keystream starting at block `counter`.
  local function chachaXor(key, nonce, counter, data)
    local n = #data
    if n == 0 then return "" end
    local k0, k1, k2, k3, k4, k5, k6, k7 = string.unpack("<I4I4I4I4I4I4I4I4", key)
    local n0, n1, n2 = string.unpack("<I4I4I4", nonce)
    local padded = data .. string.rep("\0", (-n) % 64)
    local out = {}
    for off = 1, #padded, 64 do
      local c = counter & M32
      local x0, x1, x2, x3 = 0x61707865, 0x3320646e, 0x79622d32, 0x6b206574
      local x4, x5, x6, x7, x8, x9, x10, x11 = k0, k1, k2, k3, k4, k5, k6, k7
      local x12, x13, x14, x15 = c, n0, n1, n2
      for _ = 1, 10 do
        x0 = (x0 + x4) & 0xffffffff; x12 = x12 ~ x0; x12 = ((x12 << 16) | (x12 >> 16)) & 0xffffffff
        x8 = (x8 + x12) & 0xffffffff; x4 = x4 ~ x8; x4 = ((x4 << 12) | (x4 >> 20)) & 0xffffffff
        x0 = (x0 + x4) & 0xffffffff; x12 = x12 ~ x0; x12 = ((x12 << 8) | (x12 >> 24)) & 0xffffffff
        x8 = (x8 + x12) & 0xffffffff; x4 = x4 ~ x8; x4 = ((x4 << 7) | (x4 >> 25)) & 0xffffffff
        x1 = (x1 + x5) & 0xffffffff; x13 = x13 ~ x1; x13 = ((x13 << 16) | (x13 >> 16)) & 0xffffffff
        x9 = (x9 + x13) & 0xffffffff; x5 = x5 ~ x9; x5 = ((x5 << 12) | (x5 >> 20)) & 0xffffffff
        x1 = (x1 + x5) & 0xffffffff; x13 = x13 ~ x1; x13 = ((x13 << 8) | (x13 >> 24)) & 0xffffffff
        x9 = (x9 + x13) & 0xffffffff; x5 = x5 ~ x9; x5 = ((x5 << 7) | (x5 >> 25)) & 0xffffffff
        x2 = (x2 + x6) & 0xffffffff; x14 = x14 ~ x2; x14 = ((x14 << 16) | (x14 >> 16)) & 0xffffffff
        x10 = (x10 + x14) & 0xffffffff; x6 = x6 ~ x10; x6 = ((x6 << 12) | (x6 >> 20)) & 0xffffffff
        x2 = (x2 + x6) & 0xffffffff; x14 = x14 ~ x2; x14 = ((x14 << 8) | (x14 >> 24)) & 0xffffffff
        x10 = (x10 + x14) & 0xffffffff; x6 = x6 ~ x10; x6 = ((x6 << 7) | (x6 >> 25)) & 0xffffffff
        x3 = (x3 + x7) & 0xffffffff; x15 = x15 ~ x3; x15 = ((x15 << 16) | (x15 >> 16)) & 0xffffffff
        x11 = (x11 + x15) & 0xffffffff; x7 = x7 ~ x11; x7 = ((x7 << 12) | (x7 >> 20)) & 0xffffffff
        x3 = (x3 + x7) & 0xffffffff; x15 = x15 ~ x3; x15 = ((x15 << 8) | (x15 >> 24)) & 0xffffffff
        x11 = (x11 + x15) & 0xffffffff; x7 = x7 ~ x11; x7 = ((x7 << 7) | (x7 >> 25)) & 0xffffffff
        x0 = (x0 + x5) & 0xffffffff; x15 = x15 ~ x0; x15 = ((x15 << 16) | (x15 >> 16)) & 0xffffffff
        x10 = (x10 + x15) & 0xffffffff; x5 = x5 ~ x10; x5 = ((x5 << 12) | (x5 >> 20)) & 0xffffffff
        x0 = (x0 + x5) & 0xffffffff; x15 = x15 ~ x0; x15 = ((x15 << 8) | (x15 >> 24)) & 0xffffffff
        x10 = (x10 + x15) & 0xffffffff; x5 = x5 ~ x10; x5 = ((x5 << 7) | (x5 >> 25)) & 0xffffffff
        x1 = (x1 + x6) & 0xffffffff; x12 = x12 ~ x1; x12 = ((x12 << 16) | (x12 >> 16)) & 0xffffffff
        x11 = (x11 + x12) & 0xffffffff; x6 = x6 ~ x11; x6 = ((x6 << 12) | (x6 >> 20)) & 0xffffffff
        x1 = (x1 + x6) & 0xffffffff; x12 = x12 ~ x1; x12 = ((x12 << 8) | (x12 >> 24)) & 0xffffffff
        x11 = (x11 + x12) & 0xffffffff; x6 = x6 ~ x11; x6 = ((x6 << 7) | (x6 >> 25)) & 0xffffffff
        x2 = (x2 + x7) & 0xffffffff; x13 = x13 ~ x2; x13 = ((x13 << 16) | (x13 >> 16)) & 0xffffffff
        x8 = (x8 + x13) & 0xffffffff; x7 = x7 ~ x8; x7 = ((x7 << 12) | (x7 >> 20)) & 0xffffffff
        x2 = (x2 + x7) & 0xffffffff; x13 = x13 ~ x2; x13 = ((x13 << 8) | (x13 >> 24)) & 0xffffffff
        x8 = (x8 + x13) & 0xffffffff; x7 = x7 ~ x8; x7 = ((x7 << 7) | (x7 >> 25)) & 0xffffffff
        x3 = (x3 + x4) & 0xffffffff; x14 = x14 ~ x3; x14 = ((x14 << 16) | (x14 >> 16)) & 0xffffffff
        x9 = (x9 + x14) & 0xffffffff; x4 = x4 ~ x9; x4 = ((x4 << 12) | (x4 >> 20)) & 0xffffffff
        x3 = (x3 + x4) & 0xffffffff; x14 = x14 ~ x3; x14 = ((x14 << 8) | (x14 >> 24)) & 0xffffffff
        x9 = (x9 + x14) & 0xffffffff; x4 = x4 ~ x9; x4 = ((x4 << 7) | (x4 >> 25)) & 0xffffffff
      end
      local d0, d1, d2, d3, d4, d5, d6, d7, d8, d9, d10, d11, d12, d13, d14, d15 = string.unpack(FMT16, padded, off)
      out[#out + 1] = string.pack(FMT16,
        d0 ~ ((x0 + 0x61707865) & M32), d1 ~ ((x1 + 0x3320646e) & M32), d2 ~ ((x2 + 0x79622d32) & M32), d3 ~ ((x3 + 0x6b206574) & M32),
        d4 ~ ((x4 + k0) & M32), d5 ~ ((x5 + k1) & M32), d6 ~ ((x6 + k2) & M32), d7 ~ ((x7 + k3) & M32),
        d8 ~ ((x8 + k4) & M32), d9 ~ ((x9 + k5) & M32), d10 ~ ((x10 + k6) & M32), d11 ~ ((x11 + k7) & M32),
        d12 ~ ((x12 + c) & M32), d13 ~ ((x13 + n0) & M32), d14 ~ ((x14 + n1) & M32), d15 ~ ((x15 + n2) & M32))
      counter = counter + 1
    end
    return table.concat(out):sub(1, n)
  end

  -- Poly1305 as init / update (whole 16-byte blocks) / finish, so a long
  -- message can be fed in pieces.
  local function polyInit(key)
    local t0, t1, t2, t3 = string.unpack("<I4I4I4I4", key)
    local r0 = t0 & 0x3ffffff
    local r1 = ((t0 >> 26) | (t1 << 6)) & 0x3ffff03
    local r2 = ((t1 >> 20) | (t2 << 12)) & 0x3ffc0ff
    local r3 = ((t2 >> 14) | (t3 << 18)) & 0x3f03fff
    local r4 = (t3 >> 8) & 0x00fffff
    return { r0, r1, r2, r3, r4, 0, 0, 0, 0, 0, key }
  end

  local function polyUpdate(st, msg)   -- #msg must be a multiple of 16
    local r0, r1, r2, r3, r4 = st[1], st[2], st[3], st[4], st[5]
    local h0, h1, h2, h3, h4 = st[6], st[7], st[8], st[9], st[10]
    local s1, s2, s3, s4 = r1 * 5, r2 * 5, r3 * 5, r4 * 5
    for off = 1, #msg, 16 do
      local m0, m1, m2, m3 = string.unpack("<I4I4I4I4", msg, off)
      h0 = h0 + (m0 & 0x3ffffff)
      h1 = h1 + (((m0 >> 26) | (m1 << 6)) & 0x3ffffff)
      h2 = h2 + (((m1 >> 20) | (m2 << 12)) & 0x3ffffff)
      h3 = h3 + (((m2 >> 14) | (m3 << 18)) & 0x3ffffff)
      h4 = h4 + ((m3 >> 8) | 0x1000000)
      local d0 = h0 * r0 + h1 * s4 + h2 * s3 + h3 * s2 + h4 * s1
      local d1 = h0 * r1 + h1 * r0 + h2 * s4 + h3 * s3 + h4 * s2
      local d2 = h0 * r2 + h1 * r1 + h2 * r0 + h3 * s4 + h4 * s3
      local d3 = h0 * r3 + h1 * r2 + h2 * r1 + h3 * r0 + h4 * s4
      local d4 = h0 * r4 + h1 * r3 + h2 * r2 + h3 * r1 + h4 * r0
      local c = d0 >> 26; h0 = d0 & 0x3ffffff
      d1 = d1 + c; c = d1 >> 26; h1 = d1 & 0x3ffffff
      d2 = d2 + c; c = d2 >> 26; h2 = d2 & 0x3ffffff
      d3 = d3 + c; c = d3 >> 26; h3 = d3 & 0x3ffffff
      d4 = d4 + c; c = d4 >> 26; h4 = d4 & 0x3ffffff
      h0 = h0 + c * 5; c = h0 >> 26; h0 = h0 & 0x3ffffff
      h1 = h1 + c
    end
    st[6], st[7], st[8], st[9], st[10] = h0, h1, h2, h3, h4
  end

  local function polyFinish(st)
    local h0, h1, h2, h3, h4 = st[6], st[7], st[8], st[9], st[10]
    local c = h1 >> 26; h1 = h1 & 0x3ffffff
    h2 = h2 + c; c = h2 >> 26; h2 = h2 & 0x3ffffff
    h3 = h3 + c; c = h3 >> 26; h3 = h3 & 0x3ffffff
    h4 = h4 + c; c = h4 >> 26; h4 = h4 & 0x3ffffff
    h0 = h0 + c * 5; c = h0 >> 26; h0 = h0 & 0x3ffffff
    h1 = h1 + c
    local g0 = h0 + 5; c = g0 >> 26; g0 = g0 & 0x3ffffff
    local g1 = h1 + c; c = g1 >> 26; g1 = g1 & 0x3ffffff
    local g2 = h2 + c; c = g2 >> 26; g2 = g2 & 0x3ffffff
    local g3 = h3 + c; c = g3 >> 26; g3 = g3 & 0x3ffffff
    local g4 = h4 + c - (1 << 26)
    if g4 >= 0 then h0, h1, h2, h3, h4 = g0, g1, g2, g3, g4 end
    local f0 = (h0 | (h1 << 26)) & M32
    local f1 = ((h1 >> 6) | (h2 << 20)) & M32
    local f2 = ((h2 >> 12) | (h3 << 14)) & M32
    local f3 = ((h3 >> 18) | (h4 << 8)) & M32
    local p0, p1, p2, p3 = string.unpack("<I4I4I4I4", st[11], 17)
    local f = f0 + p0; f0 = f & M32
    f = f1 + p1 + (f >> 32); f1 = f & M32
    f = f2 + p2 + (f >> 32); f2 = f & M32
    f = f3 + p3 + (f >> 32); f3 = f & M32
    return string.pack("<I4I4I4I4", f0, f1, f2, f3)
  end

  local function oneTimeKey(key, nonce) return chachaXor(key, nonce, 0, string.rep("\0", 32)) end
  local function macInput(aad, ct)   -- always a multiple of 16 bytes
    return aad .. string.rep("\0", (-#aad) % 16) .. ct .. string.rep("\0", (-#ct) % 16) .. string.pack("<I8I8", #aad, #ct)
  end
  local function aeadTag(key, nonce, aad, ct)
    local st = polyInit(oneTimeKey(key, nonce))
    polyUpdate(st, macInput(aad, ct))
    return polyFinish(st)
  end

  -- nonce: 12 bytes. Returns ciphertext .. 16-byte tag. For small messages.
  function C.aeadEncrypt(key, nonce, plaintext, aad)
    aad = aad or ""
    local ct = chachaXor(key, nonce, 1, plaintext)
    return ct .. aeadTag(key, nonce, aad, ct)
  end

  -- Returns plaintext, or nil when the tag does not verify. For small messages.
  function C.aeadDecrypt(key, nonce, data, aad)
    aad = aad or ""
    if #data < 16 then return nil end
    local ct, tag = data:sub(1, -17), data:sub(-16)
    if aeadTag(key, nonce, aad, ct) ~= tag then return nil end
    return chachaXor(key, nonce, 1, ct)
  end

  -- Longest message the direct functions should be given in one call.
  C.AEAD_DIRECT_MAX = 384

  -- The same decryption for a message of any size; k(plaintext | nil).
  function C.aeadDecryptSteps(add, key, nonce, data, aad, k)
    aad = aad or ""
    if #data < 16 then return add(COST.TAIL, function() k(nil) end) end
    local ct, tag = data:sub(1, -17), data:sub(-16)
    local mac, st, pos = macInput(aad, ct), nil, 1
    add(COST.POLY, function()
      st = st or polyInit(oneTimeKey(key, nonce))
      polyUpdate(st, mac:sub(pos, pos + POLY_CHUNK - 1))
      pos = pos + POLY_CHUNK
      return pos <= #mac
    end)
    local parts, off, counter, good = {}, 1, 1, false
    add(COST.TAIL, function() good = polyFinish(st) == tag end)
    add(COST.CHACHA, function()
      if not good then return false end
      parts[#parts + 1] = chachaXor(key, nonce, counter, ct:sub(off, off + CHACHA_CHUNK - 1))
      off = off + CHACHA_CHUNK
      counter = counter + CHACHA_CHUNK // 64
      return off <= #ct
    end)
    add(COST.TAIL, function() k(good and table.concat(parts) or nil) end)
  end
end

-- ----- Curve25519 field + X25519 + Ed25519 -----------------------------------
-- The arithmetic is a port of the public-domain TweetNaCl reference: field
-- elements are 16 limbs of 16 bits held in 64-bit integers.
do
  local function gf() return { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } end
  local function copy(a) local r = {}; for i = 1, 16 do r[i] = a[i] end; return r end

  local function unpack25519(n)
    local o = {}
    for i = 1, 16 do o[i] = n:byte(2 * i - 1) | (n:byte(2 * i) << 8) end
    o[16] = o[16] & 0x7fff
    return o
  end

  local function car(o)
    for i = 1, 16 do
      local v = o[i] + 65536
      local c = v // 65536
      if i < 16 then o[i + 1] = o[i + 1] + c - 1 else o[1] = o[1] + 38 * (c - 1) end
      o[i] = v - c * 65536
    end
  end

  local function pack25519(n)
    local t, m = copy(n), {}
    car(t); car(t); car(t)
    for _ = 1, 2 do
      m[1] = t[1] - 0xffed
      for i = 2, 15 do
        m[i] = t[i] - 0xffff - ((m[i - 1] >> 16) & 1)
        m[i - 1] = m[i - 1] & 0xffff
      end
      m[16] = t[16] - 0x7fff - ((m[15] >> 16) & 1)
      local b = (m[16] >> 16) & 1
      m[15] = m[15] & 0xffff
      if b == 0 then t, m = m, t end
    end
    local out = {}
    for i = 1, 16 do out[i] = string.char(t[i] & 0xff, (t[i] >> 8) & 0xff) end
    return table.concat(out)
  end

  local function A(o, a, b) for i = 1, 16 do o[i] = a[i] + b[i] end end
  local function Z(o, a, b) for i = 1, 16 do o[i] = a[i] - b[i] end end

  -- Field multiplication and squaring, written out term by term (generated
  -- code): a third of the instructions of the looped version, and this is
  -- where nearly all of a connect's maths is spent.
  local function M(o, a, b)
    local a1, a2, a3, a4, a5, a6, a7, a8 = a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8]
    local a9, a10, a11, a12, a13, a14, a15, a16 = a[9], a[10], a[11], a[12], a[13], a[14], a[15], a[16]
    local b1, b2, b3, b4, b5, b6, b7, b8 = b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8]
    local b9, b10, b11, b12, b13, b14, b15, b16 = b[9], b[10], b[11], b[12], b[13], b[14], b[15], b[16]
    local t1 = a1 * b1
    local t2 = a1 * b2 + a2 * b1
    local t3 = a1 * b3 + a2 * b2 + a3 * b1
    local t4 = a1 * b4 + a2 * b3 + a3 * b2 + a4 * b1
    local t5 = a1 * b5 + a2 * b4 + a3 * b3 + a4 * b2 + a5 * b1
    local t6 = a1 * b6 + a2 * b5 + a3 * b4 + a4 * b3 + a5 * b2 + a6 * b1
    local t7 = a1 * b7 + a2 * b6 + a3 * b5 + a4 * b4 + a5 * b3 + a6 * b2 + a7 * b1
    local t8 = a1 * b8 + a2 * b7 + a3 * b6 + a4 * b5 + a5 * b4 + a6 * b3 + a7 * b2 + a8 * b1
    local t9 = a1 * b9 + a2 * b8 + a3 * b7 + a4 * b6 + a5 * b5 + a6 * b4 + a7 * b3 + a8 * b2 + a9 * b1
    local t10 = a1 * b10 + a2 * b9 + a3 * b8 + a4 * b7 + a5 * b6 + a6 * b5 + a7 * b4 + a8 * b3 + a9 * b2 + a10 * b1
    local t11 = a1 * b11 + a2 * b10 + a3 * b9 + a4 * b8 + a5 * b7 + a6 * b6 + a7 * b5 + a8 * b4 + a9 * b3 + a10 * b2 + a11 * b1
    local t12 = a1 * b12 + a2 * b11 + a3 * b10 + a4 * b9 + a5 * b8 + a6 * b7 + a7 * b6 + a8 * b5 + a9 * b4 + a10 * b3 + a11 * b2 + a12 * b1
    local t13 = a1 * b13 + a2 * b12 + a3 * b11 + a4 * b10 + a5 * b9 + a6 * b8 + a7 * b7 + a8 * b6 + a9 * b5 + a10 * b4 + a11 * b3 + a12 * b2 + a13 * b1
    local t14 = a1 * b14 + a2 * b13 + a3 * b12 + a4 * b11 + a5 * b10 + a6 * b9 + a7 * b8 + a8 * b7 + a9 * b6 + a10 * b5 + a11 * b4 + a12 * b3 + a13 * b2 + a14 * b1
    local t15 = a1 * b15 + a2 * b14 + a3 * b13 + a4 * b12 + a5 * b11 + a6 * b10 + a7 * b9 + a8 * b8 + a9 * b7 + a10 * b6 + a11 * b5 + a12 * b4 + a13 * b3 + a14 * b2 + a15 * b1
    local t16 = a1 * b16 + a2 * b15 + a3 * b14 + a4 * b13 + a5 * b12 + a6 * b11 + a7 * b10 + a8 * b9 + a9 * b8 + a10 * b7 + a11 * b6 + a12 * b5 + a13 * b4 + a14 * b3 + a15 * b2 + a16 * b1
    local t17 = a2 * b16 + a3 * b15 + a4 * b14 + a5 * b13 + a6 * b12 + a7 * b11 + a8 * b10 + a9 * b9 + a10 * b8 + a11 * b7 + a12 * b6 + a13 * b5 + a14 * b4 + a15 * b3 + a16 * b2
    local t18 = a3 * b16 + a4 * b15 + a5 * b14 + a6 * b13 + a7 * b12 + a8 * b11 + a9 * b10 + a10 * b9 + a11 * b8 + a12 * b7 + a13 * b6 + a14 * b5 + a15 * b4 + a16 * b3
    local t19 = a4 * b16 + a5 * b15 + a6 * b14 + a7 * b13 + a8 * b12 + a9 * b11 + a10 * b10 + a11 * b9 + a12 * b8 + a13 * b7 + a14 * b6 + a15 * b5 + a16 * b4
    local t20 = a5 * b16 + a6 * b15 + a7 * b14 + a8 * b13 + a9 * b12 + a10 * b11 + a11 * b10 + a12 * b9 + a13 * b8 + a14 * b7 + a15 * b6 + a16 * b5
    local t21 = a6 * b16 + a7 * b15 + a8 * b14 + a9 * b13 + a10 * b12 + a11 * b11 + a12 * b10 + a13 * b9 + a14 * b8 + a15 * b7 + a16 * b6
    local t22 = a7 * b16 + a8 * b15 + a9 * b14 + a10 * b13 + a11 * b12 + a12 * b11 + a13 * b10 + a14 * b9 + a15 * b8 + a16 * b7
    local t23 = a8 * b16 + a9 * b15 + a10 * b14 + a11 * b13 + a12 * b12 + a13 * b11 + a14 * b10 + a15 * b9 + a16 * b8
    local t24 = a9 * b16 + a10 * b15 + a11 * b14 + a12 * b13 + a13 * b12 + a14 * b11 + a15 * b10 + a16 * b9
    local t25 = a10 * b16 + a11 * b15 + a12 * b14 + a13 * b13 + a14 * b12 + a15 * b11 + a16 * b10
    local t26 = a11 * b16 + a12 * b15 + a13 * b14 + a14 * b13 + a15 * b12 + a16 * b11
    local t27 = a12 * b16 + a13 * b15 + a14 * b14 + a15 * b13 + a16 * b12
    local t28 = a13 * b16 + a14 * b15 + a15 * b14 + a16 * b13
    local t29 = a14 * b16 + a15 * b15 + a16 * b14
    local t30 = a15 * b16 + a16 * b15
    local t31 = a16 * b16
    t1 = t1 + 38 * t17
    t2 = t2 + 38 * t18
    t3 = t3 + 38 * t19
    t4 = t4 + 38 * t20
    t5 = t5 + 38 * t21
    t6 = t6 + 38 * t22
    t7 = t7 + 38 * t23
    t8 = t8 + 38 * t24
    t9 = t9 + 38 * t25
    t10 = t10 + 38 * t26
    t11 = t11 + 38 * t27
    t12 = t12 + 38 * t28
    t13 = t13 + 38 * t29
    t14 = t14 + 38 * t30
    t15 = t15 + 38 * t31
    local c
    t1 = t1 + 65536; c = t1 // 65536; t2 = t2 + c - 1; t1 = t1 - c * 65536
    t2 = t2 + 65536; c = t2 // 65536; t3 = t3 + c - 1; t2 = t2 - c * 65536
    t3 = t3 + 65536; c = t3 // 65536; t4 = t4 + c - 1; t3 = t3 - c * 65536
    t4 = t4 + 65536; c = t4 // 65536; t5 = t5 + c - 1; t4 = t4 - c * 65536
    t5 = t5 + 65536; c = t5 // 65536; t6 = t6 + c - 1; t5 = t5 - c * 65536
    t6 = t6 + 65536; c = t6 // 65536; t7 = t7 + c - 1; t6 = t6 - c * 65536
    t7 = t7 + 65536; c = t7 // 65536; t8 = t8 + c - 1; t7 = t7 - c * 65536
    t8 = t8 + 65536; c = t8 // 65536; t9 = t9 + c - 1; t8 = t8 - c * 65536
    t9 = t9 + 65536; c = t9 // 65536; t10 = t10 + c - 1; t9 = t9 - c * 65536
    t10 = t10 + 65536; c = t10 // 65536; t11 = t11 + c - 1; t10 = t10 - c * 65536
    t11 = t11 + 65536; c = t11 // 65536; t12 = t12 + c - 1; t11 = t11 - c * 65536
    t12 = t12 + 65536; c = t12 // 65536; t13 = t13 + c - 1; t12 = t12 - c * 65536
    t13 = t13 + 65536; c = t13 // 65536; t14 = t14 + c - 1; t13 = t13 - c * 65536
    t14 = t14 + 65536; c = t14 // 65536; t15 = t15 + c - 1; t14 = t14 - c * 65536
    t15 = t15 + 65536; c = t15 // 65536; t16 = t16 + c - 1; t15 = t15 - c * 65536
    t16 = t16 + 65536; c = t16 // 65536; t1 = t1 + 38 * (c - 1); t16 = t16 - c * 65536
    t1 = t1 + 65536; c = t1 // 65536; t2 = t2 + c - 1; t1 = t1 - c * 65536
    t2 = t2 + 65536; c = t2 // 65536; t3 = t3 + c - 1; t2 = t2 - c * 65536
    t3 = t3 + 65536; c = t3 // 65536; t4 = t4 + c - 1; t3 = t3 - c * 65536
    t4 = t4 + 65536; c = t4 // 65536; t5 = t5 + c - 1; t4 = t4 - c * 65536
    t5 = t5 + 65536; c = t5 // 65536; t6 = t6 + c - 1; t5 = t5 - c * 65536
    t6 = t6 + 65536; c = t6 // 65536; t7 = t7 + c - 1; t6 = t6 - c * 65536
    t7 = t7 + 65536; c = t7 // 65536; t8 = t8 + c - 1; t7 = t7 - c * 65536
    t8 = t8 + 65536; c = t8 // 65536; t9 = t9 + c - 1; t8 = t8 - c * 65536
    t9 = t9 + 65536; c = t9 // 65536; t10 = t10 + c - 1; t9 = t9 - c * 65536
    t10 = t10 + 65536; c = t10 // 65536; t11 = t11 + c - 1; t10 = t10 - c * 65536
    t11 = t11 + 65536; c = t11 // 65536; t12 = t12 + c - 1; t11 = t11 - c * 65536
    t12 = t12 + 65536; c = t12 // 65536; t13 = t13 + c - 1; t12 = t12 - c * 65536
    t13 = t13 + 65536; c = t13 // 65536; t14 = t14 + c - 1; t13 = t13 - c * 65536
    t14 = t14 + 65536; c = t14 // 65536; t15 = t15 + c - 1; t14 = t14 - c * 65536
    t15 = t15 + 65536; c = t15 // 65536; t16 = t16 + c - 1; t15 = t15 - c * 65536
    t16 = t16 + 65536; c = t16 // 65536; t1 = t1 + 38 * (c - 1); t16 = t16 - c * 65536
    o[1] = t1; o[2] = t2; o[3] = t3; o[4] = t4; o[5] = t5; o[6] = t6; o[7] = t7; o[8] = t8
    o[9] = t9; o[10] = t10; o[11] = t11; o[12] = t12; o[13] = t13; o[14] = t14; o[15] = t15; o[16] = t16
  end

  local function S(o, a)
    local a1, a2, a3, a4, a5, a6, a7, a8 = a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8]
    local a9, a10, a11, a12, a13, a14, a15, a16 = a[9], a[10], a[11], a[12], a[13], a[14], a[15], a[16]
    local t1 = a1 * a1
    local t2 = 2 * (a1 * a2)
    local t3 = 2 * (a1 * a3) + a2 * a2
    local t4 = 2 * (a1 * a4 + a2 * a3)
    local t5 = 2 * (a1 * a5 + a2 * a4) + a3 * a3
    local t6 = 2 * (a1 * a6 + a2 * a5 + a3 * a4)
    local t7 = 2 * (a1 * a7 + a2 * a6 + a3 * a5) + a4 * a4
    local t8 = 2 * (a1 * a8 + a2 * a7 + a3 * a6 + a4 * a5)
    local t9 = 2 * (a1 * a9 + a2 * a8 + a3 * a7 + a4 * a6) + a5 * a5
    local t10 = 2 * (a1 * a10 + a2 * a9 + a3 * a8 + a4 * a7 + a5 * a6)
    local t11 = 2 * (a1 * a11 + a2 * a10 + a3 * a9 + a4 * a8 + a5 * a7) + a6 * a6
    local t12 = 2 * (a1 * a12 + a2 * a11 + a3 * a10 + a4 * a9 + a5 * a8 + a6 * a7)
    local t13 = 2 * (a1 * a13 + a2 * a12 + a3 * a11 + a4 * a10 + a5 * a9 + a6 * a8) + a7 * a7
    local t14 = 2 * (a1 * a14 + a2 * a13 + a3 * a12 + a4 * a11 + a5 * a10 + a6 * a9 + a7 * a8)
    local t15 = 2 * (a1 * a15 + a2 * a14 + a3 * a13 + a4 * a12 + a5 * a11 + a6 * a10 + a7 * a9) + a8 * a8
    local t16 = 2 * (a1 * a16 + a2 * a15 + a3 * a14 + a4 * a13 + a5 * a12 + a6 * a11 + a7 * a10 + a8 * a9)
    local t17 = 2 * (a2 * a16 + a3 * a15 + a4 * a14 + a5 * a13 + a6 * a12 + a7 * a11 + a8 * a10) + a9 * a9
    local t18 = 2 * (a3 * a16 + a4 * a15 + a5 * a14 + a6 * a13 + a7 * a12 + a8 * a11 + a9 * a10)
    local t19 = 2 * (a4 * a16 + a5 * a15 + a6 * a14 + a7 * a13 + a8 * a12 + a9 * a11) + a10 * a10
    local t20 = 2 * (a5 * a16 + a6 * a15 + a7 * a14 + a8 * a13 + a9 * a12 + a10 * a11)
    local t21 = 2 * (a6 * a16 + a7 * a15 + a8 * a14 + a9 * a13 + a10 * a12) + a11 * a11
    local t22 = 2 * (a7 * a16 + a8 * a15 + a9 * a14 + a10 * a13 + a11 * a12)
    local t23 = 2 * (a8 * a16 + a9 * a15 + a10 * a14 + a11 * a13) + a12 * a12
    local t24 = 2 * (a9 * a16 + a10 * a15 + a11 * a14 + a12 * a13)
    local t25 = 2 * (a10 * a16 + a11 * a15 + a12 * a14) + a13 * a13
    local t26 = 2 * (a11 * a16 + a12 * a15 + a13 * a14)
    local t27 = 2 * (a12 * a16 + a13 * a15) + a14 * a14
    local t28 = 2 * (a13 * a16 + a14 * a15)
    local t29 = 2 * (a14 * a16) + a15 * a15
    local t30 = 2 * (a15 * a16)
    local t31 = a16 * a16
    t1 = t1 + 38 * t17
    t2 = t2 + 38 * t18
    t3 = t3 + 38 * t19
    t4 = t4 + 38 * t20
    t5 = t5 + 38 * t21
    t6 = t6 + 38 * t22
    t7 = t7 + 38 * t23
    t8 = t8 + 38 * t24
    t9 = t9 + 38 * t25
    t10 = t10 + 38 * t26
    t11 = t11 + 38 * t27
    t12 = t12 + 38 * t28
    t13 = t13 + 38 * t29
    t14 = t14 + 38 * t30
    t15 = t15 + 38 * t31
    local c
    t1 = t1 + 65536; c = t1 // 65536; t2 = t2 + c - 1; t1 = t1 - c * 65536
    t2 = t2 + 65536; c = t2 // 65536; t3 = t3 + c - 1; t2 = t2 - c * 65536
    t3 = t3 + 65536; c = t3 // 65536; t4 = t4 + c - 1; t3 = t3 - c * 65536
    t4 = t4 + 65536; c = t4 // 65536; t5 = t5 + c - 1; t4 = t4 - c * 65536
    t5 = t5 + 65536; c = t5 // 65536; t6 = t6 + c - 1; t5 = t5 - c * 65536
    t6 = t6 + 65536; c = t6 // 65536; t7 = t7 + c - 1; t6 = t6 - c * 65536
    t7 = t7 + 65536; c = t7 // 65536; t8 = t8 + c - 1; t7 = t7 - c * 65536
    t8 = t8 + 65536; c = t8 // 65536; t9 = t9 + c - 1; t8 = t8 - c * 65536
    t9 = t9 + 65536; c = t9 // 65536; t10 = t10 + c - 1; t9 = t9 - c * 65536
    t10 = t10 + 65536; c = t10 // 65536; t11 = t11 + c - 1; t10 = t10 - c * 65536
    t11 = t11 + 65536; c = t11 // 65536; t12 = t12 + c - 1; t11 = t11 - c * 65536
    t12 = t12 + 65536; c = t12 // 65536; t13 = t13 + c - 1; t12 = t12 - c * 65536
    t13 = t13 + 65536; c = t13 // 65536; t14 = t14 + c - 1; t13 = t13 - c * 65536
    t14 = t14 + 65536; c = t14 // 65536; t15 = t15 + c - 1; t14 = t14 - c * 65536
    t15 = t15 + 65536; c = t15 // 65536; t16 = t16 + c - 1; t15 = t15 - c * 65536
    t16 = t16 + 65536; c = t16 // 65536; t1 = t1 + 38 * (c - 1); t16 = t16 - c * 65536
    t1 = t1 + 65536; c = t1 // 65536; t2 = t2 + c - 1; t1 = t1 - c * 65536
    t2 = t2 + 65536; c = t2 // 65536; t3 = t3 + c - 1; t2 = t2 - c * 65536
    t3 = t3 + 65536; c = t3 // 65536; t4 = t4 + c - 1; t3 = t3 - c * 65536
    t4 = t4 + 65536; c = t4 // 65536; t5 = t5 + c - 1; t4 = t4 - c * 65536
    t5 = t5 + 65536; c = t5 // 65536; t6 = t6 + c - 1; t5 = t5 - c * 65536
    t6 = t6 + 65536; c = t6 // 65536; t7 = t7 + c - 1; t6 = t6 - c * 65536
    t7 = t7 + 65536; c = t7 // 65536; t8 = t8 + c - 1; t7 = t7 - c * 65536
    t8 = t8 + 65536; c = t8 // 65536; t9 = t9 + c - 1; t8 = t8 - c * 65536
    t9 = t9 + 65536; c = t9 // 65536; t10 = t10 + c - 1; t9 = t9 - c * 65536
    t10 = t10 + 65536; c = t10 // 65536; t11 = t11 + c - 1; t10 = t10 - c * 65536
    t11 = t11 + 65536; c = t11 // 65536; t12 = t12 + c - 1; t11 = t11 - c * 65536
    t12 = t12 + 65536; c = t12 // 65536; t13 = t13 + c - 1; t12 = t12 - c * 65536
    t13 = t13 + 65536; c = t13 // 65536; t14 = t14 + c - 1; t13 = t13 - c * 65536
    t14 = t14 + 65536; c = t14 // 65536; t15 = t15 + c - 1; t14 = t14 - c * 65536
    t15 = t15 + 65536; c = t15 // 65536; t16 = t16 + c - 1; t15 = t15 - c * 65536
    t16 = t16 + 65536; c = t16 // 65536; t1 = t1 + 38 * (c - 1); t16 = t16 - c * 65536
    o[1] = t1; o[2] = t2; o[3] = t3; o[4] = t4; o[5] = t5; o[6] = t6; o[7] = t7; o[8] = t8
    o[9] = t9; o[10] = t10; o[11] = t11; o[12] = t12; o[13] = t13; o[14] = t14; o[15] = t15; o[16] = t16
  end

  -- x^(2^255-21) (the inverse) when skipA/skipB = 2/4 from 253,
  -- x^(2^252-3) (for square roots) when skip = 1 from 250. k(result)
  local function powChainSteps(add, x, from, skipA, skipB, k)
    local c, a = copy(x), from
    add(COST.INV, function()
      for _ = 1, 4 do
        S(c, c)
        if a ~= skipA and a ~= skipB then M(c, c, x) end
        a = a - 1
        if a < 0 then return false end
      end
      return true
    end)
    add(COST.TAIL, function() k(c) end)
  end
  local function invSteps(add, x, k) powChainSteps(add, x, 253, 2, 4, k) end
  local function pow2523Steps(add, x, k) powChainSteps(add, x, 250, 1, 1, k) end

  local C121665 = gf(); C121665[1] = 0xDB41; C121665[2] = 1

  -- X25519: k(32-byte result). shared = (mySecret, theirPublic); public = (secret, C.X25519_BASE)
  function C.x25519Steps(add, n, p, k)
    local z = { n:byte(1, 32) }
    z[32] = (z[32] & 127) | 64
    z[1] = z[1] & 248
    local x = unpack25519(p)
    local a, b, c, d, e, f = gf(), copy(x), gf(), gf(), gf(), gf()
    a[1] = 1; d[1] = 1
    local i = 254
    add(COST.LADDER, function()
      local r = (z[(i >> 3) + 1] >> (i & 7)) & 1
      if r == 1 then a, b = b, a; c, d = d, c end
      A(e, a, c); Z(a, a, c); A(c, b, d); Z(b, b, d)
      S(d, e); S(f, a); M(a, c, a); M(c, b, e)
      A(e, a, c); Z(a, a, c); S(b, a); Z(c, d, f)
      M(a, c, C121665); A(a, a, d); M(c, c, a); M(a, d, f)
      M(d, b, x); S(b, e)
      if r == 1 then a, b = b, a; c, d = d, c end
      i = i - 1
      return i >= 0
    end)
    add(COST.TAIL, function()
      invSteps(add, c, function(ci) M(a, a, ci); k(pack25519(a)) end)
    end)
  end
  C.X25519_BASE = "\9" .. string.rep("\0", 31)

  -- ---- Ed25519 ----
  local function fromHexLE(h) return unpack25519(unhex(h)) end
  local D2 = fromHexLE("59f1b226949bd6eb56b183829a14e00030d1f3eef2808e19e7fcdf56dcd90624")
  local D  = fromHexLE("a3785913ca4deb75abd841414d0a700098e879777940c78c73fe6f2bee6c0352")
  local BX = fromHexLE("1ad5258f602d56c9b2a7259560c72c695cdcd6fd31e2a4c0fe536ecdd3366921")
  local BY = fromHexLE("5866666666666666666666666666666666666666666666666666666666666666")
  local SQRTM1 = fromHexLE("b0a00e4a271beec478e42fad0618432fa7d7fb3d99004d2b0bdfc14f8024832b")
  local GF0, GF1 = gf(), gf(); GF1[1] = 1
  local function identity() return { copy(GF0), copy(GF1), copy(GF1), copy(GF0) } end

  local function padd(p, q)   -- p = p + q (extended coordinates; q is only read; p may be q)
    local a, b, c, d, t, e, f, g, h = gf(), gf(), gf(), gf(), gf(), gf(), gf(), gf(), gf()
    Z(a, p[2], p[1]); Z(t, q[2], q[1]); M(a, a, t)
    A(b, p[1], p[2]); A(t, q[1], q[2]); M(b, b, t)
    M(c, p[4], q[4]); M(c, c, D2)
    M(d, p[3], q[3]); A(d, d, d)
    Z(e, b, a); Z(f, d, c); A(g, d, c); A(h, b, a)
    M(p[1], e, f); M(p[2], h, g); M(p[3], g, f); M(p[4], e, h)
  end

  local function packPointSteps(add, p, k)   -- k(32 bytes)
    invSteps(add, p[3], function(zi)
      local tx, ty = gf(), gf()
      M(tx, p[1], zi); M(ty, p[2], zi)
      local r = pack25519(ty)
      local par = pack25519(tx):byte(1) & 1
      k(r:sub(1, 31) .. string.char(r:byte(32) ~ (par << 7)))
    end)
  end

  -- s * q for any point q (q is consumed). Plain double-and-add. k(point)
  local function scalarmultSteps(add, q, s, k)
    local p = identity()
    local i, phase, b = 255, 1, 0
    add(COST.PADD, function()
      if phase == 1 then
        b = (s:byte((i >> 3) + 1) >> (i & 7)) & 1
        if b == 1 then p, q = q, p end
        padd(q, p)
        phase = 2
        return true
      end
      padd(p, p)
      if b == 1 then p, q = q, p end
      phase = 1
      i = i - 1
      return i >= 0
    end)
    add(COST.TAIL, function() k(p) end)
  end

  -- s * B for the fixed base point: 4 bits at a time from a 16-entry table
  -- (built once), about a third less work than double-and-add. k(point)
  local BASE_TABLE
  local function scalarbaseSteps(add, s, k)
    local function main()
      local p = identity()
      local j, phase = 63, 0
      add(COST.PADD, function()
        if phase < 4 then
          padd(p, p)
          phase = phase + 1
          return true
        end
        local byte = s:byte((j >> 1) + 1)
        local nib = (j & 1 == 1) and (byte >> 4) or (byte & 15)
        if nib ~= 0 then padd(p, BASE_TABLE[nib]) end
        phase = 0
        j = j - 1
        return j >= 0
      end)
      add(COST.TAIL, function() k(p) end)
    end
    if BASE_TABLE then return main() end
    local base = { copy(BX), copy(BY), copy(GF1), gf() }
    M(base[4], BX, BY)
    local t, n = { [1] = base }, 2
    add(COST.PADD, function()
      local q = { copy(t[n - 1][1]), copy(t[n - 1][2]), copy(t[n - 1][3]), copy(t[n - 1][4]) }
      padd(q, base)
      t[n] = q
      n = n + 1
      return n <= 15
    end)
    add(COST.TAIL, function() BASE_TABLE = t; main() end)
  end

  local LL = { 0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58, 0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14,
               0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10 }

  local function modL(x)   -- x[0..63] -> 32-byte string (x mod group order)
    for i = 63, 32, -1 do
      local carry = 0
      local j = i - 32
      while j < i - 12 do
        x[j] = x[j] + carry - 16 * x[i] * LL[j - (i - 32) + 1]
        carry = (x[j] + 128) // 256
        x[j] = x[j] - carry * 256
        j = j + 1
      end
      x[j] = x[j] + carry
      x[i] = 0
    end
    local carry = 0
    for j = 0, 31 do
      x[j] = x[j] + carry - (x[31] // 16) * LL[j + 1]
      carry = x[j] // 256
      x[j] = x[j] & 255
    end
    for j = 0, 31 do x[j] = x[j] - carry * LL[j + 1] end
    local r = {}
    for i = 0, 31 do
      x[i + 1] = x[i + 1] + (x[i] // 256)
      r[i + 1] = string.char(x[i] & 255)
    end
    return table.concat(r)
  end

  local function reduce(h)   -- 64-byte hash -> 32-byte scalar
    local x = {}
    for i = 0, 63 do x[i] = h:byte(i + 1) end
    return modL(x)
  end

  local function clampedScalar(seed)
    local d = C.sha512(seed)
    local a = string.char(d:byte(1) & 248) .. d:sub(2, 31) .. string.char((d:byte(32) & 127) | 64)
    return a, d:sub(33, 64)
  end

  -- k(32-byte public key)
  function C.edPublicSteps(add, seed, k)
    local a = clampedScalar(seed)
    scalarbaseSteps(add, a, function(p) packPointSteps(add, p, k) end)
  end

  -- k(64-byte signature)
  function C.edSignSteps(add, seed, pk, msg, k)
    local a, prefix = clampedScalar(seed)
    local r
    add(COST.MODL, function()
      r = reduce(C.sha512(prefix .. msg))
      scalarbaseSteps(add, r, function(p)
        packPointSteps(add, p, function(R)
          local h
          add(COST.MODL, function() h = reduce(C.sha512(R .. pk .. msg)) end)
          add(COST.MODL, function()
            local x, ab = {}, { a:byte(1, 32) }
            for i = 0, 63 do x[i] = 0 end
            for i = 0, 31 do x[i] = r:byte(i + 1) end
            for i = 0, 31 do
              local hi = h:byte(i + 1)
              for j = 0, 31 do x[i + j] = x[i + j] + hi * ab[j + 1] end
            end
            k(R .. modL(x))
          end)
        end)
      end)
    end)
  end

  -- k(true | false)
  function C.edVerifySteps(add, pk, msg, sig, k)
    if type(sig) ~= "string" or #sig ~= 64 or type(pk) ~= "string" or #pk ~= 32 then
      return add(COST.TAIL, function() k(false) end)
    end
    -- decompress the public key (negated), as TweetNaCl's unpackneg
    local r = { gf(), unpack25519(pk), copy(GF1), gf() }
    local t, chk, num, den, den2, den4, den6 = gf(), gf(), gf(), gf(), gf(), gf(), gf()
    add(COST.PADD, function()
      S(num, r[2]); M(den, num, D); Z(num, num, r[3]); A(den, r[3], den)
      S(den2, den); S(den4, den2); M(den6, den4, den2)
      M(t, den6, num); M(t, t, den)
      pow2523Steps(add, t, function(t2)
        local h
        add(COST.MODL, function() h = reduce(C.sha512(sig:sub(1, 32) .. pk .. msg)) end)
        add(COST.PADD + COST.TAIL, function()
          t = t2
          M(t, t, num); M(t, t, den); M(t, t, den); M(r[1], t, den)
          S(chk, r[1]); M(chk, chk, den)
          if pack25519(chk) ~= pack25519(num) then M(r[1], r[1], SQRTM1) end
          S(chk, r[1]); M(chk, chk, den)
          if pack25519(chk) ~= pack25519(num) then k(false); return end
          if (pack25519(r[1]):byte(1) & 1) == (pk:byte(32) >> 7) then Z(r[1], GF0, r[1]) end
          M(r[4], r[1], r[2])
          scalarmultSteps(add, r, h, function(p)
            scalarbaseSteps(add, sig:sub(33, 64), function(sb)
              add(COST.PADD, function()
                padd(p, sb)
                packPointSteps(add, p, function(bytes) k(bytes == sig:sub(1, 32)) end)
              end)
            end)
          end)
        end)
      end)
    end)
  end
end

-- ----- SRP-6a, 3072-bit group (RFC 5054), SHA-512 -----------------------------
-- Big numbers are 103 limbs of 30 bits, little-endian limb order, multiplied
-- in Montgomery form. One 3072-bit multiplication is ~140,000 instructions,
-- so even a single one is spread over several steps (SRP_ROWS rows each).
-- Only ever runs during pairing: about 2,300 multiplications in all.
do
  local NHEX  = "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD"
    .. "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
    .. "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F"
    .. "83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
    .. "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510"
    .. "15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7"
    .. "ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200C"
    .. "BBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF"
  local R2HEX = "1DF35DA5840647B2C29C3B048172E78EED1DBC9C45E66562CFD1E604CB348B88291D6810FBAE7F68EA3A22A2987781D8"
    .. "FCDDEB7010C8736D60E916281FCD3503D98A4D6732823D97553D9DCCF3560CD1F16227EB4E71E91D215D243C9FFF0230"
    .. "BBE2A5762EA698AEF65FCDE9D4BEF7BE5D97745A4150EEAE3360CD931FE39B44F8FAB86E90EF508C2276AF82C6ABB3CD"
    .. "9C66D427B306D61B35944D5F649CDCD06E809DF72265E3B67CBADB3A2F3491F1DC91E82EB3D973C0AE8CED566789AEF8"
    .. "49904AD8E72F9B12F2AFA087A60CF35A5ACA2F32D3573E679E94C69539FC99603CF35A152B802D7E06AD15B2A6383A41"
    .. "E274CD07655E74383FC8EF298F8428DC3E3DD9CED69FF33530B572E1AF25DFDAA48C32D48852999F642BCB5F6A203E00"
    .. "82D8133BF38E5ADB4BFA69BBA2B0000BEB492EA0036858077D8C73EE90FCCD8EE83AE191BE4EECC0EEA769D0A7ABF58C"
    .. "A3F439D5B3A07077C935DD78A885D449A3FF67400C354E6F72391FDB1BE96E807FE29CA9C39FFA8C8D241CD5AC8B4FB5"
  local KRHEX = "365B68E61D45406C2815CD2EF2E51E1256ED45217B3B736F93CA803DEF61C9EB4F54C7E07E4F84BE538E4580F5732ED1"
    .. "044440DBCC137E33CE9A35B2AC0CEAD3B7C5273946ADBBE6D5EF3263299B8A0728758F9EE5A17DAEC527998CDF74D7BA"
    .. "91C2D450EDD35F5BEBCC460F85BD58B58CDB23769B813828539D89335625DDEDF600E6FC8661C51B9039115AAF98DB6D"
    .. "2F666876980A4BD7458E1745D65929F60D786EAD5395225A490DC6347EB1964FC68B2312D0764051A0CD55B7494B6960"
    .. "8BB670726D0FB60F0BC669F0D163788B1ADF7559710B7C3F31F2DFEAA59F38237C96513F2B263B5CA53EC72B8F6E35A2"
    .. "9D63658D67072615577FDCD2F370EBA23276867A40F15DD41BD586A6677E576918CA40590A3759FE33FFB46A8B3C98B4"
    .. "36CD7C14B28AE0280C27195A0B134283B57FBDA973005D8B9BE8428014C7D33B1267A7D52356C7E858B72164010A5636"
    .. "3542EB2B6510BEEB105D08594C7ADE2F2CEA8C5C60B71A3C597F902D6A2AA5301738EDF44D15E2067C1E16B729C2B105"      -- H(N | pad(g)) * R mod N: the SRP multiplier k, ready to use
  local N0INV = 0x1
  local LIMBS, BITS, MASK = 103, 30, 0x3fffffff
  local SRP_ROWS = 8
  local Nb, N, R2, KR, ONE, G

  -- big-endian bytes -> limbs. n = exact limb count, or nil for "as many as needed"
  local function fromBytes(s, n)
    local r, acc, bits, idx = {}, 0, 0, 1
    for i = #s, 1, -1 do
      acc = acc | (s:byte(i) << bits)
      bits = bits + 8
      if bits >= BITS then
        r[idx] = acc & MASK; idx = idx + 1
        acc = acc >> BITS; bits = bits - BITS
      end
    end
    if bits > 0 then r[idx] = acc; idx = idx + 1 end
    if n then
      for i = idx, n do r[i] = 0 end
      for i = n + 1, #r do r[i] = nil end
    end
    return r
  end

  local function toBytes(a, nbytes)   -- big-endian, exactly nbytes long
    local out, acc, bits = {}, 0, 0
    for i = 1, #a do
      acc = acc | (a[i] << bits)
      bits = bits + BITS
      while bits >= 8 do
        out[#out + 1] = string.char(acc & 255)
        acc = acc >> 8; bits = bits - 8
      end
    end
    if bits > 0 then out[#out + 1] = string.char(acc & 255) end
    local s = table.concat(out):reverse()
    if #s > nbytes then return s:sub(#s - nbytes + 1) end
    return string.rep("\0", nbytes - #s) .. s
  end

  local function cmp(a, b, n)
    for i = n, 1, -1 do
      local x, y = a[i] or 0, b[i] or 0
      if x ~= y then return x < y and -1 or 1 end
    end
    return 0
  end

  local function sub(a, b, n)   -- (a - b) mod 2^(30n)
    local r, borrow = {}, 0
    for i = 1, n do
      local v = (a[i] or 0) - (b[i] or 0) - borrow
      if v < 0 then v = v + 0x40000000; borrow = 1 else borrow = 0 end
      r[i] = v
    end
    return r
  end

  local function addn(a, b)
    local n = math.max(#a, #b)
    local r, c = {}, 0
    for i = 1, n do
      local v = (a[i] or 0) + (b[i] or 0) + c
      r[i] = v & MASK; c = v >> BITS
    end
    r[n + 1] = c
    return r
  end

  local function mul(a, b)   -- plain product, for the short exponent a + u*x
    local na, nb = #a, #b
    local r = {}
    for i = 1, na + nb do r[i] = 0 end
    for i = 1, na do
      local ai, c = a[i], 0
      for j = 1, nb do
        local v = r[i + j - 1] + ai * b[j] + c
        r[i + j - 1] = v & MASK; c = v >> BITS
      end
      r[i + nb] = r[i + nb] + c
    end
    return r
  end

  local function isZero(a)
    for i = 1, #a do if a[i] ~= 0 then return false end end
    return true
  end

  local function init()
    if N then return end
    Nb = unhex(NHEX)
    N = fromBytes(Nb, LIMBS)
    R2 = fromBytes(unhex(R2HEX), LIMBS)
    KR = fromBytes(unhex(KRHEX), LIMBS)
    ONE = fromBytes("\1", LIMBS)
    G = fromBytes("\5", LIMBS)
  end

  -- One Montgomery multiplication a*b*R^-1 mod N, resumable row by row.
  local function mmStart(a, b)
    local t = {}
    for i = 1, LIMBS + 1 do t[i] = 0 end
    return { a = a, b = b, t = t, i = 1 }
  end

  -- Rows first..last of that multiplication. Generated code: the running
  -- value lives in 104 local variables and the modulus is written into the
  -- code as constants, which brings one row down to 8 instructions per limb
  -- (a loop over tables needs 13). Pairing time is almost entirely spent here.
  local function mmRows(a, b, t, first, last)
    local t1, t2, t3, t4, t5, t6, t7, t8 = t[1], t[2], t[3], t[4], t[5], t[6], t[7], t[8]
    local t9, t10, t11, t12, t13, t14, t15, t16 = t[9], t[10], t[11], t[12], t[13], t[14], t[15], t[16]
    local t17, t18, t19, t20, t21, t22, t23, t24 = t[17], t[18], t[19], t[20], t[21], t[22], t[23], t[24]
    local t25, t26, t27, t28, t29, t30, t31, t32 = t[25], t[26], t[27], t[28], t[29], t[30], t[31], t[32]
    local t33, t34, t35, t36, t37, t38, t39, t40 = t[33], t[34], t[35], t[36], t[37], t[38], t[39], t[40]
    local t41, t42, t43, t44, t45, t46, t47, t48 = t[41], t[42], t[43], t[44], t[45], t[46], t[47], t[48]
    local t49, t50, t51, t52, t53, t54, t55, t56 = t[49], t[50], t[51], t[52], t[53], t[54], t[55], t[56]
    local t57, t58, t59, t60, t61, t62, t63, t64 = t[57], t[58], t[59], t[60], t[61], t[62], t[63], t[64]
    local t65, t66, t67, t68, t69, t70, t71, t72 = t[65], t[66], t[67], t[68], t[69], t[70], t[71], t[72]
    local t73, t74, t75, t76, t77, t78, t79, t80 = t[73], t[74], t[75], t[76], t[77], t[78], t[79], t[80]
    local t81, t82, t83, t84, t85, t86, t87, t88 = t[81], t[82], t[83], t[84], t[85], t[86], t[87], t[88]
    local t89, t90, t91, t92, t93, t94, t95, t96 = t[89], t[90], t[91], t[92], t[93], t[94], t[95], t[96]
    local t97, t98, t99, t100, t101, t102, t103, t104 = t[97], t[98], t[99], t[100], t[101], t[102], t[103], t[104]
    local ai, m, v, c
    for i = first, last do
      ai = a[i]
      v = t1 + ai * b[1]
      m = v & 0x3fffffff
      v = v + m * 0x3fffffff
      c = v >> 30
      v = t2 + ai * b[2] + m * 0x3fffffff + c; t1 = v & 0x3fffffff; c = v >> 30
      v = t3 + ai * b[3] + m * 0x13ad2caf + c; t2 = v & 0x3fffffff; c = v >> 30
      v = t4 + ai * b[4] + m * 0x20b4482a + c; t3 = v & 0x3fffffff; c = v >> 30
      v = t5 + ai * b[5] + m * 0x3d108e4b + c; t4 = v & 0x3fffffff; c = v >> 30
      v = t6 + ai * b[6] + m * 0x2d6ff383 + c; t5 = v & 0x3fffffff; c = v >> 30
      v = t7 + ai * b[7] + m * 0x1ab3143d + c; t6 = v & 0x3fffffff; c = v >> 30
      v = t8 + ai * b[8] + m * 0x13e81d39 + c; t7 = v & 0x3fffffff; c = v >> 30
      v = t9 + ai * b[9] + m * 0x06e208e2 + c; t8 = v & 0x3fffffff; c = v >> 30
      v = t10 + ai * b[10] + m * 0x2302eb65 + c; t9 = v & 0x3fffffff; c = v >> 30
      v = t11 + ai * b[11] + m * 0x16c77098 + c; t10 = v & 0x3fffffff; c = v >> 30
      v = t12 + ai * b[12] + m * 0x15de9857 + c; t11 = v & 0x3fffffff; c = v >> 30
      v = t13 + ai * b[13] + m * 0x0cbbe117 + c; t12 = v & 0x3fffffff; c = v >> 30
      v = t14 + ai * b[14] + m * 0x205dec80 + c; t13 = v & 0x3fffffff; c = v >> 30
      v = t15 + ai * b[15] + m * 0x0521f2b1 + c; t14 = v & 0x3fffffff; c = v >> 30
      v = t16 + ai * b[16] + m * 0x0fb21a99 + c; t15 = v & 0x3fffffff; c = v >> 30
      v = t17 + ai * b[17] + m * 0x18760273 + c; t16 = v & 0x3fffffff; c = v >> 30
      v = t18 + ai * b[18] + m * 0x26282193 + c; t17 = v & 0x3fffffff; c = v >> 30
      v = t19 + ai * b[19] + m * 0x12ffa06d + c; t18 = v & 0x3fffffff; c = v >> 30
      v = t20 + ai * b[20] + m * 0x34bb9afc + c; t19 = v & 0x3fffffff; c = v >> 30
      v = t21 + ai * b[21] + m * 0x23d2261a + c; t20 = v & 0x3fffffff; c = v >> 30
      v = t22 + ai * b[22] + m * 0x1586773b + c; t21 = v & 0x3fffffff; c = v >> 30
      v = t23 + ai * b[23] + m * 0x094e04a2 + c; t22 = v & 0x3fffffff; c = v >> 30
      v = t24 + ai * b[24] + m * 0x0cf5c7a3 + c; t23 = v & 0x3fffffff; c = v >> 30
      v = t25 + ai * b[25] + m * 0x2e8cdb09 + c; t24 = v & 0x3fffffff; c = v >> 30
      v = t26 + ai * b[26] + m * 0x131eafd6 + c; t25 = v & 0x3fffffff; c = v >> 30
      v = t27 + ai * b[27] + m * 0x385a6e1e + c; t26 = v & 0x3fffffff; c = v >> 30
      v = t28 + ai * b[28] + m * 0x1f6ce5c3 + c; t27 = v & 0x3fffffff; c = v >> 30
      v = t29 + ai * b[29] + m * 0x175d060c + c; t28 = v & 0x3fffffff; c = v >> 30
      v = t30 + ai * b[30] + m * 0x2a2ba9c5 + c; t29 = v & 0x3fffffff; c = v >> 30
      v = t31 + ai * b[31] + m * 0x058dbef0 + c; t30 = v & 0x3fffffff; c = v >> 30
      v = t32 + ai * b[32] + m * 0x3b3ee141 + c; t31 = v & 0x3fffffff; c = v >> 30
      v = t33 + ai * b[33] + m * 0x1f1cba64 + c; t32 = v & 0x3fffffff; c = v >> 30
      v = t34 + ai * b[34] + m * 0x215486af + c; t33 = v & 0x3fffffff; c = v >> 30
      v = t35 + ai * b[35] + m * 0x0507a33a + c; t34 = v & 0x3fffffff; c = v >> 30
      v = t36 + ai * b[36] + m * 0x0cc5c341 + c; t35 = v & 0x3fffffff; c = v >> 30
      v = t37 + ai * b[37] + m * 0x2ac42dad + c; t36 = v & 0x3fffffff; c = v >> 30
      v = t38 + ai * b[38] + m * 0x0a396a2a + c; t37 = v & 0x3fffffff; c = v >> 30
      v = t39 + ai * b[39] + m * 0x20510157 + c; t38 = v & 0x3fffffff; c = v >> 30
      v = t40 + ai * b[40] + m * 0x0986263e + c; t39 = v & 0x3fffffff; c = v >> 30
      v = t41 + ai * b[41] + m * 0x2ae515d2 + c; t40 = v & 0x3fffffff; c = v >> 30
      v = t42 + ai * b[42] + m * 0x25f3aa55 + c; t41 = v & 0x3fffffff; c = v >> 30
      v = t43 + ai * b[43] + m * 0x31839954 + c; t42 = v & 0x3fffffff; c = v >> 30
      v = t44 + ai * b[44] + m * 0x3da55605 + c; t43 = v & 0x3fffffff; c = v >> 30
      v = t45 + ai * b[45] + m * 0x09de2bcb + c; t44 = v & 0x3fffffff; c = v >> 30
      v = t46 + ai * b[46] + m * 0x01bd314b + c; t45 = v & 0x3fffffff; c = v >> 30
      v = t47 + ai * b[47] + m * 0x3b5c55df + c; t46 = v & 0x3fffffff; c = v >> 30
      v = t48 + ai * b[48] + m * 0x3b01e8a3 + c; t47 = v & 0x3fffffff; c = v >> 30
      v = t49 + ai * b[49] + m * 0x1b2783a2 + c; t48 = v & 0x3fffffff; c = v >> 30
      v = t50 + ai * b[50] + m * 0x203a180e + c; t49 = v & 0x3fffffff; c = v >> 30
      v = t51 + ai * b[51] + m * 0x39e772c1 + c; t50 = v & 0x3fffffff; c = v >> 30
      v = t52 + ai * b[52] + m * 0x0db38ef8 + c; t51 = v & 0x3fffffff; c = v >> 30
      v = t53 + ai * b[53] + m * 0x105e462e + c; t52 = v & 0x3fffffff; c = v >> 30
      v = t54 + ai * b[54] + m * 0x2085f0ca + c; t53 = v & 0x3fffffff; c = v >> 30
      v = t55 + ai * b[55] + m * 0x06c08ca1 + c; t54 = v & 0x3fffffff; c = v >> 30
      v = t56 + ai * b[56] + m * 0x26013c5d + c; t55 = v & 0x3fffffff; c = v >> 30
      v = t57 + ai * b[57] + m * 0x354e4abc + c; t56 = v & 0x3fffffff; c = v >> 30
      v = t58 + ai * b[58] + m * 0x19b59c30 + c; t57 = v & 0x3fffffff; c = v >> 30
      v = t59 + ai * b[59] + m * 0x10770969 + c; t58 = v & 0x3fffffff; c = v >> 30
      v = t60 + ai * b[60] + m * 0x2ee7b54a + c; t59 = v & 0x3fffffff; c = v >> 30
      v = t61 + ai * b[61] + m * 0x16208552 + c; t60 = v & 0x3fffffff; c = v >> 30
      v = t62 + ai * b[62] + m * 0x18718bcd + c; t61 = v & 0x3fffffff; c = v >> 30
      v = t63 + ai * b[63] + m * 0x3dca3ad9 + c; t62 = v & 0x3fffffff; c = v >> 30
      v = t64 + ai * b[64] + m * 0x20d95748 + c; t63 = v & 0x3fffffff; c = v >> 30
      v = t65 + ai * b[65] + m * 0x3d24cf5f + c; t64 = v & 0x3fffffff; c = v >> 30
      v = t66 + ai * b[66] + m * 0x2458fea3 + c; t65 = v & 0x3fffffff; c = v >> 30
      v = t67 + ai * b[67] + m * 0x055d39a6 + c; t66 = v & 0x3fffffff; c = v >> 30
      v = t68 + ai * b[68] + m * 0x36920d87 + c; t67 = v & 0x3fffffff; c = v >> 30
      v = t69 + ai * b[69] + m * 0x23bf0598 + c; t68 = v & 0x3fffffff; c = v >> 30
      v = t70 + ai * b[70] + m * 0x01f2e285 + c; t69 = v & 0x3fffffff; c = v >> 30
      v = t71 + ai * b[71] + m * 0x05b3dc20 + c; t70 = v & 0x3fffffff; c = v >> 30
      v = t72 + ai * b[72] + m * 0x19947b39 + c; t71 = v & 0x3fffffff; c = v >> 30
      v = t73 + ai * b[73] + m * 0x1fe64928 + c; t72 = v & 0x3fffffff; c = v >> 30
      v = t74 + ai * b[74] + m * 0x1045f12c + c; t73 = v & 0x3fffffff; c = v >> 30
      v = t75 + ai * b[75] + m * 0x3a5ae9f2 + c; t74 = v & 0x3fffffff; c = v >> 30
      v = t76 + ai * b[76] + m * 0x3ed6a267 + c; t75 = v & 0x3fffffff; c = v >> 30
      v = t77 + ai * b[77] + m * 0x2dee386b + c; t76 = v & 0x3fffffff; c = v >> 30
      v = t78 + ai * b[78] + m * 0x1bd01adf + c; t77 = v & 0x3fffffff; c = v >> 30
      v = t79 + ai * b[79] + m * 0x30bff5cb + c; t78 = v & 0x3fffffff; c = v >> 30
      v = t80 + ai * b[80] + m * 0x298dfb5a + c; t79 = v & 0x3fffffff; c = v >> 30
      v = t81 + ai * b[81] + m * 0x344c42e9 + c; t80 = v & 0x3fffffff; c = v >> 30
      v = t82 + ai * b[82] + m * 0x0979fb1b + c; t81 = v & 0x3fffffff; c = v >> 30
      v = t83 + ai * b[83] + m * 0x085b5766 + c; t82 = v & 0x3fffffff; c = v >> 30
      v = t84 + ai * b[84] + m * 0x14709179 + c; t83 = v & 0x3fffffff; c = v >> 30
      v = t85 + ai * b[85] + m * 0x21356d6d + c; t84 = v & 0x3fffffff; c = v >> 30
      v = t86 + ai * b[86] + m * 0x3c50dd3f + c; t85 = v & 0x3fffffff; c = v >> 30
      v = t87 + ai * b[87] + m * 0x30a6df25 + c; t86 = v & 0x3fffffff; c = v >> 30
      v = t88 + ai * b[88] + m * 0x10c6cc0a + c; t87 = v & 0x3fffffff; c = v >> 30
      v = t89 + ai * b[89] + m * 0x19b3cd3a + c; t88 = v & 0x3fffffff; c = v >> 30
      v = t90 + ai * b[90] + m * 0x1377be54 + c; t89 = v & 0x3fffffff; c = v >> 30
      v = t91 + ai * b[91] + m * 0x0798e340 + c; t90 = v & 0x3fffffff; c = v >> 30
      v = t92 + ai * b[92] + m * 0x08945282 + c; t91 = v & 0x3fffffff; c = v >> 30
      v = t93 + ai * b[93] + m * 0x263b139b + c; t92 = v & 0x3fffffff; c = v >> 30
      v = t94 + ai * b[94] + m * 0x10082efa + c; t93 = v & 0x3fffffff; c = v >> 30
      v = t95 + ai * b[95] + m * 0x08a67cc7 + c; t94 = v & 0x3fffffff; c = v >> 30
      v = t96 + ai * b[96] + m * 0x0a409382 + c; t95 = v & 0x3fffffff; c = v >> 30
      v = t97 + ai * b[97] + m * 0x00dc1cd1 + c; t96 = v & 0x3fffffff; c = v >> 30
      v = t98 + ai * b[98] + m * 0x13198a2e + c; t97 = v & 0x3fffffff; c = v >> 30
      v = t99 + ai * b[99] + m * 0x168c234c + c; t98 = v & 0x3fffffff; c = v >> 30
      v = t100 + ai * b[100] + m * 0x03f6a888 + c; t99 = v & 0x3fffffff; c = v >> 30
      v = t101 + ai * b[101] + m * 0x3fffffc9 + c; t100 = v & 0x3fffffff; c = v >> 30
      v = t102 + ai * b[102] + m * 0x3fffffff + c; t101 = v & 0x3fffffff; c = v >> 30
      v = t103 + ai * b[103] + m * 0x00000fff + c; t102 = v & 0x3fffffff; c = v >> 30
      v = t104 + c; t103 = v & 0x3fffffff; t104 = v >> 30
    end
    t[1] = t1; t[2] = t2; t[3] = t3; t[4] = t4; t[5] = t5; t[6] = t6; t[7] = t7; t[8] = t8
    t[9] = t9; t[10] = t10; t[11] = t11; t[12] = t12; t[13] = t13; t[14] = t14; t[15] = t15; t[16] = t16
    t[17] = t17; t[18] = t18; t[19] = t19; t[20] = t20; t[21] = t21; t[22] = t22; t[23] = t23; t[24] = t24
    t[25] = t25; t[26] = t26; t[27] = t27; t[28] = t28; t[29] = t29; t[30] = t30; t[31] = t31; t[32] = t32
    t[33] = t33; t[34] = t34; t[35] = t35; t[36] = t36; t[37] = t37; t[38] = t38; t[39] = t39; t[40] = t40
    t[41] = t41; t[42] = t42; t[43] = t43; t[44] = t44; t[45] = t45; t[46] = t46; t[47] = t47; t[48] = t48
    t[49] = t49; t[50] = t50; t[51] = t51; t[52] = t52; t[53] = t53; t[54] = t54; t[55] = t55; t[56] = t56
    t[57] = t57; t[58] = t58; t[59] = t59; t[60] = t60; t[61] = t61; t[62] = t62; t[63] = t63; t[64] = t64
    t[65] = t65; t[66] = t66; t[67] = t67; t[68] = t68; t[69] = t69; t[70] = t70; t[71] = t71; t[72] = t72
    t[73] = t73; t[74] = t74; t[75] = t75; t[76] = t76; t[77] = t77; t[78] = t78; t[79] = t79; t[80] = t80
    t[81] = t81; t[82] = t82; t[83] = t83; t[84] = t84; t[85] = t85; t[86] = t86; t[87] = t87; t[88] = t88
    t[89] = t89; t[90] = t90; t[91] = t91; t[92] = t92; t[93] = t93; t[94] = t94; t[95] = t95; t[96] = t96
    t[97] = t97; t[98] = t98; t[99] = t99; t[100] = t100; t[101] = t101; t[102] = t102; t[103] = t103; t[104] = t104
  end

  local function mmRun(st, rows)   -- -> result limbs when finished, else nil
    local n = LIMBS
    local last = st.i + rows - 1
    if last > n then last = n end
    mmRows(st.a, st.b, st.t, st.i, last)
    st.i = last + 1
    if last < n then return nil end
    local t = st.t
    if t[n + 1] ~= 0 or cmp(t, N, n) >= 0 then return sub(t, N, n) end
    t[n + 1] = nil
    return t
  end

  -- Runs a stream of multiplications. nextOp() -> a, b, sink (or nil at the
  -- end); sink(result) receives each product. Then continues with k().
  local function planSteps(add, nextOp, k)
    local cur, sink
    add(COST.ROWS, function()
      if not cur then
        local a, b, s = nextOp()
        if not a then return false end
        cur, sink = mmStart(a, b), s
      end
      local r = mmRun(cur, SRP_ROWS)
      if r then
        cur = nil
        sink(r)
      end
      return true
    end)
    add(COST.TAIL, function() k() end)
  end

  -- Powers of the generator: GT[i] = g^(16^i), i = 0..127 (Montgomery form).
  -- 508 squarings to build, once per script run and before the PIN is known;
  -- after that g^e for any exponent up to 512 bits is about 140
  -- multiplications instead of about 650.
  local GT
  local function tableOps()
    local t, cur, i, sq, started = {}, nil, 0, 0, false
    return function()
      if not started then
        started = true
        return G, R2, function(r) cur = r; t[0] = r end
      end
      if i >= 127 then GT = t; return nil end
      return cur, cur, function(r)
        cur = r
        sq = sq + 1
        if sq == 4 then sq = 0; i = i + 1; t[i] = r end
      end
    end
  end

  local function withTable(add, cont)
    if GT then return cont() end
    planSteps(add, tableOps(), cont)
  end

  -- g^e from the table. exp: big-endian bytes (at most 64). onResult(limbs).
  -- For each digit value d = 15..1: fold the table entries whose digit is d
  -- into a running product, and fold the running product into the result.
  local function fixedOps(exp, onResult)
    local byDigit = {}
    for d = 1, 15 do byDigit[d] = {} end
    local n = #exp
    for idx = 0, 2 * n - 1 do
      local byte = exp:byte(n - (idx >> 1))
      local nib = (idx & 1 == 0) and (byte & 15) or (byte >> 4)
      if nib ~= 0 then
        local l = byDigit[nib]
        l[#l + 1] = idx
      end
    end
    local d, pos, run, acc, finished = 15, 1, nil, nil, false
    return function()
      while d >= 1 do
        local l = byDigit[d]
        if pos <= #l then
          local entry = GT[l[pos]]
          pos = pos + 1
          if run then return run, entry, function(r) run = r end end
          run = entry
        else
          d = d - 1
          pos = 1
          if run then
            if acc then return acc, run, function(r) acc = r end end
            acc = run
          end
        end
      end
      if finished then return nil end
      finished = true
      if acc then return acc, ONE, onResult end
      onResult(ONE)
      return nil
    end
  end

  -- Sliding-window plan for base^exp: a list whose first entry is the odd
  -- power to start from; after that 0 = square, odd k = multiply by base^k.
  local function slidingPlan(exp)
    local bits = {}
    for i = 1, #exp do
      local byte = exp:byte(i)
      for sh = 7, 0, -1 do bits[#bits + 1] = (byte >> sh) & 1 end
    end
    local n, i, plan = #bits, 1, {}
    while i <= n and bits[i] == 0 do i = i + 1 end
    while i <= n do
      if bits[i] == 0 then
        plan[#plan + 1] = 0
        i = i + 1
      else
        local j = i + 4
        if j > n then j = n end
        while bits[j] == 0 do j = j - 1 end
        local v = 0
        for q = i, j do v = (v << 1) | bits[q] end
        if #plan > 0 then for _ = i, j do plan[#plan + 1] = 0 end end
        plan[#plan + 1] = v
        i = j + 1
      end
    end
    return plan
  end

  -- The multiplications of base^exp for such a plan, as a nextOp stream.
  -- base: limbs (< N). onResult(limbs). note(done, total): optional progress.
  local function powOps(base, plan, onResult, note)
    local odd, bm, b2, acc = {}, nil, nil, nil
    local stage, k, pi = 1, 3, 1
    return function()
      if stage == 1 then
        stage = 2
        return base, R2, function(r) bm = r; odd[1] = r end
      elseif stage == 2 then
        stage = 3
        return bm, bm, function(r) b2 = r end
      end
      if stage == 3 then
        if k <= 31 then
          local kk = k
          k = k + 2
          return odd[kk - 2], b2, function(r) odd[kk] = r end
        end
        stage = 4
        if #plan > 0 then acc = odd[plan[1]]; pi = 2 end
      end
      if stage == 4 then
        if acc and pi <= #plan then
          local op = plan[pi]
          pi = pi + 1
          if note then note(pi, #plan) end
          if op == 0 then return acc, acc, function(r) acc = r end end
          return acc, odd[op], function(r) acc = r end
        end
        stage = 5
        if acc then return acc, ONE, onResult end
        onResult(ONE)
      end
      return nil
    end
  end

  local function strip(s) return (s:gsub("^\0+", "")) end
  local function pad(s) return string.rep("\0", 384 - #s) .. s end

  -- Our SRP key pair. Does not depend on the PIN, so it can be worked out
  -- while the user is still typing. k({ a = private bytes, A = 384 public bytes })
  -- fixedA: optional 32-byte private value (tests).
  function C.srpPublicSteps(add, fixedA, k)
    init()
    local a = fixedA or C.random(32)
    local Apub
    withTable(add, function()
      planSteps(add, fixedOps(a, function(r) Apub = r end), function()
        local Abytes = toBytes(Apub, 384)
        if Abytes:byte(1) == 0 then
          -- keep A full-length so every padding convention agrees (1 in 256)
          C.srpPublicSteps(add, nil, k)
          return
        end
        k({ a = a, A = Abytes })
      end)
    end)
  end

  -- The proof for a PIN. pin: digits as text. salt, Bbytes: from the Apple TV.
  -- keys: from srpPublicSteps. progress(fraction) optional.
  -- k({ A, M1, M2, K }) or k(nil, errorText)
  function C.srpProofSteps(add, pin, salt, Bbytes, keys, progress, k)
    init()
    if #Bbytes > 384 then return add(COST.TAIL, function() k(nil, "server key too long") end) end
    local B = fromBytes(Bbytes, LIMBS)
    if cmp(B, N, LIMBS) >= 0 then B = sub(B, N, LIMBS) end
    if isZero(B) then return add(COST.TAIL, function() k(nil, "invalid server key") end) end
    local Abytes = keys.A
    local x, u, v, kv, Sm, K, M1, hx, hI
    local function noteS(done, total) if progress then progress(0.1 + 0.9 * done / total) end end
    add(COST.HASH, function() x = C.sha512(salt .. C.sha512("Pair-Setup:" .. pin)) end)
    add(COST.HASH, function()
      u = C.sha512(Abytes .. pad(Bbytes))
      withTable(add, function()
        local sent = false
        local inner = fixedOps(x, function(r) v = r end)                       -- v = g^x
        local function vThenKv()
          if inner then
            local a, b, s = inner()
            if a then return a, b, s end
            inner = nil
          end
          if sent then return nil end
          sent = true
          return KR, v, function(r) kv = r end                                  -- k*v
        end
        planSteps(add, vThenKv, function()
          local base, plan
          if progress then progress(0.1) end
          add(COST.PLAN, function()
            if cmp(B, kv, LIMBS) >= 0 then base = sub(B, kv, LIMBS) else base = sub(addn(B, N), kv, LIMBS) end
            local e = addn(fromBytes(keys.a), mul(fromBytes(u), fromBytes(x)))   -- a + u*x
            plan = slidingPlan(toBytes(e, (#e * BITS + 7) // 8))
            -- S = (B - k*v) ^ (a + u*x)
            planSteps(add, powOps(base, plan, function(r) Sm = r end, noteS), function()
            add(COST.HASH, function() K = C.sha512(strip(toBytes(Sm, 384))) end)
            add(COST.HASH, function()
              local hN, hg = C.sha512(Nb), C.sha512("\5")
              hx = {}
              for i = 1, 64 do hx[i] = string.char(hN:byte(i) ~ hg:byte(i)) end
              hx = table.concat(hx)
              hI = C.sha512("Pair-Setup")
            end)
            add(COST.HASH, function()
              M1 = C.sha512(hx .. hI .. salt .. strip(Abytes) .. strip(Bbytes) .. K)
            end)
            add(COST.HASH, function()
              k({ A = Abytes, M1 = M1, M2 = C.sha512(strip(Abytes) .. M1 .. K), K = K })
            end)
            end)
          end)
        end)
      end)
    end)
  end
end

-- ===================== WIRE FORMATS =========================================

-- ----- OPACK (Apple's compact binary object format) -------------------------
-- Lua mapping when packing:
--   integer -> int, float -> double, string -> UTF-8 string, boolean -> bool,
--   OP.bytes(s) -> raw data, OP.array{...} -> array, any other table -> dict.
-- When unpacking, both strings and raw data come back as Lua strings.
local OP = {}
do
  local BYTES, ARRAY = {}, {}
  function OP.bytes(s) return setmetatable({ s }, BYTES) end
  function OP.array(t) return setmetatable(t, ARRAY) end

  local function pack(v)
    local t = type(v)
    if t == "boolean" then
      return v and "\1" or "\2"
    elseif t == "number" then
      if math.type(v) == "integer" then
        if v >= 0 and v < 0x28 then return string.char(v + 8)
        elseif v >= 0 and v <= 0xFF then return string.char(0x30, v)
        elseif v >= 0 and v <= 0xFFFF then return string.pack("<BI2", 0x31, v)
        elseif v >= 0 and v <= 0xFFFFFFFF then return string.pack("<BI4", 0x32, v)
        else return string.pack("<Bi8", 0x33, v) end
      end
      return string.pack("<Bd", 0x36, v)
    elseif t == "string" then
      local n = #v
      if n <= 0x20 then return string.char(0x40 + n) .. v
      elseif n <= 0xFF then return string.char(0x61, n) .. v
      elseif n <= 0xFFFF then return string.pack("<BI2", 0x62, n) .. v
      elseif n <= 0xFFFFFF then return string.pack("<BI3", 0x63, n) .. v
      else return string.pack("<BI4", 0x64, n) .. v end
    elseif t == "table" then
      local mt = getmetatable(v)
      if mt == BYTES then
        local b = v[1]
        local n = #b
        if n <= 0x20 then return string.char(0x70 + n) .. b
        elseif n <= 0xFF then return string.char(0x91, n) .. b
        elseif n <= 0xFFFF then return string.pack("<BI2", 0x92, n) .. b
        else return string.pack("<BI4", 0x93, n) .. b end
      elseif mt == ARRAY then
        local n = #v
        local parts = { string.char(0xD0 + math.min(n, 15)) }
        for i = 1, n do parts[#parts + 1] = pack(v[i]) end
        if n >= 15 then parts[#parts + 1] = "\3" end
        return table.concat(parts)
      else
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        local parts = { string.char(0xE0 + math.min(#keys, 15)) }
        for _, k in ipairs(keys) do
          parts[#parts + 1] = pack(k)
          parts[#parts + 1] = pack(v[k])
        end
        if #keys >= 15 then parts[#parts + 1] = "\3" end
        return table.concat(parts)
      end
    end
    error("opack: cannot pack a " .. t)
  end
  OP.pack = pack

  function OP.unpack(data)
    local pos = 1
    local objs, seen = {}, {}     -- back-reference table, as the sender builds it
    local function remember(tag, v)
      local key = tag .. tostring(v)
      if not seen[key] then seen[key] = true; objs[#objs + 1] = v end
      return v
    end
    local function take(n)
      if pos + n - 1 > #data then error("opack: truncated") end
      local s = data:sub(pos, pos + n - 1)
      pos = pos + n
      return s
    end
    local function uint(n) return (string.unpack("<I" .. n, take(n))) end
    local one
    local function untilEnd(fn)
      while true do
        local b = data:byte(pos)
        if not b then error("opack: unterminated container") end
        if b == 0x03 then pos = pos + 1; return end
        fn()
      end
    end
    function one()
      local b = data:byte(pos)
      if not b then error("opack: truncated") end
      pos = pos + 1
      if b == 0x01 then return true
      elseif b == 0x02 then return false
      elseif b == 0x04 then return nil
      elseif b == 0x05 then return remember("u", take(16))
      elseif b == 0x06 then return remember("n", (string.unpack("<d", take(8))))
      elseif b >= 0x08 and b <= 0x2F then return b - 8
      elseif b == 0x35 then return remember("n", (string.unpack("<f", take(4))))
      elseif b == 0x36 then return remember("n", (string.unpack("<d", take(8))))
      elseif b >= 0x30 and b <= 0x33 then return remember("n", uint(1 << (b & 0x0F)))
      elseif b >= 0x40 and b <= 0x60 then return remember("s", take(b - 0x40))
      elseif b >= 0x61 and b <= 0x64 then return remember("s", take(uint(b & 0x0F)))
      elseif b >= 0x70 and b <= 0x90 then return remember("b", take(b - 0x70))
      elseif b >= 0x91 and b <= 0x94 then return remember("b", take(uint(1 << ((b & 0x0F) - 1))))
      elseif b >= 0xA0 and b <= 0xC0 then return objs[b - 0xA0 + 1]
      elseif b >= 0xC1 and b <= 0xC4 then return objs[uint(b - 0xC0) + 1]
      elseif (b & 0xF0) == 0xD0 then
        local count, out = b & 0x0F, {}
        if count == 15 then
          untilEnd(function() out[#out + 1] = one() end)
        else
          for _ = 1, count do out[#out + 1] = one() end
        end
        return out
      elseif (b & 0xF0) == 0xE0 then
        local count, out = b & 0x0F, {}
        local function pair()
          local k = one()
          local v = one()
          if k ~= nil then out[k] = v end
        end
        if count == 15 then untilEnd(pair) else for _ = 1, count do pair() end end
        return out
      end
      error(string.format("opack: unknown tag 0x%02x at %d", b, pos - 1))
    end
    return one()
  end

  -- compact one-line rendering for TRACE logs (binary shown as <n bytes>)
  function OP.show(v, depth)
    depth = depth or 0
    local t = type(v)
    if t == "string" then
      if v:find("[^\32-\126]") then return "<" .. #v .. " bytes>" end
      return '"' .. v .. '"'
    elseif t ~= "table" then
      return tostring(v)
    end
    local mt = getmetatable(v)
    if mt == BYTES then return "<" .. #v[1] .. " bytes>" end
    if depth > 4 then return "{...}" end
    local parts = {}
    for k, x in pairs(v) do
      parts[#parts + 1] = (mt == ARRAY and "" or (tostring(k) .. "=")) .. OP.show(x, depth + 1)
    end
    table.sort(parts)
    return "{" .. table.concat(parts, " ") .. "}"
  end
end

-- ----- TLV8 (HomeKit pairing containers) -------------------------------------
local TLV = { Method = 0, Identifier = 1, Salt = 2, PublicKey = 3, Proof = 4, EncryptedData = 5,
              SeqNo = 6, Error = 7, BackOff = 8, Signature = 10, Info = 17 }
do
  -- list: { {type, value}, ... } in the order to write
  function TLV.write(list)
    local out = {}
    for _, kv in ipairs(list) do
      local t, v = kv[1], kv[2]
      if #v == 0 then out[#out + 1] = string.char(t, 0) end
      for pos = 1, #v, 255 do
        local chunk = v:sub(pos, pos + 254)
        out[#out + 1] = string.char(t, #chunk) .. chunk
      end
    end
    return table.concat(out)
  end

  -- -> { [type] = value } ; repeated types are fragments and are joined
  function TLV.read(data)
    local out, pos = {}, 1
    while pos + 1 <= #data do
      local t, n = data:byte(pos, pos + 1)
      out[t] = (out[t] or "") .. data:sub(pos + 2, pos + 1 + n)
      pos = pos + 2 + n
    end
    return out
  end

  local ERR = { [1] = "unknown error", [2] = "authentication failed", [3] = "too many attempts - back off",
                [4] = "max peers reached", [5] = "max tries reached", [6] = "unavailable", [7] = "busy" }
  function TLV.errorText(t)
    local code = t[TLV.Error] and t[TLV.Error]:byte(1)
    if not code then return nil end
    local s = ERR[code] or ("error " .. code)
    local bo = t[TLV.BackOff]
    if bo and #bo > 0 then
      local secs = 0
      for i = #bo, 1, -1 do secs = (secs << 8) | bo:byte(i) end
      s = s .. string.format(" (wait %d s)", secs)
    end
    return s, code
  end
end

-- ----- binary property lists (only what remote text input needs) -------------
-- Writer input:  string | integer | BP.uid(n) | BP.data(bytes)
--                | BP.array{...} | BP.dict{ {key, value}, ... }
-- Reader output: Lua values; data -> {__data=bytes}, UID -> {__uid=n}
local BP = {}
do
  function BP.uid(n) return { __uid = n } end
  function BP.data(s) return { __data = s } end
  function BP.array(t) return { __array = t } end
  function BP.dict(t) return { __dict = t } end

  local function utf8Codepoints(s)
    local cps, i, n = {}, 1, #s
    while i <= n do
      local c = s:byte(i)
      local cp, extra
      if c < 0x80 then cp, extra = c, 0
      elseif c >= 0xF0 then cp, extra = c & 0x07, 3
      elseif c >= 0xE0 then cp, extra = c & 0x0F, 2
      elseif c >= 0xC0 then cp, extra = c & 0x1F, 1
      else cp, extra = 0xFFFD, 0 end
      for k = 1, extra do
        local cc = s:byte(i + k)
        if not cc or (cc & 0xC0) ~= 0x80 then cp = 0xFFFD; extra = k - 1; break end
        cp = (cp << 6) | (cc & 0x3F)
      end
      cps[#cps + 1] = cp
      i = i + 1 + extra
    end
    return cps
  end

  local function utf8Char(cp)
    if cp < 0x80 then return string.char(cp)
    elseif cp < 0x800 then return string.char(0xC0 | (cp >> 6), 0x80 | (cp & 0x3F))
    elseif cp < 0x10000 then return string.char(0xE0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F))
    end
    return string.char(0xF0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3F), 0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F))
  end

  local function intObj(n)
    if n < 0 then return string.pack(">Bi8", 0x13, n)
    elseif n < 0x100 then return string.char(0x10, n)
    elseif n < 0x10000 then return string.pack(">BI2", 0x11, n)
    elseif n < 0x100000000 then return string.pack(">BI4", 0x12, n)
    else return string.pack(">Bi8", 0x13, n) end
  end

  local function marker(typ, count)
    if count < 15 then return string.char(typ | count) end
    return string.char(typ | 15) .. intObj(count)
  end

  local function stringObj(s)
    if not s:find("[\128-\255]") then return marker(0x50, #s) .. s end
    local units = {}
    for _, cp in ipairs(utf8Codepoints(s)) do
      if cp >= 0x10000 then
        cp = cp - 0x10000
        units[#units + 1] = string.pack(">I2I2", 0xD800 | (cp >> 10), 0xDC00 | (cp & 0x3FF))
      else
        units[#units + 1] = string.pack(">I2", cp)
      end
    end
    local body = table.concat(units)
    return marker(0x60, #body // 2) .. body
  end

  function BP.encode(root)
    local nodes = {}
    local function flatten(o)
      local node = {}
      nodes[#nodes + 1] = node
      local idx = #nodes - 1
      local t = type(o)
      if t == "string" then node.bytes = stringObj(o)
      elseif t == "number" and math.type(o) == "integer" then node.bytes = intObj(o)
      elseif t == "number" then node.bytes = string.pack(">Bd", 0x23, o)
      elseif t == "boolean" then node.bytes = o and "\9" or "\8"
      elseif t == "table" and o.__uid then node.bytes = string.char(0x80, o.__uid)
      elseif t == "table" and o.__data then node.bytes = marker(0x40, #o.__data) .. o.__data
      elseif t == "table" and o.__array then
        node.typ, node.refs = 0xA0, {}
        for _, v in ipairs(o.__array) do node.refs[#node.refs + 1] = flatten(v) end
        node.count = #node.refs
      elseif t == "table" and o.__dict then
        node.typ, node.refs = 0xD0, {}
        for _, kv in ipairs(o.__dict) do node.refs[#node.refs + 1] = flatten(kv[1]) end
        for _, kv in ipairs(o.__dict) do node.refs[#node.refs + 1] = flatten(kv[2]) end
        node.count = #o.__dict
      else
        error("bplist: cannot encode " .. t)
      end
      return idx
    end
    flatten(root)
    local refFmt = #nodes < 256 and ">I1" or ">I2"
    local out, offsets, pos = { "bplist00" }, {}, 8
    for i, node in ipairs(nodes) do
      local b = node.bytes
      if not b then
        local parts = { marker(node.typ, node.count) }
        for _, r in ipairs(node.refs) do parts[#parts + 1] = string.pack(refFmt, r) end
        b = table.concat(parts)
      end
      offsets[i] = pos
      out[#out + 1] = b
      pos = pos + #b
    end
    local offSize = pos < 0x100 and 1 or (pos < 0x10000 and 2 or 4)
    for _, off in ipairs(offsets) do out[#out + 1] = string.pack(">I" .. offSize, off) end
    out[#out + 1] = string.rep("\0", 6) .. string.char(offSize, #nodes < 256 and 1 or 2)
      .. string.pack(">I8I8I8", #nodes, 0, pos)
    return table.concat(out)
  end

  function BP.decode(data)
    if type(data) ~= "string" or #data < 40 or data:sub(1, 6) ~= "bplist" then error("bplist: bad header") end
    local offSize, refSize, numObj, top, tableOff = string.unpack(">BBI8I8I8", data, #data - 25)
    local function int(pos, size)
      local v = 0
      for i = 0, size - 1 do v = (v << 8) | (data:byte(pos + i) or error("bplist: truncated")) end
      return v
    end
    if numObj > 100000 then error("bplist: too many objects") end
    local cache = {}
    local function obj(idx, depth)
      if cache[idx] ~= nil then return cache[idx] end
      if depth > 40 or idx >= numObj then error("bplist: bad reference") end
      local pos = int(tableOff + 1 + idx * offSize, offSize) + 1
      local m = data:byte(pos) or error("bplist: truncated")
      local typ, info = m & 0xF0, m & 0x0F
      pos = pos + 1
      local function count()
        if info ~= 15 then return info end
        local size = 1 << (data:byte(pos) & 0x0F)
        local v = int(pos + 1, size)
        pos = pos + 1 + size
        return v
      end
      local v
      if typ == 0x00 then
        if info == 8 then v = false elseif info == 9 then v = true else v = { __null = true } end
      elseif typ == 0x10 then v = int(pos, 1 << info)
      elseif typ == 0x20 then v = (info == 2) and (string.unpack(">f", data, pos)) or (string.unpack(">d", data, pos))
      elseif typ == 0x30 then v = (string.unpack(">d", data, pos))
      elseif typ == 0x40 then local n = count(); v = { __data = data:sub(pos, pos + n - 1) }
      elseif typ == 0x50 then local n = count(); v = data:sub(pos, pos + n - 1)
      elseif typ == 0x60 then
        local n = count()
        local chars, i = {}, 0
        while i < n do
          local u = int(pos + 2 * i, 2)
          i = i + 1
          if u >= 0xD800 and u < 0xDC00 and i < n then
            u = 0x10000 + ((u - 0xD800) << 10) + (int(pos + 2 * i, 2) - 0xDC00)
            i = i + 1
          end
          chars[#chars + 1] = utf8Char(u)
        end
        v = table.concat(chars)
      elseif typ == 0x80 then v = { __uid = int(pos, info + 1) }
      elseif typ == 0xA0 or typ == 0xC0 then
        local n = count()
        v = {}
        cache[idx] = v
        for i = 0, n - 1 do v[i + 1] = obj(int(pos + i * refSize, refSize), depth + 1) end
      elseif typ == 0xD0 then
        local n = count()
        v = {}
        cache[idx] = v
        for i = 0, n - 1 do
          local k = obj(int(pos + i * refSize, refSize), depth + 1)
          local val = obj(int(pos + (n + i) * refSize, refSize), depth + 1)
          if type(k) == "string" then v[k] = val end
        end
      else
        error(string.format("bplist: unknown marker 0x%02x", m))
      end
      cache[idx] = v
      return v
    end
    return obj(top, 0)
  end
end

-- ----- DNS messages (for the one mDNS lookup) --------------------------------
local DNS = { PTR = 12, SRV = 33, A = 1, TXT = 16 }
do
  -- name: "a.b.c" or a list of labels (labels may themselves contain dots)
  local function encodeName(name)
    local out = {}
    if type(name) == "table" then
      for _, label in ipairs(name) do out[#out + 1] = string.char(#label) .. label end
    else
      for label in name:gmatch("[^%.]+") do out[#out + 1] = string.char(#label) .. label end
    end
    return table.concat(out) .. "\0"
  end

  -- questions: { {name, qtype}, ... }. The "unicast response wanted" bit is set.
  function DNS.query(questions)
    local parts = { string.pack(">I2I2I2I2I2I2", 0, 0, #questions, 0, 0, 0) }
    for _, q in ipairs(questions) do
      parts[#parts + 1] = encodeName(q[1]) .. string.pack(">I2I2", q[2], 0x8001)
    end
    return table.concat(parts)
  end

  -- -> name (labels joined with "."), position after the name, list of labels
  local function readName(data, pos)
    local labels, after, hops = {}, nil, 0
    while true do
      local len = data:byte(pos)
      if not len then error("dns: truncated name") end
      if len == 0 then
        pos = pos + 1
        break
      elseif (len & 0xC0) == 0xC0 then
        local lo = data:byte(pos + 1) or error("dns: truncated pointer")
        after = after or (pos + 2)
        pos = (((len & 0x3F) << 8) | lo) + 1
        hops = hops + 1
        if hops > 30 then error("dns: pointer loop") end
      else
        labels[#labels + 1] = data:sub(pos + 1, pos + len)
        pos = pos + 1 + len
      end
    end
    return table.concat(labels, "."), after or pos, labels
  end

  -- -> list of { name, labels, type, target/targetLabels/port/ip }
  function DNS.parse(data)
    if #data < 12 then error("dns: short packet") end
    local _, _, qd, an, ns, ar = string.unpack(">I2I2I2I2I2I2", data)
    local pos = 13
    for _ = 1, qd do
      local _, p = readName(data, pos)
      pos = p + 4
    end
    local recs = {}
    for _ = 1, an + ns + ar do
      local name, p, labels = readName(data, pos)
      if p + 9 > #data then error("dns: truncated record") end
      local rtype, _, _, rdlen = string.unpack(">I2I2I4I2", data, p)
      local rpos = p + 10
      local rec = { name = name, labels = labels, type = rtype }
      if rtype == DNS.PTR then
        local tname, _, tlabels = readName(data, rpos)
        rec.target, rec.targetLabels = tname, tlabels
      elseif rtype == DNS.SRV then
        rec.port = string.unpack(">I2", data, rpos + 4)
        local tname, _, tlabels = readName(data, rpos + 6)
        rec.target, rec.targetLabels = tname, tlabels
      elseif rtype == DNS.A and rdlen == 4 then
        rec.ip = string.format("%d.%d.%d.%d", data:byte(rpos, rpos + 3))
      end
      recs[#recs + 1] = rec
      pos = rpos + rdlen
    end
    return recs
  end
end

-- ===================== COMPANION LINK SESSION ================================
-- Link.command(label, identifier, content, cb)  send a request, auto-connect,
--                                               retry once; cb(ok, message)
-- Link.event(identifier, content)               fire-and-forget event
-- Link.ensure(cb) / Link.close(reason)          session control
-- Link.pairStart() / Link.pairVerifyPin(pin)    one-time pairing
-- Link.onReady / Link.onEvent / Link.onPower    hooks set by the UI section
--
-- GLOBAL on purpose: Q-SYS garbage-collects sockets that are only held in
-- locals, which silently kills them.
AppleTV_Sock = nil
AppleTV_Udp  = nil

local Link = { power = nil }
local S = {
  state = "idle",        -- idle | discover | connect | verify | setup | ready | pairing
  gen = 0,               -- bumped on every teardown; stale callbacks compare and bail
  rx = "", enc = nil, pending = {}, waiters = {},
  xid = (os.time() * 31 + math.floor(Timer.Now() * 1000)) & 0xffff,   -- transaction counter; any start value will do
  authCb = nil, authSeq = 0,
  link = {},             -- persisted: { port, name }
  nonceStyle = (NONCE_STYLE == "pad8") and "pad8" or "le12",
  backoff = 0, reconnectToken = 0, authRejected = false,
  last = { disc = "-", tcp = "-", auth = "-" },   -- for Diagnostics
}
Link.S = S

do
  local FT = { NoOp = 1, PS_Start = 3, PS_Next = 4, PV_Start = 5, PV_Next = 6, U_OPACK = 7, E_OPACK = 8, P_OPACK = 9 }
  local SERVICE = "_companion-link._tcp.local"
  local P = { stage = nil }   -- pairing: nil | "connecting" | "pin" | "working"
  Link.P = P

  -- ----- credentials ---------------------------------------------------------
  -- Text form (same as pyatv): hex(AppleTV public key):hex(our private seed):
  --                            hex(AppleTV identifier):hex(our identifier)
  local credCache = { str = nil, obj = nil }
  local function parseCreds(str)
    local a, b, c, d = trim(str):match("^(%x+):(%x+):(%x+):(%x+)$")
    if not a or #a ~= 64 or #b ~= 64 or #c % 2 ~= 0 or #d % 2 ~= 0 then return nil end
    return { atvLtpk = unhex(a), ltsk = unhex(b), atvId = unhex(c), clientId = unhex(d) }
  end
  local function credsTag(t) return t:sub(-24) .. "/" .. #t end   -- tail of our own identifier: enough to tell pairings apart
  local function creds()
    local t = token()
    if t == "" then return nil end
    if credCache.str ~= t then
      credCache.str, credCache.obj = t, parseCreds(t)
      -- our own public key is derived from the private seed (a second of maths);
      -- it is remembered next to the port so that happens only once
      local o = credCache.obj
      if o and S.link.clientFor == credsTag(t) and type(S.link.clientPub) == "string" and #S.link.clientPub == 64 then
        o.clientPub = unhex(S.link.clientPub)
      end
    end
    return credCache.obj
  end
  Link.creds = creds
  local function rememberClientPub(c)
    local tag = credsTag(token())
    if c.clientPub and (S.link.clientFor ~= tag or S.link.clientPub ~= tohex(c.clientPub)) then
      S.link.clientFor, S.link.clientPub = tag, tohex(c.clientPub)
      persistWrite("link", S.link)
    end
  end

  local function uuid4(bytes)   -- bytes: 16 random bytes (drawn here if not given)
    local b = { (bytes or C.random(16)):byte(1, 16) }
    b[7] = (b[7] & 0x0F) | 0x40
    b[9] = (b[9] & 0x3F) | 0x80
    return string.format("%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x", table.unpack(b))
  end

  -- ----- framing --------------------------------------------------------------
  -- frame = type(1) length(3, big-endian) payload. After pair-verify every
  -- non-empty payload is ChaCha20-Poly1305 with the 4 header bytes as AAD and
  -- a per-direction message counter as nonce.
  local function nonceFor(style, ctr)
    if style == "pad8" then return string.pack("<I4I8", 0, ctr) end
    return string.pack("<I8I4", ctr, 0)
  end

  local function sendFrame(ftype, payload)
    local sock = AppleTV_Sock
    if not (sock and sock.IsConnected) then return false, "not connected" end
    local frame
    if S.enc and #payload > 0 then
      local header = string.pack(">BI3", ftype, #payload + 16)
      frame = header .. C.aeadEncrypt(S.enc.outKey, nonceFor(S.enc.style, S.enc.outCtr), payload, header)
      S.enc.outCtr = S.enc.outCtr + 1
    else
      frame = string.pack(">BI3", ftype, #payload) .. payload
    end
    local ok, err = pcall(function() sock:Write(frame) end)
    if not ok then return false, tostring(err) end
    return true
  end

  -- ----- teardown / reconnect --------------------------------------------------
  local ensureSession   -- forward declaration

  local function closeSession(reason)
    S.gen = S.gen + 1
    S.state = "idle"
    S.enc, S.rx, S.authCb, S.rxBusy = nil, "", nil, false
    local sock = AppleTV_Sock
    AppleTV_Sock = nil
    if sock then
      sock.EventHandler = function() end
      pcall(function() sock:Disconnect() end)
    end
    setOnline(false)
    local pend, waiters = S.pending, S.waiters
    S.pending, S.waiters = {}, {}
    for _, e in pairs(pend) do e.cb(false, { _em = reason or "session closed", _transport = true }) end
    for _, w in ipairs(waiters) do w(false, reason or "session closed") end
  end
  Link.close = closeSession

  local function scheduleReconnect()
    if not AUTO_RECONNECT or S.authRejected or P.stage or not creds() or ip() == "" then return end
    S.backoff = math.min(math.max(S.backoff * 2, RECONNECT_MIN), RECONNECT_MAX)
    S.reconnectToken = S.reconnectToken + 1
    local tok = S.reconnectToken
    L.debug("reconnect in %ds", S.backoff)
    Timer.CallAfter(function()
      if tok ~= S.reconnectToken or S.state ~= "idle" or P.stage then return end
      ensureSession(function() end)
    end, S.backoff)
  end

  local function pairAbort(status)
    P.stage, P.salt, P.B, P.keys, P.pendingPin, P.pinAt = nil, nil, nil, nil, nil, nil
    if S.state == "pairing" then closeSession("pairing ended") end
    if status then setStatus(status) end
  end

  local function dropSession(reason)
    local wasReady = S.state == "ready"
    if S.state == "pairing" then
      local waited = P.pinAt and (now() - P.pinAt) or nil
      if waited then
        L.error("pairing: %s, %.0f s after the PIN appeared%s", reason, waited,
          P.stage == "working" and " - the Apple TV stopped waiting before the PIN maths was done" or "")
        return pairAbort(string.format("Apple TV stopped waiting after %.0f s - press Pair and enter the PIN straight away", waited))
      end
      L.error("pairing: %s", reason)
      return pairAbort("Pairing stopped: " .. reason .. " - press Pair again")
    end
    if S.state == "idle" then return end
    if wasReady then L.warn("session lost: %s", reason) else L.error("connect failed: %s", reason) end
    closeSession(reason)
    if wasReady then setStatus("Disconnected: " .. reason) end
    scheduleReconnect()
  end

  -- ----- receive ---------------------------------------------------------------
  local function onFrame(ftype, payload)
    if ftype == FT.NoOp then return end
    if ftype >= FT.PS_Start and ftype <= FT.PV_Next then
      local cb = S.authCb
      S.authCb = nil
      if not cb then L.debug("rx: unexpected pairing frame %d", ftype); return end
      local ok, msg = pcall(OP.unpack, payload)
      if not ok or type(msg) ~= "table" then return cb(nil, "unreadable reply (" .. tostring(msg) .. ")") end
      if type(msg._pd) ~= "string" then return cb(nil, "reply without pairing data") end
      local tlv = TLV.read(msg._pd)
      local etext, ecode = TLV.errorText(tlv)
      if etext then return cb(nil, etext, ecode) end
      return cb(tlv)
    end
    if ftype == FT.E_OPACK or ftype == FT.U_OPACK or ftype == FT.P_OPACK then
      local ok, msg = pcall(OP.unpack, payload)
      if not ok or type(msg) ~= "table" then
        L.warn("rx: cannot parse message (%s)", tostring(msg))
        return
      end
      if currentLevel() >= LEVELS.TRACE then L.trace("rx %s", truncate(OP.show(msg), TRACE_BODY_MAX)) end
      if msg._t == 3 then
        local x = msg._x
        local entry = x ~= nil and S.pending[x] or nil
        if entry then
          S.pending[x] = nil
          entry.cb(msg._em == nil, msg)
        else
          L.debug("rx: reply to a request that is no longer waiting (%s)", tostring(x))
        end
      elseif msg._t == 1 then
        if Link.onEvent then Link.onEvent(tostring(msg._i), type(msg._c) == "table" and msg._c or {}) end
      else
        L.debug("rx: ignoring message type %s (%s)", tostring(msg._t), tostring(msg._i))
      end
      return
    end
    L.debug("rx: ignoring frame type %d (%d bytes)", ftype, #payload)
  end

  -- One frame per call into the script, so a burst of frames can never add
  -- up to the Core's execution limit. Large frames are decrypted in steps.
  local function pumpRx()
    if S.rxBusy or #S.rx < 4 then return end
    local ftype, len = string.unpack(">BI3", S.rx)
    if len > 0x400000 then return dropSession("oversized frame from Apple TV") end
    if #S.rx < 4 + len then return end
    local header, payload = S.rx:sub(1, 4), S.rx:sub(5, 4 + len)
    S.rx = S.rx:sub(5 + len)
    local gen = S.gen
    local function deliver(plain)
      onFrame(ftype, plain)
      if gen == S.gen and #S.rx >= 4 then
        Timer.CallAfter(function() if gen == S.gen then pumpRx() end end, SOON)
      end
    end
    if not (S.enc and len > 0) then return deliver(payload) end
    local e = S.enc
    local nonce = nonceFor(e.style, e.inCtr)
    e.inCtr = e.inCtr + 1
    if len <= C.AEAD_DIRECT_MAX then
      local plain = C.aeadDecrypt(e.inKey, nonce, payload, header)
      if not plain then return dropSession("could not decrypt a frame from the Apple TV") end
      return deliver(plain)
    end
    S.rxBusy = true
    runTask("decrypt", function(add, finish)
      C.aeadDecryptSteps(add, e.inKey, nonce, payload, header, finish)
    end, function(ok, plain)
      S.rxBusy = false
      if not ok or not plain then return dropSession("could not decrypt a frame from the Apple TV") end
      deliver(plain)
    end, function() return gen == S.gen end)
  end

  local function onData(sock)
    local chunk = sock:Read(sock.BufferLength)
    if not chunk or #chunk == 0 then return end
    C.stir(chunk:sub(1, 48))
    S.rx = S.rx .. chunk
    pumpRx()
  end

  -- ----- TCP -------------------------------------------------------------------
  local function openSocket(port, onConnected, onFail)
    local gen = S.gen
    local sock = TcpSocket.New()
    AppleTV_Sock = sock
    sock.ReconnectTimeout = 0          -- we do our own reconnecting (the port can change)
    local connected, failed = false, false
    local function fail(why)
      if failed or gen ~= S.gen then return end
      failed = true
      if connected then dropSession("connection closed (" .. why .. ")") else onFail(why) end
    end
    sock.EventHandler = function(s, evt, err)
      if gen ~= S.gen then return end
      if evt == TcpSocket.Events.Connected then
        connected = true
        onConnected()
      elseif evt == TcpSocket.Events.Data then
        onData(s)
      elseif evt == TcpSocket.Events.Reconnect then
        -- auto-reconnect is off
      else
        fail(tostring((err ~= nil and err ~= "") and err or evt))
      end
    end
    local ok, err = pcall(function() sock:Connect(ip(), port) end)
    if not ok then return fail(tostring(err)) end
    Timer.CallAfter(function() if not connected then fail("no answer in " .. CONNECT_TIMEOUT .. "s") end end, CONNECT_TIMEOUT)
  end

  -- ----- mDNS: which port is Companion Link on right now? ----------------------
  -- The Apple TV picks the port itself and may change it after a restart, so
  -- ask it directly (unicast DNS query to <ip>:5353, plus the multicast group
  -- as a second chance). Falls back to the last port that worked.
  local function manualPort()
    local p = Controls.Port and tonumber(trim(Controls.Port.String)) or nil
    if p and p > 0 and p < 65536 then return math.floor(p) end
    if COMPANION_PORT and COMPANION_PORT > 0 then return COMPANION_PORT end
    return nil
  end

  local function discoverPort(cb)   -- cb(port | nil, deviceName | nil, how)
    local manual = manualPort()
    if manual then
      S.last.disc = "fixed:" .. manual
      return cb(manual, nil, "fixed")
    end
    local target, t0, done = ip(), now(), false
    local srv, addr, ptr, asked = {}, {}, {}, {}
    if AppleTV_Udp then pcall(function() AppleTV_Udp:Close() end) end
    local udp = UdpSocket.New()
    AppleTV_Udp = udp

    local function finish(port, name, how)
      if done then return end
      done = true
      pcall(function() udp:Close() end)
      if AppleTV_Udp == udp then AppleTV_Udp = nil end
      if port then
        L.info("discover: %s is on port %d%s (%s, %dms)", target, port, name and (' "' .. name .. '"') or "", how, math.floor((now() - t0) * 1000))
        S.last.disc = "ok:" .. port
        if S.link.port ~= port or (name and S.link.name ~= name) then
          S.link.port, S.link.name = port, name or S.link.name
          persistWrite("link", S.link)
        end
        return cb(port, name, how)
      end
      if S.link.port then
        L.warn("discover: no mDNS answer from %s in %.1fs - trying last known port %d", target, DISCOVER_TIMEOUT, S.link.port)
        S.last.disc = "none,last:" .. S.link.port
        return cb(S.link.port, S.link.name, "last known")
      end
      L.warn("discover: no mDNS answer from %s in %.1fs and no port known from before", target, DISCOVER_TIMEOUT)
      S.last.disc = "none"
      cb(nil)
    end

    local function send(questions)
      local pkt = DNS.query(questions)
      pcall(function() udp:Send(target, 5353, pkt) end)
      pcall(function() udp:Send("224.0.0.251", 5353, pkt) end)
    end

    local function evaluate(final)
      local lone, count = nil, 0
      for _, s in pairs(srv) do
        local hostIp = addr[s.target:lower()]
        if hostIp == target then return finish(s.port, s.label, "mDNS") end
        if hostIp == nil and s.from == target then lone = s; count = count + 1 end
      end
      if final then
        if count == 1 then return finish(lone.port, lone.label, "mDNS, host name unconfirmed") end
        finish(nil)
      end
    end

    local function followUp()
      local qs = {}
      for key, labels in pairs(ptr) do
        if not srv[key] and not asked[key] then asked[key] = true; qs[#qs + 1] = { labels, DNS.SRV } end
      end
      for _, s in pairs(srv) do
        local h = s.target:lower()
        if not addr[h] and not asked[h] then asked[h] = true; qs[#qs + 1] = { s.targetLabels, DNS.A } end
      end
      if #qs > 0 then send(qs) end
    end

    local function onPacket(_, packet)
      if done or type(packet) ~= "table" or type(packet.Data) ~= "string" then return end
      local ok, recs = pcall(DNS.parse, packet.Data)
      if not ok then
        L.debug("discover: unreadable reply from %s (%s)", tostring(packet.Address), tostring(recs))
        return
      end
      for _, r in ipairs(recs) do
        local lname = r.name:lower()
        if r.type == DNS.PTR and lname == SERVICE then
          ptr[r.target:lower()] = r.targetLabels
        elseif r.type == DNS.SRV and lname:sub(-#SERVICE - 1) == "." .. SERVICE then
          srv[lname] = { port = r.port, target = r.target, targetLabels = r.targetLabels, from = packet.Address, label = r.labels[1] }
        elseif r.type == DNS.A then
          addr[lname] = r.ip
        end
      end
      evaluate(false)
      if not done then followUp() end
    end
    udp.EventHandler = onPacket

    local ok, err = pcall(function() udp:Open() end)
    if not ok then
      L.warn("discover: cannot open a UDP socket (%s)", tostring(err))
      return finish(nil)
    end
    send({ { SERVICE, DNS.PTR } })
    Timer.CallAfter(function() if not done then send({ { SERVICE, DNS.PTR } }); followUp() end end, DISCOVER_TIMEOUT * 0.4)
    Timer.CallAfter(function() if not done then evaluate(true) end end, DISCOVER_TIMEOUT)
  end
  Link.discoverPort, Link.openSocket = discoverPort, openSocket

  -- ----- pairing-frame exchange (plain OPACK around a TLV8 blob) ---------------
  local function authExchange(ftype, tlvList, extra, cb)   -- cb(tlv | nil, errText, errCode)
    local msg = { _pd = OP.bytes(TLV.write(tlvList)) }
    for k, v in pairs(extra or {}) do msg[k] = v end
    S.xid = (S.xid + 1) & 0x7fffffff
    msg._x = S.xid
    S.authSeq = S.authSeq + 1
    local seq, gen = S.authSeq, S.gen
    S.authCb = cb
    local ok, err = sendFrame(ftype, OP.pack(msg))
    if not ok then S.authCb = nil; return cb(nil, err) end
    Timer.CallAfter(function()
      if gen == S.gen and seq == S.authSeq and S.authCb == cb then
        S.authCb = nil
        cb(nil, "no reply in " .. AUTH_TIMEOUT .. "s")
      end
    end, AUTH_TIMEOUT)
  end

  -- ----- requests / events on the encrypted session ----------------------------
  local function nextXid()
    S.xid = (S.xid + 1) & 0x7fffffff
    return S.xid
  end

  local function rawRequest(identifier, content, cb, timeout)
    local x = nextXid()
    local msg = { _i = identifier, _t = 2, _c = content, _x = x }
    if currentLevel() >= LEVELS.TRACE then L.trace("tx %s", truncate(OP.show(msg), TRACE_BODY_MAX)) end
    local entry = { cb = cb }
    S.pending[x] = entry
    local ok, err = sendFrame(FT.E_OPACK, OP.pack(msg))
    if not ok then
      S.pending[x] = nil
      return cb(false, { _em = err, _transport = true })
    end
    Timer.CallAfter(function()
      if S.pending[x] == entry then
        S.pending[x] = nil
        cb(false, { _em = "no reply in " .. (timeout or COMMAND_TIMEOUT) .. "s", _transport = true })
      end
    end, timeout or COMMAND_TIMEOUT)
  end

  local function rawEvent(identifier, content)
    local msg = { _i = identifier, _t = 1, _c = content, _x = nextXid() }
    if currentLevel() >= LEVELS.TRACE then L.trace("tx %s", truncate(OP.show(msg), TRACE_BODY_MAX)) end
    return sendFrame(FT.E_OPACK, OP.pack(msg))
  end

  -- ----- pair-verify: prove we hold the pairing, derive session keys -----------
  -- A spare one-time key pair is prepared in the background while a session
  -- is up, so the next connect does not have to wait for it.
  local function prepareSpareKey()
    if S.spare or S.spareBusy then return end
    S.spareBusy = true
    local secret = C.random(32)
    runTask("spare-key", function(add, finish)
      C.x25519Steps(add, secret, C.X25519_BASE, finish)
    end, function(ok, pub)
      S.spareBusy = false
      if ok then S.spare = { secret = secret, pub = pub } end
    end)
  end

  -- The Apple TV's signature over the key exchange. Checked in the background
  -- once the session is up (it is the most expensive piece of maths); a
  -- failure tears the session down again.
  local function checkDevice(c, info)
    local gen = S.gen
    runTask("device-check", function(add, finish)
      C.edVerifySteps(add, c.atvLtpk, info.srvPub .. info.id .. info.ePub, info.sig, finish)
    end, function(ok, good)
      if gen ~= S.gen then return end
      if ok and good then
        L.debug("device check: the Apple TV's signature is good")
        return prepareSpareKey()
      end
      L.error("device check: the Apple TV's signature did NOT verify - closing the session; pair again if this repeats")
      S.authRejected = true
      S.last.auth = "bad-signature"
      closeSession("device signature invalid")
      setStatus("Apple TV identity check failed - press Pair")
    end, function() return gen == S.gen end)
  end

  local function pairVerify(c, done)   -- done(ok, errText, errCode)
    local gen = S.gen
    local function live() return gen == S.gen end
    local eph

    local function exchange()
      authExchange(FT.PV_Start, { { TLV.SeqNo, "\1" }, { TLV.PublicKey, eph.pub } }, { _auTy = 4 }, function(tlv, err, code)
        if not tlv then return done(false, err, code) end
        local srvPub, encData = tlv[TLV.PublicKey], tlv[TLV.EncryptedData]
        if not srvPub or #srvPub ~= 32 or not encData then return done(false, "malformed reply to step 1") end
        runTask("verify-proof", function(add, finish)
          C.x25519Steps(add, eph.secret, srvPub, function(shared)
            local key, outKey, inKey
            add(COST.HKDF, function() key = C.hkdf("Pair-Verify-Encrypt-Salt", "Pair-Verify-Encrypt-Info", shared) end)
            add(COST.HKDF, function() outKey = C.hkdf("", "ClientEncrypt-main", shared) end)
            add(COST.HKDF, function() inKey = C.hkdf("", "ServerEncrypt-main", shared) end)
            add(COST.CHACHA, function()
              local plain = C.aeadDecrypt(key, "\0\0\0\0PV-Msg02", encData, "")
              if not plain then finish(nil, "could not decrypt the Apple TV's proof"); return end
              local sub = TLV.read(plain)
              local id, sig = sub[TLV.Identifier], sub[TLV.Signature]
              if id ~= c.atvId then
                finish(nil, "a different Apple TV answered than the one that was paired - re-pair", 2)
                return
              end
              C.edSignSteps(add, c.ltsk, c.clientPub, eph.pub .. c.clientId .. srvPub, function(mySig)
                add(COST.CHACHA, function()
                  local m3 = C.aeadEncrypt(key, "\0\0\0\0PV-Msg03",
                    TLV.write({ { TLV.Identifier, c.clientId }, { TLV.Signature, mySig } }), "")
                  finish({ outKey = outKey, inKey = inKey, m3 = m3, check = { srvPub = srvPub, id = id, sig = sig, ePub = eph.pub } })
                end)
              end)
            end)
          end)
        end, function(ok2, res, err2, code2)
          if not ok2 then return done(false, "maths failed (" .. tostring(res) .. ")") end
          if not res then return done(false, err2, code2) end
          authExchange(FT.PV_Next, { { TLV.SeqNo, "\3" }, { TLV.EncryptedData, res.m3 } }, nil, function(tlv2, err3, code3)
            if not tlv2 then return done(false, err3, code3) end
            S.enc = { outKey = res.outKey, inKey = res.inKey, outCtr = 0, inCtr = 0, style = S.nonceStyle }
            S.deviceCheck = VERIFY_DEVICE_SIGNATURE and res.check or nil
            done(true)
          end)
        end, live)
      end)
    end

    local function ephemeral()
      if S.spare then
        eph, S.spare = S.spare, nil
        return exchange()
      end
      local secret = C.random(32)
      runTask("session-key", function(add, finish)
        C.x25519Steps(add, secret, C.X25519_BASE, finish)
      end, function(ok, pub)
        if not ok then return done(false, "maths failed (" .. tostring(pub) .. ")") end
        eph = { secret = secret, pub = pub }
        exchange()
      end, live)
    end

    if c.clientPub then return ephemeral() end
    runTask("own-key", function(add, finish)
      C.edPublicSteps(add, c.ltsk, finish)
    end, function(ok, pub)
      if not ok then return done(false, "maths failed (" .. tostring(pub) .. ")") end
      c.clientPub = pub
      rememberClientPub(c)
      ephemeral()
    end, live)
  end

  -- ----- session start-up (mirrors what the iOS remote sends) ------------------
  local function sessionSetup(c, done)
    local gen = S.gen
    local flipped = false
    -- The one framing detail that protocol write-ups disagree on is the nonce
    -- layout. The two layouts are identical for the first frame and differ
    -- from the second, so a wrong guess shows up right here as silence or a
    -- closed connection. In "auto" mode, switch layout for the next attempt.
    local function noAnswer(what, why)
      if NONCE_STYLE == "auto" and not flipped then
        flipped = true
        S.nonceStyle = (S.nonceStyle == "le12") and "pad8" or "le12"
        L.warn("no answer to %s during session start (%s) - next attempt will use nonce layout '%s'", what, tostring(why), S.nonceStyle)
      end
    end
    local id = tohex(C.sha512("qsys-appletv-id" .. c.clientId))
    local mac = id:sub(1, 12):upper():gsub("%x%x", "%0:")
    local steps = {
      { "_systemInfo", {
          _bf = 0, _cf = 512, _clFl = 128, _i = id:sub(13, 24), _idsID = OP.bytes(c.clientId),
          _pubID = mac:sub(1, 17), _sf = 256, _sv = "170.18", model = "iPhone10,6", name = FRIENDLY_NAME,
        } },
      { "_touchStart", { _height = 1000.0, _tFl = 0, _width = 1000.0 } },
      { "_sessionStart", { _srvT = "com.apple.tvremoteservices", _sid = (S.xid * 2654435761 + os.time()) & 0x7fffffff } },
      { "TVRCSessionStart", { ProtocolVersionKey = "1.2" }, nil, 2 },   -- newer tvOS; older ones may not answer
      { "_tiStart", {} },
      { "FetchAttentionState", {}, function(ok, m)
          if ok and type(m._c) == "table" and Link.onPower then Link.onPower(m._c.state) end
        end },
    }
    local function step(i)
      local s = steps[i]
      if not s then
        rawEvent("_interest", { _regEvents = OP.array({ "_iMC" }) })
        rawEvent("_interest", { _regEvents = OP.array({ "SystemStatus" }) })
        rawEvent("_interest", { _regEvents = OP.array({ "TVSystemStatus" }) })
        return done(true)
      end
      rawRequest(s[1], s[2], function(ok, m)
        -- The first two requests must be answered: that proves both nonce
        -- layouts line up. After that an error reply or silence is tolerated
        -- (a tvOS version may not know a request).
        if not ok and m._transport and (i <= 2 or gen ~= S.gen) then noAnswer(s[1], m._em) end
        if gen ~= S.gen then return end
        if not ok then
          if i == 1 or (i == 2 and m._transport) then return done(false, s[1] .. ": " .. tostring(m._em)) end
          L.debug("setup: %s not accepted (%s) - continuing", s[1], tostring(m._em))
        end
        if s[3] then s[3](ok, m) end
        step(i + 1)
      end, s[4])
    end
    step(1)
  end

  -- ----- bring the session up ---------------------------------------------------
  function ensureSession(cb)   -- cb(ok, errText)
    if S.state == "ready" then return cb(true) end
    if S.state == "pairing" or P.stage then return cb(false, "pairing in progress") end
    if ip() == "" then return cb(false, "no IP address set") end
    local c = creds()
    if not c then
      return cb(false, token() == "" and "not paired" or "the Token box does not hold valid credentials")
    end
    S.waiters[#S.waiters + 1] = cb
    if S.state ~= "idle" then return end          -- already on its way; cb is queued
    S.reconnectToken = S.reconnectToken + 1       -- cancels any scheduled reconnect
    stats.conn = stats.conn + 1
    S.last = { disc = "-", tcp = "-", auth = "-" }
    local gen, t0 = S.gen, now()

    local function fail(err, authFail)
      if gen ~= S.gen then return end
      L.error("connect failed: %s", err)
      if authFail then
        S.authRejected = true
        L.error("the Apple TV does not accept the stored credentials - press Pair to pair again")
      end
      closeSession(err)
      setStatus(authFail and "Credentials rejected by the Apple TV - press Pair" or ("Offline: " .. truncate(err, 70)))
      updateStats()
      if not authFail then scheduleReconnect() end
    end

    S.state = "discover"
    discoverPort(function(port, name)
      if gen ~= S.gen then return end
      if not port then return fail("Apple TV not found at " .. ip() .. " (no mDNS answer)") end
      S.state = "connect"
      openSocket(port, function()
        S.last.tcp = "ok"
        S.state = "verify"
        pairVerify(c, function(ok, err, code)
          if gen ~= S.gen then return end
          if not ok then
            S.last.auth = (code == 2) and "rejected" or "failed"
            return fail("pair-verify: " .. tostring(err), code == 2)
          end
          S.last.auth = "ok"
          S.state = "setup"
          sessionSetup(c, function(ok2, err2)
            if gen ~= S.gen then return end
            if not ok2 then return fail("session start: " .. tostring(err2)) end
            S.state = "ready"
            S.backoff, S.authRejected = 0, false
            setOnline(true)
            L.info("session up with %s:%d%s in %dms", ip(), port, name and (' "' .. name .. '"') or "", math.floor((now() - t0) * 1000))
            updateStats()
            if S.deviceCheck then
              local info = S.deviceCheck
              S.deviceCheck = nil
              checkDevice(c, info)
            else
              prepareSpareKey()
            end
            if Link.onReady then Link.onReady() end
            local waiters = S.waiters
            S.waiters = {}
            for _, w in ipairs(waiters) do w(true) end
          end)
        end)
      end, function(why)
        S.last.tcp = "refused"
        fail(string.format("TCP %s:%d - %s", ip(), port, why))
      end)
    end)
  end
  Link.ensure = ensureSession

  -- ----- public: request with auto-connect and one retry -------------------------
  local function describe(err)
    if err == "not paired" then return "Not paired - press Pair" end
    if err == "no IP address set" then return "No IP address set" end
    return "Offline: " .. tostring(err)
  end

  -- opts: retry (default true), timeout, quiet (do not touch Status on failure)
  function Link.command(label, identifier, content, cb, opts)
    opts = opts or {}
    stats.req = stats.req + 1
    local function finish(ok, msg)
      updateStats()
      if cb then cb(ok, msg) end
    end
    local function attempt(mayRetry)
      ensureSession(function(up, err)
        if not up then
          stats.fail = stats.fail + 1
          L.error("%s: %s", label, tostring(err))
          if not opts.quiet then setStatus(describe(err)) end
          return finish(false, { _em = err, _transport = true })
        end
        local t0 = now()
        rawRequest(identifier, content, function(ok, msg)
          stats.lastRtt = math.floor((now() - t0) * 1000)
          if ok then
            stats.ok = stats.ok + 1
            stats.lastOk = os.date("%H:%M:%S")
            L.debug("%s <- ok in %dms", label, stats.lastRtt)
            return finish(true, msg)
          end
          if msg._transport and mayRetry then
            stats.retry = stats.retry + 1
            L.warn("%s: %s - reconnecting and retrying once", label, tostring(msg._em))
            if not opts.quiet then setStatus("No answer - reconnecting and retrying") end
            if S.state == "ready" then closeSession("no reply") end
            return attempt(false)
          end
          stats.fail = stats.fail + 1
          if msg._transport then
            L.error("%s: offline after retry (%s)", label, tostring(msg._em))
            if not opts.quiet then setStatus("Offline: " .. tostring(msg._em)) end
          else
            L.warn("%s: Apple TV answered with an error: %s", label, tostring(msg._em))
            if not opts.quiet then setStatus("Apple TV: " .. truncate(msg._em, 60)) end
          end
          finish(false, msg)
        end, opts.timeout)
      end)
    end
    attempt(opts.retry ~= false)
  end

  function Link.event(identifier, content)
    if S.state ~= "ready" then return false end
    return rawEvent(identifier, content)
  end

  -- ----- one-time pairing ----------------------------------------------------------
  -- SRP is by far the heaviest maths in the script: roughly 300 million Lua
  -- instructions, spread over a few thousand timer ticks. The part that does
  -- not depend on the PIN (our SRP key) starts as soon as the PIN is on the
  -- TV, while the user is still typing.
  local startProof   -- forward declaration

  local function pairAlive(gen) return function() return gen == S.gen and P.stage ~= nil end end

  function Link.pairStart()
    if ip() == "" then L.error("pairing: no IP address set"); setStatus("No IP address set"); return end
    L.info("pairing: start (this controller will be listed on the Apple TV as \"%s\")", FRIENDLY_NAME)
    pairAbort(nil)
    closeSession("pairing")
    S.reconnectToken = S.reconnectToken + 1
    S.state, P.stage = "pairing", "connecting"
    P.keys, P.pendingPin = nil, nil
    local gen = S.gen
    setStatus("Looking for the Apple TV...")
    discoverPort(function(port)
      if gen ~= S.gen then return end
      if not port then
        L.error("pairing: Apple TV not found at %s", ip())
        return pairAbort("Apple TV not found at " .. ip() .. " - check IP and network")
      end
      openSocket(port, function()
        setStatus("Asking the Apple TV for a PIN...")
        authExchange(FT.PS_Start, { { TLV.Method, "\0" }, { TLV.SeqNo, "\1" } }, { _pwTy = 1 }, function(tlv, err)
          if gen ~= S.gen then return end
          if not tlv then
            L.error("pairing: PIN request failed: %s", tostring(err))
            return pairAbort("PIN request failed: " .. tostring(err))
          end
          P.salt, P.B = tlv[TLV.Salt], tlv[TLV.PublicKey]
          if not P.salt or not P.B then
            L.error("pairing: reply to the PIN request was incomplete")
            return pairAbort("PIN request failed: incomplete reply")
          end
          P.stage, P.pinAt = "pin", now()
          L.info("pairing: PIN displayed on TV - enter it promptly, the Apple TV only waits about half a minute")
          setStatus("PIN is on the TV - type it in PIN, press VerifyPIN (be quick)")
          local stat
          stat = runTask("pair-key", function(add, finish)
            C.srpPublicSteps(add, nil, finish)
          end, function(ok, keys)
            if gen ~= S.gen then return end
            if not ok then
              L.error("pairing: key maths failed: %s", tostring(keys))
              return pairAbort("Pairing failed - see log, then press Pair again")
            end
            L.info("pairing: our key is ready (%.1fs, %d ticks)", now() - P.pinAt, stat.ticks)
            P.keys = keys
            if P.pendingPin then
              local pin = P.pendingPin
              P.pendingPin = nil
              startProof(pin, gen)
            end
          end, pairAlive(gen))
        end)
      end, function(why)
        L.error("pairing: cannot connect to %s:%d (%s)", ip(), port, why)
        pairAbort("Cannot connect to the Apple TV: " .. why)
      end)
    end)
  end

  function Link.pairVerifyPin(pin)
    pin = trim(pin):gsub("%s", "")
    if P.stage == "working" then setStatus("Still working on the PIN..."); return end
    if P.stage ~= "pin" then L.warn("pairing: VerifyPIN pressed but no PIN is pending"); setStatus("Press Pair first"); return end
    if pin == "" then L.warn("pairing: verify pressed with empty PIN"); setStatus("Enter the PIN first"); return end
    P.stage = "working"
    L.info("pairing: verifying PIN (%d digits), %.0f s after it appeared - working, Status shows progress%s", #pin, now() - (P.pinAt or now()),
      Budget.rate and string.format(" (roughly %.0f s on this Core)", 120e6 / Budget.rate * 1.4) or "")
    setStatus("Checking PIN - 0%")
    if P.keys then startProof(pin, S.gen) else P.pendingPin = pin end
  end

  function startProof(pin, gen)
    local salt, B, keys = P.salt, P.B, P.keys
    local live = pairAlive(gen)
    local function failed(logText, status)
      L.error("pairing: %s", logText)
      pairAbort(status)
    end
    local shown, t0 = -1, now()
    local function progress(f)
      local pct = math.floor(math.min(f, 0.99) * 100)
      if pct > shown and live() then
        shown = pct
        setStatus(string.format("Checking PIN - %d%%", pct))
      end
    end
    local stat
    stat = runTask("pair-srp", function(add, finish)
      C.srpProofSteps(add, pin, salt, B, keys, progress, finish)
    end, function(ok, r, why)
      if not ok then return failed("SRP maths failed: " .. tostring(r), "Pairing failed - see log, then press Pair again") end
      if not r then return failed("SRP: " .. tostring(why), "Pairing failed: " .. tostring(why)) end
      L.info("pairing: PIN maths took %.1fs in %d ticks; proof sent %.0f s after the PIN appeared", now() - t0, stat.ticks, now() - (P.pinAt or now()))
      setStatus("Checking PIN - sending proof...")
      authExchange(FT.PS_Next, { { TLV.SeqNo, "\3" }, { TLV.PublicKey, r.A }, { TLV.Proof, r.M1 } }, { _pwTy = 1 }, function(tlv, err)
        if gen ~= S.gen then return end
        if not tlv then
          return failed("PIN rejected (" .. tostring(err) .. ") - press Pair again for a fresh PIN",
            "PIN rejected (" .. tostring(err) .. ") - press Pair again")
        end
        if tlv[TLV.Proof] ~= r.M2 then L.warn("pairing: the Apple TV's proof does not match ours - continuing") end
        setStatus("PIN accepted - exchanging keys...")
        local rnd = C.random(96)
        local seed, clientId = rnd:sub(1, 32), uuid4(rnd:sub(33, 48))
        local sessKey, signKey
        runTask("pair-keys", function(add, finish)
          add(COST.HKDF, function() sessKey = C.hkdf("Pair-Setup-Encrypt-Salt", "Pair-Setup-Encrypt-Info", r.K) end)
          add(COST.HKDF, function() signKey = C.hkdf("Pair-Setup-Controller-Sign-Salt", "Pair-Setup-Controller-Sign-Info", r.K) end)
          add(COST.TAIL, function()
            C.edPublicSteps(add, seed, function(pk)
              C.edSignSteps(add, seed, pk, signKey .. clientId .. pk, function(sig)
                add(COST.CHACHA, function()
                  local info = OP.pack({
                    altIRK = OP.bytes(rnd:sub(49, 64)), accountID = uuid4(rnd:sub(65, 80)):upper(), model = "iPhone10,6",
                    wifiMAC = OP.bytes(rnd:sub(81, 86)), name = FRIENDLY_NAME, mac = OP.bytes(rnd:sub(87, 92)),
                  })
                  local sub = TLV.write({ { TLV.Identifier, clientId }, { TLV.PublicKey, pk }, { TLV.Signature, sig }, { TLV.Info, info } })
                  finish({ pk = pk, m5 = C.aeadEncrypt(sessKey, "\0\0\0\0PS-Msg05", sub, "") })
                end)
              end)
            end)
          end)
        end, function(ok2, k)
          if not ok2 then return failed("key maths failed: " .. tostring(k), "Pairing failed - see log") end
          authExchange(FT.PS_Next, { { TLV.SeqNo, "\5" }, { TLV.EncryptedData, k.m5 } }, { _pwTy = 1 }, function(tlv2, err2)
            if gen ~= S.gen then return end
            if not tlv2 then return failed("key exchange refused: " .. tostring(err2), "Pairing failed: " .. tostring(err2)) end
            local enc = tlv2[TLV.EncryptedData]
            local plain = enc and C.aeadDecrypt(sessKey, "\0\0\0\0PS-Msg06", enc, "")
            if not plain then return failed("could not decrypt the Apple TV's keys", "Pairing failed - see log") end
            local sub = TLV.read(plain)
            local atvId, atvLtpk = sub[TLV.Identifier], sub[TLV.PublicKey]
            if not atvId or not atvLtpk or #atvLtpk ~= 32 then
              return failed("the Apple TV's key reply was incomplete", "Pairing failed - see log")
            end
            local str = string.format("%s:%s:%s:%s", tohex(atvLtpk), tohex(seed), tohex(atvId), tohex(clientId))
            storeToken(str)
            saveToken(str)
            credCache.str = str
            credCache.obj = { atvLtpk = atvLtpk, ltsk = seed, atvId = atvId, clientId = clientId, clientPub = k.pk }
            rememberClientPub(credCache.obj)
            if Controls.PIN then Controls.PIN.String = "" end
            S.authRejected, S.backoff = false, 0
            L.info("pairing: success, credentials %s stored", maskToken(str))
            pairAbort("Paired. Connecting...")
            Timer.CallAfter(function() ensureSession(function() end) end, 0.5)
          end)
        end, live)
      end)
    end, live)
  end
end

-- ===================== COMMANDS =============================================
local HID = { Up = 1, Down = 2, Left = 3, Right = 4, Menu = 5, Select = 6, Home = 7, VolumeUp = 8,
              VolumeDown = 9, Siri = 10, Screensaver = 11, Sleep = 12, Wake = 13, PlayPause = 14,
              ChannelUp = 15, ChannelDown = 16, Guide = 17, PageUp = 18, PageDown = 19 }
local MCC = { Play = 1, Pause = 2, Next = 3, Previous = 4, GetVolume = 5, SetVolume = 6, SkipBy = 7,
              FastForwardBegin = 8, FastForwardEnd = 9, RewindBegin = 10, RewindEnd = 11 }

local function holdMode()
  return Options.HoldRepeat and Options.HoldRepeat.Boolean or false
end

-- One edge of a remote key. down = true (pressed) | false (released)
local function hid(name, down, cb)
  Link.command(name .. (down and " down" or " up"), "_hidC", { _hBtS = down and 1 or 2, _hidC = HID[name] }, cb)
end

-- Press and release. holdSeconds > 0 keeps it down that long (long-press).
local function tapKey(name, holdSeconds)
  hid(name, true, function(ok)
    if not ok then L.info("key %s FAILED", name); return end
    local function release()
      hid(name, false, function(ok2)
        if ok2 then L.info("key %s OK", name); setStatus("OK: " .. name) else L.info("key %s FAILED", name) end
      end)
    end
    if holdSeconds and holdSeconds > 0 then Timer.CallAfter(release, holdSeconds) else release() end
  end)
end

local function mediaControl(label, cmd, args, cb)
  local content = { _mcc = MCC[cmd] }
  for k, v in pairs(args or {}) do content[k] = v end
  Link.command(label, "_mcc", content, function(ok, msg)
    if ok then L.info("%s OK", label); setStatus("OK: " .. label) end
    if cb then cb(ok, msg) end
  end)
end

local function wakeTV(cb)
  hid("Wake", false, function(ok)
    if ok then L.info("wake sent"); setStatus("Wake sent") end
    if cb then cb(ok) end
  end)
end

local function sleepTV()
  hid("Sleep", false, function(ok)
    if ok then L.info("sleep sent"); setStatus("Sleep sent") end
  end)
end

-- target: bundle ID, or a URL (anything containing "://") for a deep link
local function launchApp(target)
  target = trim(target)
  if target == "" then L.warn("launchApp: empty app ID"); setStatus("No app ID"); return end
  local key = target:find("://", 1, true) and "_urlS" or "_bundleID"
  Link.command("launch " .. target, "_launchApp", { [key] = target }, function(ok)
    if ok then L.info("launched %s", target); setStatus("Launched " .. target)
    else L.warn("launch %s failed - not installed, or ID / URL wrong?", target) end
  end)
end

-- ----- remote text input -----------------------------------------------------
-- The Apple TV only accepts text while one of its text fields has focus (the
-- on-screen keyboard is up). The payload is a small NSKeyedArchiver property
-- list addressed to the keyboard session the Apple TV reports.
local TEXT_MAX_BYTES = 400   -- keeps the encrypted message small enough to build in one call
local function rtiPayload(sessionUUID, text)
  local U, D, A = BP.uid, BP.dict, BP.array
  local ops, objects
  if text == nil then   -- clear the field
    ops = D({ { "$class", U(7) }, { "targetSessionUUID", U(5) }, { "keyboardOutput", U(2) }, { "textToAssert", U(4) } })
    objects = { "$null", ops, D({ { "$class", U(3) } }),
      D({ { "$classname", "TIKeyboardOutput" }, { "$classes", A({ "TIKeyboardOutput", "NSObject" }) } }), "" }
  else                  -- insert text at the cursor
    ops = D({ { "keyboardOutput", U(2) }, { "$class", U(7) }, { "targetSessionUUID", U(5) } })
    objects = { "$null", ops, D({ { "insertionText", U(3) }, { "$class", U(4) } }), text,
      D({ { "$classname", "TIKeyboardOutput" }, { "$classes", A({ "TIKeyboardOutput", "NSObject" }) } }) }
  end
  objects[6] = D({ { "NS.uuidbytes", BP.data(sessionUUID) }, { "$class", U(6) } })
  objects[7] = D({ { "$classname", "NSUUID" }, { "$classes", A({ "NSUUID", "NSObject" }) } })
  objects[8] = D({ { "$classname", "RTITextOperations" }, { "$classes", A({ "RTITextOperations", "NSObject" }) } })
  return BP.encode(D({ { "$version", 100000 }, { "$archiver", "RTIKeyedArchiver" },
    { "$top", D({ { "textOperations", U(1) } }) }, { "$objects", A(objects) } }))
end

local function rtiSessionUUID(tiData)
  local ok, plist = pcall(BP.decode, tiData)
  if not ok or type(plist) ~= "table" then return nil, tostring(plist) end
  local objects, top = plist["$objects"], plist["$top"]
  local function deref(v)
    if type(v) == "table" and v.__uid and type(objects) == "table" then return objects[v.__uid + 1] end
    return v
  end
  local el = deref(type(top) == "table" and top.sessionUUID or nil)
  if type(el) == "table" and el.__data then return el.__data end
  if type(el) == "table" then
    local b = deref(el["NS.uuidbytes"])
    if type(b) == "table" and b.__data then return b.__data end
  end
  return nil, "no sessionUUID in the keyboard data"
end

-- text = "" with clear = true just empties the field
local function sendText(text, clear)
  text = text or ""
  if text == "" and not clear then L.warn("sendText: nothing to send"); setStatus("Nothing to send"); return end
  if #text > TEXT_MAX_BYTES then
    L.warn("sendText: %d bytes is more than one message may carry (%d) - send it in pieces", #text, TEXT_MAX_BYTES)
    setStatus("Text too long - send it in pieces")
    return
  end
  -- restart the text-input session so the Apple TV tells us the current keyboard session
  Link.command("text: stop", "_tiStop", {}, function()
    Link.command("text: start", "_tiStart", {}, function(ok, msg)
      if not ok then return end
      local tiData = type(msg._c) == "table" and msg._c._tiD or nil
      if type(tiData) ~= "string" or tiData == "" then
        L.warn("sendText: no text field has focus on the Apple TV")
        setStatus("No text field is active on the Apple TV")
        return
      end
      local uuid, why = rtiSessionUUID(tiData)
      if not uuid then
        L.error("sendText: cannot read the keyboard session (%s)", tostring(why))
        setStatus("Text entry failed - see log")
        return
      end
      if clear then Link.event("_tiC", { _tiV = 1, _tiD = OP.bytes(rtiPayload(uuid, nil)) }) end
      if text ~= "" then Link.event("_tiC", { _tiV = 1, _tiD = OP.bytes(rtiPayload(uuid, text)) }) end
      L.info("text %s (%d chars)", clear and (text == "" and "cleared" or "replaced") or "sent", #text)
      setStatus(text == "" and "Text cleared" or "Text sent")
    end, { retry = false })
  end, { quiet = true })
end

-- ===================== INSTALLED APPS -> AppButtons ========================
-- installedApps = { {name=, fullName=, pkg=}, ... } after APP_EXCLUDE / APP_PIN.
local installedApps = {}

local metaWarned = {}
local function setMeta(btn, prop, value)
  local ok, err = pcall(function() btn[prop] = value end)
  if not ok and not metaWarned[prop] then
    metaWarned[prop] = true
    L.warn("control property %s not settable on this firmware (%s) - ignoring", prop, tostring(err))
  end
end

-- ----- icon cache + download queue -----------------------------------------
local iconCache  = {}   -- pkg -> base64 image (in memory)
local iconFailed = {}   -- pkg -> true after a failed lookup/download (until RefreshApps)
local knownIcons = {}   -- pkg -> artwork URL (persisted with the app cache)
local iconQueue, iconActive = {}, 0
local iconNetWarned, iconsDirty = false, false
local lookupBusy, lastLookup = false, 0
local pumpIconQueue, saveIconMap     -- forward declarations

local function writeIconFace(btn, pkg, textLegend)
  local b64 = APP_ICONS and pkg and iconCache[pkg]
  if b64 then
    btn.Legend = json.encode({ DrawChrome = APP_ICON_CHROME, IconData = b64, Legend = "" })
  else
    btn.Legend = textLegend
  end
end

-- Resolve a QUICK_LAUNCH entry to what to launch (bundle ID or URL), or nil.
local function quickTarget(q)
  if q.url then return q.url end
  if q.pkg then return q.pkg end
  if q.name then
    local want = q.name:lower()
    for _, a in ipairs(installedApps) do
      if a.fullName:lower():find(want, 1, true) then return a.pkg end
    end
  end
  return nil
end

local function quickIconKey(q) return q.pkg or (q.name and quickTarget(q)) or q.url end

local function writeQuickLaunchFaces(onlyKey)
  local btns = asArray(Controls.QuickLaunch)
  for i, q in ipairs(QUICK_LAUNCH) do
    local btn, key = btns[i], quickIconKey(q)
    if btn and (onlyKey == nil or key == onlyKey) then writeIconFace(btn, key, q.legend) end
  end
end

local function refreshFacesFor(pkg)
  local btns = asArray(Controls.AppButtons)
  for i, app in ipairs(installedApps) do
    if app.pkg == pkg and btns[i] then writeIconFace(btns[i], app.pkg, app.name) end
  end
  writeQuickLaunchFaces(pkg)
end

local function iconNetFail(code, err)
  if not iconNetWarned and (err or code == 0 or code == nil) then
    iconNetWarned = true
    L.warn("icon: requests failing at the transport level - does the Core have internet access (itunes.apple.com, *.mzstatic.com)? Set APP_ICONS=false to stop trying")
  end
end

local function fetchIconImage(job)
  local t0 = now()
  L.debug("icon: GET %s (%s)", job.url, job.pkg)
  HttpClient.Download {
    Url = job.url, Timeout = APP_ICON_TIMEOUT,
    EventHandler = function(_, code, data, err)
      iconActive = iconActive - 1
      local ms = math.floor((now() - t0) * 1000)
      if err or code ~= 200 or type(data) ~= "string" or #data == 0 then
        iconFailed[job.pkg] = true
        L.warn("icon: %s failed (%s / %s) after %dms", job.pkg, tostring(code), tostring(err), ms)
        iconNetFail(code, err)
      elseif #data > APP_ICON_MAX_BYTES then
        iconFailed[job.pkg] = true
        L.warn("icon: %s is %d bytes (> APP_ICON_MAX_BYTES %d) - skipped, lower APP_ICON_SIZE", job.pkg, #data, APP_ICON_MAX_BYTES)
      else
        iconCache[job.pkg] = Crypto.Base64Encode(data)
        L.info("icon: %s %d bytes in %dms", job.pkg, #data, ms)
        refreshFacesFor(job.pkg)
      end
      pumpIconQueue()
    end,
  }
end

-- App Store artwork URLs end in /<w>x<h>bb.<ext>; ask for a square PNG of our size.
local function sizedArtwork(url)
  local resized, n = url:gsub("/%d+x%d+[%w%-]*%.%a+$", string.format("/%dx%dbb.png", APP_ICON_SIZE, APP_ICON_SIZE))
  if n == 1 then return resized end
  return url
end

-- One lookup at a time, APP_ICON_LOOKUP_GAP apart: Apple limits this service
-- to roughly 20 requests a minute. attempt 1 = plain lookup, attempt 2 = the
-- same restricted to Apple TV software (for tvOS-only apps).
local function lookupArtwork(job, attempt)
  local url = string.format("https://itunes.apple.com/lookup?bundleId=%s&country=%s&limit=1%s",
    job.pkg, APP_ICON_COUNTRY, attempt == 2 and "&entity=tvSoftware" or "")
  L.debug("icon: lookup %s", url)
  lastLookup = now()
  HttpClient.Download {
    Url = url, Timeout = APP_ICON_TIMEOUT,
    EventHandler = function(_, code, data, err)
      -- The reply is JSON, but only two things in it matter and a full App
      -- Store record does not always get through the Core's JSON decoder, so
      -- they are picked out of the text directly.
      local art, answered = nil, false
      if not err and code == 200 and type(data) == "string" then
        if data:find('"resultCount"%s*:%s*%d') then
          answered = true
          art = data:match('"artworkUrl512"%s*:%s*"([^"]+)"') or data:match('"artworkUrl100"%s*:%s*"([^"]+)"')
            or data:match('"artworkUrl60"%s*:%s*"([^"]+)"')
          if art then art = art:gsub("\\/", "/") end
        else
          L.debug("icon: unexpected lookup reply for %s: %s", job.pkg, truncate(data, 120))
        end
      else
        iconNetFail(code, err)
      end
      if type(art) == "string" and art ~= "" then
        knownIcons[job.pkg] = sizedArtwork(art)
        iconsDirty = true
        job.url = knownIcons[job.pkg]
        table.insert(iconQueue, 1, job)
      elseif answered and attempt == 1 then
        return Timer.CallAfter(function() lookupArtwork(job, 2) end, APP_ICON_LOOKUP_GAP)
      else
        iconFailed[job.pkg] = true
        if answered then
          knownIcons[job.pkg] = ""        -- remembered: not in the App Store (Apple's own apps)
          iconsDirty = true
          L.debug("icon: no App Store artwork for %s - text legend", job.pkg)
        else
          L.debug("icon: lookup for %s failed (HTTP %s%s) - text legend for now", job.pkg, tostring(code), err and (", " .. tostring(err)) or "")
        end
      end
      lookupBusy = false
      pumpIconQueue()
    end,
  }
end

pumpIconQueue = function()
  local i = 1
  while i <= #iconQueue do
    local job = iconQueue[i]
    if iconCache[job.pkg] or iconFailed[job.pkg] then
      table.remove(iconQueue, i)
    elseif job.url and iconActive < APP_ICON_PARALLEL then
      table.remove(iconQueue, i)
      iconActive = iconActive + 1
      fetchIconImage(job)
    elseif not job.url and not lookupBusy then
      table.remove(iconQueue, i)
      lookupBusy = true
      Timer.CallAfter(function() lookupArtwork(job, 1) end, math.max(0, lastLookup + APP_ICON_LOOKUP_GAP - now()))
    else
      i = i + 1
    end
  end
  if iconsDirty and #iconQueue == 0 and iconActive == 0 and not lookupBusy then
    iconsDirty = false
    if saveIconMap then saveIconMap() end
  end
end

local function queueMissingIcons()
  if not APP_ICONS then return end
  local queued, inQueue = 0, {}
  for _, job in ipairs(iconQueue) do inQueue[job.pkg] = true end
  local function enqueue(pkg, explicitUrl)
    if not pkg or iconCache[pkg] or iconFailed[pkg] or inQueue[pkg] then return end
    local url = explicitUrl or knownIcons[pkg]
    if url == "" then return end                                   -- looked up before: no artwork exists
    if not url and pkg:find("://", 1, true) then return end        -- deep links have nothing to look up
    inQueue[pkg] = true
    iconQueue[#iconQueue + 1] = { pkg = pkg, url = url }
    queued = queued + 1
  end
  local btns = asArray(Controls.AppButtons)
  for i, app in ipairs(installedApps) do
    if i > #btns then break end
    enqueue(app.pkg)
  end
  if #asArray(Controls.QuickLaunch) > 0 then
    for _, q in ipairs(QUICK_LAUNCH) do
      local key = quickIconKey(q)
      if key then enqueue(key, q.icon) end
    end
  end
  if queued > 0 then L.info("icon: %d icons to fetch", queued) end
  pumpIconQueue()
end

local function populateAppButtons()
  local btns = asArray(Controls.AppButtons)
  if #btns == 0 then return end
  for i, btn in ipairs(btns) do
    local app = installedApps[i]
    if app then
      writeIconFace(btn, app.pkg, app.name)
      setMeta(btn, "IsInvisible", false)
      setMeta(btn, "IsDisabled", false)
      btn.EventHandler = function(c) if c.Boolean then launchApp(app.pkg) end end
    else
      btn.Legend = ""
      setMeta(btn, "IsInvisible", HIDE_UNUSED_APP_BUTTONS)
      setMeta(btn, "IsDisabled", true)
      btn.EventHandler = nil
    end
  end
  if #installedApps > #btns then
    L.info("apps: %d installed, AppButtons has Count %d - showing the first %d (use APP_PIN/APP_EXCLUDE to choose)", #installedApps, #btns, #btns)
  end
end

local function placeholderAppButtons()
  local btns = asArray(Controls.AppButtons)
  for i, btn in ipairs(btns) do
    btn.Legend = "App " .. i
    setMeta(btn, "IsInvisible", false)
    setMeta(btn, "IsDisabled", true)
    btn.EventHandler = nil
  end
end

-- Greedy word-wrap: up to `maxLines` lines of <= `width` chars, joined with
-- "\n". A single word longer than `width` is hard-split. If the text still
-- does not fit, the last line is truncated with "…".
local function wrapLegend(text, width, maxLines)
  if #text <= width then return text end
  local words, lines, cur = {}, {}, ""
  for w in text:gmatch("%S+") do words[#words + 1] = w end
  local i = 1
  while i <= #words do
    local w = words[i]
    if cur == "" then
      if #w > width then
        lines[#lines + 1] = w:sub(1, width)
        words[i] = w:sub(width + 1)
      else
        cur = w; i = i + 1
      end
    elseif #cur + 1 + #w <= width then
      cur = cur .. " " .. w; i = i + 1
    else
      lines[#lines + 1] = cur; cur = ""
    end
    if #lines == maxLines then break end
  end
  if cur ~= "" and #lines < maxLines then lines[#lines + 1] = cur; cur = "" end
  local leftover = (cur ~= "") or (i <= #words)
  if leftover then
    local last = lines[#lines]
    if #last >= width then last = last:sub(1, width - 1) end
    lines[#lines] = last .. "…"
  end
  return table.concat(lines, "\n")
end

local function shortAppName(name, pkg)
  local n = APP_NAME_OVERRIDES[pkg]
  if n then return n end
  n = name
  n = n:match("^(.-)%s+%-%s+") or n
  n = n:match("^(.-):%s+") or n
  for _, suf in ipairs(APP_NAME_STRIP) do
    if #n > #suf and n:sub(-#suf) == suf then n = n:sub(1, -#suf - 1) end
  end
  return wrapLegend(trim(n), APP_LEGEND_LINE, APP_LEGEND_LINES)
end

local function isExcluded(pkg)
  for _, pat in ipairs(APP_EXCLUDE) do
    if pkg:find(pat, 1, true) then return true end
  end
  return false
end

local APP_LIST_MAX = 250   -- more apps than this are ignored (keeps sorting inside one call's allowance)

local function orderApps(list)
  local byPkg, used, out, rest = {}, {}, {}, {}
  for _, a in ipairs(list) do byPkg[a.pkg] = a end
  for _, pkg in ipairs(APP_PIN) do
    if byPkg[pkg] and not used[pkg] then out[#out + 1] = byPkg[pkg]; used[pkg] = true end
  end
  for _, a in ipairs(list) do
    if not used[a.pkg] then
      a.key = a.key or a.fullName:lower()
      rest[#rest + 1] = a
    end
  end
  table.sort(rest, function(x, y)
    if x.key ~= y.key then return x.key < y.key end
    return x.pkg < y.pkg
  end)
  for _, a in ipairs(rest) do out[#out + 1] = a end
  return out
end

local function saveAppCache(list)
  local apps = {}
  for i, a in ipairs(list) do apps[i] = { pkg = a.pkg, name = a.name, fullName = a.fullName } end
  local payload = { apps = apps, icons = knownIcons }
  if Controls.AppCache then
    local ok, s = pcall(json.encode, payload)
    if ok then Controls.AppCache.String = s end
  end
  persistWrite("apps", payload)
end

saveIconMap = function()
  if #installedApps > 0 then saveAppCache(installedApps) end
end

local function loadAppCache()
  local c
  if Controls.AppCache and (Controls.AppCache.String or "") ~= "" then
    local ok, d = pcall(json.decode, Controls.AppCache.String)
    if ok then c = d end
  end
  if type(c) ~= "table" then c = persistRead("apps") end
  if type(c) ~= "table" or type(c.apps) ~= "table" then return nil end
  if type(c.icons) == "table" then
    for pkg, url in pairs(c.icons) do if type(url) == "string" then knownIcons[pkg] = url end end
  end
  local list = {}
  for _, a in ipairs(c.apps) do
    if type(a) == "table" and type(a.pkg) == "string" and type(a.name) == "string" then
      list[#list + 1] = { pkg = a.pkg, name = a.name, fullName = type(a.fullName) == "string" and a.fullName or a.name }
    end
  end
  if #list > 0 then return list end
  return nil
end

local lastAppSig = nil
local function appSig(list)
  local parts = {}
  for _, a in ipairs(list) do parts[#parts + 1] = a.pkg .. "=" .. a.name end
  return table.concat(parts, ";")
end

local function appDiff(oldList, newList)
  local old, new, added, removed = {}, {}, {}, {}
  for _, a in ipairs(oldList or {}) do old[a.pkg] = a end
  for _, a in ipairs(newList or {}) do new[a.pkg] = a end
  for pkg, a in pairs(new) do if not old[pkg] then added[#added + 1] = a.fullName or a.name end end
  for pkg, a in pairs(old) do if not new[pkg] then removed[#removed + 1] = a.fullName or a.name end end
  table.sort(added); table.sort(removed)
  return added, removed
end

-- Turn an app list into buttons. A long list is too much work for one call
-- into the script, so it is filtered, sorted and applied over a few ticks.
--   input.raw  = { [bundleId] = name }      as the Apple TV sends it
--   input.list = { {pkg=, name=, fullName=} }  from the cache
--   opts: silent (leave Status alone), force (redraw even if unchanged), cached
local appRun = 0
local function installAppList(input, source, opts)
  opts = opts or {}
  appRun = appRun + 1
  local run = appRun
  runTask("app-list", function(add, finish)
    local list, skipped, total, cursor = input.list or {}, 0, 0, nil
    if input.raw then
      add(9000, function()
        for _ = 1, 25 do
          local pkg, name = next(input.raw, cursor)
          if pkg == nil then return false end
          cursor = pkg
          if type(pkg) == "string" and type(name) == "string" then
            total = total + 1
            if isExcluded(pkg) then
              skipped = skipped + 1
            elseif #list < APP_LIST_MAX then
              list[#list + 1] = { name = shortAppName(name, pkg), fullName = name, pkg = pkg }
            end
          end
        end
        return true
      end)
    end
    add(40000, function() finish(orderApps(list), skipped, total) end)
  end, function(ok, list, skipped, total)
    if not ok then L.warn("app list: could not be processed (%s)", tostring(list)); return end
    if #list == 0 then
      L.warn("app list: the Apple TV returned no launchable apps")
      if not opts.silent then setStatus("No apps in reply - see log") end
      return
    end
    if total - skipped > #list then
      L.warn("app list: %d apps, only the first %d are used (APP_LIST_MAX)", total - skipped, #list)
    end
    local sig = appSig(list)
    if opts.cached then
      lastAppSig = sig
    elseif sig == lastAppSig and not opts.force then
      L.info("app list: %d apps, no change", #list)
      if not opts.silent then setStatus(#list .. " apps (no change)") end
      return
    else
      local added, removed = appDiff(installedApps, list)
      if lastAppSig ~= nil and (#added > 0 or #removed > 0) then
        L.info("apps changed: +%d [%s]  -%d [%s]", #added, truncate(table.concat(added, ", "), 200), #removed, truncate(table.concat(removed, ", "), 200))
        if opts.silent then setStatus(string.format("Apps updated: +%d -%d", #added, #removed)) end
      else
        L.info("app list: %d apps, %d excluded", #list, skipped)
      end
      lastAppSig = sig
    end
    installedApps = list
    populateAppButtons()
    writeQuickLaunchFaces()
    queueMissingIcons()
    L.info("apps: %d apps on buttons (from %s)", math.min(#installedApps, #asArray(Controls.AppButtons)), source)
    if currentLevel() >= LEVELS.DEBUG then
      -- the full list with bundle IDs, a few lines per tick
      local i = 0
      local function some()
        if run ~= appRun then return end
        for _ = 1, 10 do
          i = i + 1
          local a = installedApps[i]
          if not a then return end
          L.debug("  app %3d %-24s %s", i, a.fullName, a.pkg)
        end
        Timer.CallAfter(some, 0.02)
      end
      Timer.CallAfter(some, 0.02)
    end
    if not opts.cached then
      saveAppCache(list)
      if not opts.silent then setStatus(#list .. " apps loaded") end
    end
  end, function() return run == appRun end)
end

-- silent: don't touch Status. force: redraw even if unchanged. onDone(ok) optional.
local function refreshApps(silent, onDone, force)
  if not Link.creds() then
    L.debug("refreshApps: not paired, skipping")
    if onDone then onDone(false) end
    return
  end
  Link.command("app list", "FetchLaunchableApplicationsEvent", {}, function(ok, msg)
    stats.discover = os.date("%H:%M:%S") .. (ok and " ok" or " FAIL")
    updateStats()
    if onDone then onDone(ok) end
    if not ok then return end
    if type(msg._c) ~= "table" then
      L.warn("app list: unexpected reply shape")
      if not silent then setStatus("Could not read app list") end
      return
    end
    installAppList({ raw = msg._c }, "Apple TV", { silent = silent, force = force })
  end, { quiet = silent })
end

-- ===================== POWER STATE / EVENTS =================================
local POWER_NAMES = { [0] = "unknown", [1] = "asleep", [2] = "screensaver", [3] = "awake", [4] = "idle" }

Link.onPower = function(state)
  if type(state) ~= "number" then return end
  state = math.floor(state)
  local changed = Link.power ~= state
  Link.power = state
  if Controls.Awake then Controls.Awake.Boolean = (state ~= 1 and state ~= 0) end
  if changed then L.info("power: Apple TV is %s", POWER_NAMES[state] or ("state " .. state)) end
  if state == 1 and Options.KeepAwake and Options.KeepAwake.Boolean then
    L.info("power: asleep and KeepAwake is on - waking")
    wakeTV()
  end
end

Link.onEvent = function(name, content)
  if name == "SystemStatus" or name == "TVSystemStatus" then
    Link.onPower(content.state)
  elseif name == "_iMC" then
    L.debug("event: media control flags %s", tostring(content._mcF))
  elseif name == "_tiStarted" then
    L.debug("event: a text field got focus on the Apple TV")
  elseif name == "_tiStopped" then
    L.debug("event: text field closed")
  else
    L.debug("event: %s", name)
  end
end

local function loadLink()
  local t = persistRead("link")
  S.link = (type(t) == "table") and { port = tonumber(t.port), name = type(t.name) == "string" and t.name or nil, nonce = t.nonce } or {}
  if NONCE_STYLE == "auto" and (S.link.nonce == "le12" or S.link.nonce == "pad8") then S.nonceStyle = S.link.nonce end
end

Link.onReady = function()
  if S.link.nonce ~= S.nonceStyle then
    S.link.nonce = S.nonceStyle
    persistWrite("link", S.link)
  end
  setStatus("Ready - " .. (S.link.name or ip()))
  refreshApps(true)
end

-- ===================== CORE EXECUTION LIMIT =================================
-- The maths budget (Budget.value) is remembered in media/<folder>/core.json:
-- lowered automatically if a step ever hits the limit, set from a measurement
-- when Diagnostics runs. Changing CPU_BUDGET above discards what was learned.
Budget.save = function()
  persistWrite("core", { configured = CPU_BUDGET, budget = Budget.value, limit = Budget.limit, rate = Budget.rate })
end

local function loadBudget()
  local t = persistRead("core")
  if type(t) == "table" and t.configured == CPU_BUDGET and type(t.budget) == "number" and t.budget >= 4000 then
    Budget.value, Budget.limit, Budget.rate = math.floor(t.budget), tonumber(t.limit), tonumber(t.rate)
    Budget.known = true
  end
end

-- Find out how many instructions this Core lets one call run: count loop
-- passes until the Core stops the loop. The stop is caught here, so it does
-- no harm, but nothing after it in the same call can be relied on - the
-- follow-up is therefore queued before the loop starts.
-- cb(limit in instructions | nil when no limit was reached, instructions per second | nil)
local PROBE_COST, PROBE_MAX = 7, 3000000     -- instructions per loop pass; give up counting here
local function probeLimit(cb)
  local n = 0
  Timer.CallAfter(function()
    Timer.CallAfter(function()
      local limit = (n < PROBE_MAX) and (n * PROBE_COST) or nil
      -- speed: a loop a quarter of that size, timed
      local passes = math.max(1000, math.min(n // 4, 150000))
      Timer.CallAfter(function()
        local t0, t, m = now(), { 1 }, 0
        for i = 1, passes do t[1] = (t[1] * 3 + i) & 0xffff; m = i end
        local dt = now() - t0
        cb(limit, dt > 0 and (m * PROBE_COST / dt) or nil)
      end, 0.02)
    end, 0.05)
    pcall(function()
      local t = { 1 }
      for i = 1, PROBE_MAX do t[1] = (t[1] * 3 + i) & 0xffff; n = i end
    end)
  end, SOON)
end

-- Measure the limit and the speed, and set the maths budget from them:
-- 40% of what one call may use, and no tick longer than about 12 ms.
-- cb(limit | nil, rate | nil)
local function tuneBudget(cb)
  probeLimit(function(limit, rate)
    Budget.limit, Budget.rate, Budget.known = limit, rate, true
    local budget = limit and (limit * 2 // 5) or 400000
    if rate then budget = math.min(budget, math.floor(rate * 0.012)) end
    budget = math.max(8000, math.min(budget, 400000))
    L.info("this Core stops a call after %s instructions and runs about %s million a second - maths budget %d per tick (was %d)",
      limit and tostring(limit) or ("more than " .. PROBE_MAX * PROBE_COST), rate and string.format("%.0f", rate / 1e6) or "?", budget, Budget.value)
    Budget.value = budget
    Budget.save()
    if cb then cb(limit, rate) end
  end)
end

-- ===================== DIAGNOSTICS ==========================================
-- ENV   : this Core's Lua gives the right answers for published test vectors
-- LIMIT : instructions the Core allows per call (the maths budget follows it)
-- DISC  : mDNS found the Companion Link port
-- TCP   : that port accepts a connection
-- AUTH  : the stored credentials are accepted (pair-verify)
local function runDiagnostics()
  L.info("---- diagnostics start ----")
  L.info("diag: IP=%s token=%s level=%s lua=%s sha512=%s nonce=%s budget=%d", ip() == "" and "(none)" or ip(), maskToken(token()),
    LEVEL_NAMES[currentLevel()], tostring(_VERSION), C.shaImpl, S.nonceStyle, Budget.value)
  local result = { env = "?", limit = "?", disc = "?", tcp = "?", auth = "?" }
  local function finish()
    local summary = string.format("ENV:%s  LIMIT:%s  DISC:%s  TCP:%s  AUTH:%s", result.env, result.limit, result.disc, result.tcp, result.auth)
    L.info("---- diagnostics: %s ----", summary)
    setStatus("Diag " .. summary)
  end

  local function network()
    if ip() == "" then L.error("diag: no IP set, stopping"); return finish() end
    if Link.P.stage then L.warn("diag: pairing is in progress, skipping the network checks"); return finish() end
    Link.close("diagnostics")
    if Link.creds() then
      Link.ensure(function(up, err)
        result.disc, result.tcp, result.auth = S.last.disc, S.last.tcp, S.last.auth
        if up then L.info("diag: session is up") else L.error("diag: %s", tostring(err)) end
        finish()
      end)
    else
      result.auth = token() == "" and "not-paired" or "bad-token"
      S.state = "discover"
      local gen = S.gen
      Link.discoverPort(function(port)
        if gen ~= S.gen then return end
        result.disc = S.last.disc
        if not port then result.tcp = "skipped"; Link.close("diagnostics"); return finish() end
        Link.openSocket(port, function()
          result.tcp = "ok"
          L.info("diag: port %d accepts connections", port)
          Link.close("diagnostics")
          finish()
        end, function(why)
          result.tcp = "refused"
          L.error("diag: port %d did not accept a connection (%s)", port, why)
          Link.close("diagnostics")
          finish()
        end)
      end)
    end
  end

  local function selfTest()
    local t0 = now()
    local bad = {}
    local function check(name, got, want) if type(got) ~= "string" or tohex(got) ~= want then bad[#bad + 1] = name end end
    runTask("self-test", function(add, done)
      add(COST.HASH + COST.CHACHA, function()
        check("sha512", C.sha512("abc"), "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")
        check("chacha20-poly1305", C.aeadEncrypt(string.rep("\1", 32), string.rep("\2", 12), "Q-SYS", "hdr"), "b731a177de1aec6056c65f6e341b081793063ca3ce")
        C.x25519Steps(add, unhex("a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4"),
          unhex("e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c"), function(out)
          check("x25519", out, "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552")
          local seed = unhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
          C.edPublicSteps(add, seed, function(pk)
            check("ed25519 key", pk, "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
            C.edSignSteps(add, seed, pk, "", function(sig)
              check("ed25519 sign", sig, "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")
              C.edVerifySteps(add, pk, "", sig, function(good)
                if not good then bad[#bad + 1] = "ed25519 verify" end
                done()
              end)
            end)
          end)
        end)
      end)
    end, function(ok, err)
      local secs = now() - t0
      if not ok then
        result.env = "error"
        L.error("diag: crypto self-test stopped: %s", tostring(err))
      elseif #bad > 0 then
        result.env = "FAIL"
        L.error("diag: crypto self-test FAILED for: %s - this Core's Lua behaves differently than expected; nothing else will work", table.concat(bad, ", "))
      else
        result.env = "ok"
        -- the self-test is ~15 million instructions, the PIN step of pairing ~120 million, a connect ~5 million
        L.info("diag: crypto self-test passed in %.1fs. At this pace: a connect about %.1fs, the PIN step of pairing about %.0fs",
          secs, secs * 5 / 15, secs * 120 / 15)
      end
      network()
    end)
  end

  setStatus("Diagnostics running...")
  tuneBudget(function(limit)
    result.limit = limit and string.format("%dk", limit // 1000) or "none"
    selfTest()
  end)
end

-- ===================== GROUPED BUTTON DEFINITIONS ===========================
local function svgIcon(paths)
  return string.format(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="%s" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">%s</svg>',
    ICON_COLOR, paths)
end
local ICONS = {
  up        = svgIcon('<path d="M6 15l6-6 6 6"/>'),
  down      = svgIcon('<path d="M6 9l6 6 6-6"/>'),
  left      = svgIcon('<path d="M15 6l-6 6 6 6"/>'),
  right     = svgIcon('<path d="M9 6l6 6-6 6"/>'),
  select    = svgIcon('<circle cx="12" cy="12" r="8"/><circle cx="12" cy="12" r="2.5" fill="' .. ICON_COLOR .. '"/>'),
  back      = svgIcon('<path d="M15 6l-6 6 6 6"/><path d="M9 12h0"/>'),
  home      = svgIcon('<rect x="3" y="5" width="18" height="12" rx="2"/><path d="M8 21h8M12 17v4"/>'),
  control   = svgIcon('<path d="M4 8h10M18 8h2M4 16h2M10 16h10"/><circle cx="16" cy="8" r="2"/><circle cx="8" cy="16" r="2"/>'),
  playpause = svgIcon('<path d="M4 5l8 7-8 7V5z"/><path d="M16 5v14M20 5v14"/>'),
  rewind    = svgIcon('<path d="M11 19l-8-7 8-7v14z"/><path d="M21 19l-8-7 8-7v14z"/>'),
  fastfwd   = svgIcon('<path d="M3 5l8 7-8 7V5z"/><path d="M13 5l8 7-8 7V5z"/>'),
  previous  = svgIcon('<path d="M19 19l-10-7 10-7v14z"/><path d="M5 5v14"/>'),
  next      = svgIcon('<path d="M5 5l10 7-10 7V5z"/><path d="M19 5v14"/>'),
  wake      = svgIcon('<path d="M12 3v9"/><path d="M6.3 6.3a8 8 0 1 0 11.4 0"/>'),
  sleep     = svgIcon('<path d="M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5z"/>'),
  volup     = svgIcon('<path d="M4 9v6h4l5 4V5L8 9H4z"/><path d="M17 12h4M19 10v4"/>'),
  voldown   = svgIcon('<path d="M4 9v6h4l5 4V5L8 9H4z"/><path d="M17 12h4"/>'),
}

local function iconLegend(svg)
  return json.encode({ DrawChrome = ICON_CHROME, IconData = Crypto.Base64Encode(svg), Legend = "" })
end

-- A remote key. With HoldRepeat on it follows the button (down on press, up
-- on release); otherwise each press is one tap.
local function keyFn(name)
  return function(ctl)
    if holdMode() then
      hid(name, ctl.Boolean, function(ok)
        if ok and not ctl.Boolean then L.info("key %s OK", name); setStatus("OK: " .. name) end
      end)
    elseif ctl.Boolean then
      tapKey(name)
    end
  end
end

-- Rewind / FastFwd: scan while held (HoldRepeat) or skip SKIP_SECONDS per tap.
local function scanFn(direction)
  local fwd = direction == "forward"
  return function(ctl)
    if holdMode() then
      local cmd = fwd and (ctl.Boolean and "FastForwardBegin" or "FastForwardEnd") or (ctl.Boolean and "RewindBegin" or "RewindEnd")
      mediaControl("scan " .. direction .. (ctl.Boolean and " begin" or " end"), cmd)
    elseif ctl.Boolean then
      mediaControl(string.format("skip %s %ds", direction, SKIP_SECONDS), "SkipBy", { _skpS = (fwd and 1.0 or -1.0) * SKIP_SECONDS })
    end
  end
end

local function pressFn(f)  -- fire on press only
  return function(ctl) if ctl.Boolean then f() end end
end

-- optional = true: the entry is an extra beyond the Fire TV layout; no
-- "Count too low" warning if the control has fewer buttons.
local GROUPS = {
  Nav = {
    { legend = "Up",     icon = "▲", svg = ICONS.up,      fn = keyFn("Up") },
    { legend = "Down",   icon = "▼", svg = ICONS.down,    fn = keyFn("Down") },
    { legend = "Left",   icon = "◀", svg = ICONS.left,    fn = keyFn("Left") },
    { legend = "Right",  icon = "▶", svg = ICONS.right,   fn = keyFn("Right") },
    { legend = "Select", icon = "●", svg = ICONS.select,  fn = keyFn("Select") },
    { legend = "Back",   icon = "‹", svg = ICONS.back,    fn = keyFn("Menu") },
    { legend = "Home",   icon = "▭", svg = ICONS.home,    fn = keyFn("Home") },
    { legend = "Control\nCenter", icon = "≡", svg = ICONS.control, fn = pressFn(function() tapKey("Home", 1.0) end) },
  },
  Media = {
    { legend = "Play/Pause", icon = "⏯", svg = ICONS.playpause, fn = pressFn(function() tapKey("PlayPause") end) },
    { legend = "Rewind",     icon = "⏪", svg = ICONS.rewind,    fn = scanFn("back") },
    { legend = "FastFwd",    icon = "⏩", svg = ICONS.fastfwd,   fn = scanFn("forward") },
    { legend = "Previous",   icon = "⏮", svg = ICONS.previous,  fn = pressFn(function() mediaControl("previous", "Previous") end), optional = true },
    { legend = "Next",       icon = "⏭", svg = ICONS.next,      fn = pressFn(function() mediaControl("next", "Next") end), optional = true },
  },
  Power = {
    { legend = "Wake",  icon = "⏻", svg = ICONS.wake,  fn = pressFn(function() setStatus("Waking..."); wakeTV() end) },
    { legend = "Sleep", icon = "⏾", svg = ICONS.sleep, fn = pressFn(sleepTV) },
  },
  Volume = {
    { legend = "Vol +", icon = "V+", svg = ICONS.volup,   fn = keyFn("VolumeUp"), optional = true },
    { legend = "Vol -", icon = "V-", svg = ICONS.voldown, fn = keyFn("VolumeDown"), optional = true },
  },
  Pairing = {
    { legend = "Pair",      fn = pressFn(function() Link.pairStart() end) },
    { legend = "VerifyPIN", fn = pressFn(function() Link.pairVerifyPin(Controls.PIN and Controls.PIN.String or "") end) },
  },
  QuickLaunch = {},  -- filled from QUICK_LAUNCH below
  Apps = {
    { legend = "LaunchApp",   fn = pressFn(function() launchApp(Controls.AppID and Controls.AppID.String or "") end) },
    { legend = "RefreshApps", fn = pressFn(function()
        iconFailed = {}; iconNetWarned = false
        for pkg, url in pairs(knownIcons) do if url == "" then knownIcons[pkg] = nil end end   -- look those up again
        refreshApps(false, nil, true)
      end) },
  },
  SendText = {
    { legend = "SendText",  fn = pressFn(function() sendText(Controls.TextEntry and Controls.TextEntry.String or "", TEXT_REPLACE) end) },
    { legend = "ClearText", fn = pressFn(function() sendText("", true) end), optional = true },
  },
  Debug = {
    { legend = "Diagnostics", fn = pressFn(runDiagnostics) },
    { legend = "ClearLog",    fn = pressFn(function() clearLog(); L.info("log cleared") end) },
  },
}
for i, q in ipairs(QUICK_LAUNCH) do
  GROUPS.QuickLaunch[i] = { legend = q.legend, fn = pressFn(function()
    local target = quickTarget(q)
    if target then
      launchApp(target)
    else
      L.warn("QuickLaunch %s: no installed app has '%s' in its name (press RefreshApps, or set pkg=)", q.legend, tostring(q.name))
      setStatus(q.legend .. " is not installed")
    end
  end) }
end

local OPTION_LEGENDS = { "HoldRepeat", "Poll", "KeepAwake" }

-- ===================== WIRING ===============================================
local shortGroups = {}
local wired = {}

for groupName, defs in pairs(GROUPS) do
  local btns = asArray(Controls[groupName])
  if #btns > 0 then
    local required = 0
    for _, d in ipairs(defs) do if not d.optional then required = required + 1 end end
    if #btns < required then
      shortGroups[#shortGroups + 1] = string.format("%s needs Count %d (has %d)", groupName, required, #btns)
    end
    for i, btn in ipairs(btns) do
      local def = defs[i]
      if def then
        if def.svg and LEGEND_MODE == "svg" then
          btn.Legend = iconLegend(def.svg)
        elseif def.icon and LEGEND_MODE == "icon" then
          btn.Legend = def.icon
        elseif not (def.icon and LEGEND_MODE == "keep") then
          btn.Legend = def.legend
        end
        btn.EventHandler = def.fn
      else
        btn.Legend = ""
        btn.EventHandler = nil
      end
    end
    wired[#wired + 1] = string.format("%s[%d]", groupName, #btns)
  end
end
table.sort(wired)

do
  local opts = asArray(Controls.Options)
  if #opts > 0 and #opts < #OPTION_LEGENDS then
    shortGroups[#shortGroups + 1] = string.format("Options needs Count %d (has %d)", #OPTION_LEGENDS, #opts)
  end
  for i, btn in ipairs(opts) do
    local name = OPTION_LEGENDS[i]
    btn.Legend = name or ""
    if name then
      Options[name] = btn
      btn.EventHandler = function(c) L.info("option %s = %s", name, tostring(c.Boolean)) end
    end
  end
  if #opts > 0 then wired[#wired + 1] = string.format("Options[%d]", #opts) end
end

if Controls.LogLevel then
  Controls.LogLevel.Choices = LEVEL_NAMES
  if not LEVELS[Controls.LogLevel.String] then Controls.LogLevel.String = DEFAULT_LOG_LEVEL end
  Controls.LogLevel.EventHandler = function(c) L.info("log level -> %s", c.String) end
end

-- App grid + QuickLaunch faces. Runs after the GROUPS wiring above (which
-- writes QuickLaunch's text legends) so cached icons can overwrite them.
do
  local btns = asArray(Controls.AppButtons)
  if #btns > 0 then wired[#wired + 1] = string.format("AppButtons[%d]", #btns) end
  placeholderAppButtons()
  local cached = loadAppCache()
  if cached then
    installAppList({ list = cached }, "AppCache", { cached = true, silent = true })
  else
    queueMissingIcons()
  end
end

-- (Re)start from scratch for the current IP / Token / Port values.
local function restartLink(why)
  Link.close(why)
  S.authRejected, S.backoff = false, 0
  S.reconnectToken = S.reconnectToken + 1
  if ip() ~= "" and Link.creds() and AUTO_RECONNECT then
    local tok = S.reconnectToken
    Timer.CallAfter(function()
      if tok == S.reconnectToken and S.state == "idle" then Link.ensure(function() end) end
    end, 1)
  end
end

if Controls.IP then
  Controls.IP.EventHandler = function(c)
    L.info("IP changed -> %s", trim(c.String))
    Link.close("IP changed")
    loadLink()
    setStatus("IP changed")
    restartLink("IP changed")
  end
end
if Controls.Token then
  Controls.Token.EventHandler = function(c)
    local t = trim(c.String)
    L.info("token changed -> %s", maskToken(t))
    if t ~= "" then
      if looksLikeCreds(t) then saveToken(t) else L.warn("token: that is not an Apple TV credentials string (expected four hex fields separated by ':')") end
    end
    restartLink("credentials changed")
  end
end
if Controls.PIN then
  Controls.PIN.EventHandler = function(c)
    local pin = trim(c.String):gsub("%s", "")
    if AUTO_VERIFY_PIN and Link.P.stage == "pin" and pin:match("^%d%d%d%d$") then
      L.info("pairing: 4 digits entered - verifying without waiting for VerifyPIN")
      Link.pairVerifyPin(pin)
    end
  end
end
if Controls.Port then
  Controls.Port.EventHandler = function(c)
    L.info("port override -> %s", trim(c.String) == "" and "(mDNS)" or trim(c.String))
    restartLink("port changed")
  end
end

-- ===================== TIMERS ===============================================
-- GLOBAL on purpose: a local Timer is garbage-collected once the main chunk
-- finishes and silently stops firing. Q-SYS timers must be globals.

-- App discovery: independent of the Poll option; only while a session is up
-- (reconnecting is the session's own job).
AppleTV_DiscoverTimer = Timer.New()
AppleTV_DiscoverTimer.EventHandler = function()
  if S.state ~= "ready" then L.debug("app refresh: skipped (no session)"); return end
  refreshApps(true)
end
if APP_REFRESH_INTERVAL and APP_REFRESH_INTERVAL > 0 then
  AppleTV_DiscoverTimer:Start(APP_REFRESH_INTERVAL)
end

-- Liveness poll: asks for the power state. A session that died silently
-- (Apple TV restarted, switch rebooted) is noticed here and rebuilt.
AppleTV_PollTimer = Timer.New()
AppleTV_PollTimer.EventHandler = function()
  if not (Options.Poll and Options.Poll.Boolean) then return end
  if ip() == "" or not Link.creds() or Link.P.stage or S.authRejected then L.trace("poll: skipped"); return end
  Link.command("poll", "FetchAttentionState", {}, function(ok, msg)
    L.debug("poll: %s", ok and "online" or "offline")
    if ok and type(msg._c) == "table" then Link.onPower(msg._c.state) end
  end, { quiet = true })
end
AppleTV_PollTimer:Start(POLL_INTERVAL)

-- ===================== STARTUP ==============================================
setOnline(false)
if Controls.Awake then Controls.Awake.Boolean = false end
updateStats()
loadBudget()
loadLink()
restoreToken()
L.info("startup: IP=%s token=%s level=%s persist=%s sha512=%s controls=[%s]",
  ip() == "" and "(none)" or ip(), maskToken(token()), LEVEL_NAMES[currentLevel()],
  PERSIST_ENABLE and persistPath("token") or "off", C.shaImpl, table.concat(wired, " "))
L.info("startup: maths budget %d instructions per tick%s, %g s between ticks", Budget.value, Budget.known and " (measured on this Core)" or "", CPU_GAP)
if CPU_AUTO_TUNE and not Budget.known then
  -- first run on this Core: find out what it allows, before any real maths is needed
  Timer.CallAfter(function() if not Budget.known then tuneBudget() end end, 1)
end
for _, s in ipairs(shortGroups) do L.warn("startup: %s", s) end

if #shortGroups > 0 then
  setStatus("Control Count too low: " .. table.concat(shortGroups, "; "))
elseif ip() == "" then
  setStatus("Set IP, then press Pair")
elseif token() == "" then
  setStatus("Not paired - press Pair")
elseif not Link.creds() then
  setStatus("Token box does not hold valid credentials - press Pair")
  L.error("startup: the Token value is not a credentials string (four hex fields separated by ':')")
else
  setStatus("Connecting...")
  Timer.CallAfter(function()
    if S.state == "idle" and not Link.P.stage then Link.ensure(function() end) end
  end, STARTUP_DELAY)
end

-- test hook (inert on a Core: nothing defines ATV_TEST_HOOK there)
if type(rawget(_G, "ATV_TEST_HOOK")) == "function" then
  ATV_TEST_HOOK({ C = C, runTask = runTask, OP = OP, TLV = TLV, BP = BP, DNS = DNS, Link = Link, S = S,
    rtiPayload = rtiPayload, rtiSessionUUID = rtiSessionUUID, stats = stats, Budget = Budget, probeLimit = probeLimit })
end
