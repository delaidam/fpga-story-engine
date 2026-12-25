# SDRAM controller for the Tang Nano 20K (stage S2, simulation, build and a board test)

The design was loaded into the SRAM of a Tang Nano 20K and tested; see "Board result" at the end. The first version took read data one clock too late and worked only at phases 11 to 15. This is corrected; the corrected build `out_fix5` works on the board at phases 4 to 9 (see the last section).

## Facts and where they come from
- The chip holds a 64 Mbit, 32-bit SDR SDRAM in the package: 4 banks x 2048 rows x 256 columns x 32 bits = 2^21 words = 8 MB, 4 byte masks.
  Source: Gowin IDE `ipcore/SDRC_EMB/GW2AR/tb/...tb.v` (widths 32/2/11/8), `SDRC_EMB/doc/sdrc_embedded.html` ("sipped 64Mbit SDRAM"), SUG1541 p.53 (internal pins in the package).
- Top-level port names: `O_sdram_clk, _cke, _cs_n, _ras_n, _cas_n, _wen_n, _dqm[3:0], _addr[10:0], _ba[1:0], IO_sdram_dq[31:0]` (same sources). The place-and-route tool binds them to the memory by name; no pin constraint is needed (pin report: p73, p18, p22, ...).
- rPLL: UG286 section 5.1 (fCLKOUT = fCLKIN x FBDIV / IDIV, VCO = fCLKOUT x ODIV, phase PSDA 0..15 in 22.5 degree steps on CLKOUTP, DUTYDA = PSDA + 8). 27 MHz x 2 / 1 = 54 MHz, ODIV 16 gives VCO 864 MHz.
- **Assumed, not found in the installed files** (the memory datasheet is not installed): tRCD 20 ns, tRP 20, tRAS 45 (max 100 us), tRC 70, tRFC 70, tWR 15, tRRD 15, tMRD 2 clocks, power-up wait 200 us, 8 start-up refreshes, 4096 refreshes per 64 ms (one every 7.5 us is used), CL 2 or 3, burst length 1. The VCO limit for 864 MHz is also assumed. All are conservative JEDEC-style values; each is a parameter in `sdram_ctrl.sv`.

## Files
`rtl/sdram_ctrl.sv` controller, `rtl/mem_test.sv` memory test, `rtl/sdram_sys.sv` UART commands, `rtl/sdram_pll.sv` the only file with the Gowin PLL, `rtl/sdram_top.sv` board top (pins: clk 4, rx 70, tx 69 plus the memory ports; no LEDs). `sim/` model, test benches, `run_all.sh`. `build/` Gowin script, constraints. Uses `board/rtl/uart_rx.sv`, `uart_tx.sv` and `rtl/engine.sv` by reference.

## Interface of the controller
Request: `req_valid/req_ready`, 21-bit word address, `write`, `len_m1` (burst 1..256 words, may cross rows and banks). Write data: `wdata_valid/ready`, `wdata`, `wmask` (1 = write the byte). Read data: `rdata_valid/ready`, `rdata`. A consumer that is not ready only slows the stream (16-word FIFO, reads are issued only when a slot is reserved). Address map {row, bank, column}, so consecutive 256-word pages sit in consecutive banks; the next page is opened early, so a long burst runs at about one word per clock. Refresh stops the stream for a moment. Open-row policy. Burst length 1 is programmed, one column command per word.

## Clocking
54 MHz system clock from the PLL; the SDRAM clock is CLKOUTP, 90 degrees later (static `PSDA_SEL`, parameter `PHASE`). Read data is taken one clock earlier than in the first version (see "Correction after the board test"). Timing margin (model, pad delays assumed 1.5-3.5 ns out, 0.5-2.0 ns in): the read passes for a clock-insertion delay of 1 to 5 ns at phase 4, so about 5 ns of window around the default; phases 3 to 6 each cover a shifted 5 ns band. A build with `DYN_PHASE=1` lets the host change the phase (command 07) to search for the centre of the window on the real board; the dynamic PSDA/DUTYDA path is simulated only as a model, not as silicon.
Why 54 MHz: the UART modules count at most 512 clocks per bit (469 at 54 MHz and 115200 baud; 81 MHz would need 703), CL 2 is enough, and the window is wider than at 81 MHz. 81 MHz was tried only with the first, wrong memory model, so nothing is known about it.

