#!/usr/bin/env bash
# One-line run:  bash run_all.sh
# reference model self-test -> vectors -> generate RTL (byte compare with the shipped rtl/) -> syntax / lint
# -> per-stage exhaustive -> flat vectors (CT, GS; PIPE 0 1 2) -> 256-point NTT / inverse NTT -> control experiments -> summary table.
# Tools: python3 (with numpy), iverilog (+vvp), verilator.  yosys is used for an extra syntax check only if it is installed.
# Exit code: 0 everything as expected / 1 a control experiment did not FAIL as expected / 2 a PASS-expected row failed
# (or a tool is missing, or generation failed).
# Work files go to _build/ (about 20 MB of vectors; safe to delete).
set -u
cd "$(dirname "$0")"
export PYTHONDONTWRITEBYTECODE=1

for tool in python3 iverilog vvp verilator; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool"; exit 2; }
done
python3 -c "import numpy" 2>/dev/null || { echo "missing python module: numpy"; exit 2; }

mkdir -p _build
LOG=_build/log.txt
: > "$LOG"
G=_build/gen          # freshly generated files
VD=_build/vec         # reference vectors
ROWS=()
RC=0

bump() { # $1 = 2 (PASS expected but not seen) | 1 (control not caught)
  if [ "$1" = 2 ]; then RC=2; elif [ $RC -eq 0 ]; then RC=1; fi
}

# row <name> <expected PASS|FAIL> <result line>  - the first word of the result line must be PASS or FAIL
row() {
  local name="$1" expect="$2" line="$3"
  local verdict="${line%% *}" ok="as expected"
  case "$verdict" in PASS|FAIL) ;; *) verdict="ERROR($line)" ;; esac
  if [ "$verdict" != "$expect" ]; then
    ok="MISMATCH (expected $expect)"
    if [ "$expect" = FAIL ]; then bump 1; else bump 2; fi
  fi
  ROWS+=("$name|$verdict - $ok|${line#* }")
  echo "[$name] $line"
}

# vsim <DUT module> <vector file> <MODE> <PIPE> <files...> - last PASS/FAIL line of tb_bfly
vsim() {
  local dut="$1" vec="$2" mode="$3" pipe="$4"; shift 4
  iverilog -g2005 -DDUT="$dut" -DVEC=\""$vec"\" -Ptb_bfly.MODE="$mode" -Ptb_bfly.PIPE="$pipe" -o _build/t.vvp tb/tb_bfly.v "$@" >>"$LOG" 2>&1 \
    || { echo "COMPILE_FAIL"; return; }
  vvp -n _build/t.vvp 2>&1 | tee -a "$LOG" | grep -E '^(PASS|FAIL) n=' | tail -1
}
# nsim <DUT> <zeta file> <INV> <PIPE> <BAD_I> <files...>
nsim() {
  local dut="$1" zet="$2" inv="$3" pipe="$4" badi="$5"; shift 5
  local pin="$VD/ntt_in.hex" pout="$VD/ntt_out.hex"
  if [ "$inv" = 1 ]; then pin="$VD/intt_in.hex"; pout="$VD/intt_out.hex"; fi
  iverilog -g2005 -DDUT="$dut" -DZET=\""$zet"\" -DPIN=\""$pin"\" -DPOUT=\""$pout"\" -Ptb_ntt.INV="$inv" -Ptb_ntt.PIPE="$pipe" -Ptb_ntt.BAD_I="$badi" \
    -o _build/t2.vvp tb/tb_ntt.v "$@" >>"$LOG" 2>&1 \
    || { echo "COMPILE_FAIL"; return; }
  vvp -n _build/t2.vvp 2>&1 | tee -a "$LOG" | grep -E '^(PASS|FAIL) n=' | tail -1
}

echo "== 0. reference model self-test (FIPS 203 Alg 9/10 vs Appendix A, Alg 11/12 vs schoolbook)"
if python3 ref/test_ref.py >>"$LOG" 2>&1; then row "reference model test_ref.py" PASS "PASS n=3"; else row "reference model test_ref.py" PASS "FAIL n=3 (see _build/log.txt)"; fi

echo "== 1. vectors and RTL generation"
if ! python3 vec/gen_vec.py "$VD" >>"$LOG" 2>&1; then echo "vector generation failed"; exit 2; fi
if ! python3 gen_rtl.py --vec "$VD" --out "$G"; then echo "RTL generation failed"; exit 2; fi
MULS=$(tr "\n" " " < "$G/tags.txt")
for t in $MULS; do
  bad=0
  for f in "mlkem_bfly_$t.v" "zetas_$t.hex"; do
    cmp -s "$G/$f" "rtl/$f" || { bad=1; echo "differs from shipped rtl/: $f"; }
  done
  if [ $bad = 0 ]; then row "generated == shipped rtl/ $t" PASS "PASS n=2 (byte compare .v + zetas)"; else row "generated == shipped rtl/ $t" PASS "FAIL n=1"; fi
done

