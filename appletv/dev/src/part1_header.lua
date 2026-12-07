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
