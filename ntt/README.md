License: Apache-2.0 (see ../LICENSE and ../NOTICE)

# mlkem_ntt - ML-KEM (FIPS 203) NTT core with an APB wrapper, and its reproduction kit

This directory is part of the butterfly kit one level up (`../README.md`). It reuses the butterfly `../rtl/mlkem_bfly_kred2.v`
through a relative path; that file is not copied here. Plain Verilog-2005, no vendor primitives, ASCII only.

## What the block does and does not do

It does (q = 3329, polynomials of 256 coefficients of 12 bit):

- forward NTT, inverse NTT (two scalings), BaseCaseMultiply of two NTT-domain polynomials, multiply-accumulate of such a product
  into a third polynomial, and a constant multiplication to the Montgomery form (see "Commands and constants");
- up to NSLOT polynomial slots in an external memory (the memory is outside the block);
- a register interface (AMBA APB3) with start, busy, sticky done and err, and an interrupt output.

It does not do, on purpose, and the customer adds these around the block if needed:

- no hash (no SHA-3 / SHAKE), no random number generator, no sampler (no SampleNTT, no centered binomial sampler);
- no compression or decompression, no encoding or decoding of byte strings;
- no KEM sequencer: nothing runs KeyGen, Encaps or Decaps; the host (or the customer's own controller) issues the commands one by one;
- no instruction memory: control is a fixed state machine plus a command register.

### Integration boundary note

Before this block was released, a patent survey looked at published claims of granted patents on whole ML-KEM / Kyber
processors. As read there, the independent claims of two of them need elements that this block does not contain
(a hash or random number core with an instruction-memory controlled sampler; compression and decompression together with
a controller that runs all Kyber algorithms). The block was kept free of those elements: see the list above. The block also does not
use a constant-geometry single-port data layout. A system that puts this block together with its own hash, sampler,
compression and sequencing is a different thing from this block alone, and the elements that were left out here may be present
in such a system. Whoever builds that system should have it reviewed on its own. The patent survey is not legal advice.

## Files

| path | content |
|---|---|
| `rtl/mlkem_ntt_core.v` | the core `mlkem_ntt_core` (parameters NBF, LR, PIPE, NSLOT, ROMCASE) |
| `rtl/mlkem_ntt_apb.v` | the APB3 wrapper `mlkem_ntt_apb` (core + registers; memory ports pass straight through) |
| `rtl/mlkem_ntt_top.v` | `mlkem_ntt_top`: wrapper + two behavioural memory banks, for demos and tests only |
| `rtl/mlkem_ntt_small.v` | helper modules: delay line, operation counter, decoder, `$readmemh` ROM, behavioural memory bank `mlkem_ntt_mem` (model for tests; not for synthesis) |
| `rtl/mlkem_ntt_rom_case.v` | twiddle ROM as a case statement (use this one for synthesis; same values as `../rtl/zetas_kred2.hex`) |
| `rtl/lint_waivers.vlt` | Verilator waivers, each with its reason |
| `tb/tb_ntt_vec.v`, `tb/tb_ntt_apb.v` | test benches (core vector test, APB test) |
| `ref/ntt_ref.py` | expected values (FIPS 203 reference `../ref/mlkem_ntt.py` plus the constant factors below) |
| `test/ntt_kit.py` | test driver |
| `run_all.sh` | everything in one command |

## Ports

### `mlkem_ntt_apb` (the block to integrate)

Parameters: `NBF` 1 or 2, `LR` 1 or 2, `PIPE` 0, 1 or 2, `NSLOT` 2, 4 or 8, `ROMCASE` 0 or 1 (defaults 1, 1, 0, 4, 0).
A value outside these sets stops elaboration (a module that does not exist is instantiated).
`SW` = log2(NSLOT), `AW` = SW + 6.

| port | dir | width | meaning |
|---|---|---|---|
| `PCLK` | in | 1 | clock (also the clock of the core and of the memory) |
| `PRESETn` | in | 1 | synchronous reset, active low; also resets the core (a running command is stopped, memory is not touched) |
| `PSEL`, `PENABLE`, `PWRITE` | in | 1 | APB3 |
| `PADDR` | in | 8 | byte address, word aligned |
| `PWDATA` | in | 32 | write data |
| `PRDATA` | out | 32 | read data (0 for unmapped addresses) |
| `PREADY` | out | 1 | constant 1 (no wait states) |
| `PSLVERR` | out | 1 | see "Register map" |
| `irq` | out | 1 | level interrupt |
| `b0_*`, `b1_*` | | | memory ports of bank 0 and bank 1, see below |

Memory ports of bank N (N = 0, 1):

| port | dir | width | meaning |
|---|---|---|---|
| `bN_req` | out | 1 | read request (NBF = 1: read or write request) |
| `bN_we` | out | 1 | NBF = 1: the request is a write. NBF = 2: constant 0 |
| `bN_addr` | out | AW | address of the read (NBF = 1: of the read or write) |
| `bN_wdata` | out | 24 | write data (valid with a write) |
| `bN_rdata` | in | 24 | read data; the data of a read request of cycle t is on `bN_rdata` in cycle t + LR |
| `bN_wreq` | out | 1 | NBF = 2 only: write request on the separate write port (NBF = 1: constant 0) |
| `bN_waddr` | out | AW | NBF = 2 only: write address (NBF = 1: constant 0) |

- NBF = 1: one single-port memory per bank (`req`, `we`, `addr`, `wdata`, `rdata`). By design the core never reads and writes the same bank in the same cycle. This kit checks that only indirectly, through the results; the development flow compared every memory access with a cycle model.
- NBF = 2: one memory with a read port and a write port per bank (`req`, `addr`, `rdata` and `wreq`, `waddr`, `wdata`).
- Each bank holds NSLOT * 64 words of 24 bit.
- The customer connects their own SRAM here. `mlkem_ntt_top` shows a behavioural example.

The core `mlkem_ntt_core` has the same memory ports and, instead of the APB signals, `clk`, `rst_n`, `start`, `cmd[2:0]`,
`src_a`, `src_b`, `dst` (SW bit each), `busy`, `done`, `err`.

### Timing of a command

`start` is a one-clock pulse (the APB wrapper makes it from a write to CTRL). Cycle 0 of a command is the first cycle with `busy` = 1
(the cycle after `start`). `busy` falls and `done` is high for one clock in the cycle after the last memory write. The core takes a
new `start` in that cycle. At the APB, `STATUS.busy` stays 1 through the cycle in which the core reports done, so busy = 0 is never seen without done = 1.

## Register map (APB3, 32 bit, `PADDR` is a byte address)

| address | name | access | bits |
|---|---|---|---|
| 0x00 | `ID` | RO | `32'h4D4C4E54` (ASCII "MLNT") |
| 0x04 | `VERSION` | RO | `32'h00010000` = {major[15:0], minor[7:0], patch[7:0]} = 1.0.0 |
| 0x08 | `CONFIG` | RO | [3:0] NBF, [7:4] LR, [11:8] PIPE, [19:16] NSLOT (the parameters of this instance) |
| 0x0C | `CTRL` | RW | [0] `start`: write 1 to start (always reads 0); [10:8] `cmd`; [14:12] `src_a`; [18:16] `src_b`; [22:20] `dst`; other bits read 0 |
| 0x10 | `STATUS` | mixed | [0] `busy` (RO); [1] `done` (sticky, write 1 to clear); [2] `err` (sticky, write 1 to clear) |
| 0x14 | `IRQ_MASK` | RW | [1] done enable; [2] err enable (same bit positions as `STATUS`) |

- Reset values: `CTRL` 0, `STATUS` 0, `IRQ_MASK` 0; `ID`, `VERSION`, `CONFIG` as above.
- `CTRL` keeps the field values of the last write (also of a write without start), so software can read them back. The command fields are taken from the
  same write that sets `start`; a write with `start` = 0 only stores the fields.
- `irq` = (`done` and `IRQ_MASK[1]`) or (`err` and `IRQ_MASK[2]`). It is a level: it stays high until the sticky bit is cleared or masked.
- Write-1-to-clear: writing 1 to bit 1 or bit 2 of `STATUS` clears that bit; writing 0 changes nothing; a write to bit 0 is ignored (no error).
  If a new event comes in the same clock as a clear, the event wins and the bit stays 1.
- `err` is set (the start runs nothing and touches no memory) by: a start while busy (the running command is not disturbed and still ends with `done`),
  `cmd` 6 or 7, a slot field >= NSLOT, BCM or ACC with `src_a` = `src_b`, and ACC with `dst` = `src_a` or `dst` = `src_b`.
- `PSLVERR` is 1 in the access phase (`PSEL` and `PENABLE`) of: any read or write of an unmapped address, any access with `PADDR[1:0]` not 00,
  and a write to a read-only register (`ID`, `VERSION`, `CONFIG`). Such a read returns 0, such a write changes nothing. `PSLVERR` is 0 in all other cycles.
  Writes to reserved bits of mapped registers are ignored without an error.
- Typical use: write `IRQ_MASK`, write `CTRL` with `start`, wait for `irq` (or poll `STATUS.busy`), read `STATUS`, write 1 to the bits that were set.

## Memory layout

- A polynomial has 256 coefficients of 12 bit, stored as 128 words of 24 bit. Word w (0..127) = coefficient pair `{f[2w+1], f[2w]}`
  (the even coefficient in bits [11:0], the odd one in [23:12]).
- Two banks. The bank of word w is the parity of w: the XOR of the 7 bits of w (bank 1 if the parity is 1, bank 0 if it is 0).
- The address inside a bank is `{slot, w >> 1}` (SW + 6 bit), i.e. `slot * 64 + (w >> 1)`.
- Slot numbers 0 .. NSLOT-1. A command names its source and destination slots; the slots are different regions of the same memories.

## Commands and constants

q = 3329. c = 169 = 2^-16 mod q is the factor that the multiplier of the butterfly leaves in every product; c^-1 = 2^16 mod q = 2285.
The twiddle ROM holds `wr = zeta * c^-1 mod q` for zeta = zetas[k] of FIPS 203 Appendix A (128 words; `../rtl/zetas_kred2.hex`), so that a butterfly
product comes out as plain `zeta * v`. The BCM constant gamma of pair i is `zetas[64 + (i >> 1)]` for even i and its negative (q minus it) for odd i,
which equals zeta^(2 BitRev7(i) + 1) of FIPS 203 Algorithm 11. A constant register K feeds the same `wr` input in the constant passes; the number that is really
multiplied in is K * c mod q.

| cmd | name | what it does | constants |
|---|---|---|---|
| 0 | NTT | `dst = NTT(src_a)` (FIPS 203 Algorithm 9) | none |
| 1 | INTT | `dst = INTT(src_a)` (FIPS 203 Algorithm 10, including the last multiplication by 3303 = 128^-1) | K = 512; K * c = 3303 |
| 2 | INTT_M | `dst = c^-1 * INTT(src_a)`: removes the factor c that BCM leaves | K = 1441; K * c = 512 = 3303 * c^-1 |
| 3 | BCM | `dst = c * (src_a x src_b)`: BaseCaseMultiply of the 128 coefficient pairs (Algorithm 11); the result carries one factor c | gamma from the ROM |
| 4 | ACC | `dst = dst + c * (src_a x src_b)`: multiply-accumulate in place; the sum is made inside the 5 multiplications of a pair | gamma from the ROM |
| 5 | CMUL | `dst = 2^16 * src_a mod q` (to the Montgomery form, as `poly_tomont` of the Kyber reference code) | K = 1353 = 2285 * c^-1; K * c = 2285 |

Typical sequence for a product of two polynomials in the normal domain: `NTT f`, `NTT g`, `BCM`, `INTT_M` (the factor c of BCM is removed by INTT_M).
The result is the product f * g in Z_q[X]/(X^256 + 1), checked against a schoolbook product. ACC adds products with the factor c, so a sum of ACC results
also ends with `INTT_M`.

Slot rules:

- NTT, INTT, INTT_M, CMUL: `dst` = `src_a` (in place) is allowed, and so is `dst` different from `src_a` (`src_a` stays as it was). `src_b` is not used, but like every slot field it must be below NSLOT or the start is refused.
- BCM: `dst` may equal `src_a` or `src_b`. `src_a` = `src_b` is refused.
- ACC: `dst` is the accumulator and must differ from `src_a` and `src_b`; `src_a` = `src_b` is refused.
- Inputs must be in [0, q). A reset in the middle of a command leaves the destination slot with unusable content.

## Cycle counts

Busy cycles of a command (cycle 0 = first cycle with `busy` = 1, up to and including the cycle of the last memory write). INTT_M takes as long as INTT, ACC as long as BCM.
`run_all.sh` measures all 12 configurations in simulation and compares them with this table. The APB access cycles for starting and polling come on top.

| NBF | LR | PIPE | NTT | INTT, INTT_M | BCM, ACC | CMUL |
|---|---|---|---:|---:|---:|---:|
| 1 | 1 | 0 | 898 | 1154 | 645 | 258 |
| 1 | 1 | 1 | 898 | 1154 | 645 | 258 |
| 1 | 1 | 2 | 900 | 1156 | 650 | 260 |
| 1 | 2 | 0 | 898 | 1154 | 645 | 258 |
| 1 | 2 | 1 | 900 | 1156 | 648 | 260 |
| 1 | 2 | 2 | 900 | 1156 | 650 | 260 |
| 2 | 1 | 0 | 449 | 577 | 324 | 129 |
| 2 | 1 | 1 | 450 | 578 | 325 | 130 |
| 2 | 1 | 2 | 451 | 579 | 329 | 131 |
| 2 | 2 | 0 | 450 | 578 | 325 | 130 |
| 2 | 2 | 1 | 451 | 579 | 326 | 131 |
| 2 | 2 | 2 | 452 | 580 | 330 | 132 |

With NBF = 1 and LR + PIPE odd the core adds one register stage on the read data (otherwise a read and a write would meet at one single port).

## Synthesis estimate of the core logic

An estimate, not a place-and-route result: one synthesis run per row (so no run-to-run spread is known), yosys + ABC (delay target 3000 ps)
mapped to `sky130_fd_sc_hd` (tt, 25 C, 1.8 V), no wiring. Condition: LR = 1, NSLOT = 4, ROMCASE = 1. Memory is excluded, and so is the APB wrapper (it is not part of this table).
Core logic area = ABC area minus the buffers that join the removed register inputs and outputs (buf_1 3.75 um^2 each). Register area = register bits x 20.02 um^2 (dfxtp_1).
NTT time = cycles x longest combinational stage (no clock-to-q, setup or wiring). The flow that produced this table is not part of this kit, so the kit cannot reproduce these numbers; run your own flow for your library and constraints.

| NBF | PIPE | core logic um^2 | register bits | register um^2 | total um^2 | longest stage ps | NTT cycles | NTT time us |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 0 | 25254 | 401 | 8028 | 33282 | 13722 | 898 | 12.32 |
| 1 | 1 | 24960 | 381 | 7627 | 32588 | 11359 | 898 | 10.20 |
| 1 | 2 | 25321 | 495 | 9910 | 35230 | 7815 | 900 | 7.03 |
| 2 | 0 | 41062 | 494 | 9889 | 50951 | 14079 | 449 | 6.32 |
| 2 | 1 | 41605 | 571 | 11431 | 53036 | 11004 | 450 | 4.95 |
| 2 | 2 | 41377 | 673 | 13473 | 54850 | 8186 | 451 | 3.69 |

## Run it

Tools: `python3` (with `numpy`), `iverilog` (with `vvp`), `verilator`. The kit must stay inside the butterfly kit (it reads `../rtl/`, `../ref/` and `../lint_waivers.vlt`).

```
bash run_all.sh
```

It runs, in order:

1. the reference self-test (`ref/ntt_ref.py`: the expected values against FIPS 203 Algorithms 9 to 12 and a schoolbook product);
2. RTL vector tests of the core (Verilator) for (NBF, LR, PIPE) = (1,1,1), (2,1,0) and (2,2,2), with both ROM kinds: NTT, INTT, INTT_M, BCM, ACC, CMUL and the program
   NTT f, NTT g, BCM, INTT_M, on 237 polynomial triples each (edge cases and 200 random ones), plus the busy cycles; then a sweep of all 12 configurations with 57 triples each;
3. the APB test `tb/tb_ntt_apb.v` for the same three configurations, in Verilator and in iverilog: register reset values, read back, W1C, `PSLVERR` on unmapped addresses and read-only writes,
   `irq`, rejected starts, start while busy, reset during a command, and the program NTT f, NTT g, BCM, INTT_M driven through APB and compared with the schoolbook product (6 vectors);
4. control experiments, each of which must FAIL: an APB wrapper whose W1C bit does not clear, and one that takes `cmd` from the wrong bit position;
5. lint: Verilator `-Wall` with the waivers on `mlkem_ntt_apb` and `mlkem_ntt_top` (12 configurations with the case ROM and 3 with the `$readmemh` ROM), `iverilog -g2005 -Wall`,
   ASCII / `default_nettype none` / no `timescale` in the RTL, and a refused parameter value.

Exit code 0 means every row came out as expected; 1 means a control experiment did not fail as it should; 2 means a row that should pass did not (or a tool is missing).
A plain rerun takes a few minutes. Work files go to `_build/` (safe to delete). To use the RTL with `$readmemh` ROM (ROMCASE = 0) in your own simulation, put `../rtl/zetas_kred2.hex`
into the simulator's working directory as `zetas_kred2.hex`; with ROMCASE = 1 no file is read.

## Known limits

- The memory is only tested with the behavioural bank model `mlkem_ntt_mem` (read data exactly LR cycles after the request, no wait states, no error signals).
  A real SRAM macro with other timing, a different read-during-write behaviour or wait states is outside what was tested.
- Coefficients must be in [0, q) at the start of every command; there is no input check.
- Tests are simulations (Verilator, iverilog) with directed edge cases and random vectors; there is no exhaustive or formal proof of the core, and no FPGA or silicon test.
  BCM is checked against the schoolbook product; the lines of FIPS 203 Algorithm 12 were not read in the source text.
- The APB interface is APB3 only (no `PSTRB`, no `PPROT`); a write always writes all 32 bits.
  Behaviour for a transfer that violates the APB protocol (for example `PENABLE` without a setup phase) was not tested.
- Only one command runs at a time; a start while busy is refused with `err`. A reset in the middle of a command leaves the destination slot unusable.
- No side-channel countermeasure is included, and constant-time behaviour was not analysed.
- The synthesis numbers are single ABC estimates on SKY130 hd without wiring, memory or the APB wrapper; they are not place-and-route results.
- The patent survey is not legal advice (see "Integration boundary note").
