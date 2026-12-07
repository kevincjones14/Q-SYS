--[[
================================================================================
  Amazon Fire TV controller for Q-SYS  (Text Controller script)
  Uses the local "Lightning" REST API that the official Fire TV phone app
  uses. No ADB / developer mode required. Survives reboots and FW updates.

  Transport:  HTTPS :8080  (self-signed cert, fixed public API key + a client
              token you get once by PIN pairing)
              HTTP  :8009  DIAL "wake" poke - the :8080 service does not listen
              while the stick is asleep, so every command auto-wakes + retries.

  --------------------------------------------------------------------------
  CONTROLS TO CREATE ON THE TEXT CONTROLLER  (Properties > Controls)
  Names are case-sensitive. Grouped buttons are ONE control with a Count;
  the script writes each button's function into its Legend at startup -
  Nav/Media/Power as vector icons, glyphs, words, or left alone (LEGEND_MODE).
  Missing controls are skipped. Button type: Momentary unless noted.
  --------------------------------------------------------------------------
  Buttons (Momentary)              Count   Legends (index order)
    Nav                              8     ▲ ▼ ◀ ▶ ● ↩ ⌂ ≡
                                           (Up Down Left Right Select Back
                                            Home Menu)
    Media                            3     ⏯ ⏪ ⏩   (Play/Pause Rewind FastFwd)
    Power                            2     ⏻ ⏾     (Wake Sleep)
    Pairing                          2     Pair VerifyPIN
    QuickLaunch                      6     (icons, or text until loaded)
                                           Netflix YouTube Prime Disney+
                                           Hulu AppleTV   (edit QUICK_LAUNCH)
    Apps                             2     LaunchApp RefreshApps
    AppButtons                      24     (dynamic, any Count) one per installed app.
                                           Shows the app's icon (downloaded
                                           from Amazon's CDN, see APP_ICONS)
                                           or its name if no icon. Order:
                                           APP_PIN first, then A-Z; APP_EXCLUDE
                                           drops packages. Unused buttons are
                                           hidden (HIDE_UNUSED_APP_BUTTONS).
                                           Square buttons look best.
    SendText                         1     SendText
    Debug                            2     Diagnostics ClearLog

  Buttons (Toggle)
    Options                          3     HoldRepeat Poll KeepAwake
        HoldRepeat: D-pad / FF / RW send keyDown on press and keyUp on
                    release, so a held button scrolls. Off = one press per tap.
        Poll:       check the stick every POLL_INTERVAL s, drives Online.
        KeepAwake:  if a poll finds it asleep, wake it (needs Poll on).
    (App discovery is separate and always on: see APP_REFRESH_INTERVAL.
     New/removed apps appear on AppButtons within that interval.)

  Text boxes (Count 1)
    IP          Fire TV IP address                            (required)
    Token       client token from pairing (auto-filled)       (required)
    PIN         type the 4-digit PIN shown on the TV here     (pairing)
    Status      one-line, user-facing: last result / last error
    TextEntry   text to send to the on-screen keyboard
    AppID       package name for Apps[1] LaunchApp, e.g. com.netflix.ninja
    Log         rolling log, newest line at the top (LOG_LINES deep)
    Stats       counters: requests / ok / fail / retries / wakes / last RTT
    AppCache    optional; last good app list as JSON so AppButtons are
                populated immediately after a script restart

  Combo box (Count 1)
    LogLevel    ERROR | WARN | INFO | DEBUG | TRACE   (default INFO)


  LED / Indicator (Count 1)
    Online      true when the :8080 API answered the last request

  --------------------------------------------------------------------------
  LOGGING - WHAT YOU GET AT EACH LEVEL
    ERROR  pairing failures, HTTP 4xx/5xx after retry, offline after retry
    WARN   transport failure that triggered a wake+retry, token rejected,
           Count mismatches, parse problems
    INFO   commands sent and their outcome (one line each), pairing steps,
           wake pokes, app list loaded, startup summary
    DEBUG  every request as "#id METHOD path" and "#id <- code in Nms",
           retry decisions, poll results
    TRACE  request headers (token masked), request bodies, response bodies
           (truncated to TRACE_BODY_MAX)
  Every line goes to the Text Controller's debug window (print) and to the
  Log text box. Nothing is written to the Core's Event Log.
  Diagnostics (Debug[1]) runs a 3-step self-test and prints a summary:
    1. DIAL :8009 reachable?   2. :8080 answering?   3. token accepted?

  --------------------------------------------------------------------------
  FIRST-TIME PAIRING
    1. Set IP, press Pairing[1] (Pair). A 4-digit PIN appears on the TV.
    2. Type it into PIN, press Pairing[2] (VerifyPIN). Token fills in.
    3. Copy the Token value into the Designer file (paste it as the Token
       text box's value) so a future "Save to Core & Run" does not blank it,
       or paste it into TOKEN_FALLBACK below.
    The token is the only secret. Anyone on the LAN who has it can drive
    the stick, so treat the design file accordingly. The log never prints
    the full token.
================================================================================
]]

json = require("json")

-- ===================== USER SETTINGS ========================================
local API_KEY          = "0987654321"   -- fixed public value used by the app
local FRIENDLY_NAME    = "Q-SYS"        -- shown on the TV during pairing
local TOKEN_FALLBACK   = ""             -- optional: hard-code a paired token
local PERSIST_ENABLE   = true           -- mirror token + app cache to the Core's media/ folder
local PERSIST_FOLDER   = "FireTV"       -- media/<this>/<ip>.token.json etc.
local HTTP_TIMEOUT     = 3              -- seconds (official app uses 3)
local WAKE_RETRY_DELAY = 1.5            -- seconds to wait after a wake poke
local POLL_INTERVAL    = 60             -- seconds between Online polls (Options Poll)
local APP_REFRESH_INTERVAL = 120        -- seconds between automatic app-list re-reads (always on; 0 = off)
local STARTUP_DELAY    = 5              -- s after script start before the first check (network settle)
local STARTUP_RETRIES  = 6              -- how many startup checks before giving up (stick may boot slower than Core)
local STARTUP_RETRY_DELAY = 15          -- s between startup checks
local DEFAULT_LOG_LEVEL = "INFO"        -- used when LogLevel control is absent
local LOG_LINES        = 60             -- lines kept in the Log text box
local TRACE_BODY_MAX   = 300            -- chars of a body shown at TRACE
local LOG_PREFIX       = "[FireTV]"     -- debug-window tag

-- How Nav / Media / Power button legends are written at startup:
--   "svg"   vector icons drawn by the script (ICONS table), via IconData
--   "icon"  Unicode glyphs  (▲ ▼ ◀ ▶ ● ↩ ⌂ ≡ / ⏯ ⏪ ⏩ / ⏻ ⏾)
--   "text"  words           (Up Down Left ... / Play/Pause Rewind FastFwd)
--   "keep"  do not touch legends - use when you set Designer's own icons on
--           the buttons, so the script does not overwrite them.
-- Other groups (Pairing, Apps, Debug...) always get text.
local LEGEND_MODE      = "svg"
local ICON_COLOR       = "#F2F2F2"      -- stroke colour of the SVG icons; pick to contrast your button fill
local ICON_CHROME      = true           -- true: normal button with the icon inset. false: icon fills the control

-- ----- AppButtons (dynamic app grid) ---------------------------------------
local HIDE_UNUSED_APP_BUTTONS = true    -- hide buttons beyond the installed count
-- Packages to leave off the grid (plain substring match against the package).
local APP_EXCLUDE = {
  "com.amazon.tv.launcher",
  "com.amazon.tv.settings",
  "com.amazon.tv.alexa",
  "com.amazon.tv.legal",
}
-- Packages to place first, in this order; everything else follows A-Z.
local APP_PIN = {
  "com.netflix.ninja",
  "com.amazon.firetv.youtube",
  "com.disney.disneyplus",
}
-- Only list apps the stick reports as installed (appsV2 includes
-- recommended-but-not-installed apps with isInstalled=false).
local APP_INSTALLED_ONLY = true
-- ----- App icons on AppButtons ----------------------------------------------
-- appsV2 gives a tvIconArt URL per app (Amazon's CDN). The Core downloads
-- each PNG, base64-encodes it, and writes it into the button's Legend as
-- {DrawChrome=..., IconData=...} - the same mechanism QSC's QRCode example
-- and the community album-art plugins use. Needs the Core to reach
-- https://m.media-amazon.com (internet). Falls back to the text name per
-- button if a download fails.
local APP_ICONS           = true   -- master switch
local APP_ICON_SIZE       = 320    -- px; Amazon CDN resizes via ._SL<n>_ in the URL. 0 = original (~300-500 px)
local APP_ICON_CHROME     = false  -- false: image fills the control (no frame/press highlight).
                                   -- true: normal button with the image inset as an icon (small).
local APP_ICON_PARALLEL   = 3      -- concurrent downloads
local APP_ICON_TIMEOUT    = 10     -- seconds per download
local APP_ICON_MAX_BYTES  = 400000 -- skip anything bigger (keeps UCI payloads sane)
-- Button legends: the stick's names can be long ("AirScreen - AirPlay & Cast
-- & Miracast & DLNA"). Overrides win (put a "\n" in one to force a break);
-- otherwise the name is cut at the first " - " or ": ", common suffixes are
-- dropped, then it is fitted: one line if it is <= APP_LEGEND_LINE chars,
-- else wrapped at a space onto up to APP_LEGEND_LINES lines, and only
-- truncated with "…" if it still does not fit.
local APP_LEGEND_LINE  = 10   -- characters per line that fit your button width
local APP_LEGEND_LINES = 2    -- max lines on a button
local APP_NAME_OVERRIDES = {
  ["com.amazon.cloud9"]         = "Silk\nBrowser",
  ["com.amazon.bueller.music"]  = "Amazon\nMusic",
  ["com.amazon.bueller.photos"] = "Photos",
  ["com.amazon.tahoe"]          = "Kids",
  ["com.amazon.spiderpork"]     = "Luna",
}
local APP_NAME_STRIP = { " for Fire TV", " for FireTV" }  -- suffixes to drop

-- Quick-launch list: edit freely. Order = button index. Legend = label.
-- Artwork: each button shows the icon the stick reports for that package
-- (installed or not), falling back to the legend text. For a package the
-- stick does not list, give the image yourself:  icon = "https://.../x.png"
-- NOTE: com.amazon.cloud9 is the Silk web browser, not Prime Video. Prime
-- Video is part of the Fire TV launcher; com.amazon.firebat is its package
-- on most sticks but it does not appear in appsV2, so verify on your unit
-- and add an icon URL for it if you want artwork.
local QUICK_LAUNCH = {
  { legend = "Netflix", pkg = "com.netflix.ninja" },
  { legend = "YouTube", pkg = "com.amazon.firetv.youtube" },
  { legend = "Prime",   pkg = "com.amazon.firebat" },   -- icon = "https://..." to add artwork
  { legend = "Disney+", pkg = "com.disney.disneyplus" },
  { legend = "Crave",   pkg = "ca.bellmedia.cravetv" },
  { legend = "CBC Gem", pkg = "ca.cbc.android.cbctv" },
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

-- Wall-clock seconds only: the Core's own log line carries precise ms, and
-- Timer.Now() is not aligned to the wall clock so mixing them was misleading.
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
local stats = { req = 0, ok = 0, fail = 0, retry = 0, wake = 0, lastRtt = 0, lastOk = "-", discover = "-" }
local function updateStats()
  if not Controls.Stats then return end
  Controls.Stats.String = string.format(
    "req %d  ok %d  fail %d  retry %d  wake %d  rtt %dms  lastOK %s  discover %s",
    stats.req, stats.ok, stats.fail, stats.retry, stats.wake, stats.lastRtt, stats.lastOk, stats.discover)
end

-- ===================== HELPERS ==============================================
local function trim(s) return (tostring(s or "")):match("^%s*(.-)%s*$") end

local function ip() return Controls.IP and trim(Controls.IP.String) or "" end

local function token()
  local t = Controls.Token and trim(Controls.Token.String) or ""
  if t == "" then t = TOKEN_FALLBACK end
  return t
end

local function maskToken(t)
  if t == nil or t == "" then return "(none)" end
  if #t <= 3 then return "***" end
  return t:sub(1, 2) .. string.rep("*", #t - 2)
end

-- ===================== PERSISTENCE (media/ folder on the Core) =============
-- The Token control is part of the design: a "Save to Core & Run" from
-- Designer pushes the design's saved value and can blank it. The Core's
-- media/ folder is separate storage that survives reboots and pushes, so the
-- token (and the app cache) are mirrored there, keyed by the stick's IP.
local PERSIST_DIR = "media/" .. PERSIST_FOLDER

local function persistPath(kind)
  local key = ip():gsub("[^%w]", "_")
  return string.format("%s/%s.%s.json", PERSIST_DIR, key, kind)
end

local persistWarned = false
local function persistWrite(kind, tbl)
  if not PERSIST_ENABLE or ip() == "" then return false end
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
  if not PERSIST_ENABLE or ip() == "" then return nil end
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

local function saveToken(tok)
  if tok and tok ~= "" then persistWrite("token", { token = tok, savedAt = os.date("%Y-%m-%d %H:%M:%S") }) end
end

-- Returns the saved token for the current IP, or nil.
local function loadToken()
  local t = persistRead("token")
  if t and type(t.token) == "string" and t.token ~= "" then return t.token, t.savedAt end
  return nil
end

-- Called at startup: if the Token control is blank but the Core has a saved
-- token for this IP, restore it into the control.
local function restoreToken()
  if not Controls.Token then return end
  local ctl = trim(Controls.Token.String)
  local saved, when = loadToken()
  if ctl == "" and saved then
    Controls.Token.String = saved
    L.info("token: control was blank - restored %s from %s (saved %s)", maskToken(saved), persistPath("token"), tostring(when))
  elseif ctl == "" and TOKEN_FALLBACK ~= "" then
    Controls.Token.String = TOKEN_FALLBACK
    L.info("token: control was blank - using TOKEN_FALLBACK %s", maskToken(TOKEN_FALLBACK))
  elseif ctl ~= "" and saved ~= ctl then
    saveToken(ctl)   -- control has a newer/different token (pasted by hand): keep the file current
    L.info("token: control value %s saved to %s", maskToken(ctl), persistPath("token"))
  end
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

-- A control with Count 1 is the control itself; Count > 1 is a 1-based
-- table of controls. Normalise to a table either way.
local function asArray(c)
  if c == nil then return {} end
  -- A single Control object throws on c[1] ("Property '1' does not exist"),
  -- a Count>1 control is a plain Lua table. Probe inside pcall.
  local ok, first = pcall(function() return c[1] end)
  if ok and first ~= nil then return c end
  return { c }
end

local function headers(withToken)
  local h = {
    ["X-Api-Key"]    = API_KEY,
    ["Content-Type"] = "application/json; charset=utf-8", -- charset is required
    ["user-agent"]   = "okhttp/4.10.0",
  }
  if withToken then h["X-Client-Token"] = token() end
  return h
end

local function headersForLog(h)
  local parts = {}
  for k, v in pairs(h) do
    if k == "X-Client-Token" then v = maskToken(v) end
    parts[#parts + 1] = k .. "=" .. tostring(v)
  end
  table.sort(parts)
  return table.concat(parts, " ")
end

-- ===================== TRANSPORT ============================================
local reqSeq = 0

-- DIAL wake: plain HTTP on :8009, works while the stick is asleep.
-- cb(reachable:boolean, code, err)
local function wake(cb)
  if ip() == "" then L.error("wake: no IP address set"); setStatus("No IP address set"); return end
  stats.wake = stats.wake + 1
  local t0 = now()
  local url = "http://" .. ip() .. ":8009/apps/FireTVRemote"
  L.info("wake: POST %s", url)
  HttpClient.Upload {
    Url = url, Method = "POST", Data = "", Timeout = HTTP_TIMEOUT,
    EventHandler = function(_, code, data, err)
      local ms = math.floor((now() - t0) * 1000)
      local reachable = (err == nil) and code ~= nil and code ~= 0
      if reachable then
        L.debug("wake: <- %d in %dms", code, ms)
        L.trace("wake: body %s", truncate(data, TRACE_BODY_MAX))
      else
        L.warn("wake: no answer on :8009 after %dms (%s) - stick off, wrong IP, or VLAN/firewall", ms, tostring(err))
      end
      updateStats()
      if cb then Timer.CallAfter(function() cb(reachable, code, err) end, WAKE_RETRY_DELAY) end
    end,
  }
end

-- Generic Lightning request with auto-wake-and-retry.
-- opts: path (string, incl. query), method ("POST"|"GET", default POST),
--       body (string), auth (bool, default true), retry (bool, default true),
--       label (string, for the log), cb(ok, code, data)
local function request(opts)
  if ip() == "" then L.error("%s: no IP address set", opts.label or opts.path); setStatus("No IP address set"); return end
  if opts.auth ~= false and token() == "" then
    L.error("%s: not paired (no token)", opts.label or opts.path)
    setStatus("Not paired - press Pair"); return
  end

  if not opts.id then
    reqSeq = reqSeq + 1
    opts.id = reqSeq
    stats.req = stats.req + 1
  end
  local id     = opts.id
  local method = (opts.method or "POST"):upper()
  local url    = "https://" .. ip() .. ":8080" .. opts.path
  local hdrs   = headers(opts.auth ~= false)
  local t0     = now()

  L.debug("#%d %s %s%s", id, method, opts.path, opts.retrying and " (retry)" or "")
  L.trace("#%d headers: %s", id, headersForLog(hdrs))
  if opts.body and opts.body ~= "" then
    L.trace("#%d body: %s", id, opts.secret and "(masked)" or truncate(opts.body, TRACE_BODY_MAX))
  end

  local function handle(_, code, data, err)
    local ms = math.floor((now() - t0) * 1000)
    stats.lastRtt = ms
    local transportFail = (err ~= nil) or (code == nil) or (code == 0)

    if transportFail then
      if opts.retry ~= false then
        stats.retry = stats.retry + 1
        L.warn("#%d no answer after %dms (%s) - waking and retrying once", id, ms, tostring(err))
        setStatus("No answer - waking stick and retrying")
        opts.retry = false
        opts.retrying = true
        wake(function(reachable)
          if not reachable then L.warn("#%d wake poke also failed - retrying anyway", id) end
          request(opts)
        end)
      else
        stats.fail = stats.fail + 1
        setOnline(false)
        L.error("#%d offline after retry: %s (%dms)", id, tostring(err or "no response"), ms)
        setStatus("Offline: " .. tostring(err or "no response"))
        if opts.cb then opts.cb(false, code, data) end
      end
      updateStats()
      return
    end

    setOnline(true)
    L.debug("#%d <- %d in %dms", id, code, ms)
    L.trace("#%d response: %s", id, opts.secret and "(masked)" or truncate(data, TRACE_BODY_MAX))

    if code == 200 then
      stats.ok = stats.ok + 1
      stats.lastOk = os.date("%H:%M:%S")
      if opts.cb then opts.cb(true, code, data) end
    else
      stats.fail = stats.fail + 1
      if code == 401 or code == 403 then
        L.error("#%d rejected %d - token %s not accepted, re-pair", id, code, maskToken(token()))
        setStatus("Rejected (" .. code .. ") - token invalid, re-pair")
      else
        L.error("#%d HTTP %d: %s", id, code, truncate(data, 120))
        setStatus(string.format("HTTP %d: %s", code, truncate(data, 60)))
      end
      if opts.cb then opts.cb(false, code, data) end
    end
    updateStats()
  end

  local t = { Url = url, Headers = hdrs, Timeout = HTTP_TIMEOUT, EventHandler = handle }
  if method == "GET" then
    HttpClient.Download(t)
  else
    t.Method = method
    t.Data = opts.body or ""
    HttpClient.Upload(t)
  end
end

-- ===================== COMMANDS =============================================

local function holdMode()
  return Options.HoldRepeat and Options.HoldRepeat.Boolean or false
end

-- Navigation key. keyActionType = nil (discrete press) | "keyDown" | "keyUp"
local function sendKey(action, keyActionType)
  local body = ""
  if keyActionType then body = json.encode({ keyActionType = keyActionType }) end
  local label = action .. (keyActionType and (" " .. keyActionType) or "")
  request {
    label = label, path = "/v1/FireTV?action=" .. action, body = body,
    cb = function(ok)
      if ok then L.info("key %s OK", label); setStatus("OK: " .. label)
      else L.info("key %s FAILED", label) end
    end,
  }
end

local function playPause()
  request {
    label = "play/pause", path = "/v1/media?action=play",
    cb = function(ok)
      if ok then L.info("play/pause OK"); setStatus("OK: play/pause") end
    end,
  }
end

-- direction = "forward" | "back"; keyActionType = "keyDown" | "keyUp"
local function scan(direction, keyActionType)
  local label = "scan " .. direction .. " " .. (keyActionType or "keyDown")
  request {
    label = label, path = "/v1/media?action=scan",
    body = json.encode({ direction = direction, keyAction = { keyActionType = keyActionType or "keyDown" } }),
    cb = function(ok) if ok then L.info("%s OK", label); setStatus("OK: " .. label) end end,
  }
end

local function launchApp(pkg)
  pkg = trim(pkg)
  if pkg == "" then L.warn("launchApp: empty app ID"); setStatus("No app ID"); return end
  request {
    label = "launch " .. pkg, path = "/v1/FireTV/app/" .. pkg,
    cb = function(ok)
      if ok then L.info("launched %s", pkg); setStatus("Launched " .. pkg)
      else L.warn("launch %s failed - package not installed or ID wrong?", pkg) end
    end,
  }
end

local function sendText(txt)
  if txt == nil or txt == "" then L.warn("sendText: nothing to send"); setStatus("Nothing to send"); return end
  request {
    label = "keyboard", path = "/v1/FireTV/keyboard", body = json.encode({ text = txt }),
    cb = function(ok) if ok then L.info("text sent (%d chars)", #txt); setStatus("Text sent") end end,
  }
end

-- ===================== INSTALLED APPS -> AppButtons ========================
-- installedApps = { {name=, pkg=}, ... } sorted by name (after APP_EXCLUDE
-- and APP_PIN are applied). Button i shows installedApps[i].
local installedApps = {}

-- IsInvisible / IsDisabled are "metadata" properties; older firmware may not
-- expose them on script controls, so set through pcall and warn once.
local metaWarned = {}
local function setMeta(btn, prop, value)
  local ok, err = pcall(function() btn[prop] = value end)
  if not ok and not metaWarned[prop] then
    metaWarned[prop] = true
    L.warn("control property %s not settable on this firmware (%s) - ignoring", prop, tostring(err))
  end
end

-- ----- icon cache + download queue -----------------------------------------
local iconCache  = {}   -- pkg -> base64 PNG (in memory; refilled after a script restart)
local iconFailed = {}   -- pkg -> true after a failed download (don't retry until RefreshApps)
local iconQueue, iconActive = {}, 0
local iconNetWarned = false

-- Amazon CDN: /images/I/<id>.png -> /images/I/<id>._SL160_.png
local function iconUrl(url)
  if type(url) ~= "string" or url == "" then return nil end
  if APP_ICON_SIZE and APP_ICON_SIZE > 0 and not url:find("%._SL%d+_%.") then
    local resized, n = url:gsub("(/images/I/[^/%.]+)(%.%w+)$", "%1._SL" .. APP_ICON_SIZE .. "_%2")
    if n == 1 then return resized end
  end
  return url
end

-- Every package the stick reported, installed or not -> tvIconArt URL.
-- Lets QuickLaunch buttons get artwork for apps that are not on the grid.
local knownIcons = {}

-- URL for a package: explicit QUICK_LAUNCH icon wins, then the stick's.
local function iconSourceFor(pkg, explicit)
  return explicit or knownIcons[pkg]
end

-- Write a button's face: image if cached, else the text legend.
local function writeIconFace(btn, pkg, textLegend)
  local b64 = APP_ICONS and iconCache[pkg]
  if b64 then
    btn.Legend = json.encode({ DrawChrome = APP_ICON_CHROME, IconData = b64, Legend = "" })
  else
    btn.Legend = textLegend
  end
end

local function writeAppButtonFace(btn, app)
  writeIconFace(btn, app.pkg, app.name)
end

-- QuickLaunch faces: text legend unless the package's icon is cached.
local function writeQuickLaunchFaces(onlyPkg)
  local btns = asArray(Controls.QuickLaunch)
  for i, q in ipairs(QUICK_LAUNCH) do
    local btn = btns[i]
    if btn and (onlyPkg == nil or q.pkg == onlyPkg) then
      writeIconFace(btn, q.pkg, q.legend)
    end
  end
end

-- Redraw every button that shows this package (grid + QuickLaunch).
local function refreshFacesFor(pkg)
  local btns = asArray(Controls.AppButtons)
  for i, app in ipairs(installedApps) do
    if app.pkg == pkg and btns[i] then writeAppButtonFace(btns[i], app) end
  end
  writeQuickLaunchFaces(pkg)
end

local pumpIconQueue  -- forward declaration

-- job = { pkg=, url= }
local function downloadIcon(job)
  local url = iconUrl(job.url)
  if not url then iconFailed[job.pkg] = true; return pumpIconQueue() end
  iconActive = iconActive + 1
  local t0 = now()
  L.debug("icon: GET %s (%s)", url, job.pkg)
  HttpClient.Download {
    Url = url, Timeout = APP_ICON_TIMEOUT,
    EventHandler = function(_, code, data, err)
      iconActive = iconActive - 1
      local ms = math.floor((now() - t0) * 1000)
      if err or code ~= 200 or type(data) ~= "string" or #data == 0 then
        iconFailed[job.pkg] = true
        L.warn("icon: %s failed (%s / %s) after %dms", job.pkg, tostring(code), tostring(err), ms)
        if not iconNetWarned and (err or code == 0 or code == nil) then
          iconNetWarned = true
          L.warn("icon: downloads failing at the transport level - does the Core have internet access to m.media-amazon.com?")
        end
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

pumpIconQueue = function()
  while iconActive < APP_ICON_PARALLEL and #iconQueue > 0 do
    local job = table.remove(iconQueue, 1)
    if not iconCache[job.pkg] and not iconFailed[job.pkg] then downloadIcon(job) end
  end
  if iconActive == 0 and #iconQueue == 0 then
    local have, want = 0, 0
    for _, a in ipairs(installedApps) do
      if a.icon then want = want + 1; if iconCache[a.pkg] then have = have + 1 end end
    end
    if want > 0 then L.debug("icon: queue drained, %d/%d grid icons cached", have, want) end
  end
end

local function queueMissingIcons()
  if not APP_ICONS then return end
  local queued, inQueue = 0, {}
  local function enqueue(pkg, url)
    if url and not iconCache[pkg] and not iconFailed[pkg] and not inQueue[pkg] then
      inQueue[pkg] = true
      iconQueue[#iconQueue + 1] = { pkg = pkg, url = url }
      queued = queued + 1
    end
  end
  -- grid first (visible immediately), then QuickLaunch
  local btns = asArray(Controls.AppButtons)
  for i, app in ipairs(installedApps) do
    if i > #btns then break end
    enqueue(app.pkg, app.icon)
  end
  if #asArray(Controls.QuickLaunch) > 0 then
    for _, q in ipairs(QUICK_LAUNCH) do
      local url = iconSourceFor(q.pkg, q.icon)
      if url then enqueue(q.pkg, url)
      elseif not iconFailed[q.pkg] then L.debug("icon: no icon URL for QuickLaunch %s (%s) - text legend", q.legend, q.pkg) end
    end
  end
  if queued > 0 then L.info("icon: fetching %d icons (%d at a time)", queued, APP_ICON_PARALLEL) end
  pumpIconQueue()
end

local function populateAppButtons()
  local btns = asArray(Controls.AppButtons)
  if #btns == 0 then return end
  for i, btn in ipairs(btns) do
    local app = installedApps[i]
    if app then
      writeAppButtonFace(btn, app)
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

-- Placeholder legends so the buttons are identifiable before the first refresh.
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
      if #w > width then                       -- hard-split a long word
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

-- Short, button-sized legend for an app.
local function shortAppName(name, pkg)
  local n = APP_NAME_OVERRIDES[pkg]
  if n then return n end
  n = name
  n = n:match("^(.-)%s+%-%s+") or n          -- "AirScreen - AirPlay..." -> "AirScreen"
  n = n:match("^(.-):%s+") or n              -- "Amazon Luna: Games..."  -> "Amazon Luna"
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

-- Order: pinned packages first (in APP_PIN order), then the rest alphabetically.
local function orderApps(list)
  local byPkg, pinned, rest = {}, {}, {}
  for _, a in ipairs(list) do byPkg[a.pkg] = a end
  local used = {}
  for _, pkg in ipairs(APP_PIN) do
    if byPkg[pkg] and not used[pkg] then pinned[#pinned + 1] = byPkg[pkg]; used[pkg] = true end
  end
  for _, a in ipairs(list) do
    if not used[a.pkg] then rest[#rest + 1] = a end
  end
  table.sort(rest, function(x, y) return x.name:lower() < y.name:lower() end)
  for _, a in ipairs(rest) do pinned[#pinned + 1] = a end
  return pinned
end

local function applyAppList(list, source)
  installedApps = orderApps(list)
  populateAppButtons()
  writeQuickLaunchFaces()
  queueMissingIcons()
  L.info("apps: %d apps on buttons (from %s)", math.min(#installedApps, #asArray(Controls.AppButtons)), source)
  for i, a in ipairs(installedApps) do L.trace("  app %2d %-24s %s", i, a.name, a.pkg) end
end

-- Optional AppCache text control: last good list (+ icon URL map) survives
-- a script restart, so buttons populate and icon downloads start at once.
local function saveAppCache(list)
  local payload = { apps = list, icons = knownIcons }
  if Controls.AppCache then
    local ok, s = pcall(json.encode, payload)
    if ok then Controls.AppCache.String = s end
  end
  persistWrite("apps", payload)
end

local function loadAppCache()
  local c
  if Controls.AppCache and (Controls.AppCache.String or "") ~= "" then
    local ok, d = pcall(json.decode, Controls.AppCache.String)
    if ok then c = d end
  end
  if type(c) ~= "table" then c = persistRead("apps") end
  if type(c) ~= "table" then return nil end
  if c.apps then                     -- current format
    if type(c.icons) == "table" then
      for pkg, url in pairs(c.icons) do knownIcons[pkg] = url end
    end
    if type(c.apps) == "table" and #c.apps > 0 then return c.apps end
    return nil
  end
  if #c > 0 then return c end        -- older cache: bare list
  return nil
end

-- silent: don't touch Status on success. allowWake: if the stick doesn't
-- answer, DIAL-wake it and retry once (startup + RefreshApps button).
-- onDone(ok, code) is optional.
-- Signature of the last applied list, so a poll that returns the same apps
-- does not redraw the buttons. Covers package, name, order and icon URL.
local lastAppSig = nil
local function appSig(list)
  local parts = {}
  for _, a in ipairs(list) do parts[#parts + 1] = a.pkg .. "=" .. a.name .. "|" .. tostring(a.icon) end
  return table.concat(parts, ";")
end

-- Human-readable diff of two app lists, by package.
local function appDiff(oldList, newList)
  local old, new, added, removed = {}, {}, {}, {}
  for _, a in ipairs(oldList or {}) do old[a.pkg] = a end
  for _, a in ipairs(newList or {}) do new[a.pkg] = a end
  for pkg, a in pairs(new) do if not old[pkg] then added[#added + 1] = a.fullName or a.name end end
  for pkg, a in pairs(old) do if not new[pkg] then removed[#removed + 1] = a.fullName or a.name end end
  table.sort(added); table.sort(removed)
  return added, removed
end

-- force: redraw even if the list is unchanged (RefreshApps button).
local function refreshApps(silent, allowWake, onDone, force)
  local haveControls = #asArray(Controls.AppButtons) > 0 or #asArray(Controls.QuickLaunch) > 0
  if token() == "" then L.debug("refreshApps: no token, skipping"); if onDone then onDone(false) end; return end
  request {
    label = "appsV2", method = "GET", path = "/v1/FireTV/appsV2", retry = allowWake and true or false,
    cb = function(ok, code, data)
      if onDone then onDone(ok, code) end
      if not ok or not haveControls then return end
      local okj, r = pcall(json.decode, data)
      if not okj or type(r) ~= "table" then
        L.warn("appsV2: could not parse JSON (%s) - raw: %s", tostring(r), truncate(data, 200))
        if not silent then setStatus("Could not parse app list") end
        return
      end
      local list, seen, objects, skipped, notInstalled = {}, {}, 0, 0, 0
      -- Walk the JSON defensively: an "app" is any object carrying a
      -- package-looking id and a display name. Confirmed shape (Stick 4K):
      -- [{appId, name, isInstalled, isShortcutApp, appShortcutLaunchIntent, tvIconArt}, ...]
      local function walk(t, depth)
        if type(t) ~= "table" or depth > 6 then return end
        objects = objects + 1
        local pkg  = t.appId or t.packageName or t.package or t.id
        local name = t.displayName or t.name or t.title or t.appName
        if type(pkg) == "string" and pkg:find("%.") and type(name) == "string" and name ~= "" then
          if type(t.tvIconArt) == "string" and t.tvIconArt ~= "" then knownIcons[pkg] = t.tvIconArt end
          if isExcluded(pkg) then
            skipped = skipped + 1
          elseif APP_INSTALLED_ONLY and t.isInstalled == false then
            notInstalled = notInstalled + 1
            L.debug("appsV2: skipping %s (%s) - not installed", name, pkg)
          elseif not seen[pkg] then
            seen[pkg] = true
            list[#list + 1] = { name = shortAppName(name, pkg), fullName = name, pkg = pkg, icon = t.tvIconArt }
          end
        else
          for _, v in pairs(t) do walk(v, depth + 1) end
        end
      end
      walk(r, 0)
      if #list == 0 then
        L.warn("appsV2: parsed %d objects but found no app entries - send this at TRACE: %s", objects, truncate(data, TRACE_BODY_MAX))
        if not silent then setStatus("No apps found in response - see log") end
        return
      end
      local sig = appSig(list)
      if sig == lastAppSig and not force then
        L.info("appsV2: %d apps installed (%d not installed), no change", #list, notInstalled)
        if not silent then setStatus(#list .. " apps (no change)") end
        return
      end
      local added, removed = appDiff(installedApps, list)
      if lastAppSig ~= nil and (#added > 0 or #removed > 0) then
        L.info("apps changed: +%d [%s]  -%d [%s]", #added, table.concat(added, ", "), #removed, table.concat(removed, ", "))
        if silent then setStatus(string.format("Apps updated: +%d -%d", #added, #removed)) end
      else
        L.info("appsV2: %d apps installed, %d not installed, %d excluded", #list, notInstalled, skipped)
      end
      lastAppSig = sig
      applyAppList(list, "stick")
      saveAppCache(list)
      if not silent then setStatus(#list .. " apps loaded") end
    end,
  }
end

-- ===================== PAIRING ==============================================
local function pairStart()
  L.info("pairing: start (friendlyName=%s)", FRIENDLY_NAME)
  setStatus("Waking stick and requesting PIN...")
  wake(function(reachable)
    if not reachable then L.warn("pairing: wake failed, trying PIN request anyway") end
    request {
      label = "pin/display", path = "/v1/FireTV/pin/display", auth = false, retry = false,
      body = json.encode({ friendlyName = FRIENDLY_NAME }),
      cb = function(ok, code, data)
        if ok then
          L.info("pairing: PIN displayed on TV")
          setStatus("PIN is on the TV - type it in PIN, press VerifyPIN")
        else
          L.error("pairing: PIN request failed (%s) %s", tostring(code), truncate(data, 120))
          setStatus("PIN request failed (" .. tostring(code) .. ")")
        end
      end,
    }
  end)
end

local function pairVerify()
  local pin = Controls.PIN and trim(Controls.PIN.String):gsub("%s", "") or ""
  if pin == "" then L.warn("pairing: verify pressed with empty PIN"); setStatus("Enter the PIN first"); return end
  L.info("pairing: verifying PIN (%d digits)", #pin)
  request {
    label = "pin/verify", path = "/v1/FireTV/pin/verify", auth = false, retry = false, secret = true,
    body = json.encode({ pin = pin }),
    cb = function(ok, code, data)
      if not ok then
        L.error("pairing: PIN rejected (%s) - press Pair again for a fresh PIN", tostring(code))
        setStatus("PIN rejected (" .. tostring(code) .. ") - press Pair again")
        return
      end
      local okj, r = pcall(json.decode, data)
      local tok = okj and type(r) == "table" and r.description or nil
      if type(tok) == "string" and #tok > 0 then
        if Controls.Token then Controls.Token.String = tok end
        if Controls.PIN then Controls.PIN.String = "" end
        saveToken(tok)
        L.info("pairing: success, token %s stored (%d chars)", maskToken(tok), #tok)
        setStatus("Paired. Token stored - copy it into the design file.")
        Timer.CallAfter(function() refreshApps(true) end, 1)
      else
        L.error("pairing: unexpected verify response: %s", truncate(data, 200))
        setStatus("Unexpected verify response - see log")
      end
    end,
  }
end

-- ===================== DIAGNOSTICS ==========================================
-- Three sequential probes, no auto-wake, then a summary line.
local function runDiagnostics()
  local result = { dial = "?", api = "?", auth = "?" }
  L.info("---- diagnostics start ----")
  L.info("diag: IP=%s token=%s level=%s", ip() == "" and "(none)" or ip(), maskToken(token()), LEVEL_NAMES[currentLevel()])
  if ip() == "" then L.error("diag: no IP set, aborting"); return end

  local function finish()
    local summary = string.format("DIAL:%s  API:%s  AUTH:%s", result.dial, result.api, result.auth)
    L.info("---- diagnostics: %s ----", summary)
    setStatus("Diag " .. summary)
  end

  local function step3()
    if token() == "" then result.auth = "no-token"; return finish() end
    request {
      label = "diag/auth", method = "GET", path = "/v1/FireTV/appsV2", retry = false,
      cb = function(ok, code)
        if ok then result.auth = "ok"
        elseif code == 401 or code == 403 then result.auth = "rejected"
        else result.auth = "http" .. tostring(code) end
        finish()
      end,
    }
  end

  local function step2()
    -- unauthenticated probe: a 401/403 still proves the service is up
    local t0 = now()
    HttpClient.Download {
      Url = "https://" .. ip() .. ":8080/v1/FireTV/appsV2",
      Headers = headers(false), Timeout = HTTP_TIMEOUT,
      EventHandler = function(_, code, data, err)
        local ms = math.floor((now() - t0) * 1000)
        if err or code == nil or code == 0 then
          result.api = "down"
          L.error("diag: :8080 no answer after %dms (%s). If :8009 was OK the stick is asleep or the TLS handshake failed - look for 'SSL'/'certificate' in the error text", ms, tostring(err))
          -- the service may be down because it is asleep; skip auth probe
          result.auth = "skipped"
          return finish()
        end
        result.api = "up"
        L.info("diag: :8080 answered %d in %dms (unauthenticated probe)", code, ms)
        L.trace("diag: :8080 body %s", truncate(data, TRACE_BODY_MAX))
        step3()
      end,
    }
  end

  wake(function(reachable, code, err)
    if reachable then
      result.dial = "ok"
      L.info("diag: :8009 DIAL reachable (HTTP %d)", code)
    else
      result.dial = "down"
      L.error("diag: :8009 DIAL unreachable (%s) - wrong IP, stick unplugged, or not routable from the Core", tostring(err))
    end
    step2()
  end)
end

-- ===================== GROUPED BUTTON DEFINITIONS ===========================
-- ----- Vector icons for Nav / Media / Power (LEGEND_MODE = "svg") ----------
-- 24x24 line icons. Written into the button as Legend JSON with IconData =
-- base64(SVG), the same mechanism as the app artwork. Edit freely.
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
  back      = svgIcon('<path d="M9 14l-4-4 4-4"/><path d="M5 10h9a5 5 0 0 1 0 10h-3"/>'),
  home      = svgIcon('<path d="M3 11l9-8 9 8"/><path d="M5 10v10h5v-6h4v6h5V10"/>'),
  menu      = svgIcon('<path d="M4 7h16M4 12h16M4 17h16"/>'),
  playpause = svgIcon('<path d="M4 5l8 7-8 7V5z"/><path d="M16 5v14M20 5v14"/>'),
  rewind    = svgIcon('<path d="M11 19l-8-7 8-7v14z"/><path d="M21 19l-8-7 8-7v14z"/>'),
  fastfwd   = svgIcon('<path d="M3 5l8 7-8 7V5z"/><path d="M13 5l8 7-8 7V5z"/>'),
  wake      = svgIcon('<path d="M12 3v9"/><path d="M6.3 6.3a8 8 0 1 0 11.4 0"/>'),
  sleep     = svgIcon('<path d="M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5z"/>'),
}

local function iconLegend(svg)
  return json.encode({ DrawChrome = ICON_CHROME, IconData = Crypto.Base64Encode(svg), Legend = "" })
end

local function keyFn(action, hold)
  return function(ctl)
    if hold and holdMode() then
      sendKey(action, ctl.Boolean and "keyDown" or "keyUp")
    elseif ctl.Boolean then
      sendKey(action)
    end
  end
end

local function scanFn(direction)
  return function(ctl)
    if holdMode() then
      scan(direction, ctl.Boolean and "keyDown" or "keyUp")
    elseif ctl.Boolean then
      scan(direction, "keyDown")
    end
  end
end

local function pressFn(f)  -- fire on press only
  return function(ctl) if ctl.Boolean then f() end end
end

local GROUPS = {
  Nav = {
    { legend = "Up",     icon = "▲", svg = ICONS.up,        fn = keyFn("dpad_up", true) },
    { legend = "Down",   icon = "▼", svg = ICONS.down,      fn = keyFn("dpad_down", true) },
    { legend = "Left",   icon = "◀", svg = ICONS.left,      fn = keyFn("dpad_left", true) },
    { legend = "Right",  icon = "▶", svg = ICONS.right,     fn = keyFn("dpad_right", true) },
    { legend = "Select", icon = "●", svg = ICONS.select,    fn = keyFn("select") },
    { legend = "Back",   icon = "↩", svg = ICONS.back,      fn = keyFn("back") },
    { legend = "Home",   icon = "⌂", svg = ICONS.home,      fn = keyFn("home") },
    { legend = "Menu",   icon = "≡", svg = ICONS.menu,      fn = keyFn("menu") },
  },
  Media = {
    { legend = "Play/Pause", icon = "⏯", svg = ICONS.playpause, fn = pressFn(playPause) },
    { legend = "Rewind",     icon = "⏪", svg = ICONS.rewind,    fn = scanFn("back") },
    { legend = "FastFwd",    icon = "⏩", svg = ICONS.fastfwd,   fn = scanFn("forward") },
  },
  Power = {
    { legend = "Wake",  icon = "⏻", svg = ICONS.wake,      fn = pressFn(function() setStatus("Waking..."); wake(function() refreshApps(true) end) end) },
    { legend = "Sleep", icon = "⏾", svg = ICONS.sleep,     fn = keyFn("sleep") },
  },
  Pairing = {
    { legend = "Pair",      fn = pressFn(pairStart) },
    { legend = "VerifyPIN", fn = pressFn(pairVerify) },
  },
  QuickLaunch = {},  -- filled from QUICK_LAUNCH below
  Apps = {
    { legend = "LaunchApp",   fn = pressFn(function() launchApp(Controls.AppID and Controls.AppID.String or "") end) },
    { legend = "RefreshApps", fn = pressFn(function() iconFailed = {}; iconNetWarned = false; refreshApps(false, true, nil, true) end) },
  },
  SendText = {
    { legend = "SendText", fn = pressFn(function() sendText(Controls.TextEntry and Controls.TextEntry.String or "") end) },
  },
  Debug = {
    { legend = "Diagnostics", fn = pressFn(runDiagnostics) },
    { legend = "ClearLog",    fn = pressFn(function() clearLog(); L.info("log cleared") end) },
  },
}
for i, q in ipairs(QUICK_LAUNCH) do
  GROUPS.QuickLaunch[i] = { legend = q.legend, fn = pressFn(function() launchApp(q.pkg) end) }
end

local OPTION_LEGENDS = { "HoldRepeat", "Poll", "KeepAwake" }

-- ===================== WIRING ===============================================
local shortGroups = {}
local wired = {}

for groupName, defs in pairs(GROUPS) do
  local btns = asArray(Controls[groupName])
  if #btns > 0 then
    if #btns < #defs then
      shortGroups[#shortGroups + 1] = string.format("%s needs Count %d (has %d)", groupName, #defs, #btns)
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
  local cached = loadAppCache()
  if cached then
    applyAppList(cached, "AppCache")
    lastAppSig = appSig(installedApps)   -- so the startup check only redraws on a real change
  else
    placeholderAppButtons()
    queueMissingIcons()   -- QuickLaunch entries with an explicit icon URL
  end
end

if Controls.IP then
  Controls.IP.EventHandler = function(c) setOnline(false); L.info("IP changed -> %s", trim(c.String)); setStatus("IP changed") end
end
if Controls.Token then
  Controls.Token.EventHandler = function(c)
    local t = trim(c.String)
    L.info("token changed -> %s (%d chars)", maskToken(t), #t)
    if t ~= "" then saveToken(t) end
  end
end

-- ===================== APP DISCOVERY (always on) ============================
-- Independent of the Poll option. Every APP_REFRESH_INTERVAL s re-reads the
-- stick's app list; if the remote service has gone idle it is woken first
-- (otherwise discovery would silently stall the first time that happened).
-- Buttons only redraw when the list actually changed.
local discoverBusy, discoverRuns = false, 0
-- GLOBAL on purpose: a local Timer is garbage-collected once the main chunk
-- finishes and silently stops firing. Q-SYS timers must be globals.
FireTV_DiscoverTimer = Timer.New()
FireTV_DiscoverTimer.EventHandler = function()
  discoverRuns = discoverRuns + 1
  if ip() == "" or token() == "" then L.debug("discover: skipped (no IP/token)"); return end
  if discoverBusy then L.warn("discover: previous run still in flight after %ds - resetting", APP_REFRESH_INTERVAL); discoverBusy = false end
  discoverBusy = true
  refreshApps(true, true, function(ok, code)
    discoverBusy = false
    stats.discover = os.date("%H:%M:%S") .. (ok and " ok" or " FAIL")
    updateStats()
    L.info("discover: run #%d %s", discoverRuns, ok and "list read" or ("failed (" .. tostring(code) .. ")"))
  end)
end
if APP_REFRESH_INTERVAL and APP_REFRESH_INTERVAL > 0 then
  FireTV_DiscoverTimer:Start(APP_REFRESH_INTERVAL)
  L.info("discover: timer started, every %ds", APP_REFRESH_INTERVAL)
else
  L.info("discover: disabled (APP_REFRESH_INTERVAL = 0)")
end

-- ===================== ONLINE POLL / KEEP AWAKE =============================
-- Lightweight liveness check for the Online LED. Does not wake the stick
-- unless KeepAwake is on. App discovery no longer depends on this.
FireTV_PollTimer = Timer.New()   -- global, see note above
FireTV_PollTimer.EventHandler = function()
  if not (Options.Poll and Options.Poll.Boolean) then return end
  if ip() == "" or token() == "" then L.trace("poll: skipped (no IP or token)"); return end
  request {
    label = "poll", method = "GET", path = "/v1/FireTV/appsV2", retry = false,
    cb = function(ok)
      L.debug("poll: %s", ok and "online" or "asleep/offline")
      if not ok and Options.KeepAwake and Options.KeepAwake.Boolean then
        L.info("poll: asleep and KeepAwake is on - waking")
        wake()
      end
    end,
  }
end
FireTV_PollTimer:Start(POLL_INTERVAL)

-- ===================== STARTUP ==============================================
setOnline(false)
updateStats()
restoreToken()
L.info("startup: IP=%s token=%s level=%s persist=%s controls=[%s]",
  ip() == "" and "(none)" or ip(), maskToken(token()), LEVEL_NAMES[currentLevel()],
  PERSIST_ENABLE and persistPath("token") or "off", table.concat(wired, " "))
for _, s in ipairs(shortGroups) do L.warn("startup: %s", s) end

-- Startup check: wake the stick if needed, confirm the token, load apps.
-- Delayed so the Core's network is up after a reboot; retried a few times
-- because the stick can take longer than the Core to come back.
local startupTries = 0
local function startupCheck()
  startupTries = startupTries + 1
  L.info("startup check %d/%d", startupTries, STARTUP_RETRIES)
  refreshApps(true, true, function(ok, code)
    if ok then
      setStatus("Ready - " .. ip())
      L.info("startup check: OK, token accepted")
    elseif code == 401 or code == 403 then
      setStatus("Token rejected by stick - press Pair to re-pair")
      L.error("startup check: stick rejected token %s (HTTP %d) - the stick no longer knows this token", maskToken(token()), code)
    elseif startupTries < STARTUP_RETRIES then
      setStatus(string.format("Stick not answering (paired) - retry %d/%d in %ds", startupTries, STARTUP_RETRIES, STARTUP_RETRY_DELAY))
      Timer.CallAfter(startupCheck, STARTUP_RETRY_DELAY)
    else
      setStatus("Stick not answering (paired) - will wake on next press")
      L.warn("startup check: gave up after %d tries; token is held, commands will wake+retry", STARTUP_RETRIES)
    end
  end)
end

if #shortGroups > 0 then
  setStatus("Control Count too low: " .. table.concat(shortGroups, "; "))
elseif ip() ~= "" and token() ~= "" then
  setStatus("Checking stick...")
  Timer.CallAfter(startupCheck, STARTUP_DELAY)
elseif ip() == "" then
  setStatus("Set IP, then press Pair")
else
  setStatus("Not paired - press Pair")
end
