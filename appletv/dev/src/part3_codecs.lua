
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
