# Digit demo on the Tang Nano 20K

The 64-32-10 digit network from `rtl/digit_top.sv` (unchanged) runs on the board and talks to a PC over the USB UART (COM4, 115200 8N1, 27 MHz clock). Only three pins are used: clock 4, UART rx 70, UART tx 69. No LEDs, no other outputs; unused pins stay at the tool default (inputs).

## Protocol
Host to board: `A5 | cmd | [64 pixels, 0..16, only for cmd 02] | checksum` (checksum = sum of cmd and pixels mod 256). Cmd 01 = ping, 02 = run one image. The board shifts each pixel left by 10, as the model does.
Board to host: `5A | status | cmd | payload | checksum` (checksum = sum of all bytes after 5A mod 256). Status 00 ok, 01 bad checksum, 02 unknown command, 03 pixel above 16 (errors have no payload). Ping payload: `53 44 47 01`. Run payload (87 bytes): predicted digit, cycle count (2 bytes, start to done), 32 hidden values after ReLU and 10 logits (INT16, high byte first).
A frame that stalls for more than 10 ms is dropped without a reply. Bytes before the `A5` are ignored. The host must wait for a reply (or 10 ms of silence) before the next frame.

## Files
`rtl/` uart_rx, uart_tx, board_top. `sim/run_sim.sh` lints and simulates board_top at bit level (Verilator). `build/build.tcl` builds with Gowin gw_sh (`gw_sh board/build/build.tcl` from the project folder). `host/board_host.py` is the board test (pyserial). `results/` holds the summary.

## Build
Gowin was used instead of the open flow because it states the unused-pin option explicitly. The tool opens the weight file relative to its project folder, so the Tcl script copies it there (without it the ROM is silently empty and the design shrinks).

## Run
Load with `programmer_cli --device GW2AR-18C --cable-index 1 --run 2 --fsFile <absolute path>` (SRAM only; the environment variable PYTHONIOENCODING must be unset), run `host/board_host.py`. Unplugging the board removes the design.

## Result
Simulation: 1,025 frames, 0 mismatches, 611 cycles each, all error cases recovered. Board: two passes of the 1,000 test images, 0 mismatches in digit, hidden values, logits and cycle count (611); wrong-checksum and cut-frame tests recovered. See `results/run2/summary.json`.

## Limits
The cycle count is compared with the Verilator value (611), not with the model file, which has none. The power-on reset relies on flip-flops starting at 0 after configuration. Frame timeout is silent. The timing check is at 27 MHz only (Fmax 89.5 MHz). Hold-time and long-run (days) behaviour were not tested.
