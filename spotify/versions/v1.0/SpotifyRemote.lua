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
local function setLegend(c, s) if c then c.Legend = tostring(s or "") end end

-- A control with Count > 1 is a table of controls; Count == 1 is the control itself.
local function asArray(c)
  if c == nil then return {} end
  local ok, first = pcall(function() return c[1] end)
  if ok and first ~= nil then return c end
  return { c }
end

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

local function redirectUri()
  local r = str("RedirectURI")
  if r == "" then r = DEFAULT_REDIRECT; setStr("RedirectURI", r) end
  return r
end

local function fmtTime(ms)
  local s = math.max(0, math.floor((ms or 0) / 1000))
  return string.format("%d:%02d", math.floor(s / 60), s % 60)
end

local function pollInterval()
  local c = ctl("PollInterval")
  local v = c and tonumber(c.Value) or DEFAULT_POLL
  return math.max(1, v or DEFAULT_POLL)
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

  playlists        = {},           -- { {name=, uri=, id=}, ... }
  playlistPage     = 1,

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
      if tonumber(code) == 200 and body and body.access_token then
        S.accessToken = body.access_token
        S.expiresAt   = os.time() + (tonumber(body.expires_in) or 3600) - 60
        if body.refresh_token and body.refresh_token ~= "" then
          setStr("RefreshToken", body.refresh_token)   -- PKCE rotates refresh tokens
        end
        onDone(true)
      else
        local msg = (body and (body.error_description or body.error)) or err or ("HTTP " .. tostring(code))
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
      status("Authorization failed: " .. tostring(msg))
    end
  end)
end

--------------------------------------------------------------------------------
--  Generic API call
--------------------------------------------------------------------------------
local function api(method, path, query, body, onDone, isRetry)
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

    local function handler(tbl, code, data, err, respHeaders)
      code = tonumber(code) or 0
      log(method, path, "->", code, err or "")
      if code == 0 then S.netErrors = S.netErrors + 1 else S.netErrors = 0 end

      if code == 401 and not isRetry then
        S.expiresAt = 0
        return api(method, path, query, body, onDone, true)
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
        local reason = b and b.error and b.error.reason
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
  local reason = body and body.error and body.error.reason
  local msg    = body and body.error and (body.error.message or body.error.reason) or err or ("HTTP " .. tostring(code))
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
  setBool("PlayPause", false)
  setStr("TrackTitle", msg or "Nothing playing")
  setStr("TrackArtist", "")
  setStr("TrackAlbum", "")
  setStr("ActiveDevice", "")
  setStr("NowPlayingContext", "")
  setAlbumArt(nil)
  updateProgressUi()
end

local function playlistNameForUri(uri)
  for _, p in ipairs(S.playlists) do if p.uri == uri then return p.name end end
  return nil
end