echo "== 2. syntax (iverilog -g2005 -Wall; yosys read_verilog if installed; any warning is a FAIL)"
for t in $MULS; do
  f="$G/mlkem_bfly_$t.v"
  w1=$(iverilog -g2005 -Wall -o /dev/null "$f" 2>&1)
  w2=""
  if command -v yosys >/dev/null 2>&1; then
    w2=$(yosys -p "read_verilog $f; hierarchy -check -top mlkem_bfly_$t" 2>&1 | grep -iE 'warning|error')
  fi
  if [ -z "$w1$w2" ]; then row "syntax $t" PASS "PASS n=0 (0 warnings)"; else echo "$w1 $w2"; row "syntax $t" PASS "FAIL n=1 $w1 $w2"; fi
done

echo "== 2b. lint with waivers (PIPE 0 1 2) - ASCII - no timescale - PIPE=3 stops elaboration"
for t in $MULS; do
  f="$G/mlkem_bfly_$t.v"
  l=""
  for p in 0 1 2; do l="$l$(verilator --lint-only -Wall --language 1364-2005 -GPIPE=$p lint_waivers.vlt $f 2>&1)"; done
  if [ -z "$l" ]; then row "lint $t (PIPE 0 1 2)" PASS "PASS n=0 (0 warnings)"; else echo "$l"; row "lint $t (PIPE 0 1 2)" PASS "FAIL n=1 lint"; fi
  if LC_ALL=C grep -qP '[^\x00-\x7F]' "$f" || grep -q '`timescale 1' "$f"; then row "header $t ASCII, no timescale" PASS "FAIL n=1"; else row "header $t ASCII, no timescale" PASS "PASS n=1"; fi
  if iverilog -g2005 -Pmlkem_bfly_$t.PIPE=3 -o /dev/null "$f" >/dev/null 2>&1; then row "PIPE=3 refused $t iverilog" FAIL "PASS n=1 (did not stop)"; else row "PIPE=3 refused $t iverilog" FAIL "FAIL n=1 (stopped)"; fi
  if command -v yosys >/dev/null 2>&1; then
    if yosys -p "read_verilog $f; hierarchy -check -top mlkem_bfly_$t -chparam PIPE 3" >/dev/null 2>&1; then row "PIPE=3 refused $t yosys" FAIL "PASS n=1 (did not stop)"; else row "PIPE=3 refused $t yosys" FAIL "FAIL n=1 (stopped)"; fi
  fi
done

echo "== 3. per-stage exhaustive (Verilator)"
for t in $MULS; do
  for s in pre st1 st2; do
    row "exhaustive $t $s" PASS "$(python3 check/exh.py $G $t $s)"
  done
done

echo "== 4. flat vectors (CT, GS; PIPE 0 1 2) and 256-point NTT / inverse NTT"
for t in $MULS; do
  for p in 0 1 2; do
    row "flat $t CT PIPE=$p" PASS "$(vsim mlkem_bfly_$t $G/vec/${t}_ct.hex 0 $p $G/mlkem_bfly_$t.v)"
    row "flat $t GS PIPE=$p" PASS "$(vsim mlkem_bfly_$t $G/vec/${t}_gs.hex 1 $p $G/mlkem_bfly_$t.v)"
    row "NTT  $t PIPE=$p"    PASS "$(nsim mlkem_bfly_$t $G/zetas_$t.hex 0 $p 0 $G/mlkem_bfly_$t.v)"
    row "iNTT $t PIPE=$p"    PASS "$(nsim mlkem_bfly_$t $G/zetas_$t.hex 1 $p 0 $G/mlkem_bfly_$t.v)"
  done
done

echo "== 5. control experiments (each must FAIL)"
for t in $MULS; do
  row "control(a) $t st1 wrong constant -> exhaustive" FAIL "$(python3 check/exh.py $G $t st1 --file $G/ctrl/${t}_st1_badconst.v)"
  for p in 0 1 2; do
    row "control(b) $t GS u,v swapped PIPE=$p" FAIL "$(vsim mlkem_bfly_${t}_swapuv $G/vec/${t}_gs.hex 1 $p $G/mlkem_bfly_$t.v $G/ctrl/${t}_swapuv.v)"
  done
done
row "control NTT barC1 zeta i=1 wrong"    FAIL "$(nsim mlkem_bfly_barC1 $G/zetas_barC1.hex 0 0 1 $G/mlkem_bfly_barC1.v)"
row "control iNTT barC1 zeta i=64 wrong" FAIL "$(nsim mlkem_bfly_barC1 $G/zetas_barC1.hex 1 0 64 $G/mlkem_bfly_barC1.v)"

echo
echo "================ summary ================"
printf '%-52s | %-34s | %s\n' "test" "result" "count / note"
printf '%-52s-+-%-34s-+-%s\n' "----------------------------------------------------" "----------------------------------" "------"
for r in "${ROWS[@]}"; do
  IFS='|' read -r a b c <<<"$r"
  printf '%-52s | %-34s | %s\n' "$a" "$b" "$c"
done
echo "exit code: $RC (0 all as expected / 1 a control did not FAIL / 2 a PASS-expected row failed)"
exit $RC
