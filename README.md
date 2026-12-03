License: Apache-2.0 (see LICENSE and NOTICE)

# mlkem_bfly - combined CT / GS butterfly for the ML-KEM (FIPS 203) NTT, with a self-contained reproduction kit

One module per multiplier form that does both butterflies of the ML-KEM number-theoretic transform
(q = 3329) with one multiplier: the Cooley-Tukey butterfly of the forward NTT and the Gentleman-Sande
butterfly of the inverse NTT. Plain Verilog-2005, no vendor primitives, ASCII only.

Forms shipped (one file each in `rtl/`):

| module | multiplier reduction | c (see wr below) |
|---|---|---|
| `mlkem_bfly_barC1` | Barrett-style reduction with at most one parallel correction, fused with the add / subtract | 1 |
| `mlkem_bfly_kred2` | two K-RED rounds (Longa-Naehrig style), fused with the add / subtract | 169 |
| `mlkem_bfly_mont16` | Montgomery reduction with R = 2^16, fused with the add / subtract | 169 (= 2^-16 mod q) |
| `mlkem_bfly_barC1_sep` | baseline for comparison only: fully reduced product, then a separate modular add / subtract | 1 |

(A patented folding variant is omitted from this kit on purpose.)

## Ports and meaning

```
module mlkem_bfly_<form> #(parameter PIPE = 0) (
  input clk, input rst_n,           // used only when PIPE >= 1
  input mode,                       // 0 = CT (forward NTT), 1 = GS (inverse NTT)
  input [11:0] u, v,                // data, each in [0, 3329)
  input [11:0] wr,                  // twiddle ROM value, in [0, 3329)
  output [11:0] x, y);              // results, exactly in [0, 3329)
```

With `zeta = zetas[i]` (FIPS 203 Appendix A order):

- `mode = 0`, Algorithm 9 lines 8-10 (`u = f[j]`, `v = f[j+len]`):
  `x = (u + zeta*v) mod q`, `y = (u - zeta*v) mod q`.
- `mode = 1`, Algorithm 10 lines 8-10 (`u = f[j]`, `v = f[j+len]`):
  `x = (u + v) mod q`, `y = zeta*(v - u) mod q`.
- The final multiplication by 128^-1 = 3303 of Algorithm 10 is outside the butterfly (do it elsewhere).

### Twiddle value

The multiplier front end leaves a constant factor c in its result, so the ROM stores a pre-scaled value:

```
wr = zeta * c^-1 mod q          (c = 1: wr = zeta;  c = 169 for kred2 and mont16)
```

`rtl/zetas_<form>.hex` holds the 128 ROM words (3 hex digits per line, line k = `zetas[k] * c^-1 mod q`).
The same `wr` is used in both modes.

### Input range

`u`, `v`, `wr` must be in [0, q). An input outside that range gives an undefined result.
The module is exact (x, y in [0, q)) on all valid inputs; this is shown by the exhaustive stage checks below.

### Latency, reset, throughput

| PIPE | registers | latency |
|---|---|---|
| 0 | none (combinational) | 0 clocks |
| 1 | one register stage after the multiplier reduction | 1 clock |
| 2 | two register stages: after the raw product and after the reduction | 2 clocks |

- Throughput is one butterfly per clock; there is no valid signal (the caller tracks the latency).
- Reset is synchronous and active low (`rst_n = 0` clears the data registers to 0). `clk` and `rst_n` are present but unused for PIPE = 0.
  After reset is released, the first PIPE outputs come from the cleared registers (for example the first clock
  of PIPE = 2 outputs x = y = 0), so ignore outputs until PIPE clocks after the first real input.
- There are no registers at the inputs or at the outputs: the path from `u, v, wr` to the first register and from the last register to `x, y` are combinational paths in the caller's timing budget.
- PIPE other than 0, 1 or 2 stops elaboration (a module that does not exist is instantiated); this is tested.

### Not included

The multiplication by 128^-1 = 3303 of the inverse NTT is outside the butterfly (see above). There is no ROM,
address generator or control logic; the files here are the arithmetic core only.

## Run it

Tools: `python3` (with `numpy`), `iverilog` (with `vvp`), `verilator`. `yosys` is used for an extra syntax check only when installed.

```
bash run_all.sh
```

It runs, in order: reference-model self-test, vector generation, RTL generation (and a byte compare with the shipped
`rtl/`), syntax and lint checks, per-stage exhaustive checks (Verilator), flat vector tests (CT and GS, PIPE 0/1/2),
256-point NTT and inverse NTT against the reference model (PIPE 0/1/2), control experiments, and prints a summary table.
Exit code 0 means every row came out as expected; 1 means a control experiment did not fail as it should;
2 means a row that should pass did not (or a tool is missing). Work files go to `_build/` (about 20 MB, safe to delete).
Expect a few minutes on one core.

