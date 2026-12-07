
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
