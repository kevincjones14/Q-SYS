local M = dofile("test/mock_qsys.lua")
local V = dofile("test/vectors.lua")
local nativeSha = arg[2] == "native"
if nativeSha then Crypto.Digest = function(alg, d) assert(alg == "sha512") return sha2.digest512(d) end end
Controls = M.makeControls()
local X
ATV_TEST_HOOK = function(t) X = t end
dofile(arg[1])
local C = X.C
local fails, n = 0, 0
local function eq(name, a, b) n = n + 1 if a ~= b then fails = fails + 1 M.realPrint("FAIL " .. name) end end
local function hex(s) return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end
local function uh(h) return (h:gsub("%x%x", function(b) return string.char(tonumber(b, 16)) end)) end

-- every step is run under an instruction counter and compared with the cost it declared
local worst, steps, total = {}, 0, 0
local function meter(cost, fn)
  local count = 0
  debug.sethook(function() count = count + 200 end, "", 200)
  local r = fn()
  debug.sethook()
  steps = steps + 1 total = total + count
  if count > (worst[cost] or 0) then worst[cost] = count end
  return r
end
local function run(build) return C.sync(build, meter) end
local function x25519(nn, p) return run(function(add, fin) C.x25519Steps(add, nn, p, fin) end) end
local function edPublic(seed) return run(function(add, fin) C.edPublicSteps(add, seed, fin) end) end
local function edSign(seed, pk, msg) return run(function(add, fin) C.edSignSteps(add, seed, pk, msg, fin) end) end
local function edVerify(pk, msg, sig) return run(function(add, fin) C.edVerifySteps(add, pk, msg, sig, fin) end) end
local function instr(f) local before = total f() return total - before end

for i, v in ipairs(V.sha) do eq("sha" .. i, C.sha512_lua(v[1]), v[2]) end
for i, v in ipairs(V.hmac) do eq("hmac" .. i, C.hmac(v[1], v[2]), v[3]) end
for i, v in ipairs(V.aead) do
  eq("aead-enc" .. i, C.aeadEncrypt(v[1], v[2], v[3], v[4]), v[5])
  eq("aead-dec" .. i, C.aeadDecrypt(v[1], v[2], v[5], v[4]), v[3])
  local bad = v[5]:sub(1, -2) .. string.char(v[5]:byte(-1) ~ 1)
  eq("aead-tamper" .. i, C.aeadDecrypt(v[1], v[2], bad, v[4]), nil)
  eq("aead-steps" .. i, run(function(add, fin) C.aeadDecryptSteps(add, v[1], v[2], v[5], v[4], fin) end), v[3])
  eq("aead-steps-tamper" .. i, run(function(add, fin) C.aeadDecryptSteps(add, v[1], v[2], bad, v[4], fin) end), nil)
