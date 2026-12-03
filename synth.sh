#!/usr/bin/env bash
# Optional synthesis step (not part of run_all.sh):  bash synth.sh [PIPE]
# Runs a technology-independent yosys synthesis of each shipped form (PIPE=0 by default) and prints the generic cell count.
# If LIBERTY=/path/to/sky130_fd_sc_hd__tt_025C_1v80.lib is set, ABC maps to that library and the area is printed too.
# yosys is taken from $YOSYS, else `yosys`, else `yowasp-yosys`. Without any of them the script says so and exits 0.
# The numbers are ABC estimates without wiring - not place and route.
set -u
cd "$(dirname "$0")"
PIPE="${1:-0}"
Y="${YOSYS:-}"
[ -z "$Y" ] && command -v yosys >/dev/null 2>&1 && Y=yosys
[ -z "$Y" ] && command -v yowasp-yosys >/dev/null 2>&1 && Y=yowasp-yosys
if [ -z "$Y" ]; then echo "no yosys / yowasp-yosys found; skipping synthesis"; exit 0; fi
mkdir -p _build/synth
for t in barC1 kred2 mont16 barC1_sep; do
  f="rtl/mlkem_bfly_$t.v"
  if [ -n "${LIBERTY:-}" ]; then
    script="read_verilog $f; hierarchy -top mlkem_bfly_$t -chparam PIPE $PIPE; synth -flatten -top mlkem_bfly_$t; dfflibmap -liberty $LIBERTY; abc -liberty $LIBERTY; opt_clean; tee -o _build/synth/$t.stat stat -liberty $LIBERTY"
  else
    script="read_verilog $f; hierarchy -top mlkem_bfly_$t -chparam PIPE $PIPE; synth -flatten -top mlkem_bfly_$t; tee -o _build/synth/$t.stat stat"
  fi
  if "$Y" -q -p "$script" >_build/synth/$t.log 2>&1; then
    echo "== $t (PIPE=$PIPE)"; grep -E 'Number of cells|cells$|Chip area' _build/synth/$t.stat | head -3
  else
    echo "== $t: synthesis failed (see _build/synth/$t.log)"
  fi
done
