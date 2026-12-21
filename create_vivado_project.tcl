# Run with source in Vivado's Tcl Console, or with vivado -mode batch -source.
set root [file dirname [file normalize [info script]]]
set project_dir [file join $root vivado]
set xpr [file join $project_dir hft_full_system.xpr]

if {[file isfile $xpr]} {
    open_project $xpr
} else {
    create_project hft_full_system $project_dir -part xc7s50csga324-1
    set rtl_dir [file join $root {final integration code}]
    foreach dir {part1 part2 part3 part4} {
        add_files -fileset sources_1 -norecurse [glob -directory [file join $rtl_dir $dir] *.sv]
    }
    add_files -fileset sources_1 -norecurse [list [file join $rtl_dir hft_system_top.sv]]
    add_files -fileset sim_1 -norecurse [file join $root sim tb_hft_system.sv]
    set_property top hft_system_top [get_filesets sources_1]
    set_property top tb_hft_system [get_filesets sim_1]
    update_compile_order -fileset sources_1
    update_compile_order -fileset sim_1
}

set dataset [file join $root CME_MDP3_Vivado_dataset]
set xsim_args [format {-testplusarg "DATASET=%s"} $dataset]
set_property -dict [list xsim.simulate.xsim.more_options $xsim_args] [get_filesets sim_1]