local function handlePlayerState(code, body, err)
  if code == 204 or (code == 200 and (not body or not body.item)) then
    clearNowPlaying(code == 204 and "No active device" or "Nothing playing")
    S.activeDeviceId = body and body.device and body.device.id or nil
    return
  end
  if code ~= 200 then
    if code ~= 429 then apiError(code, body, err) end
    return
  end

  local item = body.item
  S.isPlaying     = body.is_playing == true
  S.progressMs    = tonumber(body.progress_ms) or 0
  S.durationMs    = tonumber(item.duration_ms) or 0
  S.progressStamp = os.time()
  S.contextUri    = body.context and body.context.uri or nil

  setBool("PlayPause", S.isPlaying)
  setStr("TrackTitle", item.name or "")

  -- Track vs podcast episode
  local artists = {}
  if item.artists then for _, a in ipairs(item.artists) do artists[#artists + 1] = a.name end end
  if #artists == 0 and item.show then artists[1] = item.show.publisher or item.show.name end
  setStr("TrackArtist", table.concat(artists, ", "))
  setStr("TrackAlbum", (item.album and item.album.name) or (item.show and item.show.name) or "")

  local images = (item.album and item.album.images) or item.images or {}
  setAlbumArt(images[1] and images[1].url or nil)

  setBool("Shuffle", body.shuffle_state == true)
  if body.repeat_state then setStr("RepeatMode", body.repeat_state) end

  if body.device then
    S.activeDeviceId = body.device.id
    setStr("ActiveDevice", body.device.name or "")
    if body.device.volume_percent and os.time() >= S.volumeHold then
      setVal("Volume", body.device.volume_percent)
    end
    setDisabled("Volume", body.device.supports_volume == false)
  end

  local ctxName = S.contextUri and (playlistNameForUri(S.contextUri) or S.contextUri:match("spotify:(%a+):") or "")
  setStr("NowPlayingContext", ctxName or "")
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

local function refreshDevices()
  api("GET", "/me/player/devices", nil, nil, function(code, body, err)
    if code ~= 200 or not body then if code ~= 429 then apiError(code, body, err) end return end
    S.devices = {}
    local names, activeName = {}, nil
    for _, d in ipairs(body.devices or {}) do
      local name = d.name or d.id
      if S.devices[name] then name = name .. " (" .. (d.type or "?") .. ")" end
      S.devices[name] = d
      names[#names + 1] = name
      if d.is_active then activeName = name end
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
  S.isPlaying = true; S.progressStamp = os.time(); setBool("PlayPause", true)
  command("PUT", "/me/player/play", selectedDeviceQuery())
end
local function pause()
  S.isPlaying = false; setBool("PlayPause", false)
  command("PUT", "/me/player/pause")
end
local function nextTrack()     command("POST", "/me/player/next") end
local function previousTrack() command("POST", "/me/player/previous") end

local function setShuffle(on) command("PUT", "/me/player/shuffle", { state = on and "true" or "false" }) end
local function setRepeat(mode)
  if mode ~= "off" and mode ~= "context" and mode ~= "track" then return end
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
  command("PUT", "/me/player/volume", { volume_percent = v })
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
  command("PUT", "/me/player/seek", { position_ms = ms })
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
local function playlistButtons() return asArray(ctl("PlaylistButtons")) end

local function renderPlaylistPage()
  local btns  = playlistButtons()
  local per   = #btns
  local total = #S.playlists
  local pages = per > 0 and math.max(1, math.ceil(total / per)) or 1
  S.playlistPage = math.max(1, math.min(S.playlistPage, pages))
  local base = (S.playlistPage - 1) * per
  for i, b in ipairs(btns) do
    local p = S.playlists[base + i]
    setLegend(b, p and p.name or "")
    b.IsDisabled = (p == nil)
  end
  setStr("PlaylistPageText", total > 0 and string.format("%d / %d", S.playlistPage, pages) or "")
  setDisabled("PlaylistPrev", S.playlistPage <= 1)
  setDisabled("PlaylistNext", S.playlistPage >= pages)

  -- Optional combo box alternative
  local names = {}
  for _, p in ipairs(S.playlists) do names[#names + 1] = p.name end
  setChoices("Playlists", names)
end

local function fetchPlaylists(offset, acc, page)
  offset, acc, page = offset or 0, acc or {}, page or 1
  api("GET", "/me/playlists", { limit = PAGE_LIMIT, offset = offset }, nil, function(code, body, err)
    if code ~= 200 or not body then
      if code ~= 429 then apiError(code, body, err) end
      return
    end
    for _, p in ipairs(body.items or {}) do
      if p and p.uri then
        local name = p.name or p.id
        -- disambiguate duplicate names so combo/grid selection stays unique
        for _, existing in ipairs(acc) do
          if existing.name == name then name = name .. " (" .. (p.owner and p.owner.display_name or p.id) .. ")"; break end
        end
        acc[#acc + 1] = { name = name, uri = p.uri, id = p.id, image = p.images and p.images[1] and p.images[1].url }
      end
    end
    local got = #(body.items or {})
    if body.next and got > 0 and page < MAX_PLAYLIST_PAGES then
      fetchPlaylists(offset + got, acc, page + 1)
    else
      S.playlists = acc
      renderPlaylistPage()
      status(#acc .. " playlist(s) loaded")
    end
  end)
end

local function playPlaylist(p)
  if not p then return end
  status("Starting " .. p.name)
  S.isPlaying = true; setBool("PlayPause", true)
  command("PUT", "/me/player/play", selectedDeviceQuery(), { context_uri = p.uri })
end

local function playlistByName(name)
  for _, p in ipairs(S.playlists) do if p.name == name then return p end end
  return nil
end

--------------------------------------------------------------------------------
--  Event handlers
--------------------------------------------------------------------------------
local function on(name, fn)
  local c = ctl(name)
  if c then c.EventHandler = fn end
end

on("GetAuthURL",       buildAuthUrl)
on("AuthCode",         function() exchangeAuthCode() end)
on("RefreshNow",       function() poll() end)
on("Debug",            function() end)

on("PlayPause",        function(c) if c.Boolean then play() else pause() end end)
on("Play",             play)
on("Pause",            pause)
on("Next",             nextTrack)
on("Previous",         previousTrack)
on("Shuffle",          function(c) setShuffle(c.Boolean) end)
on("RepeatMode",       function(c) setRepeat(c.String) end)
on("Repeat",           cycleRepeat)
on("Volume",           onVolumeChanged)
on("Progress",         onProgressChanged)

on("RefreshDevices",   refreshDevices)
on("Transfer",         transferPlayback)
on("Devices",          function(c)
  local d = S.devices[c.String]
  S.selectedDeviceId = d and d.id or nil
  if d then setDisabled("Volume", d.supports_volume == false) end
end)

on("RefreshPlaylists", function() fetchPlaylists() end)
on("PlaylistPrev",     function() S.playlistPage = S.playlistPage - 1; renderPlaylistPage() end)
on("PlaylistNext",     function() S.playlistPage = S.playlistPage + 1; renderPlaylistPage() end)
on("PlayPlaylist",     function() playPlaylist(playlistByName(str("Playlists"))) end)

for i, b in ipairs(playlistButtons()) do
  b.EventHandler = function()
    local idx = (S.playlistPage - 1) * #playlistButtons() + i
    playPlaylist(S.playlists[idx])
  end
end

--------------------------------------------------------------------------------
--  Start-up
--------------------------------------------------------------------------------
start = function()
  refreshDevices()
  fetchPlaylists()
  tickTimer:Stop(); tickTimer:Start(1)
  poll()
end

local function init()
  setChoices("RepeatMode", { "off", "context", "track" })
  redirectUri()
  clearNowPlaying("—")
  renderPlaylistPage()
  if str("RefreshToken") ~= "" then
    status("Connecting to Spotify…")
    refreshToken(function(ok) if ok then start() end end)
  else
    status("Not authorized – enter Client ID and press Get Auth URL")
  end
end

init()