Expected end of the output: every row ends in `as expected` and the last line is
`exit code: 0 (0 all as expected / 1 a control did not FAIL / 2 a PASS-expected row failed)`.

Optional synthesis (not part of `run_all.sh`): `bash synth.sh [PIPE]` runs a yosys synthesis of each form and prints the
cell count; with `LIBERTY=<path to a liberty file>` it maps with ABC to that library and prints the area.

## What is checked

| step | what |
|---|---|
| reference model | `ref/mlkem_ntt.py`: Algorithms 9-12; `ref/fips203_appendixA.txt` is the Appendix A zeta / gamma table (transcribed from the NIST text) |
| per-stage exhaustive | `check/exh.py`: pre stage over all (mode, u, v); multiplier stage over all (a, wr) pairs (q^2); add / subtract stage over all (u, S) in both modes, plus all (u, v) with S at the range ends and the middle |
| flat vectors | `tb/tb_bfly.v`: 100064 butterflies in CT mode and in GS mode, one per clock, output compared PIPE clocks later; reset behaviour for PIPE > 0 |
| NTT / inverse NTT | `tb/tb_ntt.v`: 100 random polynomials each, the butterfly driven in the order of Algorithms 9 and 10, compared with `ref/mlkem_ntt.py` |
| control experiments | a wrong constant in the reduction (exhaustive check must FAIL); u and v swapped on the GS path (flat test must FAIL); one wrong zeta in the NTT and in the inverse NTT (must FAIL) |
| lint | Verilator `-Wall` with `lint_waivers.vlt` (every waiver is explained in the file), ASCII only, no timescale directive, PIPE = 3 refused |

`rtl/` holds the generated files; `gen_rtl.py` + `bflylib.py` regenerate them (the run compares byte by byte).

## Results

What this kit shows, and what you can rerun yourself:

- Function: every shipped form is exact on all valid inputs (per-stage exhaustive checks), passes the flat vector
  tests in both modes for PIPE = 0, 1, 2, and computes the 256-point NTT and inverse NTT bit-exactly against the
  reference model. Every control experiment fails as it should. `bash run_all.sh` reproduces all of this.
- Area (estimate only): `synth.sh` with `LIBERTY` set runs yosys' default `synth` and then `abc -liberty`.
  There is no delay target, no wiring and no place and route. On 2026-12-03 it gave, with yosys 0.33, PIPE = 0,
  `sky130_fd_sc_hd__tt_025C_1v80.lib`, one run:

| form | chip area um^2 (yosys 0.33, default flow) |
|---|---:|
| `kred2` | 10389 |
| `mont16` | 12825 |
| `barC1` | 15698 |
| `barC1_sep` (baseline) | 15604 |

How to read these numbers:

- They are not stable between runs on different setups: an earlier run of the same script (yosys build not recorded) gave `kred2` 10175
  and `barC1_sep` 14962 um^2.
- The baseline is a plain design that a stronger optimisation flow shrinks much more than the default flow does.
  In one such flow (not part of this kit) the area gap between `kred2` and the baseline was about 15 %, much
  smaller than in the table above. Treat the table as an ordering, not as a saving you can expect in your flow.
- No area x delay or timing figure is quoted here, because this kit cannot reproduce one. Run your own flow on the
  files in `rtl/` to get numbers for your library and constraints.

Recommended default: `kred2` (the smallest form in the flow of this kit; K-RED was published in 2016, and no patent
claiming it was found in a web search - see Known limits).

## NTT core with an APB wrapper

`ntt/` holds an ML-KEM NTT core that uses the `kred2` butterfly of this kit (`rtl/mlkem_bfly_kred2.v`, not copied), an APB3 wrapper,
its tests and its own `README.md` and `run_all.sh`. Start with `ntt/README.md`.

## Known limits

- Synthesis numbers are ABC estimates on SKY130 hd (tt corner) without wiring; they are not place and route results.
- The zetas were taken from the FIPS 203 Appendix A table. On 2026-12-02 the 128 words of `rtl/zetas_kred2.hex`
  were compared with the `zetas[128]` table of the Kyber reference implementation (pq-crystals/kyber, `ref/ntt.c`,
  Montgomery form): all 128 agree mod q. The other forms' ROM files were not compared with that table.
- The Longa-Naehrig K-RED step has not yet been compared with the original paper's formula (correctness of the
  generated design was shown by the exhaustive checks, not by that comparison).
- The patent survey behind the choice of forms is not legal advice. For K-RED it was a web search for patents claiming it, which found none; that is not a freedom-to-operate opinion.
- Algorithm 11 / 12 lines of FIPS 203 were not read in the source; the reference model checks them against a schoolbook product only.
- A reduction-style equivalence check against the original research designs is not part of this kit (it needs files outside it).
