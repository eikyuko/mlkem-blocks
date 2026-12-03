#!/usr/bin/env python3
"""Per-stage exhaustive check (Verilator).
Usage: exh.py DIR <tag> pre|st1|st2 [--file <v file>]
  DIR holds mlkem_bfly_<tag>.v and info_<tag>.json (made by gen_rtl.py); scratch work goes to DIR/_exh/.
Last output line: PASS n=<count> / FAIL n=<bad count> ...  (run_all.sh reads it; the exit code is always 0)
pre : all (mode,u,v)  -> a = mode ? (v-u) mod q : v
st1 : all (a,wr), q^2 -> S == a*wr*c (mod q) and lo <= S <= hi
st2 : mode=0: all (u, S in [lo,hi]) (v random); mode=1: all (u, S) (v taken from u,S) + all (u,v) x S in {lo,hi,middle}
"""
import json, os, shutil, subprocess, sys

sys.dont_write_bytecode = True
Q = 3329

TB = {
"pre": r"""
#include "V%(top)s.h"
#include <cstdio>
#include <cstdint>
int main(){ V%(top)s* d=new V%(top)s; const uint32_t q=3329; uint64_t bad=0,n=0;
 for(uint32_t m=0;m<2;m++) for(uint32_t u=0;u<q;u++) for(uint32_t v=0;v<q;v++){
   d->mode=m; d->u=u; d->v=v; d->eval(); uint32_t want = m ? (v+q-u)%%q : v; n++; if(d->a!=want) bad++; }
 printf("%%s n=%%llu bad=%%llu\n", bad?"FAIL":"PASS", (unsigned long long)(bad?bad:n), (unsigned long long)bad); return 0; }
""",
"st1": r"""
#include "V%(top)s.h"
#include <cstdio>
#include <cstdint>
int main(){ V%(top)s* d=new V%(top)s; const uint32_t q=3329; uint64_t bm=0,br=0,n=0; uint32_t smin=~0u,smax=0;
 for(uint32_t a=0;a<q;a++) for(uint32_t w=0;w<q;w++){ d->a=a; d->wr=w; d->eval(); uint32_t S=d->S;
   if((uint64_t)S%%q != ((uint64_t)a*w*%(c)du)%%q) bm++; if(S<%(lo)du||S>%(hi)du) br++; if(S<smin) smin=S; if(S>smax) smax=S; n++; }
 printf("%%s n=%%llu bad_mod=%%llu bad_range=%%llu Smin=%%u Smax=%%u\n", (bm||br)?"FAIL":"PASS", (unsigned long long)((bm||br)?(bm+br):n),
        (unsigned long long)bm,(unsigned long long)br,smin,smax); return 0; }
""",
"st2": r"""
#include "V%(top)s.h"
#include <cstdio>
#include <cstdint>
int main(){ V%(top)s* d=new V%(top)s; const uint32_t q=3329; uint64_t bad=0,n=0; uint64_t s=88172645463325252ull;
 auto rnd=[&](){ s^=s<<13; s^=s>>7; s^=s<<17; return (uint32_t)(s%%q); };
 for(uint32_t m=0;m<2;m++) for(uint32_t u=0;u<q;u++) for(uint32_t S=%(lo)du;S<=%(hi)du;S++){
   uint32_t v = m ? (u*7u+S*13u)%%q : rnd();
   d->mode=m; d->u=u; d->v=v; d->S=S; d->eval(); uint32_t mS=S%%q, ex, ey;
   if(m){ ex=(u+v)%%q; ey=mS; } else { ex=(u+mS)%%q; ey=(u+q-mS)%%q; }
   n++; if(d->x!=ex||d->y!=ey) bad++; }
 uint32_t Ss[3]={%(lo)du,%(hi)du,(%(lo)du+%(hi)du)/2};
 for(int k=0;k<3;k++) for(uint32_t u=0;u<q;u++) for(uint32_t v=0;v<q;v++){
   d->mode=1; d->u=u; d->v=v; d->S=Ss[k]; d->eval(); n++; if(d->x!=(u+v)%%q || d->y!=Ss[k]%%q) bad++; }
 printf("%%s n=%%llu bad=%%llu\n", bad?"FAIL":"PASS", (unsigned long long)(bad?bad:n), (unsigned long long)bad); return 0; }
""",
}


def main():
    base = os.path.abspath(sys.argv[1])
    tag, stage = sys.argv[2], sys.argv[3]
    f = os.path.join(base, f"mlkem_bfly_{tag}.v")
    if "--file" in sys.argv:
        f = os.path.abspath(sys.argv[sys.argv.index("--file") + 1])
    info = json.load(open(os.path.join(base, f"info_{tag}.json")))
    top = f"mlkem_bfly_{tag}_{stage}"
    d = os.path.join(base, "_exh", f"{tag}_{stage}" + ("_ctrl" if "--file" in sys.argv else ""))
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    open(os.path.join(d, "tb.cpp"), "w").write(TB[stage] % dict(top=top, c=info["c"], lo=info["lo"], hi=info["hi"]))
    r = subprocess.run(["nice", "-n", "10", "verilator", "--cc", "-Wno-fatal", "-O1", "--top-module", top, "--exe", "tb.cpp", "--build",
                        "-j", "1", "-Mdir", "obj", f], cwd=d, capture_output=True, text=True)
    if r.returncode != 0:
        print("BUILD_FAIL " + (r.stdout + r.stderr)[-400:].replace("\n", " "))
        return
    r = subprocess.run(["nice", "-n", "10", "obj/V" + top], cwd=d, capture_output=True, text=True)
    out = r.stdout.strip().splitlines()
    print(out[-1] if out else "RUN_FAIL")
    shutil.rmtree(d, ignore_errors=True)


if __name__ == "__main__":
    main()
