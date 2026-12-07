-- Minimal Q-SYS scripting environment for running the controller under stock Lua 5.3 (texlua).
local socket = require("socket")
local M = { tcps = {}, udps = {}, periodic = {}, timers = {}, http = nil, udpPortMap = {}, prints = {} }

-- Every call into the script is limited to M.limit Lua instructions, like on a Core.
-- Work done by things that are native on a Core (json, base64) is not counted.
M.limit = tonumber(os.getenv("ATV_LIMIT") or "200000")
M.count, M.maxSeen, M.maxWhat, M.errors, M.trips, M.inNative = 0, 0, "", {}, 0, false
M.traceAt = tonumber(os.getenv("ATV_TRACE_OVER") or "0")
local function hook()
  if M.inNative then return end
  M.count = M.count + 500
  if M.traceAt > 0 and not M.traced and M.count > M.traceAt and M.count <= M.limit then M.traced = debug.traceback("", 2) end
  if M.count > M.limit then M.trips = M.trips + 1 error("Max execution limits exceeded", 2) end
end
function M.guard(what, fn, ...)
  M.count = 0
  debug.sethook(hook, "", 500)
  local r = table.pack(xpcall(fn, debug.traceback, ...))
  debug.sethook()
  if M.count > M.maxSeen and M.count <= M.limit then M.maxSeen, M.maxWhat = M.count, what end   -- busiest call that stayed inside the limit
  if M.traced then
    M.traces = M.traces or {}
    local key = (M.phase or "") .. what
    if M.count <= M.limit and not M.traces[key] then M.traces[key] = M.traced end
    M.traced = nil
  end
  M.top = M.top or {}
  local key = (M.phase or "") .. what
  if M.count <= M.limit and M.count > (M.top[key] or 0) then M.top[key] = M.count end
  if not r[1] then
    M.errors[#M.errors + 1] = what .. ": " .. tostring(r[2])
    M.realPrint("SCRIPT ERROR in " .. what .. ": " .. tostring(r[2]))
  end
  return table.unpack(r, 2, r.n)
end
local function native(fn) return function(...) local was = M.inNative M.inNative = true local r = table.pack(pcall(fn, ...)) M.inNative = was if not r[1] then error(r[2], 2) end return table.unpack(r, 2, r.n) end end
M.native = native
local function label(fn, kind) local i = debug.getinfo(fn, "S") return kind .. "@" .. tostring(i.linedefined) end

-- ---------- json (tiny) ----------
local json = {}
local function esc(s) return s:gsub('[%c"\\]', function(c) return string.format("\\u%04x", c:byte()) end) end
function json.encode(v)
  local t = type(v)
  if t == "nil" then return "null" elseif t == "boolean" then return tostring(v)
  elseif t == "number" then return math.type(v) == "integer" and tostring(v) or string.format("%.14g", v)
  elseif t == "string" then return '"' .. esc(v) .. '"'
  elseif t == "table" then
    if #v > 0 or next(v) == nil then local o = {} for i = 1, #v do o[i] = json.encode(v[i]) end return "[" .. table.concat(o, ",") .. "]" end
    local o = {} for k, x in pairs(v) do o[#o + 1] = '"' .. esc(tostring(k)) .. '":' .. json.encode(x) end
    table.sort(o) return "{" .. table.concat(o, ",") .. "}"
  end
  error("json: " .. t)
end
function json.decode(s)
  local pos = 1
  local function ws() pos = s:find("%S", pos) or #s + 1 end
  local val
  local function str()
    local out = {} pos = pos + 1
    while true do
      local c = s:sub(pos, pos)
      if c == "" then error("json: unterminated string") end
      if c == '"' then pos = pos + 1 break end
      if c == "\\" then
        local n = s:sub(pos + 1, pos + 1)
        if n == "u" then out[#out + 1] = utf8.char(tonumber(s:sub(pos + 2, pos + 5), 16)) pos = pos + 6
        else out[#out + 1] = ({ n = "\n", t = "\t", r = "\r", b = "\b", f = "\f" })[n] or n pos = pos + 2 end
      else out[#out + 1] = c pos = pos + 1 end
    end
    return table.concat(out)
  end
  function val()
    ws() local c = s:sub(pos, pos)
    if c == "{" then local o = {} pos = pos + 1 ws()
      if s:sub(pos, pos) == "}" then pos = pos + 1 return o end
      while true do ws() local k = str() ws() assert(s:sub(pos, pos) == ":", "json: expected :") pos = pos + 1
        o[k] = val() ws() local d = s:sub(pos, pos) pos = pos + 1
        if d == "}" then return o end assert(d == ",", "json: expected ,") end
    elseif c == "[" then local o = {} pos = pos + 1 ws()
      if s:sub(pos, pos) == "]" then pos = pos + 1 return o end
      while true do o[#o + 1] = val() ws() local d = s:sub(pos, pos) pos = pos + 1
        if d == "]" then return o end assert(d == ",", "json: expected , in array") end
    elseif c == '"' then return str()
    elseif s:sub(pos, pos + 3) == "true" then pos = pos + 4 return true
    elseif s:sub(pos, pos + 4) == "false" then pos = pos + 5 return false
    elseif s:sub(pos, pos + 3) == "null" then pos = pos + 4 return nil
    else local n = s:match("^-?%d+%.?%d*[eE]?[+-]?%d*", pos) assert(n and n ~= "", "json: bad value at " .. pos) pos = pos + #n return tonumber(n) end
  end
  return val()
end
json.encode, json.decode = native(json.encode), native(json.decode)
package.preload["json"] = function() return json end
M.json = json

-- ---------- Timer ----------
Timer = {}
function Timer.Now() return socket.gettime() end
function Timer.CallAfter(fn, delay, orig) M.seq = (M.seq or 0) + 1 M.timers[#M.timers + 1] = { at = socket.gettime() + (delay or 0), fn = fn, seq = M.seq, what = label(orig or fn, "timer") } end
function Timer.New()
  local t = { running = false }
  function t:Start(interval) self.interval = interval self.running = true self.next = socket.gettime() + interval M.periodic[#M.periodic + 1] = self end
  function t:Stop() self.running = false end
  return t
end

-- ---------- TcpSocket (luasocket-backed) ----------
TcpSocket = { Events = { Connected = "CONNECTED", Reconnect = "RECONNECT", Data = "DATA", Closed = "CLOSED", Error = "ERROR", Timeout = "TIMEOUT" } }
function TcpSocket.New()
  local s = { IsConnected = false, BufferLength = 0, _buf = "", ReadTimeout = 0, WriteTimeout = 0, ReconnectTimeout = 5 }
  function s:Connect(host, port)
    self._sock = socket.tcp() self._sock:settimeout(0)
    self._sock:connect(host, port) self._connecting = true self._t0 = socket.gettime()
    M.tcps[#M.tcps + 1] = self
  end
  function s:Write(data)
    if not self.IsConnected then error("TcpSocket: not connected") end
    self._sock:settimeout(5) local ok, err = self._sock:send(data) self._sock:settimeout(0)
    if not ok then error("TcpSocket write: " .. tostring(err)) end
    M.bytesOut = (M.bytesOut or 0) + #data
  end
  function s:Read(n) local d = self._buf:sub(1, n) self._buf = self._buf:sub(n + 1) self.BufferLength = #self._buf return d end
  function s:Disconnect() if self._sock then self._sock:close() end self.IsConnected = false self._dead = true end
  return s
end

-- ---------- UdpSocket (real UDP; destination port remapped for tests) ----------
UdpSocket = {}
function UdpSocket.New()
  local u = {}
  function u:Open(ip, port) self._sock = socket.udp() self._sock:setsockname("*", port or 0) self._sock:settimeout(0) M.udps[#M.udps + 1] = self end
  function u:Close() if self._sock then self._sock:close() self._sock = nil end self._dead = true end
  function u:Send(ip, port, data)
    if not self._sock then error("UdpSocket: not open") end
    M.udpSent = M.udpSent or {} M.udpSent[#M.udpSent + 1] = { ip = ip, port = port, len = #data }
    if ip:match("^22[4-9]%.") or ip:match("^23%d%.") then return end      -- drop multicast in tests
    self._sock:sendto(data, ip, M.udpPortMap[port] or port)
  end
  return u
end

-- ---------- HttpClient ----------
HttpClient = {}
local function http(tbl, method)
  M.httpLog = M.httpLog or {} M.httpLog[#M.httpLog + 1] = { url = tbl.Url, method = method }
  Timer.CallAfter(function()
    local code, data, err = 0, "", "no http handler"
    if M.http then code, data, err = M.http(tbl.Url, method, tbl) end
    tbl.EventHandler(tbl, code, data, err, {})
  end, 0.01)
end
function HttpClient.Download(t) http(t, "GET") end
function HttpClient.Upload(t) http(t, t.Method or "POST") end

-- ---------- Crypto (subset). Digest is native, as on a Core; tests swap it ----------
Crypto = {}
function Crypto.Digest(alg, data) assert(alg == "sha512", "mock Digest: only sha512") return sha2.digest512(data) end
function Crypto.Base64Encode(s)
  local b = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  return ((s:gsub(".", function(x) local r, c = "", x:byte() for i = 8, 1, -1 do r = r .. (c % 2 ^ i - c % 2 ^ (i - 1) > 0 and "1" or "0") end return r end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
    if #x < 6 then return "" end local c = 0 for i = 1, 6 do c = c + (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0) end return b:sub(c + 1, c + 1) end) .. ({ "", "==", "=" })[#s % 3 + 1])
end

Crypto.Base64Encode = native(Crypto.Base64Encode)

-- ---------- Controls ----------
local function ctl(extra) local c = { String = "", Boolean = false, Value = 0, Legend = "" } for k, v in pairs(extra or {}) do c[k] = v end return c end
local function group(n) local g = {} for i = 1, n do g[i] = ctl() end return g end
function M.makeControls(counts)
  counts = counts or {}
  local C = {
    Nav = group(counts.Nav or 8), Media = group(counts.Media or 3), Power = group(2), Pairing = group(2), QuickLaunch = group(6),
    Apps = group(2), AppButtons = group(counts.AppButtons or 24), SendText = counts.SendText and group(counts.SendText) or ctl(), Debug = group(2),
    Options = group(3), IP = ctl(), Token = ctl(), PIN = ctl(), Status = ctl(), TextEntry = ctl(), AppID = ctl(),
    Log = ctl(), Stats = ctl(), AppCache = ctl(), LogLevel = ctl(), Online = ctl(),
  }
  for k, v in pairs(counts.extra or {}) do C[k] = v end
  return C
end
M.ctl, M.group = ctl, group

-- press a momentary button: fire EventHandler with Boolean true then false
local function fire(c) if c.EventHandler then M.guard(label(c.EventHandler, "control"), c.EventHandler, c) end end
M.fire = fire
function M.press(c, hold)
  c.Boolean = true fire(c)
  if hold then M.run(hold) end
  c.Boolean = false fire(c)
end
function M.set(c, s) c.String = s fire(c) end
function M.toggle(c, b) c.Boolean = b fire(c) end

-- ---------- event loop ----------
local function pump()
  local nowt = socket.gettime()
  -- timers
  local due, rest = {}, {}
  for _, t in ipairs(M.timers) do if t.at <= nowt then due[#due + 1] = t else rest[#rest + 1] = t end end
  M.timers = rest
  table.sort(due, function(a, b) if a.at ~= b.at then return a.at < b.at end return a.seq < b.seq end)
  for _, t in ipairs(due) do M.guard(t.what, t.fn) end
  for _, t in ipairs(M.periodic) do
    if t.running and t.next <= nowt and not (t.inst and not t.inst.alive) then t.next = nowt + t.interval if t.EventHandler then M.guard(label(t.EventHandler, "periodic"), t.EventHandler, t) end end
  end
  -- tcp
  for i = #M.tcps, 1, -1 do
    local s = M.tcps[i]
    if s.inst and not s.inst.alive and not s._dead then s:Disconnect() end
    if s._dead then table.remove(M.tcps, i)
    elseif s._connecting then
      local _, w = socket.select(nil, { s._sock }, 0)
      if w and #w > 0 then
        s._connecting = false
        if s._sock:getpeername() then s.IsConnected = true if s.EventHandler then M.guard("tcp connected", s.EventHandler, s, TcpSocket.Events.Connected) end
        else s._dead = true if s.EventHandler then M.guard("tcp error", s.EventHandler, s, TcpSocket.Events.Error, "connection refused") end end
      elseif socket.gettime() - s._t0 > 3 then s._connecting = false s._dead = true if s.EventHandler then M.guard("tcp error", s.EventHandler, s, TcpSocket.Events.Error, "connect timeout") end end
    elseif s.IsConnected then
      local d, err, partial = s._sock:receive(65536)
      local data = d or partial
      if data and #data > 0 then s._buf = s._buf .. data s.BufferLength = #s._buf if s.EventHandler then M.guard("tcp data", s.EventHandler, s, TcpSocket.Events.Data) end end
      if err == "closed" and not s._dead then s.IsConnected = false s._dead = true if s.EventHandler then M.guard("tcp closed", s.EventHandler, s, TcpSocket.Events.Closed, "closed by peer") end end
    end
  end
  -- udp
  for i = #M.udps, 1, -1 do
    local u = M.udps[i]
    if u.inst and not u.inst.alive and not u._dead then u:Close() end
    if u._dead then table.remove(M.udps, i)
    elseif u._sock then
      while true do
        local d, ip, port = u._sock:receivefrom()
        if not d then break end
        if u.EventHandler then M.guard("udp data", u.EventHandler, u, { Address = ip, Port = port, Data = d }) end
        if not u._sock then break end
      end
    end
  end
end
-- run the loop for `seconds`, or until cond() is true (returns true if cond met)
function M.run(seconds, cond)
  local stop = socket.gettime() + seconds
  while socket.gettime() < stop do
    pump()
    if cond and cond() then return true end
    local soon = false
    local t = socket.gettime()
    for _, x in ipairs(M.timers) do if x.at <= t then soon = true break end end
    if not soon then socket.sleep(0.001) end
  end
  return cond == nil or cond() or false
end

-- capture print
local realPrint = print
M.realPrint = realPrint
M.echo = os.getenv("ATV_ECHO") == "1"
function print(...)
  local t = table.pack(...) for i = 1, t.n do t[i] = tostring(t[i]) end
  local line = table.concat(t, "\t") M.prints[#M.prints + 1] = line
  if M.echo then realPrint(line) end
end
function M.grep(pat) local n = 0 for _, l in ipairs(M.prints) do if l:find(pat) then n = n + 1 end end return n end

return M
