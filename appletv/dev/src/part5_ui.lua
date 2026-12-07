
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
        check("chacha20-poly1305", C.aeadEncrypt(string.rep("\1", 32), string.rep("\2", 12), "Q-SYS", "hdr"), "@@AEADKAT@@")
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
