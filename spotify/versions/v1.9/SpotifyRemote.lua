--------------------------------------------------------------------------------
--  Spotify Remote for Q-SYS  —  Text Controller script   (v1.0, Nov 2026)
--
--  Remote-controls a Spotify Connect device (Amazon Echo, Sonos Port, etc.)
--  through the Spotify Web API (Feb-2026 revision).
--
--  Requirements
--    • Spotify Premium account that owns a Development-Mode app
--      (developer.spotify.com → Dashboard).  Redirect URI in the dashboard
--      must exactly match the RedirectURI control (default below).
--    • Q-SYS Scripting Engine license on the Core.
--    • Controls as listed in README.md (every control is optional — the
--      script ignores any you don't add).
--
--  Auth flow (one-time, no browser on the Core needed)
--    1. Enter Client ID (and optionally Client Secret), press "Get Auth URL".
--    2. Open the URL on a laptop, log in, accept.  The browser lands on
--       http://127.0.0.1:8888/callback?code=XXXX (a "can't connect" page is
--       expected).  Copy the whole URL or just the code.
--    3. Paste into "Auth Code".  The script exchanges it for tokens and
--       stores the refresh token in the RefreshToken control.
--------------------------------------------------------------------------------

json = require("rapidjson")
math.randomseed(os.time())

local API        = "https://api.spotify.com/v1"
local TOKEN_URL  = "https://accounts.spotify.com/api/token"
local AUTH_URL   = "https://accounts.spotify.com/authorize"
local SCOPES     = "user-read-playback-state user-modify-playback-state "
                .. "user-read-currently-playing playlist-read-private playlist-read-collaborative"

local DEFAULT_REDIRECT   = "http://127.0.0.1:8888/callback"
local PAGE_LIMIT         = 10   -- Feb-2026 cap for paged endpoints
local MAX_PLAYLIST_PAGES = 30   -- up to 300 playlists; protects the API quota
local HTTP_TIMEOUT       = 10   -- seconds
local DEFAULT_POLL       = 3    -- seconds while playing
local IDLE_POLL_MIN      = 10   -- seconds when nothing is playing
local ACTION_POLL_DELAY  = 0.8  -- re-poll shortly after a transport command

--------------------------------------------------------------------------------
--  Control helpers — every control is optional
--------------------------------------------------------------------------------
local function ctl(n) return Controls[n] end
local function str(n) local c = Controls[n]; return c and c.String or "" end
local function setStr(n, s) local c = Controls[n]; if c then c.String = tostring(s or "") end end
local function setBool(n, b) local c = Controls[n]; if c then c.Boolean = b and true or false end end
local function setVal(n, v) local c = Controls[n]; if c then c.Value = v end end
local function setPos(n, p) local c = Controls[n]; if c then c.Position = math.max(0, math.min(1, p or 0)) end end
local function setDisabled(n, d) local c = Controls[n]; if c then c.IsDisabled = d and true or false end end
local function setChoices(n, t) local c = Controls[n]; if c then c.Choices = t end end

local function log(...)
  local d = ctl("Debug")
  if d and d.Boolean then print("[Spotify]", ...) end
end
local function status(s) setStr("Status", s); log("STATUS: " .. tostring(s)) end

local function parse(data)
  if type(data) ~= "string" or data == "" then return nil end
  local ok, v = pcall(json.decode, data)
  if ok and type(v) == "table" then return v end
  return nil
end

-- rapidjson decodes JSON null as a sentinel (a function), not nil.
-- Use these to read optional fields safely.
local function tbl(v) if type(v) == "table" then return v end return nil end
local function strv(v) if type(v) == "string" then return v end return nil end
local function firstImage(images)
  images = tbl(images)
  local first = images and tbl(images[1])
  return first and strv(first.url) or nil
end

local function redirectUri()
  local r = str("RedirectURI")
  if r == "" then r = DEFAULT_REDIRECT; setStr("RedirectURI", r) end
  return r
end

local function fmtTime(ms)
  local s = math.max(0, math.floor((ms or 0) / 1000))
  return string.format("%d:%02d", math.floor(s / 60), s % 60)
end

--------------------------------------------------------------------------------
--  SVG icons for UCI buttons
--  Set via the button Legend as JSON { DrawChrome, IconData } – no image files.
--  Add an optional "IconColor" text control (e.g. "#1DB954") to recolour.
--------------------------------------------------------------------------------
local ICON_COLOR_DEFAULT = "#FFFFFF"
local PLAYPAUSE_ICON_COLOR_DEFAULT = "#000000"   -- black glyph for a white play/pause disc
local ICON_ACTIVE_COLOR_DEFAULT    = "#1ED760"   -- Spotify green: shuffle / repeat when on
local ICON_DRAW_CHROME   = true   -- false = icon only, no button background/border