## Tests (`bash sdram/sim/run_all.sh`, about 8 minutes; `quick` skips the 8 MB test and the build)
Independent C++ model checks: commands before init, tRCD, tRP, tRAS, tRC, tRFC, tRRD, tMRD, activate on an open bank, access to a closed row, refresh (4096 per 64 ms, tRAS max), bus conflict, burst mode, setup/hold at the memory clock, reads of words never written. Results at 54 MHz, CL 2: random mixed requests about 210,000 words each way, plus runs with random stalls of source and consumer, 78 boundary cases (row, bank, last address), refresh during long bursts and 70 ms idle, 12 resets in the middle of traffic, five seeds: 0 mismatches, 0 model violations. Full 8 MB memory test, five patterns (address, inverted, walking ones, walking zeros, random), with retention wait: 0 errors. Bit-level UART test of `sdram_top`: ping, errors, recovery after a cut frame, block write and read, memory test, phase command: pass.
Negative controls, all caught: tRCD one clock short (780 violations), refresh missing, wrong column after a row crossing (9,788 mismatches), mask ignored (185), read captured one clock early (20,197). Memory faults found by the memory test: stuck data bit (first failure at 0x2000, expected 00002000, read 00000000), aliased bank line (first failure at 0, read 00000200).
Engine: the 7 matrices of layer 0 (11,328 words) are stored in the model, streamed through the controller into `engine.sv`: 600 dot products, sums and rescaled results equal to `model_int.py`, also with output stalls.

## Bandwidth (words per clock, including refresh)
| burst | clocks for 65,008 words (260,032 bytes) | words/clock | time at 54 MHz |
|---|---|---|---|
| 8 | 66,598 | 0.976 | 1233 us |
| 64 | 66,586 | 0.976 | 1233 us |
| 256 | 66,588 | 0.976 | 1233 us |
Ideal at 1 word/clock: 1204 us; the loss is refresh (about 2.4 %). Full 8 MB test: write 0.974, read 0.976 words/clock. Peak 211 MB/s.

## Build (Gowin, GW2AR-LV18QN88C8/I7, three placement options, no programmer used)
About 3,100 LUT/ALU of 20,736 (17 %), 1,483 registers (83 of them in I/O cells), 54 SSRAM cells, 0 BSRAM, 1 rPLL. Maximum frequency of the 54 MHz clock: 54.2 MHz (option 0), 60.5 MHz (options 1 and 2), 57.4 MHz (option 3); the first version failed at 48.3 MHz and was repaired by registering the look-ahead decision. No timing path exists for the SDRAM clock output and the pad timing is not constrained. Warnings: generic routing for the 27 MHz input. The report counts 3 hold-type violations: the removal check (-1.2 ns) at the clear inputs of the three reset synchroniser registers `rs`, between the 27 MHz and 54 MHz clocks. This is the crossing the synchroniser is there for (`rs[1]` and `rs[2]` still hold 0 when the clear is released); all ordinary setup and hold paths are met. Pin report: all memory ports placed, the 32 data pins as bidirectional, nothing optimised away.

## Limits and what simulation cannot show
The model is written from the same assumptions as the controller (JEDEC-style values and pad delays); the real SDRAM timing, real clock skew and PLL jitter, the VCO limit, the first power-up with the memory clock possibly not running while CKE is high, and the dynamic phase are unproven. Refresh need and the burst-length setting are assumed. Self-refresh, auto-precharge and CKE control are not used and not modelled.

## First board test plan (loads the SRAM only)
1. Flash nothing: load `build/out_p1c/sdram_top/impl/pnr/sdram_top.fs` into SRAM with the Gowin programmer.
2. Open the serial port at 115200 8N1, send ping (`A5 01 01`), expect `5A 00 01 53 44 52 01 ...`; read status until "ready".
3. Write and read back one block of words (commands 05, 06).
4. Start a short memory test (about 1 MB) and read the result; then the full 8 MB, then endless mode with a long retention wait.
5. If errors appear, use the `DYN_PHASE=1` build (not built yet) and sweep the phase (command 07) to find the passing band, then set the centre as `PHASE`.

