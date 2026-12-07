--------------------------------------------------------------------------------
-- WyreStorm NetworkHD alias configurator  (Q-SYS Text Controller)
-- Target: NHD-CTL-PRO V2 via the NetworkHD API (Telnet, TCP port 23)
-- Developed against API v2.18 (system V1.9.x / V1.10.x).
--
-- Script Controls (Text Controller > Controls tab; names are case-sensitive):
--   encoder alias    Text    count 12
--   encoder IP       Text    count 12   IPv4 address or MAC (any separator)
--   decoder alias    Text    count 24
--   decoder IP       Text    count 24   IPv4 address or MAC (any separator)
--   CTL IP           Text    count 1    control-side address of the CTL
--   save names       Button  Trigger
--   test connection  Button  Trigger    (optional)
--   status           Text    count 1    (optional) one-line progress/result
--
-- save names:
--   1. Collects every row with both an alias and an IP/MAC filled in.
--   2. Connects to the CTL and reads the device list
--      (config get devicejsonstring), which maps IP/MAC -> true device name.
--   3. Sends  config set device alias <trueName> <alias>  for each match.
--   4. Re-reads the device list to confirm each alias took, prints a
--      per-row report to the debug output, then disconnects.
--
-- test connection:
--   Connects, reports the CTL's API/system version, prints every device the
--   CTL knows about (IP, alias, true name, online state) to the debug
--   output, then disconnects.
--
-- Alias rules enforced by the CTL: no spaces , ; _ @ * & and not "NULL".
-- Offending characters are replaced with "-" and the change is logged.
--
-- Q-SYS execution limits: Q-SYS aborts any Lua event handler that does too
-- much work in one call ("Max execution limits exceeded"). A large system's
-- device list runs to tens or hundreds of kilobytes, so this script never
-- handles the whole reply inside one network event. Incoming data is only
-- counted as it arrives; once the reply is complete it is parsed in small
-- slices on a timer, each slice getting a fresh execution budget.
--------------------------------------------------------------------------------

-- ============================ USER SETTINGS =================================
local CTL_IP_DEFAULT = "192.168.1.100" -- used when the "CTL IP" control is blank
local CTL_PORT       = 23
local CTL_USERNAME   = ""   -- only needed if the CTL prompts for a Telnet login
local CTL_PASSWORD   = ""
local CMD_INTERVAL   = 0.3  -- seconds between alias commands
local QUERY_TIMEOUT  = 15   -- seconds to wait for a reply from the CTL
local VERIFY         = true -- re-read the device list after writing
local PARSE_BATCH    = 8    -- device records parsed per timer tick
local ENCODER_COUNT  = 12
local DECODER_COUNT  = 24
-- ============================================================================

-- ------------------------------ control access ------------------------------

-- A Q-SYS script control with count 1 is the control itself; with count > 1
-- it is an array of controls. These helpers hide that difference.
local function isControl(c)
  return c ~= nil and (c.String ~= nil or c.Value ~= nil)
end

local function singleControl(name)
  local c = Controls[name]
  if c == nil then return nil end
  if isControl(c) then return c end
  return c[1]
end

local function indexedControl(name, i)
  local c = Controls[name]
  if c == nil then return nil end
  if isControl(c) then return (i == 1) and c or nil end
  return c[i]
end

-- ------------------------------ string helpers ------------------------------

local function trim(s)
  s = (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
  return s
end

-- Returns cleanedAlias (or nil) and an optional note about what changed.
local function sanitizeAlias(raw)
  local s = trim(raw)
  if s == "" then return nil end
  local clean = s:gsub("[%s,;_@%*&]", "-")
  if clean:upper() == "NULL" then return nil, "'NULL' is reserved" end
  if clean ~= s then return clean, "contained illegal characters, changed to '" .. clean .. "'" end
  return clean
end

-- Returns "ip"/"mac" and the normalised value, or nil if unusable.
local function normalizeTarget(raw)
  local s = (raw or ""):gsub("%s", ""):upper()
  if s == "" then return nil end
  if s:match("^%d+%.%d+%.%d+%.%d+$") then return "ip", s end
  local hex = s:gsub("[:%-%.]", "")
  if hex:match("^%x%x%x%x%x%x%x%x%x%x%x%x$") then return "mac", hex end
  return nil
end

local function isValidIPv4(s)
  local o1, o2, o3, o4 = s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not o1 then return false end
  for _, o in ipairs({ o1, o2, o3, o4 }) do
    if tonumber(o) > 255 then return false end
  end
  return true
end

-- ------------------------------ reply parsing -------------------------------
-- Nothing in this section loops over characters in Lua. The work is done by
-- string.find / gsub / match, which run natively and cost almost nothing
-- against the execution budget.

local function count(s, pattern)
  local _, n = s:gsub(pattern, "")
  return n
end

-- Receiver for one "config get devicejsonstring" reply: a "device json
-- string:" header followed by JSON (an array of devices, or an object that
-- wraps one). Chunks are kept in a table and only the new chunk is examined
-- on each network event. The JSON is complete when its brackets and braces
-- balance (device names and aliases cannot contain brackets, so plain
-- counting is safe).
local rx = { pre = "", parts = {}, bytes = 0, started = false,
             sqOpen = 0, sqClose = 0, cuOpen = 0, cuClose = 0 }