-- Each entry is the inner SVG; %s is replaced by the colour.
local ICONS = {
  play     = '<path fill="%s" d="M7 4.5v15a1 1 0 0 0 1.52.85l12-7.5a1 1 0 0 0 0-1.7l-12-7.5A1 1 0 0 0 7 4.5z"/>',
  pause    = '<rect fill="%s" x="5" y="4" width="5" height="16" rx="1"/><rect fill="%s" x="14" y="4" width="5" height="16" rx="1"/>',
  next     = '<path fill="%s" d="M4 5.3v13.4a1 1 0 0 0 1.55.83L15 12.83a1 1 0 0 0 0-1.66L5.55 4.47A1 1 0 0 0 4 5.3z"/><rect fill="%s" x="17" y="4" width="3" height="16" rx="1"/>',
  previous = '<path fill="%s" d="M20 5.3v13.4a1 1 0 0 1-1.55.83L9 12.83a1 1 0 0 1 0-1.66l9.45-6.7A1 1 0 0 1 20 5.3z"/><rect fill="%s" x="4" y="4" width="3" height="16" rx="1"/>',
  shuffle  = '<g fill="none" stroke="%s" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M16 3h5v5"/><path d="M4 20L21 3"/><path d="M21 16v5h-5"/><path d="M15 15l6 6"/><path d="M4 4l5 5"/></g>',
  ["repeat"] = '<g fill="none" stroke="%s" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M17 1l4 4-4 4"/><path d="M3 11V9a4 4 0 0 1 4-4h14"/><path d="M7 23l-4-4 4-4"/><path d="M21 13v2a4 4 0 0 1-4 4H3"/></g>',
  repeat1  = '<g fill="none" stroke="%s" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M17 1l4 4-4 4"/><path d="M3 11V9a4 4 0 0 1 4-4h14"/><path d="M7 23l-4-4 4-4"/><path d="M21 13v2a4 4 0 0 1-4 4H3"/></g><text x="12" y="15.5" font-family="Arial, sans-serif" font-size="9" font-weight="bold" text-anchor="middle" fill="%s">1</text>',
  refresh  = '<g fill="none" stroke="%s" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M23 4v6h-6"/><path d="M1 20v-6h6"/><path d="M3.51 9a9 9 0 0 1 14.85-3.36L23 10"/><path d="M1 14l4.64 4.36A9 9 0 0 0 20.49 15"/></g>',
  cast     = '<g fill="none" stroke="%s" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M2 16.1A5 5 0 0 1 5.9 20"/><path d="M2 12.05A9 9 0 0 1 9.95 20"/><path d="M2 8V6a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2h-6"/></g><circle fill="%s" cx="2.5" cy="19.5" r="1.5"/>',
  list     = '<g fill="none" stroke="%s" stroke-width="2" stroke-linecap="round"><path d="M8 6h13"/><path d="M8 12h13"/><path d="M8 18h13"/><path d="M3 6h.01"/><path d="M3 12h.01"/><path d="M3 18h.01"/></g>',
}

local function iconColor()
  local c = str("IconColor")
  return c ~= "" and c or ICON_COLOR_DEFAULT
end

local function iconLegend(key, opacity, color)
  local inner = ICONS[key]
  if not inner then return nil end
  local col = color or iconColor()
  inner = inner:gsub("%%s", col)
  local svg = string.format(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24"%s>%s</svg>',
    opacity and string.format(' opacity="%s"', opacity) or "", inner)
  return json.encode({ DrawChrome = ICON_DRAW_CHROME, IconData = Crypto.Base64Encode(svg) })
end

local function setIcon(name, key, opacity, color)
  local c = ctl(name)
  if not c then return end
  local legend = iconLegend(key, opacity, color)
  if legend then pcall(function() c.Legend = legend end) end
end

-- Optional "PlayPauseIconColor" text control lets the main play button use a
-- different glyph colour (e.g. black on a white circle, Spotify-style).
local function playPauseIconColor()
  local c = str("PlayPauseIconColor")
  return c ~= "" and c or PLAYPAUSE_ICON_COLOR_DEFAULT
end

-- Optional "ActiveIconColor" text control overrides the "on" colour.
local function activeIconColor()
  local c = str("ActiveIconColor")
  return c ~= "" and c or ICON_ACTIVE_COLOR_DEFAULT
end

