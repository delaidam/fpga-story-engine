cd "$(dirname "$0")/.." || exit 1; source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" >/dev/null 2>&1
R="sdram/rtl"
verilator --lint-only -Wall --top-module sdram_ctrl $R/sdram_ctrl.sv 2>&1 | head -30
verilator --lint-only -Wall --top-module mem_test $R/mem_test.sv 2>&1 | head -30
verilator --lint-only -Wall --top-module sdram_sys $R/sdram_sys.sv $R/sdram_ctrl.sv $R/mem_test.sv board/rtl/uart_rx.sv board/rtl/uart_tx.sv 2>&1 | head -40
verilator --lint-only -Wall -Wno-DECLFILENAME --top-module sdram_top sdram/sim/sdram_pll_sim.sv $R/sdram_top.sv $R/sdram_sys.sv $R/sdram_ctrl.sv $R/mem_test.sv board/rtl/uart_rx.sv board/rtl/uart_tx.sv 2>&1 | head -40
