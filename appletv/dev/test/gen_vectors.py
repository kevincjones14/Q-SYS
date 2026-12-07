# Reference values from Python's cryptography / hashlib / pow() for the Lua crypto to match
import os, hashlib, hmac, random
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives import serialization as ser
random.seed(7)
rb = lambda n: bytes(random.getrandbits(8) for _ in range(n))
raw = dict(encoding=ser.Encoding.Raw, format=ser.PublicFormat.Raw)
L = []
def q(b): return '"' + "".join("\\x%02x" % x for x in b) + '"'
# sha512 / hmac
sha=[]
for n in (0,1,3,111,112,127,128,129,300,1000):
    m=rb(n); sha.append((m,hashlib.sha512(m).digest()))
L.append("sha = {" + ",".join("{%s,%s}"%(q(m),q(d)) for m,d in sha) + "}")
hm=[]
for kn,mn in ((0,10),(20,50),(128,5),(200,77)):
    k=rb(kn); m=rb(mn); hm.append((k,m,hmac.new(k,m,hashlib.sha512).digest()))
L.append("hmac = {" + ",".join("{%s,%s,%s}"%(q(k),q(m),q(d)) for k,m,d in hm) + "}")
# aead
ae=[]
for pn,an in ((0,0),(1,4),(15,0),(16,7),(17,16),(63,3),(64,4),(65,4),(200,4),(511,4),(512,4),(513,4),(1500,4),(2048,4),(6000,4)):
    k=rb(32); n=rb(12); p=rb(pn); a=rb(an)
    ae.append((k,n,p,a,ChaCha20Poly1305(k).encrypt(n,p,a)))
L.append("aead = {" + ",".join("{%s,%s,%s,%s,%s}"%tuple(map(q,t)) for t in ae) + "}")
# x25519
xs=[]
for _ in range(4):
    a=rb(32); b=rb(32)
    A=X25519PrivateKey.from_private_bytes(a); B=X25519PrivateKey.from_private_bytes(b)
    xs.append((a, A.public_key().public_bytes(**raw), B.public_key().public_bytes(**raw), A.exchange(B.public_key())))
L.append("x25519 = {" + ",".join("{%s,%s,%s,%s}"%tuple(map(q,t)) for t in xs) + "}")
# ed25519
es=[]
for mn in (0,1,32,100,500):
    s=rb(32); m=rb(mn); k=Ed25519PrivateKey.from_private_bytes(s)
    es.append((s,k.public_key().public_bytes(**raw),m,k.sign(m)))
L.append("ed = {" + ",".join("{%s,%s,%s,%s}"%tuple(map(q,t)) for t in es) + "}")
# SRP (HAP flavour, written independently with Python ints; mirrors srptools/ADK conventions)
c = dict(l.split("=",1) for l in open("consts.txt").read().split("\n"))
N=int(c["N"],16); g=5
H=lambda *a: hashlib.sha512(b"".join(a)).digest()
ib=lambda v: v.to_bytes((v.bit_length()+7)//8,'big')
pad=lambda v: v.to_bytes(384,'big')
srp=[]
for pin in ("1234","0007","9999"):
    salt=rb(16); a=rb(32); b=int.from_bytes(rb(32),'big')
    x=int.from_bytes(H(salt,H(b"Pair-Setup:"+pin.encode())),'big')
    v=pow(g,x,N); k=int.from_bytes(H(ib(N),pad(g)),'big')
    B=(k*v+pow(g,b,N))%N
    ai=int.from_bytes(a,'big'); A=pow(g,ai,N)
    u=int.from_bytes(H(pad(A),pad(B)),'big')
    S=pow((B-k*v)%N, ai+u*x, N)
    S_srv=pow(A*pow(v,u,N)%N,b,N); assert S==S_srv
    K=H(ib(S))
    hx=bytes(p^q_ for p,q_ in zip(H(ib(N)),H(ib(g))))
    M1=H(hx,H(b"Pair-Setup"),salt,ib(A),ib(B),K)
    M2=H(ib(A),M1,K)
    srp.append((pin.encode(),salt,pad(B),a,pad(A),M1,M2,K))
L.append("srp = {" + ",".join("{%s,%s,%s,%s,%s,%s,%s,%s}"%tuple(map(q,t)) for t in srp) + "}")
open("test/vectors.lua","w").write("return {\n" + ",\n".join(L) + "\n}\n")
print("vectors written")