local function setPlayPauseUi(playing)
  setBool("PlayPause", playing)
  setIcon("PlayPause", playing and "pause" or "play", nil, playPauseIconColor())
end

local function setShuffleUi(on)
  setBool("Shuffle", on)
  setIcon("Shuffle", "shuffle", nil, on and activeIconColor() or nil)
end

local function updateRepeatIcon()
  local mode = str("RepeatMode")
  if mode == "track" then setIcon("Repeat", "repeat1", nil, activeIconColor())
  elseif mode == "context" then setIcon("Repeat", "repeat", nil, activeIconColor())
  else setIcon("Repeat", "repeat") end
end

local function applyIcons()
  setIcon("Play", "play")
  setIcon("Pause", "pause")
  setIcon("Next", "next")
  setIcon("Previous", "previous")
  local sh = ctl("Shuffle")
  setShuffleUi(sh and sh.Boolean or false)
  setIcon("RefreshNow", "refresh")
  setIcon("RefreshDevices", "refresh")
  setIcon("RefreshPlaylists", "refresh")
  setIcon("Transfer", "cast")
  setIcon("PlayPlaylist", "play")
  local pp = ctl("PlayPause")
  setIcon("PlayPause", (pp and pp.Boolean) and "pause" or "play", nil, playPauseIconColor())
  updateRepeatIcon()
end

local function pollInterval()
  local c = ctl("PollInterval")
  local v = c and tonumber(c.Value) or DEFAULT_POLL
  if not v or v < 2 then v = DEFAULT_POLL end   -- a fresh knob sits at its minimum
  return v
end

--------------------------------------------------------------------------------
--  State
--------------------------------------------------------------------------------
local S = {
  accessToken      = nil,
  expiresAt        = 0,
  refreshing       = false,
  verifier         = nil,          -- PKCE code verifier for the pending auth
  rateLimitedUntil = 0,
  netErrors        = 0,

  isPlaying        = false,
  progressMs       = 0,
  durationMs       = 0,
  progressStamp    = 0,            -- os.time() when progressMs was read
  contextUri       = nil,
  lastArtUrl       = nil,
  activeDeviceId   = nil,

  devices          = {},           -- name -> device table
  selectedDeviceId = nil,
  devicePicked     = false,        -- user chose a device in the combo since last play
  playHold         = 0,            -- ignore polled play state until this time
  shuffleHold      = 0,            -- ignore polled shuffle state until this time

  playlists        = {},           -- { {name=, uri=, id=}, ... }

  volumeHold       = 0,            -- ignore polled volume until this time
  seekHold         = 0,            -- ignore polled progress until this time
  pendingVolume    = nil,
  pendingSeekPos   = nil,
}

local pollTimer = Timer.New()
local tickTimer = Timer.New()
local volTimer  = Timer.New()
local seekTimer = Timer.New()

--------------------------------------------------------------------------------
--  Auth: PKCE (default) or Client-Secret flow
--------------------------------------------------------------------------------
local function b64url(s)
  local e = Crypto.Base64Encode(s)
  e = e:gsub("%+", "-"):gsub("/", "_"):gsub("=", "")
  return e
end