local function rxReset()
  rx = { pre = "", parts = {}, bytes = 0, started = false,
         sqOpen = 0, sqClose = 0, cuOpen = 0, cuClose = 0 }
end

local function rxCount(s)
  rx.bytes   = rx.bytes + #s
  rx.sqOpen  = rx.sqOpen  + count(s, "%[")
  rx.sqClose = rx.sqClose + count(s, "%]")
  rx.cuOpen  = rx.cuOpen  + count(s, "{")
  rx.cuClose = rx.cuClose + count(s, "}")
end

-- Feeds one received chunk. Returns the complete JSON text once the whole
-- array has arrived, else nil.
local function rxFeed(chunk)
  if not rx.started then
    rx.pre = rx.pre .. chunk   -- stays small: only until the header shows up
    local lower = rx.pre:lower()
    local p = lower:find("device json string", 1, true)
           or lower:find("devicejsonstring", 1, true)
    if not p then return nil end
    local open = rx.pre:find("[%[{]", p)   -- JSON starts at the first [ or {
    if not open then return nil end
    rx.started = true
    local first = rx.pre:sub(open)
    rx.pre = ""
    rx.parts[1] = first
    rxCount(first)
  else
    rx.parts[#rx.parts + 1] = chunk
    rxCount(chunk)
  end
  if rx.sqOpen + rx.cuOpen > 0
      and rx.sqOpen == rx.sqClose and rx.cuOpen == rx.cuClose then
    return table.concat(rx.parts)
  end
  return nil
end

-- Returns a one-line version summary once the "config get version" reply
-- has fully arrived, else nil.
local function parseVersion(buf)
  local api = buf:match("API version:%s*([^\r\n]+)\r?\n")
  local sys = buf:match("System version:%s*([^\r\n]+)\r?\n")
  if api and sys then return "API " .. trim(api) .. ", system " .. trim(sys) end
  return nil
end

local function indexDevices(list)
  local byIp, byMac, byName = {}, {}, {}
  for _, d in ipairs(list) do
    byName[d.trueName] = d
    if d.ip and d.ip ~= "" then byIp[d.ip] = d end
    local mac = d.trueName:match("(%x%x%x%x%x%x%x%x%x%x%x%x)$")
    if mac then byMac[mac:upper()] = d end
  end
  return byIp, byMac, byName
end

-- ------------------------------ state ---------------------------------------

local sock = TcpSocket.New()
sock.ReadTimeout      = 0
sock.WriteTimeout     = 0
sock.ReconnectTimeout = 0

local queryTimer = Timer.New()
local cmdTimer   = Timer.New()
local parseTimer = Timer.New()

local CTL_IP      = CTL_IP_DEFAULT
local busy        = false
local state       = "idle"  -- idle | query | write | verify | test | testlist
local versionBuf  = ""      -- reply to "config get version"
local jobs        = {}      -- rows to apply, built by collectJobs()
local cmds        = {}      -- alias commands to send, built by buildCommands()
local cmdIndex    = 0
local report      = {}      -- per-row messages printed when the job finishes
local testVersion = ""
local parse       = { active = false, text = "", pos = 1, devices = {} }

local function setStatus(msg)
  print("[NHD] " .. msg)
  local s = singleControl("status")
  if s then s.String = msg end
end

local function send(cmd)
  print("[NHD] >> " .. cmd)
  sock:Write(cmd .. "\r\n")
end

local function finish(summary)
  queryTimer:Stop()
  cmdTimer:Stop()
  parseTimer:Stop()
  parse.active, parse.text, parse.devices = false, "", {}
  busy, state = false, "idle"
  if sock.IsConnected then sock:Disconnect() end
  for _, line in ipairs(report) do print("[NHD]    " .. line) end
  report = {}
  setStatus(summary)
end

-- ------------------------------ job building --------------------------------

local function collectJobs()
  jobs, report = {}, {}
  local function scan(prefix, expectedType, n)
    for i = 1, n do
      local aCtl = indexedControl(prefix .. " alias", i)
      local tCtl = indexedControl(prefix .. " IP", i)
      if aCtl == nil or tCtl == nil then
        if i == 1 then
          report[#report + 1] = "Missing script control '" .. prefix .. " alias' or '" .. prefix .. " IP'"
        end
        break
      end
      local label = prefix .. " " .. i
      local alias, note = sanitizeAlias(aCtl.String)
      local kind, target = normalizeTarget(tCtl.String)
      if alias and kind then
        jobs[#jobs + 1] = { label = label, alias = alias, kind = kind, target = target, expected = expectedType }
        if note then report[#report + 1] = label .. ": alias " .. note end
      elseif note then
        report[#report + 1] = label .. ": alias " .. note .. ", skipped"
      elseif alias and trim(tCtl.String) ~= "" then
        report[#report + 1] = label .. ": '" .. trim(tCtl.String) .. "' is not a valid IP or MAC, skipped"
      elseif kind and not alias then
        report[#report + 1] = label .. ": has an IP/MAC but no alias, skipped"
      end
    end
  end
  scan("encoder", "Transmitter", ENCODER_COUNT)
  scan("decoder", "Receiver",    DECODER_COUNT)
end

local function buildCommands(list)
  local byIp, byMac = indexDevices(list)
  cmds = {}
  for _, j in ipairs(jobs) do
    local d = (j.kind == "ip") and byIp[j.target] or byMac[j.target]
    if not d then
      report[#report + 1] = j.label .. ": no device found at " .. j.target .. ", skipped"
    else
      if d.deviceType ~= j.expected then
        report[#report + 1] = j.label .. ": warning, " .. d.trueName .. " is a " .. tostring(d.deviceType)
      end
      if not d.online then
        report[#report + 1] = j.label .. ": warning, " .. d.trueName .. " is offline"
      end
      if d.aliasName == j.alias then
        report[#report + 1] = j.label .. ": " .. d.trueName .. " already named '" .. j.alias .. "'"
      else
        j.trueName = d.trueName
        cmds[#cmds + 1] = "config set device alias " .. d.trueName .. " " .. j.alias
      end
    end
  end
end

local function verifyAliases(list)
  local _, _, byName = indexDevices(list)
  local okCount, badCount = 0, 0
  for _, j in ipairs(jobs) do
    if j.trueName then
      local d = byName[j.trueName]
      if d and d.aliasName == j.alias then
        okCount = okCount + 1
        report[#report + 1] = j.label .. ": " .. j.trueName .. " -> '" .. j.alias .. "' OK"
      else
        badCount = badCount + 1
        report[#report + 1] = j.label .. ": " .. j.trueName .. " expected '" .. j.alias ..
          "' but CTL reports '" .. tostring(d and d.aliasName or "?") .. "'"
      end
    end
  end
  return okCount, badCount
end

-- Prints every device the CTL knows about, encoders then decoders, sorted by
-- IP. Returns the counts.
local function printDeviceList(list)
  local function ipKey(ip)
    local o1, o2, o3, o4 = (ip or ""):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not o1 then return 0 end
    return ((tonumber(o1) * 256 + tonumber(o2)) * 256 + tonumber(o3)) * 256 + tonumber(o4)
  end
  local function byIp(a, b) return ipKey(a.ip) < ipKey(b.ip) end

  local tx, rx_, other = {}, {}, {}
  for _, d in ipairs(list) do
    if d.deviceType == "Transmitter" then tx[#tx + 1] = d
    elseif d.deviceType == "Receiver" then rx_[#rx_ + 1] = d
    else other[#other + 1] = d end
  end
  table.sort(tx, byIp); table.sort(rx_, byIp); table.sort(other, byIp)

  local fmt = "[NHD]   %-16s %-26s %-28s %s"
  local function dump(title, group)
    if #group == 0 then return end
    print(string.format("[NHD] %s (%d)", title, #group))
    print(string.format(fmt, "IP", "ALIAS", "TRUE NAME", "STATE"))
    for _, d in ipairs(group) do
      local alias = (d.aliasName ~= nil and d.aliasName ~= "") and d.aliasName or "(none)"
      print(string.format(fmt, d.ip or "", alias, d.trueName, d.online and "online" or "offline"))
    end
  end

  print("[NHD] ---------- NetworkHD device list from " .. CTL_IP .. " ----------")
  dump("ENCODERS",      tx)
  dump("DECODERS",      rx_)
  dump("OTHER DEVICES", other)
  print("[NHD] ------------------------------------------------------------")
  return #tx, #rx_, #other
end

-- ------------------------------ sequencing ----------------------------------

local function startQuery()
  rxReset()
  send("config get devicejsonstring")
  queryTimer:Start(QUERY_TIMEOUT)
end

local function startVersionQuery()
  versionBuf = ""
  send("config get version")
  queryTimer:Start(QUERY_TIMEOUT)
end

local function sendNext()
  cmdTimer:Stop()
  cmdIndex = cmdIndex + 1
  if cmdIndex > #cmds then
    if VERIFY then
      state = "verify"
      setStatus("Verifying...")
      startQuery()
    else
      finish(#cmds .. " alias command(s) sent (not verified)")
    end
    return
  end
  send(cmds[cmdIndex])
  cmdTimer:Start(CMD_INTERVAL)
end

local function onDeviceList(list)
  if state == "query" then
    buildCommands(list)
    if #cmds == 0 then
      finish("Nothing to change (see debug output)")
      return
    end
    state, cmdIndex = "write", 0
    setStatus("Writing " .. #cmds .. " alias(es)...")
    sendNext()

  elseif state == "verify" then
    local okCount, badCount = verifyAliases(list)
    finish(string.format("Done: %d alias(es) confirmed, %d failed", okCount, badCount))

  elseif state == "testlist" then
    local nTx, nRx, nOther = printDeviceList(list)
    finish(string.format("Connection OK: %s (%s) - %d encoders, %d decoders%s listed in log",
      CTL_IP, testVersion, nTx, nRx, nOther > 0 and (", " .. nOther .. " other") or ""))
  end
end

-- Parses the received JSON in slices of PARSE_BATCH objects, yielding to a
-- timer between slices so no single handler call can exceed the Q-SYS
-- execution budget. Each object is isolated with %b{} (balanced braces,
-- matched natively). Its own keys are read after stripping any nested
-- objects, so fields inside nested objects (group, service, or anything a
-- firmware update adds) cannot be mistaken for the device's. An object with
-- no trueName of its own but with objects inside it is treated as a wrapper
-- and its contents are parsed instead.
local function parseStep()
  parseTimer:Stop()
  if not busy or not parse.active then return end
  local text, n = parse.text, 0
  while n < PARSE_BATCH do
    local s, e = text:find("%b{}", parse.pos)
    if not s then
      parse.pos = #text + 1
      break
    end
    local inner = text:sub(s + 1, e - 1)
    local own = inner:gsub("%b{}", "")
    local name = own:match('"trueName"%s*:%s*"([^"]*)"')
    if name then
      parse.devices[#parse.devices + 1] = {
        trueName   = name,
        aliasName  = own:match('"aliasName"%s*:%s*"([^"]*)"'),
        deviceType = own:match('"deviceType"%s*:%s*"([^"]*)"'),
        ip         = own:match('"ip"%s*:%s*"([^"]*)"'),
        online     = own:match('"online"%s*:%s*(%a+)') ~= "false",
      }
      parse.pos = e + 1
    elseif inner:find("{", 1, true) then
      parse.pos = s + 1   -- wrapper object: look inside it
    else
      parse.pos = e + 1   -- nothing of interest: skip it
    end
    n = n + 1
  end

  if parse.pos <= #text then
    parseTimer:Start(0.02)   -- more to do: continue in a fresh handler call
    return
  end

  parse.active = false
  local list = parse.devices
  parse.text, parse.devices = "", {}
  if #list == 0 then
    print("[NHD] no device records found in reply; first 3000 characters follow:")
    for line in text:sub(1, 3000):gmatch("[^\r\n]+") do print("[NHD] | " .. line) end
    finish("Could not decode device list from CTL (see debug output)")
    return
  end
  print(string.format("[NHD] device list: %d bytes, %d record(s)", #text, #list))
  onDeviceList(list)
end
parseTimer.EventHandler = parseStep

local function beginParse(text)
  queryTimer:Stop()
  parse.active, parse.text, parse.pos, parse.devices = true, text, 1, {}
  parseTimer:Start(0.02)
end

local function onVersion(ver)
  queryTimer:Stop()
  testVersion = ver
  state = "testlist"
  setStatus("Connected (" .. ver .. "), reading device list...")
  startQuery()
end

queryTimer.EventHandler = function()
  queryTimer:Stop()
  if not busy then return end
  if state == "test" then
    finish("Connected to " .. CTL_IP .. " but no version reply (is this the CTL control port?)")
    return
  end
  if rx.started then
    print(string.format("[NHD] reply still incomplete after %ds: %d bytes, brackets %d/%d, braces %d/%d",
      QUERY_TIMEOUT, rx.bytes, rx.sqOpen, rx.sqClose, rx.cuOpen, rx.cuClose))
  else
    print("[NHD] no 'device json string' header seen; received text follows:")
    for line in (rx.pre or ""):sub(1, 3000):gmatch("[^\r\n]+") do print("[NHD] | " .. line) end
  end
  finish("Timed out waiting for device list from " .. CTL_IP)
end

cmdTimer.EventHandler = sendNext

sock.EventHandler = function(s, evt, err)
  if evt == TcpSocket.Events.Connected then
    setStatus("Connected to " .. CTL_IP)
    send("config set session alias off") -- replies use true names, not aliases
    if state == "query" then
      setStatus("Reading device list from " .. CTL_IP .. "...")
      startQuery()
    elseif state == "test" then
      startVersionQuery()
    end

  elseif evt == TcpSocket.Events.Data then
    local chunk = s:Read(s.BufferLength) or ""
    if CTL_USERNAME ~= "" then
      if chunk:find("[Ll]ogin:") or chunk:find("[Uu]sername:") then s:Write(CTL_USERNAME .. "\r\n") end
      if chunk:find("[Pp]assword:") then s:Write(CTL_PASSWORD .. "\r\n") end
    end

    if state == "write" then
      for line in chunk:gmatch("[^\r\n]+") do print("[NHD] << " .. line) end
    elseif state == "query" or state == "verify" or state == "testlist" then
      if not parse.active then
        local text = rxFeed(chunk)
        if text then beginParse(text) end
      end
    elseif state == "test" then
      versionBuf = versionBuf .. chunk
      local ver = parseVersion(versionBuf)
      if ver then onVersion(ver) end
    end

  elseif evt == TcpSocket.Events.Closed or evt == TcpSocket.Events.Error
      or evt == TcpSocket.Events.Timeout then
    if busy then
      local why = tostring(err or evt)
      if state == "test" then
        finish("Connection FAILED to " .. CTL_IP .. ": " .. why)
      else
        finish("Connection to " .. CTL_IP .. " lost: " .. why)
      end
    end
  end
end

-- ------------------------------ triggers ------------------------------------

-- Reads the "CTL IP" control; falls back to CTL_IP_DEFAULT when blank.
-- Returns the address, or nil plus an error message.
local function readCtlIp()
  local c = singleControl("CTL IP")
  local raw = c and trim(c.String) or ""
  if raw == "" then return CTL_IP_DEFAULT end
  if not isValidIPv4(raw) then return nil, "'" .. raw .. "' is not a valid IPv4 address" end
  return raw
end

-- Shared entry point for both buttons. Validates the CTL IP, connects (or
-- reuses the open socket) and sets the state the socket handler continues
-- from.
local function startSession(mode, onReady)
  local ip, ipErr = readCtlIp()
  if not ip then
    finish("CTL IP: " .. ipErr)
    return
  end
  if sock.IsConnected and ip ~= CTL_IP then
    sock:Disconnect() -- address changed since last run
  end
  CTL_IP = ip
  busy, state = true, mode
  if sock.IsConnected then
    onReady()
  else
    setStatus("Connecting to " .. CTL_IP .. ":" .. CTL_PORT .. "...")
    sock:Connect(CTL_IP, CTL_PORT)
  end
end

local function saveNames()
  if busy then
    print("[NHD] already running, ignoring trigger")
    return
  end
  collectJobs()
  if #jobs == 0 then
    finish("No alias/IP pairs filled in")
    return
  end
  cmds = {}
  startSession("query", function()
    setStatus("Reading device list from " .. CTL_IP .. "...")
    startQuery()
  end)
end

local function testConnection()
  if busy then
    print("[NHD] already running, ignoring trigger")
    return
  end
  report = {}
  startSession("test", startVersionQuery)
end

local saveBtn = singleControl("save names")
if saveBtn then
  saveBtn.EventHandler = saveNames
else
  print("[NHD] script control 'save names' not found")
end

local testBtn = singleControl("test connection")
if testBtn then testBtn.EventHandler = testConnection end

setStatus("Ready")
