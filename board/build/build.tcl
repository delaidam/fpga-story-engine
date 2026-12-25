# Gowin batch build of board_top for a bare Tang Nano 20K. Run from the project root:
#   gw_sh board/build/build.tcl
# Unused pins stay at the tool default (inputs, not driven). Only pins 4, 69 and 70 are constrained.
set root [file normalize [pwd]]
set out  $root/board/build/gw_build
file mkdir $out
cd $out
create_project -name board_digit -pn GW2AR-LV18QN88C8/I7 -device_version C -force
# the synthesis tool opens the weight file relative to the project folder, so put a copy there
file mkdir $out/board_digit/digits
file copy -force $root/digits/weights.mem $out/board_digit/digits/weights.mem
foreach f {rtl/rescale.sv rtl/engine.sv rtl/digit_top.sv board/rtl/uart_rx.sv board/rtl/uart_tx.sv board/rtl/board_top.sv} { add_file $root/$f }
add_file $root/digits/digit_params.svh
add_file $root/board/build/board.cst
add_file $root/board/build/board.sdc
set_option -top_module board_top
set_option -verilog_std sysv2017
set_option -include_path "$root/digits;$root/rtl"
set_option -output_base_name board_digit
set_option -gen_text_timing_rpt 1
set_option -timing_driven 1
set_option -rw_check_on_ram 1
set_option -bit_format bin
set_option -use_sspi_as_gpio 0
set_option -use_mspi_as_gpio 0
set_option -use_ready_as_gpio 0
set_option -use_done_as_gpio 0
set_option -use_jtag_as_gpio 0
set_option -use_cpu_as_gpio 0
set_option -unused_pin default
run all