local function randomVerifier(n)
  local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
  local t = {}
  for i = 1, n do local k = math.random(1, #chars); t[i] = chars:sub(k, k) end
  return table.concat(t)
end

local function buildAuthUrl()
  local clientId = str("ClientID")
  if clientId == "" then status("Enter your Spotify Client ID first"); return end

  local params = {
    response_type = "code",
    client_id     = clientId,
    scope         = SCOPES,
    redirect_uri  = redirectUri(),
  }

  if str("ClientSecret") == "" then
    -- PKCE: needs SHA-256 from the Crypto library
    local ok, digest = pcall(function()
      S.verifier = randomVerifier(64)
      return Crypto.Digest("sha256", S.verifier)
    end)
    if ok and digest then
      params.code_challenge_method = "S256"
      params.code_challenge        = b64url(digest)
    else
      S.verifier = nil
      status("PKCE unavailable on this firmware – enter a Client Secret and retry")
      return
    end
  else
    S.verifier = nil
  end

  local url = AUTH_URL .. "?" .. HttpClient.EncodeParams(params)
  setStr("AuthURL", url)

  -- Optional QR code on a button for scanning with a phone
  if ctl("AuthQR") and QRCode then
    pcall(function()
      local svg = QRCode.GenerateSVG(url, "medium")
      Controls.AuthQR.Legend = json.encode({ DrawChrome = false, IconData = Crypto.Base64Encode(svg) })
    end)
  end
  status("Open the Auth URL, log in, then paste the code into Auth Code")
end

-- POST to the token endpoint; onDone(ok, errMsg)
local function tokenRequest(params, onDone)
  local headers = { ["Content-Type"] = "application/x-www-form-urlencoded" }
  local secret  = str("ClientSecret")
  params.client_id = str("ClientID")
  if secret ~= "" then
    headers["Authorization"] = "Basic " .. Crypto.Base64Encode(params.client_id .. ":" .. secret)
  end

  HttpClient.Upload {
    Url     = TOKEN_URL,
    Method  = "POST",
    Headers = headers,
    Data    = HttpClient.EncodeParams(params),
    Timeout = 15,
    EventHandler = function(tbl, code, data, err)
      local body = parse(data)
      if tonumber(code) == 200 and body and strv(body.access_token) then
        S.accessToken = body.access_token
        S.expiresAt   = os.time() + (tonumber(body.expires_in) or 3600) - 60
        if strv(body.refresh_token) and body.refresh_token ~= "" then
          setStr("RefreshToken", body.refresh_token)   -- PKCE rotates refresh tokens
        end
        onDone(true)
      else
        local msg = (body and (strv(body.error_description) or strv(body.error))) or err or ("HTTP " .. tostring(code))
        onDone(false, tostring(msg))
      end
    end
  }
end

local pendingCalls = {}

local function refreshToken(onDone)
  local rt = str("RefreshToken")
  if rt == "" then
    status("Not authorized – press Get Auth URL")
    if onDone then onDone(false) end
    return
  end
  if S.refreshing then return end
  S.refreshing = true
  tokenRequest({ grant_type = "refresh_token", refresh_token = rt }, function(ok, msg)
    S.refreshing = false
    if ok then log("Access token refreshed") else status("Token refresh failed: " .. tostring(msg)) end
    local q = pendingCalls; pendingCalls = {}
    if ok then for _, f in ipairs(q) do f() end end
    if onDone then onDone(ok) end
  end)
end

local function withToken(fn)
  if S.accessToken and os.time() < S.expiresAt then return fn() end
  table.insert(pendingCalls, fn)
  refreshToken()
end

local start -- forward declaration

local function exchangeAuthCode()
  local raw  = str("AuthCode")
  local code = raw:match("[?&]code=([^&%s]+)")
  if not code then code = (raw:gsub("%s", "")) end
  if code == "" then return end
  if str("ClientSecret") == "" and not S.verifier then
    status("Press Get Auth URL again, then paste the new code")
    return
  end
  status("Exchanging code for tokens…")
  tokenRequest({
    grant_type    = "authorization_code",
    code          = code,
    redirect_uri  = redirectUri(),
    code_verifier = S.verifier,
  }, function(ok, msg)
    if ok then
      setStr("AuthCode", "")
      S.verifier = nil
      status("Authorized")
      start()
    else
      if str("ClientSecret") == "" then
        msg = tostring(msg) .. " (if this repeats, enter the Client Secret and press Get Auth URL again)"
      end
      status("Authorization failed: " .. tostring(msg))
    end
  end)
end

--------------------------------------------------------------------------------
--  Generic API call
--------------------------------------------------------------------------------
local MAX_5XX_RETRIES = 3            -- GETs are retried on 5xx / network errors
local RETRY_BACKOFF   = { 1, 2, 4 }  -- seconds

local function api(method, path, query, body, onDone, isRetry, attempt)
  attempt = attempt or 1
  if os.time() < S.rateLimitedUntil then
    log("Skipped " .. path .. " (rate limited)")
    return
  end
  withToken(function()
    local url = API .. path
    if query and next(query) then url = url .. "?" .. HttpClient.EncodeParams(query) end
    local headers = {
      ["Authorization"] = "Bearer " .. S.accessToken,
      ["Content-Type"]  = "application/json",
    }

    local function handler(_, code, data, err, respHeaders)
      code = tonumber(code) or 0
      if method == "GET" then
        log(method, path, "->", code, err or "")
      else
        log(method, url:sub(#API + 1), body and json.encode(body) or "", "->", code, err or "",
            (code >= 400 or code == 200) and data or "")
      end
      if code == 0 then S.netErrors = S.netErrors + 1 else S.netErrors = 0 end

      if code == 401 and not isRetry then
        S.expiresAt = 0
        return api(method, path, query, body, onDone, true, attempt)
      end
      -- Spotify throws intermittent 500/502s; GETs are safe to retry.
      if method == "GET" and (code >= 500 or code == 0) and attempt <= MAX_5XX_RETRIES then
        local wait = RETRY_BACKOFF[attempt] or RETRY_BACKOFF[#RETRY_BACKOFF]
        log(string.format("Retrying %s in %ds (attempt %d/%d)", path, wait, attempt, MAX_5XX_RETRIES))
        local t = Timer.New()
        t.EventHandler = function()
          t:Stop()
          api(method, path, query, body, onDone, isRetry, attempt + 1)
        end
        t:Start(wait)
        return
      end
      if code == 429 then
        local wait = 5
        if type(respHeaders) == "table" then
          for k, v in pairs(respHeaders) do
            if tostring(k):lower() == "retry-after" then wait = tonumber(v) or wait end
          end
        end
        S.rateLimitedUntil = os.time() + wait
        local b = parse(data)
        local e = b and tbl(b.error)
        local reason = e and strv(e.reason)
        status((reason == "QUOTA_EXCEEDED" and "API quota exceeded" or "Rate limited") .. " – waiting " .. wait .. "s")
      end
      if onDone then onDone(code, parse(data), err, respHeaders) end
    end

    if method == "GET" then
      HttpClient.Download { Url = url, Headers = headers, Timeout = HTTP_TIMEOUT, EventHandler = handler }
    else
      HttpClient.Upload {
        Url = url, Method = method, Headers = headers,
        Data = body and json.encode(body) or "",
        Timeout = HTTP_TIMEOUT, EventHandler = handler,
      }
    end
  end)
end

local function apiError(code, body, err)
  local e      = body and tbl(body.error)
  local reason = e and strv(e.reason)
  local msg    = (e and (strv(e.message) or reason)) or err or ("HTTP " .. tostring(code))
  if reason == "NO_ACTIVE_DEVICE" or code == 404 then
    msg = "No active device – pick a device and press Transfer"
  elseif reason == "PREMIUM_REQUIRED" then
    msg = "Spotify Premium required"
  elseif code == 403 then
    msg = "Forbidden (" .. tostring(msg) .. ") – check Premium / dashboard user allow-list / device restrictions"
  end
  status("Error: " .. tostring(msg))
end

--------------------------------------------------------------------------------
--  Polling: now-playing state
--------------------------------------------------------------------------------
local function schedulePoll(seconds)
  pollTimer:Stop()
  pollTimer:Start(seconds)
end

local function updateProgressUi()
  local p = S.progressMs
  if S.isPlaying and os.time() >= S.seekHold then
    p = S.progressMs + (os.time() - S.progressStamp) * 1000
  end
  if S.durationMs > 0 then p = math.min(p, S.durationMs) end
  if os.time() >= S.seekHold then setPos("Progress", S.durationMs > 0 and p / S.durationMs or 0) end
  setStr("TrackTime", fmtTime(p) .. " / " .. fmtTime(S.durationMs))
end

local function setAlbumArt(url)
  if url == S.lastArtUrl then return end
  S.lastArtUrl = url
  if url and url ~= "" then
    setStr("AlbumArt", json.encode({ Protocol = "Image", URLs = { url } }))
  else
    setStr("AlbumArt", "")
  end
  setStr("AlbumArtURL", url or "")
end

local function clearNowPlaying(msg)
  S.isPlaying, S.progressMs, S.durationMs, S.contextUri = false, 0, 0, nil
  setPlayPauseUi(false)
  setStr("TrackTitle", msg or "Nothing playing")
  setStr("TrackArtist", "")
  setStr("TrackAlbum", "")
  setStr("ActiveDevice", "")
  setStr("NowPlayingContext", "")
  setAlbumArt(nil)
  updateProgressUi()
end

local playlistNameForUri, syncListToContext   -- defined in the Playlists section

local function handlePlayerState(code, body, err)
  if code == 204 or (code == 200 and (not body or not tbl(body.item))) then
    clearNowPlaying(code == 204 and "No active device" or "Nothing playing")
    local d = body and tbl(body.device)
    S.activeDeviceId = d and strv(d.id) or nil
    return
  end
  if code ~= 200 then
    -- A transient 5xx on a routine poll isn't worth flashing on the panel.
    if code ~= 429 and code < 500 then apiError(code, body, err) end
    return
  end

  local item    = tbl(body.item) or {}
  local album   = tbl(item.album)
  local show    = tbl(item.show)
  local context = tbl(body.context)
  local device  = tbl(body.device)

  S.isPlaying     = body.is_playing == true
  S.progressMs    = tonumber(body.progress_ms) or 0
  S.durationMs    = tonumber(item.duration_ms) or 0
  S.progressStamp = os.time()
  S.contextUri    = context and strv(context.uri) or nil

  if os.time() >= S.playHold then setPlayPauseUi(S.isPlaying) end
  setStr("TrackTitle", strv(item.name) or "")

  -- Track vs podcast episode
  local artists = {}
  for _, a in ipairs(tbl(item.artists) or {}) do
    local n = tbl(a) and strv(a.name)
    if n then artists[#artists + 1] = n end
  end
  if #artists == 0 and show then artists[1] = strv(show.publisher) or strv(show.name) or "" end
  setStr("TrackArtist", table.concat(artists, ", "))
  setStr("TrackAlbum", (album and strv(album.name)) or (show and strv(show.name)) or "")

  setAlbumArt(firstImage(album and album.images) or firstImage(item.images))

  if os.time() >= S.shuffleHold then setShuffleUi(body.shuffle_state == true) end
  if strv(body.repeat_state) and str("RepeatMode") ~= body.repeat_state then
    setStr("RepeatMode", body.repeat_state)
    updateRepeatIcon()
  end

  if device then
    S.activeDeviceId = strv(device.id)
    setStr("ActiveDevice", strv(device.name) or "")
    if device.is_restricted == true then
      status("Active device '" .. (strv(device.name) or "?") .. "' is restricted – Spotify won't accept API commands for it")
    end
    if tonumber(device.volume_percent) and os.time() >= S.volumeHold then
      setVal("Volume", tonumber(device.volume_percent))
    end
    setDisabled("Volume", device.supports_volume == false)
  end

  local ctxName = S.contextUri and (playlistNameForUri(S.contextUri) or S.contextUri:match("spotify:(%a+):") or "")
  setStr("NowPlayingContext", ctxName or "")
  syncListToContext()
  updateProgressUi()
end

local function poll()
  pollTimer:Stop()
  api("GET", "/me/player", nil, nil, function(code, body, err)
    handlePlayerState(code, body, err)
    local base = pollInterval()
    local next_ = S.isPlaying and base or math.max(base * 3, IDLE_POLL_MIN)
    if S.netErrors > 0 then next_ = math.min(60, next_ * (S.netErrors + 1)) end
    schedulePoll(next_)
  end)
end
pollTimer.EventHandler = poll

tickTimer.EventHandler = function() if S.isPlaying then updateProgressUi() end end

--------------------------------------------------------------------------------
--  Devices
--------------------------------------------------------------------------------
local function selectedDeviceQuery()
  if S.selectedDeviceId then return { device_id = S.selectedDeviceId } end
  return nil
end

-- Where should a play command go?
--   • user explicitly picked a device in the combo  -> that device
--   • something is already active (playing/paused) -> no device_id: resume in place
--   • nothing active                                -> the selected device
local function playTargetQuery()
  if S.devicePicked and S.selectedDeviceId then return selectedDeviceQuery() end
  if S.activeDeviceId then return nil end
  return selectedDeviceQuery()
end

local function refreshDevices()
  api("GET", "/me/player/devices", nil, nil, function(code, body, err)
    if code ~= 200 or not body then if code ~= 429 then apiError(code, body, err) end return end
    S.devices = {}
    local names, activeName = {}, nil
    for _, d in ipairs(tbl(body.devices) or {}) do
      d = tbl(d)
      if d and strv(d.id) then
        local name = strv(d.name) or d.id
        if S.devices[name] then name = name .. " (" .. (strv(d.type) or "?") .. ")" end
        if d.is_restricted == true then name = name .. " [restricted]" end
        S.devices[name] = d
        names[#names + 1] = name
        if d.is_active == true then activeName = name end
      end
    end
    table.sort(names)
    setChoices("Devices", names)

    local current = str("Devices")
    if S.devices[current] then
      S.selectedDeviceId = S.devices[current].id
    elseif activeName then
      setStr("Devices", activeName); S.selectedDeviceId = S.devices[activeName].id
    elseif names[1] then
      setStr("Devices", names[1]); S.selectedDeviceId = S.devices[names[1]].id
    else
      S.selectedDeviceId = nil
    end
    local sel = S.devices[str("Devices")]
    if sel then setDisabled("Volume", sel.supports_volume == false) end
    status(#names > 0 and (#names .. " device(s) found") or "No Spotify Connect devices online")
  end)
end

local function transferPlayback()
  if not S.selectedDeviceId then status("Select a device first"); return end
  api("PUT", "/me/player", nil, { device_ids = { S.selectedDeviceId }, play = true }, function(code, body, err)
    if code >= 400 then apiError(code, body, err) else status("Transferred to " .. str("Devices")) end
    S.devicePicked = false
    schedulePoll(ACTION_POLL_DELAY)
  end)
end

--------------------------------------------------------------------------------
--  Transport
--------------------------------------------------------------------------------
local function command(method, path, query, body)
  api(method, path, query, body, function(code, b, err)
    if code >= 400 then apiError(code, b, err) end
    schedulePoll(ACTION_POLL_DELAY)
  end)
end

local function play()
  S.isPlaying = true; S.progressStamp = os.time(); setPlayPauseUi(true)
  S.playHold = os.time() + 2
  command("PUT", "/me/player/play", playTargetQuery())
  S.devicePicked = false
end
local function pause()
  S.isPlaying = false; setPlayPauseUi(false)
  S.playHold = os.time() + 2
  command("PUT", "/me/player/pause")
end
local function nextTrack()     command("POST", "/me/player/next") end
local function previousTrack() command("POST", "/me/player/previous") end

local function setShuffle(on) command("PUT", "/me/player/shuffle", { state = on and "true" or "false" }) end
local function setRepeat(mode)
  if mode ~= "off" and mode ~= "context" and mode ~= "track" then return end
  updateRepeatIcon()
  command("PUT", "/me/player/repeat", { state = mode })
end
local function cycleRepeat()
  local order = { off = "context", context = "track", track = "off" }
  local nxt = order[str("RepeatMode")] or "context"
  setStr("RepeatMode", nxt)
  setRepeat(nxt)
end

-- Debounced volume and seek so knob drags don't spam the API
volTimer.EventHandler = function()
  volTimer:Stop()
  if S.pendingVolume == nil then return end
  local v = math.floor(math.max(0, math.min(100, S.pendingVolume)) + 0.5)
  S.pendingVolume = nil
  command("PUT", "/me/player/volume", { volume_percent = tostring(v) })
end
local function onVolumeChanged(c)
  S.pendingVolume = c.Value
  S.volumeHold = os.time() + 3
  volTimer:Stop(); volTimer:Start(0.3)
end

seekTimer.EventHandler = function()
  seekTimer:Stop()
  if S.pendingSeekPos == nil or S.durationMs <= 0 then S.pendingSeekPos = nil return end
  local ms = math.floor(S.pendingSeekPos * S.durationMs)
  S.pendingSeekPos = nil
  S.progressMs, S.progressStamp = ms, os.time()
  command("PUT", "/me/player/seek", { position_ms = tostring(ms) })
end
local function onProgressChanged(c)
  S.pendingSeekPos = c.Position
  S.seekHold = os.time() + 3
  setStr("TrackTime", fmtTime(c.Position * S.durationMs) .. " / " .. fmtTime(S.durationMs))
  seekTimer:Stop(); seekTimer:Start(0.4)
end

--------------------------------------------------------------------------------
--  Playlists (the user's library)
--------------------------------------------------------------------------------
-- "Playlists" is a Text control shown in the UCI as a List Box (or Combo Box).
-- Selecting an entry plays it immediately, unless a "PlayPlaylist" button
-- exists – then selection only arms it and the button starts playback.
local function renderPlaylists()
  local names = {}
  for _, p in ipairs(S.playlists) do names[#names + 1] = p.name end
  setChoices("Playlists", names)
  setStr("PlaylistCount", #names > 0 and (#names .. " playlists") or "")
  setDisabled("Playlists", #names == 0)
  setDisabled("PlayPlaylist", #names == 0)
end

playlistNameForUri = function(uri)
  for _, p in ipairs(S.playlists) do if p.uri == uri then return p.name end end
  return nil
end

-- Keep the list's highlighted row in step with what Spotify is actually playing.
-- (Setting .String from script does not fire the control's EventHandler.)
syncListToContext = function()
  local name = S.contextUri and playlistNameForUri(S.contextUri)
  if name and str("Playlists") ~= name then setStr("Playlists", name) end
end

local function fetchPlaylists(offset, acc, page)
  offset, acc, page = offset or 0, acc or {}, page or 1
  api("GET", "/me/playlists", { limit = tostring(PAGE_LIMIT), offset = tostring(offset) }, nil, function(code, body, err)
    if code ~= 200 or not body then
      if code ~= 429 then apiError(code, body, err) end
      -- Keep whatever pages did arrive rather than leaving the list empty.
      if #acc > 0 then
        S.playlists = acc
        renderPlaylists()
        syncListToContext()
        status(#acc .. " playlist(s) loaded (partial – Spotify error, press Refresh Playlists)")
      end
      return
    end
    local items = tbl(body.items) or {}
    for _, p in ipairs(items) do
      p = tbl(p)
      if p and strv(p.uri) then
        local id    = strv(p.id) or p.uri
        local name  = strv(p.name) or id
        local owner = tbl(p.owner)
        -- disambiguate duplicate names so list selection stays unique
        for _, existing in ipairs(acc) do
          if existing.name == name then
            name = name .. " (" .. ((owner and strv(owner.display_name)) or id) .. ")"
            break
          end
        end
        acc[#acc + 1] = { name = name, uri = p.uri, id = id, image = firstImage(p.images) }
      end
    end
    local got = #items
    if strv(body.next) and got > 0 and page < MAX_PLAYLIST_PAGES then
      fetchPlaylists(offset + got, acc, page + 1)
    else
      S.playlists = acc
      renderPlaylists()
      syncListToContext()
      status(#acc .. " playlist(s) loaded")
    end
  end)
end

local function playPlaylist(p)
  if not p then return end
  status("Starting " .. p.name)
  S.isPlaying = true; setPlayPauseUi(true)
  S.playHold = os.time() + 2
  command("PUT", "/me/player/play", playTargetQuery(), { context_uri = p.uri })
  S.devicePicked = false
end

local function playlistByName(name)
  for _, p in ipairs(S.playlists) do if p.name == name then return p end end
  return nil
end

local function onPlaylistSelected(c)
  if ctl("PlayPlaylist") then return end          -- armed; button will start it
  playPlaylist(playlistByName(c.String))
end

--------------------------------------------------------------------------------
--  Event handlers
--------------------------------------------------------------------------------
local function on(name, fn)
  local c = ctl(name)
  if not c then return end
  -- A control with Count > 1 arrives as a Lua array of controls; the script
  -- expects every control to be Count = 1.
  local isArray = pcall(function() return c[1] ~= nil end) and c[1] ~= nil
  if isArray then
    print("[Spotify] Control '" .. name .. "' has Count > 1 – set it to 1 (one control per name)")
    return
  end
  c.EventHandler = fn
end

on("GetAuthURL",       buildAuthUrl)
on("AuthCode",         function() exchangeAuthCode() end)
on("RefreshNow",       function() poll() end)
on("Debug",            function() end)
on("IconColor",        applyIcons)
on("PlayPauseIconColor", applyIcons)
on("ActiveIconColor",  applyIcons)

on("PlayPause",        function(c) if c.Boolean then play() else pause() end end)
on("Play",             play)
on("Pause",            pause)
on("Next",             nextTrack)
on("Previous",         previousTrack)
on("Shuffle",          function(c)
  S.shuffleHold = os.time() + 2
  setShuffleUi(c.Boolean)
  setShuffle(c.Boolean)
end)
on("RepeatMode",       function(c) setRepeat(c.String) end)
on("Repeat",           cycleRepeat)
on("Volume",           onVolumeChanged)
on("Progress",         onProgressChanged)

on("RefreshDevices",   refreshDevices)
on("Transfer",         transferPlayback)
on("Devices",          function(c)
  local d = S.devices[c.String]
  S.selectedDeviceId = d and d.id or nil
  S.devicePicked = d ~= nil
  if d then setDisabled("Volume", d.supports_volume == false) end
end)

on("RefreshPlaylists", function() fetchPlaylists() end)
on("Playlists",        onPlaylistSelected)
on("PlayPlaylist",     function() playPlaylist(playlistByName(str("Playlists"))) end)

--------------------------------------------------------------------------------
--  Start-up
--------------------------------------------------------------------------------
-- Stagger the start-up calls so they don't all land on Spotify at once.
local function after(seconds, fn)
  local t = Timer.New()
  t.EventHandler = function() t:Stop(); fn() end
  t:Start(seconds)
end

start = function()
  refreshDevices()
  after(0.5, poll)
  after(1.5, function() fetchPlaylists() end)
  tickTimer:Stop(); tickTimer:Start(1)
end

local function init()
  setChoices("RepeatMode", { "off", "context", "track" })
  redirectUri()
  local pi = ctl("PollInterval")
  if pi and (tonumber(pi.Value) or 0) < 2 then pi.Value = DEFAULT_POLL end
  applyIcons()
  clearNowPlaying("—")
  renderPlaylists()
  if str("RefreshToken") ~= "" then
    status("Connecting to Spotify…")
    refreshToken(function(ok) if ok then start() end end)
  else
    status("Not authorized – enter Client ID and press Get Auth URL")
  end
end

init()
