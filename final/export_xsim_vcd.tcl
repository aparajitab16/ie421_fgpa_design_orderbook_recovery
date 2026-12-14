# Run from Tools > Run Tcl Script with the integrated project open.
set root [file dirname [file normalize [info script]]]
set scope /tb_hft_system/dut
if {[catch {get_objects -quiet $scope/aclk} objects] || ![llength $objects]} {
    if {[get_property NAME [current_project]] ne {hft_full_system}} {
        error {Open the hft_full_system Vivado project before exporting.}
    }
    set sim [get_filesets sim_1]
    set dataset [file join $root cme_mdp3_dataset]
    set xsim_args [format {-testplusarg "DATASET=%s"} $dataset]
    set_property -dict [list top tb_hft_system xsim.simulate.xsim.more_options $xsim_args] $sim
    launch_simulation
    if {![llength [get_objects -quiet $scope/aclk]]} {
        error {Vivado did not load the tb_hft_system behavioral simulation.}
    }
}

set output [file join $root vivado_trace.vcd]
for {set n 2} {[file exists $output]} {incr n} {
    set output [file join $root vivado_trace_$n.vcd]
}

restart
open_vcd $output
set failed [catch {
    log_vcd $scope/*
    run all
} message options]
close_vcd
if {$failed} {return -options $options $message}
puts "VCD saved to $output"
