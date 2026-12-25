# Gowin batch build of story_top for the Tang Nano 20K. Run from the project root:   gw_sh story/build/build.tcl
# Environment: PLACE_OPT (0..4, placement algorithm, default 0), TAG (name of the output folder, default "p<opt>"), PHASE (default 6),
#              CLK_MHZ (constraint of the system clock, default 54; any other value also needs the clock and timing parameters
#              of the PLL and of sdram_ctrl to be changed, see README), MEMDIR (folder of the ROM files, default story/build/mem),
#              EXTRA_OPT (optional: "key=value" pairs of set_option separated by spaces).
# Output goes to story/build/out_<TAG>. The bitstream is only generated, nothing is loaded into a board.
set root [file normalize [pwd]]
proc envor {n d} { if {[info exists ::env($n)]} { return $::env($n) } else { return $d } }
set opt [envor PLACE_OPT 0]; set tag [envor TAG p$opt]; set ph [envor PHASE 6]; set mhz [envor CLK_MHZ 54]
set memdir [envor MEMDIR $root/story/build/mem]
set out  $root/story/build/out_$tag
file mkdir $out
cd $out
create_project -name story_top -pn GW2AR-LV18QN88C8/I7 -device_version C -force
# copies of the package (absolute ROM folder) and of the top (phase)
set f [open $root/layer/rtl/layer_pkg.sv r]; set txt [read $f]; close $f
regsub -all {layer/build/mem/} $txt "$memdir/" txt
set f [open $out/layer_pkg_abs.sv w]; puts -nonewline $f $txt; close $f
set f [open $root/story/rtl/story_top.sv r]; set txt [read $f]; close $f
regsub {parameter logic \[3:0\] PHASE = 4'd6} $txt "parameter logic \[3:0\] PHASE = 4'd$ph" txt
set f [open $out/story_top_cfg.sv w]; puts -nonewline $f $txt; close $f
set R $root/layer/rtl; set S $root/story/rtl
foreach f [list $out/layer_pkg_abs.sv $R/layer_params_pkg.sv $S/story_params_pkg.sv $R/rom_sync.sv $R/rs_pipe.sv $R/div_seq.sv $R/norm_unit.sv $R/rope_unit.sv \
           $R/silu_unit.sv $R/resid_add.sv $R/ew_prod.sv $R/softmax_unit.sv $R/aram.sv $R/xram.sv $root/rtl/rescale.sv $root/rtl/engine.sv \
           $S/argmax_unit.sv $S/crc32_word.sv $S/story_core.sv $S/story_engine.sv $root/board/rtl/uart_rx.sv $root/board/rtl/uart_tx.sv \
           $S/story_sys.sv $root/sdram/rtl/sdram_pll.sv $root/sdram/rtl/sdram_ctrl.sv $out/story_top_cfg.sv] { add_file $f }
# constraints (clock period set from CLK_MHZ)
add_file $root/story/build/story.cst
set period [expr {1000.0 / $mhz}]
set f [open $out/story.sdc w]
puts $f "create_clock -name clk_27 -period 37.037 \[get_ports {clk_27}\]"
if {$mhz != 54} { puts $f "create_clock -name clk_sys -period $period \[get_nets {clk_sys}\]" }
close $f
add_file $out/story.sdc
set_option -top_module story_top
set_option -verilog_std sysv2017
set_option -output_base_name story_top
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
foreach kv [split [envor EXTRA_OPT ""] " "] {
  if {$kv ne ""} { set p [split $kv "="]; set_option -[lindex $p 0] [lindex $p 1] }
}
run all