end
-- direct AEAD must stay cheap at the size the script uses it for
do
  local key, nonce, msg = string.rep("k", 32), string.rep("n", 12), string.rep("m", C.AEAD_DIRECT_MAX)
  local count = 0
  debug.sethook(function() count = count + 200 end, "", 200)
  local ct = C.aeadEncrypt(key, nonce, msg, "hdr4") C.aeadDecrypt(key, nonce, ct, "hdr4")
  debug.sethook()
  eq("aead-direct-cost", count < 50000, true)
  M.realPrint(string.format("  direct AEAD encrypt+decrypt of %d bytes: %d instructions", #msg, count))
end
-- RFC 7748 / RFC 8032 published answers
eq("rfc7748", hex(x25519(uh("a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4"), uh("e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c"))),
  "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552")
local s1 = uh("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
eq("rfc8032-pk", hex(edPublic(s1)), "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
eq("rfc8032-sig", hex(edSign(s1, uh("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"), "")),
  "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")
local ix, ipub, isign, iver = 0, 0, 0, 0
for i, v in ipairs(V.x25519) do
  eq("x-pub" .. i, x25519(v[1], C.X25519_BASE), v[2])
  ix = instr(function() eq("x-shared" .. i, x25519(v[1], v[3]), v[4]) end)
end
for i, v in ipairs(V.ed) do
  ipub = instr(function() eq("ed-pub" .. i, edPublic(v[1]), v[2]) end)
  isign = instr(function() eq("ed-sign" .. i, edSign(v[1], v[2], v[3]), v[4]) end)
  iver = instr(function() eq("ed-verify" .. i, edVerify(v[2], v[3], v[4]), true) end)
  eq("ed-verify-badmsg" .. i, edVerify(v[2], v[3] .. "x", v[4]), false)
  local badsig = v[4]:sub(1, 40) .. string.char(v[4]:byte(41) ~ 4) .. v[4]:sub(42)
  eq("ed-verify-badsig" .. i, edVerify(v[2], v[3], badsig), false)
  eq("ed-verify-badkey" .. i, edVerify(v[2]:sub(1, 31), v[3], v[4]), false)
end
local isrpA, isrpP = 0, 0
for i, v in ipairs(V.srp) do
  local keys, r, lastP = nil, nil, 0
  isrpA = instr(function() keys = run(function(add, fin) C.srpPublicSteps(add, v[4], fin) end) end)
  eq("srp-A" .. i, keys.A, v[5])
  isrpP = instr(function() r = run(function(add, fin) C.srpProofSteps(add, v[1], v[2], v[3], keys, function(f) lastP = f end, fin) end) end)
  eq("srp-M1" .. i, r.M1, v[6]) eq("srp-M2" .. i, r.M2, v[7]) eq("srp-K" .. i, r.K, v[8])
  eq("srp-progress" .. i, lastP > 0.9 and lastP < 1.05, true)
end
-- OPACK: a frame captured from the real pyatv client (public debug log)
local real = uh("e4425f696046657463684c61756e636861626c654170706c69636174696f6e734576656e74425f740a425f63e0425f7831cb50")
local m = X.OP.unpack(real)
eq("opack-real-i", m._i, "FetchLaunchableApplicationsEvent") eq("opack-real-t", m._t, 2) eq("opack-real-x", m._x, 20683)
eq("opack-real-c", type(m._c) == "table" and next(m._c) == nil, true)
eq("opack-real-repack-size", #X.OP.pack({ _i = m._i, _t = m._t, _c = {}, _x = m._x }), #real)
eq("opack-float", hex(X.OP.pack(1.0)), "36000000000000f03f")
eq("opack-ints", hex(X.OP.pack(X.OP.array({ 0, 39, 40, 255, 256, 65535, 65536, true, false }))), "d9082f3028" .. "30ff" .. "310001" .. "31ffff" .. "3200000100" .. "0102")
eq("opack-bytes", hex(X.OP.pack(X.OP.bytes("ab"))), "726162")
local big = {} for i = 1, 20 do big["k" .. i] = string.rep("v", i * 3) end
local rt = X.OP.unpack(X.OP.pack(big)) local same = true for k, v in pairs(big) do same = same and rt[k] == v end
eq("opack-endless-dict", same, true)
local long = string.rep("z", 700)
local w = X.TLV.write({ { 3, long }, { 6, "\1" }, { 9, "" } })
eq("tlv-size", #w, 700 + 3 * 2 + 3 + 2) eq("tlv-roundtrip", X.TLV.read(w)[3], long) eq("tlv-small", X.TLV.read(w)[6], "\1")
local r1, r2 = C.random(32), C.random(32)
eq("rand-len", #C.random(70), 70) eq("rand-distinct", r1 ~= r2, true)

-- no step may use more instructions than it declares
local names = {} for k, v in pairs(C.COST) do names[v] = (names[v] and (names[v] .. "/") or "") .. k end
local keys = {} for cost in pairs(worst) do keys[#keys + 1] = cost end table.sort(keys)
for _, cost in ipairs(keys) do
  local okc = worst[cost] <= cost
  eq("cost " .. (names[cost] or tostring(cost)), okc, true)
  M.realPrint(string.format("  step cost %-12s declared %6d  worst seen %6d  (%2.0f%%)%s", names[cost] or "(combined)", cost, worst[cost], 100 * worst[cost] / cost, okc and "" or "   <-- OVER"))
end
M.realPrint(string.format("  instructions: x25519 %.1fM | ed25519 public %.1fM, sign %.1fM, verify %.1fM | SRP key %.0fM, SRP proof %.0fM",
  ix / 1e6, ipub / 1e6, isign / 1e6, iver / 1e6, isrpA / 1e6, isrpP / 1e6))
M.realPrint(string.format("crypto: %d checks, %d failed | sha impl=%s | %d steps metered", n, fails, C.shaImpl, steps))
os.exit(fails == 0 and 0 or 1)
