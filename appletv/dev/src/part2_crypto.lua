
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
  local K = { @@K512@@ }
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
  local NHEX  = "@@SRPN@@"
  local R2HEX = "@@SRPR2@@"
  local KRHEX = "@@SRPKR@@"      -- H(N | pad(g)) * R mod N: the SRP multiplier k, ready to use
  local N0INV = @@N0INV@@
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
@@MMROWS@@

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
