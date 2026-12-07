import re, sys, glob
c = dict(l.split("=",1) for l in open("consts.txt").read().split("\n"))
K = c["K"].split(",")
klines = ",\n    ".join(", ".join(K[i:i+4]) for i in range(0,80,4))
def wrap(h, n=96):
    return '"\n    .. "'.join(h[i:i+n] for i in range(0,len(h),n))
parts = sorted(glob.glob("src/part*.lua"))
src = "".join(open(p).read() for p in parts)
src = src.replace("@@K512@@", "\n    "+klines+"\n  ")
src = src.replace("@@SRPN@@", wrap(c["N"])).replace("@@SRPR2@@", wrap(c["R2_30"])).replace("@@SRPKR@@", wrap(c["KR_30"])).replace("@@N0INV@@", c["n0inv30"])
def mmrows():
    N=int(c["N"],16); M=(1<<30)-1
    limbs=[(N>>(30*i))&M for i in range(103)]
    assert c["n0inv30"]=="0x1" and limbs[0]==M
    L=["  local function mmRows(a, b, t, first, last)"]
    for k in range(0,104,8):
        idx=list(range(k+1,min(k+9,105)))
        L.append("    local "+", ".join(f"t{i}" for i in idx)+" = "+", ".join(f"t[{i}]" for i in idx))
    L.append("    local ai, m, v, c")
    L.append("    for i = first, last do")
    L.append("      ai = a[i]")
    L.append("      v = t1 + ai * b[1]")
    L.append("      m = v & 0x3fffffff")
    L.append("      v = v + m * 0x3fffffff")
    L.append("      c = v >> 30")
    for j in range(2,104):
        L.append(f"      v = t{j} + ai * b[{j}] + m * 0x{limbs[j-1]:08x} + c; t{j-1} = v & 0x3fffffff; c = v >> 30")
    L.append("      v = t104 + c; t103 = v & 0x3fffffff; t104 = v >> 30")
    L.append("    end")
    for k in range(0,104,8):
        idx=list(range(k+1,min(k+9,105)))
        L.append("    "+"; ".join(f"t[{i}] = t{i}" for i in idx))
    L.append("  end")
    return "\n".join(L)
src = src.replace("@@MMROWS@@", mmrows())
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
src = src.replace("@@AEADKAT@@", ChaCha20Poly1305(b"\x01"*32).encrypt(b"\x02"*12, b"Q-SYS", b"hdr").hex())
assert "@@" not in src, re.findall(r"@@\w+@@", src)
out = sys.argv[1] if len(sys.argv)>1 else "../AppleTV_Companion_TextController.lua"
open(out,"w").write(src)
print("built", out, len(src.splitlines()), "lines from", len(parts), "parts")
