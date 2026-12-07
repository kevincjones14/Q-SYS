#!/usr/bin/env python3
"""Simulated Apple TV (Companion Link) for testing the Q-SYS Lua script.

All cryptography here comes from Python's `cryptography` package and built-in
big integers, i.e. independent of the Lua implementation under test.
Wire behaviour follows pyatv's description of the protocol.
"""
import hashlib, json, os, plistlib, socket, struct, sys, threading, time, uuid
from cryptography.hazmat.primitives import hashes, serialization as ser
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

RAW = dict(encoding=ser.Encoding.Raw, format=ser.PublicFormat.Raw)
consts = dict(l.split("=", 1) for l in open(os.path.join(os.path.dirname(__file__), "..", "consts.txt")).read().split("\n"))
N = int(consts["N"], 16); G = 5

def hkdf(salt, info, ikm):
    return HKDF(algorithm=hashes.SHA512(), length=32, salt=salt.encode(), info=info.encode()).derive(ikm)
H = lambda *a: hashlib.sha512(b"".join(a)).digest()
ib = lambda v: v.to_bytes((v.bit_length() + 7) // 8, "big")
pad = lambda v: v.to_bytes(384, "big")

# ---------------- OPACK (reference implementation, pyatv conventions) ----------------
def op_pack(data, objs=None):
    objs = [] if objs is None else objs
    container = False
    if data is None: p = b"\x04"
    elif isinstance(data, bool): p = bytes([1 if data else 2])
    elif isinstance(data, float): p = b"\x36" + struct.pack("<d", data)
    elif isinstance(data, int):
        if data < 0x28: p = bytes([data + 8])
        elif data <= 0xFF: p = bytes([0x30]) + data.to_bytes(1, "little")
        elif data <= 0xFFFF: p = bytes([0x31]) + data.to_bytes(2, "little")
        elif data <= 0xFFFFFFFF: p = bytes([0x32]) + data.to_bytes(4, "little")
        else: p = bytes([0x33]) + data.to_bytes(8, "little")
    elif isinstance(data, str):
        e = data.encode()
        if len(e) <= 0x20: p = bytes([0x40 + len(e)]) + e
        elif len(e) <= 0xFF: p = bytes([0x61]) + len(e).to_bytes(1, "little") + e
        elif len(e) <= 0xFFFF: p = bytes([0x62]) + len(e).to_bytes(2, "little") + e
        else: p = bytes([0x63]) + len(e).to_bytes(3, "little") + e
    elif isinstance(data, (bytes, bytearray)):
        if len(data) <= 0x20: p = bytes([0x70 + len(data)]) + data
        elif len(data) <= 0xFF: p = bytes([0x91]) + len(data).to_bytes(1, "little") + data
        elif len(data) <= 0xFFFF: p = bytes([0x92]) + len(data).to_bytes(2, "little") + data
        else: p = bytes([0x93]) + len(data).to_bytes(4, "little") + data
    elif isinstance(data, list):
        container = True
        p = bytes([0xD0 + min(len(data), 0xF)]) + b"".join(op_pack(x, objs) for x in data)
        if len(data) >= 0xF: p += b"\x03"
    elif isinstance(data, dict):
        container = True
        p = bytes([0xE0 + min(len(data), 0xF)]) + b"".join(op_pack(k, objs) + op_pack(v, objs) for k, v in data.items())
        if len(data) >= 0xF: p += b"\x03"
    else:
        raise TypeError(type(data))
    if not container and len(p) > 1:          # back-references to repeated scalars, as the real sender does
        if p in objs:
            i = objs.index(p)
            p = bytes([0xA0 + i]) if i < 0x21 else bytes([0xC1, i]) if i <= 0xFF else bytes([0xC2]) + i.to_bytes(2, "little")
        else:
            objs.append(p)
    return p

def op_unpack(data):
    objs = []
    def one(d):
        add = True; b = d[0]
        if b == 0x01: v, r, add = True, d[1:], False
        elif b == 0x02: v, r, add = False, d[1:], False
        elif b == 0x04: v, r, add = None, d[1:], False
        elif b == 0x05: v, r = uuid.UUID(bytes=d[1:17]), d[17:]
        elif 0x08 <= b <= 0x2F: v, r, add = b - 8, d[1:], False
        elif b == 0x35: v, r = struct.unpack("<f", d[1:5])[0], d[5:]
        elif b == 0x36: v, r = struct.unpack("<d", d[1:9])[0], d[9:]
        elif (b & 0xF0) == 0x30:
            n = 2 ** (b & 0xF); v, r = int.from_bytes(d[1:1 + n], "little"), d[1 + n:]
        elif 0x40 <= b <= 0x60: n = b - 0x40; v, r = d[1:1 + n].decode(), d[1 + n:]
        elif 0x61 <= b <= 0x64:
            ln = b & 0xF; n = int.from_bytes(d[1:1 + ln], "little"); v, r = d[1 + ln:1 + ln + n].decode(), d[1 + ln + n:]
        elif 0x70 <= b <= 0x90: n = b - 0x70; v, r = bytes(d[1:1 + n]), d[1 + n:]
        elif 0x91 <= b <= 0x94:
            ln = 1 << ((b & 0xF) - 1); n = int.from_bytes(d[1:1 + ln], "little"); v, r = bytes(d[1 + ln:1 + ln + n]), d[1 + ln + n:]
        elif (b & 0xF0) == 0xD0:
            c = b & 0xF; out = []; p = d[1:]
            if c == 0xF:
                while p[0] != 0x03: x, p = one(p); out.append(x)
                p = p[1:]
            else:
                for _ in range(c): x, p = one(p); out.append(x)
            v, r, add = out, p, False
        elif (b & 0xE0) == 0xE0:
            c = b & 0xF; out = {}; p = d[1:]
            if c == 0xF:
                while p[0] != 0x03: k, p = one(p); x, p = one(p); out[k] = x
                p = p[1:]
            else:
                for _ in range(c): k, p = one(p); x, p = one(p); out[k] = x
            v, r, add = out, p, False
        elif 0xA0 <= b <= 0xC0: v, r, add = objs[b - 0xA0], d[1:], False
        elif 0xC1 <= b <= 0xC4:
            ln = b - 0xC0; v, r, add = objs[int.from_bytes(d[1:1 + ln], "little")], d[1 + ln:], False
        else: raise TypeError(hex(b))
        if add and v not in objs: objs.append(v)
        return v, r
    v, rest = one(data)
    assert rest == b"", "trailing bytes after OPACK value"
    return v

def tlv_write(items):
    out = b""
    for t, v in items:
        if not v: out += bytes([t, 0])
        for i in range(0, len(v), 255):
            c = v[i:i + 255]; out += bytes([t, len(c)]) + c
    return out
def tlv_read(data):
    out = {}; i = 0
    while i + 1 < len(data) + 1 and i < len(data):
        t, n = data[i], data[i + 1]; out[t] = out.get(t, b"") + data[i + 2:i + 2 + n]; i += 2 + n
    return out

def jsonable(v):
    if isinstance(v, (bytes, bytearray)): return {"__bytes": bytes(v).hex()}
    if isinstance(v, uuid.UUID): return str(v)
    if isinstance(v, dict): return {str(k): jsonable(x) for k, x in v.items()}
    if isinstance(v, list): return [jsonable(x) for x in v]
    return v

class FakeATV:
    def __init__(self):
        self.pin = "1234"
        self.name_labels = ["Living Room 2.0", "_companion-link", "_tcp", "local"]
        self.host_labels = ["Living-Room", "local"]
        self.ltsk = Ed25519PrivateKey.generate(); self.ltpk = self.ltsk.public_key().public_bytes(**RAW)
        self.atv_id = str(uuid.uuid4()).upper().encode()
        self.clients = {}            # client id (bytes) -> ltpk
        self.log = []                # everything interesting, for the test to assert on
        self.nonce = "le12"; self.mdns = "full"; self.focus = True; self.power = 3; self.tid_shape = "nsuuid"
        self.apps = {"com.netflix.Netflix": "Netflix", "com.google.ios.youtube": "YouTube", "com.apple.TVSettings": "Settings",
                     "com.disney.disneyplus": "Disney+", "ca.bellmedia.crave": "Crave", "ca.cbc.gem": "CBC Gem",
                     "com.apple.TVWatchList": "TV", "com.apple.TVMusic": "Music", "com.example.long": "AirScreen - AirPlay & Cast & Miracast",
                     "com.amazon.aiv.AIVApp": "Prime Video", "com.example.a": "Alpha", "com.example.b": "Beta", "com.example.c": "Gamma",
                     "com.example.d": "Delta", "com.example.e": "Epsilon", "com.example.f": "Zeta", "com.example.g": "Zeta",
                     "com.apple.TVAppStore": "App Store"}
        self.session_uuid = uuid.uuid4().bytes
        self.conn = None; self.lock = threading.Lock(); self.mute = False; self.ignore = []
        self.tcp = None; self.bind_tcp()
        self.udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); self.udp.bind(("127.0.0.1", 0))
        self.ctl = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); self.ctl.bind(("127.0.0.1", 0))
        threading.Thread(target=self.mdns_loop, daemon=True).start()

    # ---- listeners ----
    def bind_tcp(self):
        if self.tcp:
            try: self.tcp.close()
            except OSError: pass
        s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 0)); s.listen(4)
        self.tcp = s; self.port = s.getsockname()[1]
        threading.Thread(target=self.accept_loop, args=(s,), daemon=True).start()

    def accept_loop(self, srv):
        while True:
            try: c, _ = srv.accept()
            except OSError: return
            threading.Thread(target=self.serve, args=(c,), daemon=True).start()

    # ---- mDNS responder (unicast) ----
    def mdns_loop(self):
        while True:
            data, addr = self.udp.recvfrom(4096)
            try: resp = self.mdns_answer(data)
            except Exception as e: self.log.append({"mdns_error": repr(e)}); continue
            if resp and self.mdns != "silent": self.udp.sendto(resp, addr)

    def mdns_answer(self, q):
        qd = struct.unpack(">H", q[4:6])[0]; pos = 12; questions = []
        for _ in range(qd):
            labels = []
            while q[pos]: n = q[pos]; labels.append(q[pos + 1:pos + 1 + n].decode()); pos += 1 + n
            pos += 1; qtype, qclass = struct.unpack(">HH", q[pos:pos + 4]); pos += 4
            questions.append((labels, qtype, qclass))
        self.log.append({"mdns_q": [[".".join(l), t, c] for l, t, c in questions]})
        out = bytearray(); offsets = {}
        def name(labels):
            b = b""
            for i in range(len(labels)):
                key = tuple(x.lower() for x in labels[i:])
                if key in offsets: return b + struct.pack(">H", 0xC000 | offsets[key])
                offsets[key] = 12 + len(out) + len(b)
                e = labels[i].encode(); b += bytes([len(e)]) + e
            return b + b"\x00"
        def rr(labels, rtype, rdata_fn):
            out.extend(name(labels)); out.extend(struct.pack(">HHIH", rtype, 0x8001, 120, 0)); lenpos = len(out) - 2
            start = len(out); out.extend(rdata_fn()); struct.pack_into(">H", out, lenpos, len(out) - start)
        svc = self.name_labels[1:]
        ptr = lambda: rr(svc, 12, lambda: name(self.name_labels))
        srv = lambda: rr(self.name_labels, 33, lambda: struct.pack(">HHH", 0, 0, self.port) + name(self.host_labels))
        txt = lambda: rr(self.name_labels, 16, lambda: b"\x0brpMd=AppleTV6,2")
        a = lambda: rr(self.host_labels, 1, lambda: bytes([127, 0, 0, 1]))
        an = 0; ar = 0
        low = lambda l: [x.lower() for x in l]
        for labels, qtype, _ in questions:
            if qtype == 12 and low(labels) == low(svc):
                if self.mdns == "proxy":   # also answers for another (sleeping) device, like a Bonjour sleep proxy
                    other = ["Bedroom"] + svc
                    rr(svc, 12, lambda: name(other)); an += 1
                    rr(other, 33, lambda: struct.pack(">HHH", 0, 0, 49999) + name(["Bedroom", "local"])); an += 1
                    rr(["Bedroom", "local"], 1, lambda: bytes([10, 9, 9, 9])); an += 1
                ptr(); an += 1
                if self.mdns in ("full", "proxy"): srv(); txt(); a(); ar += 3
                if self.mdns == "noa": srv(); ar += 1
            elif qtype == 33 and low(labels) == low(self.name_labels): srv(); an += 1
            elif qtype == 1 and low(labels) == low(self.host_labels) and self.mdns != "noa": a(); an += 1
        if an == 0: return None
        return struct.pack(">HHHHHH", 0, 0x8400, 0, an, 0, ar) + bytes(out)

    # ---- companion connection ----
    def serve(self, c):
        st = {"enc": None, "in": 0, "out": 0, "sock": c}
        with self.lock: self.conn = st
        self.log.append({"conn": "open"})
        buf = b""
        try:
            while True:
                d = c.recv(65536)
                if not d: break
                buf += d
                while len(buf) >= 4:
                    ln = int.from_bytes(buf[1:4], "big")
                    if len(buf) < 4 + ln: break
                    header, payload, buf = buf[:4], buf[4:4 + ln], buf[4 + ln:]
                    if st["enc"] and ln:
                        payload = ChaCha20Poly1305(st["enc"][0]).decrypt(self.nonce_bytes(st["in"]), payload, header); st["in"] += 1
                    self.frame(st, header[0], payload)
        except Exception as e:
            self.log.append({"conn_error": repr(e)})
        finally:
            self.log.append({"conn": "closed"})
            try: c.close()
            except OSError: pass

    def nonce_bytes(self, ctr):
        return ctr.to_bytes(12, "little") if self.nonce == "le12" else b"\x00" * 4 + ctr.to_bytes(8, "little")

    def send(self, st, ftype, payload):
        if st["enc"] and payload:
            header = bytes([ftype]) + (len(payload) + 16).to_bytes(3, "big")
            payload = ChaCha20Poly1305(st["enc"][1]).encrypt(self.nonce_bytes(st["out"]), payload, header); st["out"] += 1
        else:
            header = bytes([ftype]) + len(payload).to_bytes(3, "big")
        st["sock"].sendall(header + payload)

    def frame(self, st, ftype, payload):
        msg = op_unpack(payload)
        if ftype in (3, 4): return self.pair_setup(st, msg)
        if ftype in (5, 6): return self.pair_verify(st, msg)
        if ftype == 8:
            if not st["enc"]: self.log.append({"error": "E_OPACK before encryption"}); return
            return self.opack(st, msg)
        self.log.append({"frame": ftype})

    def auth_reply(self, st, ftype, items):
        self.send(st, ftype, op_pack({"_pd": tlv_write(items)}))

    def pair_setup(self, st, msg):
        t = tlv_read(msg["_pd"]); seq = t[6][0]
        self.log.append({"ps": seq, "pwTy": msg.get("_pwTy"), "x": msg.get("_x")})
        if seq == 1:
            assert t[0] == b"\x00"
            st["salt"] = os.urandom(16); st["b"] = int.from_bytes(os.urandom(32), "big")
            x = int.from_bytes(H(st["salt"], H(b"Pair-Setup:" + self.pin.encode())), "big")
            st["v"] = pow(G, x, N); st["k"] = int.from_bytes(H(ib(N), pad(G)), "big")
            st["B"] = (st["k"] * st["v"] + pow(G, st["b"], N)) % N
            self.auth_reply(st, 4, [(6, b"\x02"), (2, st["salt"]), (3, pad(st["B"]))])
        elif seq == 3:
            A = int.from_bytes(t[3], "big"); B = st["B"]
            u = int.from_bytes(H(pad(A), pad(B)), "big")
            S = pow(A * pow(st["v"], u, N) % N, st["b"], N)
            K = H(ib(S)); st["K"] = K
            hx = bytes(p ^ q for p, q in zip(H(ib(N)), H(ib(G))))
            M1 = H(hx, H(b"Pair-Setup"), st["salt"], ib(A), ib(B), K)
            if M1 != t[4]:
                self.log.append({"ps_result": "bad pin"})
                return self.auth_reply(st, 4, [(6, b"\x04"), (7, b"\x02")])
            self.auth_reply(st, 4, [(6, b"\x04"), (4, H(ib(A), M1, K))])
        elif seq == 5:
            K = st["K"]; key = hkdf("Pair-Setup-Encrypt-Salt", "Pair-Setup-Encrypt-Info", K)
            sub = tlv_read(ChaCha20Poly1305(key).decrypt(b"\x00" * 4 + b"PS-Msg05", t[5], None))
            cid, cpk, sig = sub[1], sub[3], sub[10]
            Ed25519PublicKey.from_public_bytes(cpk).verify(sig, hkdf("Pair-Setup-Controller-Sign-Salt", "Pair-Setup-Controller-Sign-Info", K) + cid + cpk)
            info = op_unpack(sub[17])
            self.clients[cid] = cpk
            self.log.append({"ps_result": "paired", "client": cid.decode(), "info": jsonable(info)})
            asig = self.ltsk.sign(hkdf("Pair-Setup-Accessory-Sign-Salt", "Pair-Setup-Accessory-Sign-Info", K) + self.atv_id + self.ltpk)
            enc = ChaCha20Poly1305(key).encrypt(b"\x00" * 4 + b"PS-Msg06", tlv_write([(1, self.atv_id), (3, self.ltpk), (10, asig)]), None)
            self.auth_reply(st, 4, [(6, b"\x06"), (5, enc)])

    def pair_verify(self, st, msg):
        t = tlv_read(msg["_pd"]); seq = t[6][0]
        if seq == 1:
            self.log.append({"pv": 1, "auTy": msg.get("_auTy"), "x": msg.get("_x")})
            st["cpub"] = t[3]; eph = X25519PrivateKey.generate(); st["spub"] = eph.public_key().public_bytes(**RAW)
            st["shared"] = eph.exchange(X25519PublicKey.from_public_bytes(t[3]))
            st["vkey"] = hkdf("Pair-Verify-Encrypt-Salt", "Pair-Verify-Encrypt-Info", st["shared"])
            sig = self.ltsk.sign(st["spub"] + self.atv_id + st["cpub"])
            enc = ChaCha20Poly1305(st["vkey"]).encrypt(b"\x00" * 4 + b"PV-Msg02", tlv_write([(1, self.atv_id), (10, sig)]), None)
            self.auth_reply(st, 6, [(6, b"\x02"), (3, st["spub"]), (5, enc)])
        elif seq == 3:
            try:
                sub = tlv_read(ChaCha20Poly1305(st["vkey"]).decrypt(b"\x00" * 4 + b"PV-Msg03", t[5], None))
                cpk = self.clients[sub[1]]
                Ed25519PublicKey.from_public_bytes(cpk).verify(sub[10], st["cpub"] + sub[1] + st["spub"])
            except Exception as e:
                self.log.append({"pv": "rejected", "why": repr(e)})
                return self.auth_reply(st, 6, [(6, b"\x04"), (7, b"\x02")])
            self.log.append({"pv": "ok"})
            self.auth_reply(st, 6, [(6, b"\x04")])
            st["enc"] = (hkdf("", "ClientEncrypt-main", st["shared"]), hkdf("", "ServerEncrypt-main", st["shared"]))

    def ti_data(self):
        U = plistlib.UID
        if self.tid_shape == "raw":
            objs = ["$null", self.session_uuid, "hello"]
            top = {"sessionUUID": U(1)}
        else:
            objs = ["$null", {"NS.uuidbytes": self.session_uuid, "$class": U(2)}, {"$classname": "NSUUID", "$classes": ["NSUUID", "NSObject"]},
                    {"docSt": U(4), "$class": U(5)}, {"contextBeforeInput": U(6)}, {"$classname": "RTIDocumentState", "$classes": ["RTIDocumentState", "NSObject"]},
                    "téxt so far \U0001F600", 3.5, True] + ["filler %d" % i for i in range(20)]
            top = {"sessionUUID": U(1), "documentState": U(3)}
        return plistlib.dumps({"$version": 100000, "$archiver": "RTIKeyedArchiver", "$top": top, "$objects": objs}, fmt=plistlib.FMT_BINARY)

    def opack(self, st, msg):
        i, t, c, x = msg.get("_i"), msg.get("_t"), msg.get("_c"), msg.get("_x")
        entry = {"rx": i, "t": t, "c": jsonable(c)}
        if i == "_tiC":
            p = plistlib.loads(c["_tiD"]); objs = p["$objects"]
            ops = objs[p["$top"]["textOperations"].data]; ko = objs[ops["keyboardOutput"].data]
            entry["ti"] = {"archiver": p["$archiver"], "uuid_ok": objs[ops["targetSessionUUID"].data]["NS.uuidbytes"] == self.session_uuid,
                           "ops_class": objs[ops["$class"].data]["$classname"], "ko_class": objs[ko["$class"].data]["$classname"],
                           "insert": objs[ko["insertionText"].data] if "insertionText" in ko else None,
                           "assert": objs[ops["textToAssert"].data] if "textToAssert" in ops else None, "tiV": c.get("_tiV")}
            entry["c"] = "(plist)"
        self.log.append(entry)
        if t != 2 or self.mute or i in self.ignore: return
        reply = {}
        if i == "_sessionStart": reply = {"_sid": 4242}
        elif i == "_tiStart": reply = {"_tiD": self.ti_data(), "_tiV": 1} if self.focus else {}
        elif i == "FetchAttentionState": reply = {"state": self.power}
        elif i == "FetchLaunchableApplicationsEvent": reply = dict(self.apps)
        elif i == "_launchApp" and c.get("_bundleID") == "does.not.exist":
            return self.send(st, 8, op_pack({"_em": "kLSApplicationNotFoundErr", "_ec": 10814, "_t": 3, "_x": x}))
        self.send(st, 8, op_pack({"_c": reply, "_t": 3, "_x": x}))

    def push_event(self, name, content):
        st = self.conn
        if st and st["enc"]: self.send(st, 8, op_pack({"_i": name, "_t": 1, "_c": content, "_x": 77}))

    # ---- test control channel ----
    def control(self):
        print(json.dumps({"tcp": self.port, "udp": self.udp.getsockname()[1], "ctl": self.ctl.getsockname()[1]}), flush=True)
        while True:
            data, addr = self.ctl.recvfrom(65536)
            cmd = data.decode().split(" ", 1); arg = cmd[1] if len(cmd) > 1 else ""
            out = "ok"
            try:
                if cmd[0] == "dump": out = json.dumps(self.log, ensure_ascii=False); self.log = []
                elif cmd[0] == "set": k, v = arg.split("=", 1); setattr(self, k, json.loads(v))
                elif cmd[0] == "drop":
                    try: self.conn["sock"].shutdown(socket.SHUT_RDWR)
                    except Exception: pass
                elif cmd[0] == "rebind":
                    try: self.conn["sock"].shutdown(socket.SHUT_RDWR)
                    except Exception: pass
                    self.bind_tcp(); out = str(self.port)
                elif cmd[0] == "event": n, v = arg.split(" ", 1); self.push_event(n, json.loads(v))
                elif cmd[0] == "creds":   # register a controller key pair made here; hand back pyatv-format credentials
                    k = Ed25519PrivateKey.generate(); cid = str(uuid.uuid4()).encode()
                    seed = k.private_bytes(ser.Encoding.Raw, ser.PrivateFormat.Raw, ser.NoEncryption())
                    if arg != "unregistered": self.clients[cid] = k.public_key().public_bytes(**RAW)
                    out = ":".join(b.hex() for b in (self.ltpk, seed, self.atv_id, cid))
                elif cmd[0] == "quit": self.ctl.sendto(b"bye", addr); os._exit(0)
            except Exception as e:
                out = "error " + repr(e)
            ob = out.encode()
            for i in range(0, max(len(ob), 1), 60000): self.ctl.sendto(ob[i:i + 60000], addr)
            self.ctl.sendto(b"\x00END", addr)

if __name__ == "__main__":
    FakeATV().control()
