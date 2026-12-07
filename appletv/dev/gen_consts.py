# Derive constants from first principles (no network): SHA-512 K, Ed25519 params, RFC 3526/5054 3072-bit prime
import math, random
from fractions import Fraction

def primes(n):
    out=[];c=2
    while len(out)<n:
        if all(c%p for p in out if p*p<=c): out.append(c)
        c+=1
    return out
def icbrt(n):
    x=int(round(n**(1/3)))
    while x**3>n: x-=1
    while (x+1)**3<=n: x+=1
    return x
def isqrt(n): return math.isqrt(n)
K=[icbrt(p<<(64*3)) & ((1<<64)-1) for p in primes(80)]
H0=[isqrt(p<<128) & ((1<<64)-1) for p in primes(8)]
# sanity vs hashlib
import hashlib
print("K0", hex(K[0]), "K79", hex(K[79]), "H0", hex(H0[0]))

p=2**255-19
def inv(x): return pow(x,p-2,p)
d=(-121665*inv(121666))%p
d2=(2*d)%p
I=pow(2,(p-1)//4,p)
By=(4*inv(5))%p
def xrecover(y):
    xx=(y*y-1)*inv(d*y*y+1)
    x=pow(xx,(p+3)//8,p)
    if (x*x-xx)%p!=0: x=(x*I)%p
    if x%2!=0: x=p-x
    return x
Bx=xrecover(By)
le=lambda v:v.to_bytes(32,'little').hex()
print("D",le(d)); print("D2",le(d2)); print("X",le(Bx)); print("Y",le(By)); print("I",le(I))

# pi via Machin with big ints
def arctan_inv(x, bits):
    one=1<<bits; total=0; term=one//x; n=1; sign=1; x2=x*x
    while term:
        total+=sign*(term//n); term//=x2; n+=2; sign=-sign
    return total
bits=3200
pi=4*(4*arctan_inv(5,bits)-arctan_inv(239,bits))
pi2942=pi>>(bits-2942)
N=2**3072-2**3008-1+2**64*(pi2942+1690314)
h=format(N,'X')
print("N bits",N.bit_length(), h[:48], h[-40:])
def mr(n,k=12):
    if n%2==0: return False
    r,s=0,n-1
    while s%2==0: r+=1; s//=2
    for _ in range(k):
        a=random.randrange(2,n-2); x=pow(a,s,n)
        if x in(1,n-1): continue
        for _ in range(r-1):
            x=pow(x,2,n)
            if x==n-1: break
        else: return False
    return True
print("N prime",mr(N),"safe",mr((N-1)//2))
R=1<<3072
R2=(R*R)%N
n0inv=(-pow(N,-1,1<<24))%(1<<24)
open("consts.txt","w").write("\n".join([
 "K="+",".join("0x%016x"%k for k in K),
 "H0="+",".join("0x%016x"%k for k in H0),
 "D="+le(d),"D2="+le(d2),"X="+le(Bx),"Y="+le(By),"I="+le(I),
 "N="+h,"R2="+format(R2,'0768X'),"n0inv=0x%06x"%n0inv]))
print("n0inv",hex(n0inv), "R2 len", len(format(R2,'0768X')))
