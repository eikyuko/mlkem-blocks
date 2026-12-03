#!/usr/bin/env bash
# One-line run:  bash run_all.sh
# Checks the ML-KEM NTT core kit: reference self-test -> RTL vector tests (core, several configurations, then a sweep of all 12)
# -> APB test (Verilator and iverilog) -> control experiments (each must FAIL) -> lint. Prints a summary table.
# Tools: python3 (with numpy), iverilog (+vvp), verilator. The butterfly is used from ../rtl/mlkem_bfly_kred2.v (not copied).
# Exit code: 0 everything as expected / 1 a control experiment did not FAIL as expected / 2 a PASS-expected row failed
# (or a tool is missing). Work files go to _build/ (safe to delete). A plain rerun takes about 2 to 3 minutes on one machine.
set -u
cd "$(dirname "$0")"
export PYTHONDONTWRITEBYTECODE=1

for tool in python3 iverilog vvp verilator; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool"; exit 2; }
done
python3 -c "import numpy" 2>/dev/null || { echo "missing python module: numpy"; exit 2; }
[ -f ../rtl/mlkem_bfly_kred2.v ] || { echo "missing ../rtl/mlkem_bfly_kred2.v (this kit lives inside the butterfly kit)"; exit 2; }

mkdir -p _build
LOG=_build/log.txt
: > "$LOG"
ROWS=()
RC=0
K="python3 test/ntt_kit.py"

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

# kit <args...> - run the python driver, keep stderr in the log, print its last line
kit() {
  local out
  out=$($K "$@" 2>>"$LOG") || { echo "FAIL n=0 (driver error, see _build/log.txt)"; return; }
  echo "$out" | tail -1
}

echo "== 0. reference self-test (expected values against FIPS 203 Algorithms 9 to 12 and the schoolbook product)"
row "reference ntt_ref.py" PASS "$(kit ref)"

echo "== 1. RTL vector tests of the core: NTT INTT INTT_M BCM ACC CMUL and the program, 200 random cases + edge cases"
for cfg in "1 1 1" "2 1 0" "2 2 2"; do
  for rom in 0 1; do
    row "vectors (NBF LR PIPE)=($cfg) ROMCASE=$rom" PASS "$(kit vec $cfg $rom 200)"
  done
done

echo "== 1b. sweep of all 12 configurations (20 random cases each, ROMCASE=1): values and busy cycles"
for nbf in 1 2; do for lr in 1 2; do for pipe in 0 1 2; do
  row "sweep (NBF LR PIPE)=($nbf $lr $pipe)" PASS "$(kit vec $nbf $lr $pipe 1 20)"
done; done; done

echo "== 2. APB test: reset values, read back, W1C, PSLVERR, irq, rejected starts, reset, program NTT f, NTT g, BCM, INTT_M"
for cfg in "1 1 1" "2 1 0" "2 2 2"; do
  row "apb (NBF LR PIPE)=($cfg) ROMCASE=1 verilator" PASS "$(kit apb $cfg 1 verilator)"
  row "apb (NBF LR PIPE)=($cfg) ROMCASE=0 iverilog" PASS "$(kit apb $cfg 0 iverilog)"
done

echo "== 3. control experiments (each must FAIL)"
for cfg in "1 1 1" "2 1 0"; do
  row "control W1C bit does not clear ($cfg)" FAIL "$(kit ctrl W1C $cfg)"
  row "control cmd field at the wrong position ($cfg)" FAIL "$(kit ctrl CMDPOS $cfg)"
done

echo "== 4. lint (verilator -Wall with waivers, iverilog -Wall, ASCII, default_nettype, no timescale in RTL)"
WAIV="../lint_waivers.vlt rtl/lint_waivers.vlt"
RTLF="rtl/mlkem_ntt_apb.v rtl/mlkem_ntt_top.v rtl/mlkem_ntt_core.v rtl/mlkem_ntt_small.v rtl/mlkem_ntt_rom_case.v ../rtl/mlkem_bfly_kred2.v"
nwarn=0; nrun=0; msgs=""
for top in mlkem_ntt_apb mlkem_ntt_top; do
  for nbf in 1 2; do for lr in 1 2; do for pipe in 0 1 2; do for rom in 0 1; do
    # 12 configurations with the case ROM, plus the 3 test configurations with the $readmemh ROM
    if [ $rom = 0 ] && ! { [ $nbf$lr$pipe = 111 ] || [ $nbf$lr$pipe = 210 ] || [ $nbf$lr$pipe = 222 ]; }; then continue; fi
    l=$(verilator --lint-only -Wall --language 1364-2005 --top-module $top -GNBF=$nbf -GLR=$lr -GPIPE=$pipe -GROMCASE=$rom $WAIV $RTLF 2>&1)
    nrun=$((nrun+1))
    if [ -n "$l" ]; then nwarn=$((nwarn+1)); msgs="$msgs$l"$'\n'; fi
  done; done; done; done
done
if [ $nwarn = 0 ]; then row "lint verilator -Wall apb + top ($nrun runs)" PASS "PASS n=$nrun (0 warnings)"; else echo "$msgs" | head -20; row "lint verilator -Wall apb + top ($nrun runs)" PASS "FAIL n=$nwarn"; fi
w=$(iverilog -g2005 -Wall -s mlkem_ntt_top -o /dev/null $RTLF 2>&1)
if [ -z "$w" ]; then row "lint iverilog -g2005 -Wall mlkem_ntt_top" PASS "PASS n=0 (0 warnings)"; else echo "$w"; row "lint iverilog -g2005 -Wall mlkem_ntt_top" PASS "FAIL n=1"; fi
bad=0
for f in rtl/mlkem_ntt_*.v; do
  if LC_ALL=C grep -qP '[^\x00-\x7F]' "$f"; then echo "non-ASCII: $f"; bad=1; fi
  if ! grep -q '`default_nettype none' "$f"; then echo "no default_nettype none: $f"; bad=1; fi
  if grep -q '`timescale' "$f"; then echo "timescale in RTL: $f"; bad=1; fi
done
if LC_ALL=C grep -qP '[^\x00-\x7F]' README.md; then echo "non-ASCII: README.md"; bad=1; fi
if [ $bad = 0 ]; then row "header rules (ASCII, default_nettype none, no timescale)" PASS "PASS n=1"; else row "header rules (ASCII, default_nettype none, no timescale)" PASS "FAIL n=1"; fi
# an unsupported parameter value must stop elaboration
if verilator --lint-only --language 1364-2005 --top-module mlkem_ntt_apb -GNSLOT=3 $WAIV $RTLF >/dev/null 2>&1; then
  row "NSLOT=3 refused (apb)" FAIL "PASS n=1 (did not stop)"; else row "NSLOT=3 refused (apb)" FAIL "FAIL n=1 (stopped)"; fi

echo
echo "================ summary ================"
printf '%-58s | %-34s | %s\n' "test" "result" "count / note"
printf '%-58s-+-%-34s-+-%s\n' "----------------------------------------------------------" "----------------------------------" "------"
for r in "${ROWS[@]}"; do
  IFS='|' read -r a b c <<<"$r"
  printf '%-58s | %-34s | %s\n' "$a" "$b" "$c"
done
echo "exit code: $RC (0 all as expected / 1 a control did not FAIL / 2 a PASS-expected row failed)"
exit $RC
