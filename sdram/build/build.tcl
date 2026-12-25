# Gowin batch build of sdram_top for a bare Tang Nano 20K. Run from the project root:   gw_sh sdram/build/build.tcl
# Environment: PLACE_OPT (0..4, placement algorithm, default 0), DYN (1 = dynamic SDRAM clock phase, default 0), PHASE (0..15, default 4),
#              TAG (name of the output folder, default "p0"). Output goes to sdram/build/out_<TAG>. The bitstream is only generated.
set root [file normalize [pwd]]
proc envor {n d} { if {[info exists ::env($n)]} { return $::env($n) } else { return $d } }
set opt [envor PLACE_OPT 0]; set dyn [envor DYN 0]; set ph [envor PHASE 4]; set tag [envor TAG p$opt]; set cap [envor CAP_LATE 0]
set out  $root/sdram/build/out_$tag
file mkdir $out
cd $out
create_project -name sdram_top -pn GW2AR-LV18QN88C8/I7 -device_version C -force
# a copy of the top with the chosen parameter defaults
set f [open $root/sdram/rtl/sdram_top.sv r]; set txt [read $f]; close $f
regsub {parameter bit DYN_PHASE = 1'b0} $txt "parameter bit DYN_PHASE = 1'b$dyn" txt
regsub {parameter logic \[3:0\] PHASE = 4'd4} $txt "parameter logic \[3:0\] PHASE = 4'd$ph" txt
regsub {parameter int CAP_LATE = 0} $txt "parameter int CAP_LATE = $cap" txt
set f [open $out/sdram_top_cfg.sv w]; puts -nonewline $f $txt; close $f
foreach f [list $root/sdram/rtl/sdram_pll.sv $root/sdram/rtl/sdram_sys.sv $root/sdram/rtl/sdram_ctrl.sv $root/sdram/rtl/mem_test.sv \
           $root/board/rtl/uart_rx.sv $root/board/rtl/uart_tx.sv $out/sdram_top_cfg.sv] { add_file $f }
add_file $root/sdram/build/sdram.cst
add_file $root/sdram/build/sdram.sdc
set_option -top_module sdram_top
set_option -verilog_std sysv2017
set_option -output_base_name sdram_top
set_option -timing_driven 1
set_option -place_option $opt
set_option -ireg_in_iob 1
set_option -oreg_in_iob 1
set_option -ioreg_in_iob 1
set_option -bit_format bin
set_option -use_sspi_as_gpio 0
set_option -use_mspi_as_gpio 0
set_option -use_ready_as_gpio 0
set_option -use_done_as_gpio 0
set_option -use_jtag_as_gpio 0
set_option -use_cpu_as_gpio 0
set_option -unused_pin default
run all