## Board result
Host script `host/sdram_host.py` (decoding checked first without a board: `python host/sdram_host.py selftest`, 16 cases, among them non-zero error counter = FAIL and zero errors with too few cycles = FAIL). The summaries are in `results/runN/summary.json`; the raw byte logs are not in this repository. The board (GW2AR-18C, id 0x0000081B, status 0x6020) was loaded into SRAM only.
- `out_p1c` (static phase 4, sha256 4eeb3738...): ping and init work, but the read data is one word late in nearly all reads (word i comes back as word i+1; first failure at address 0, expected 00000000, read 00000001). Short test 1,302,318 errors of 1,310,720 words, full 8 MB 10,418,543 of 10,485,760 (run2). The same at phase 4 of the dynamic build.
- Phase sweep with the `DYN=1 PLACE_OPT=1 TAG=dyn1` build (sha256 edcaa87d..., run3, short test of 1 MB per phase): phases 0 to 9 fail (0: read FFFFFFFF; 1 to 9: one word late), 10 fails partly (1,172,604 errors), **11 to 15 pass with 0 errors**. Centre 13. The window is therefore at least 5 steps (about 5.8 ns of clock delay) wide and its upper edge was not found (phase 0 is the first failing one after 15), so the margin on that side is unknown. The controller logic was not changed.
- Run at phase 13 (run5): host block test 5,247 words in 141 blocks (page, bank, row and last-address crossings, last word), read back, re-read after 12 s: 0 mismatches; protocol controls (bad checksum, unknown command, read past the end, busy) answered correctly. The host block commands have no byte masks. Memory tests, patterns address, inverted, walking ones, walking zeros, random, 1 MB (1024 blocks) and 8 MB (8192 blocks), error counters 0 in all:

| test | wait per pattern | errors | write clocks | read clocks | words/clock w / r | MB/s w / r |
|---|---|---|---|---|---|---|
| 1 MB | 0 | 0 | 1,346,019 | 1,342,555 | 0.9738 / 0.9763 | 210.3 / 210.9 |
| 8 MB | 0 | 0 | 10,768,137 | 10,740,224 | 0.9738 / 0.9763 | 210.3 / 210.9 |
| 8 MB | 20 s | 0 | 10,768,137 | 10,740,219 | 0.9738 / 0.9763 | 210.3 / 210.9 |
| 8 MB | 0 | 0 | 10,768,176 | 10,740,222 | 0.9738 / 0.9763 | 210.3 / 210.9 |

  The size check: 5 patterns x 2^21 words = 10,485,760 words per direction; the cycle counters equal that divided by 0.974 and 0.976, as simulated (0.974 / 0.976). MB/s uses 54 MHz nominal.
- Clock check: the test with the 20 s waits took 5,421,505,806 hardware clocks (counters plus waits) in 100.47 s of PC time, 53.96 MHz (0.9993 of 54 MHz). Precision about 0.3 % (start and done were seen with a 0.25 s poll); the UART at 115200 baud working is a coarser confirmation. So the system clock is 54 MHz within that precision, but the PC time base itself was not calibrated.
- Not shown: temperature and voltage margin, phase edge above 15, longer retention than 20 s, the endless mode, a build with phase 13 as static default (the dynamic build was used; the static build `PHASE=13` has not been made or loaded), other placements.

## Correction after the board test
The first memory model returned read data one clock too late (valid at edge CL+1 after the READ instead of edge CL), and the controller was written to match it, so simulation could not show the error. On the board every word came one position early at phases 1 to 9. Both are corrected (`sdram_model.h`: data and byte mask timing; `sdram_ctrl.sv`: `RPOS`). `CAP_LATE=1` gives the old behaviour.
The bench has a delay set fitted to the measured sweep (`delays=board`). With it the old capture passes at phases 11 to 15 only, as measured, and the corrected one passes at phases 1 to 9, centre 5. The delays are fitted to that sweep, so this agreement explains the measurement but does not prove the new version. All 43 checks of `run_all.sh` pass.
Build for the next board test: `out_fix5` (`DYN=1 PHASE=5 PLACE_OPT=1 TAG=fix5`), 56.5 MHz against 54 MHz, sha256 3cca2516...bb1c5. Results `run1` to `run5` belong to the first version.

## Board result of the corrected version (`out_fix5`, SRAM load)
- Phase 5 (run6, run8): two host block tests of 5,247 words with a re-read after 12 s, one 1 MB test, and four full 8 MB tests with all five patterns (one with 20 s wait per pattern): 0 errors. Read 0.976 words/clock.
- Phase sweep, 1 MB per phase (run7): **4 to 9 pass with 0 errors**. Phases 1, 2 and 3 have 8,357, 8,081 and 1,969 errors of 1,310,720; 0 and 10 to 15 fail almost completely.
- The upper edge is where the model put it. The lower edge is not: the model passes at 1 to 3, the board does not. The cause was not investigated, so the model is too optimistic there.
- Phase 5 is only one step (1.16 ns) above the failing phase 3-4 edge. **Use phase 6**: two passing steps below it and three above. Each phase in the sweep had only one short test; phase 6 was then used for the long run below.
- Long run at phase 6 (`results/soak24`): planned for 24 hours, stopped by hand after 1.98 hours. 17,894 passes over the 8 MB, 0 errors.
- Not shown: temperature and voltage margin, runs longer than about two hours.
