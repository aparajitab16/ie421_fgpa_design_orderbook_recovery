# HFT system integration

`hft_system_top` is the design top. All four parts share `aclk` and the active-low reset `aresetn`.

```text
Feed A/B -> Part 1 ingest -> Part 2 sequencing
                                 | ordered events -> Part 3 active book -> Top-N bids/asks
                                 |
                                 + recovery FIFO --> Part 4 replay --> Part 3 recovery book
External snapshot ---------------------------------> Part 4 load ---> Part 3 recovery book
```

Part 1 parses and deduplicates payloads. Part 2 sends in-order events to Part 3 and buffers packets behind a gap. When a gap is confirmed, `snapshot_request` pulses with `gap_first_seq` and `gap_last_seq`, and `book_valid` drops. Part 4 loads the snapshot into the recovery book, discards FIFO records at or before the snapshot sequence, and replays consecutive later packets. Part 3 swaps the books after replay. Part 4 then signals `recovery_done` with `resume_seq` equal to the next packet number.

The top uses the original Part 2 controller and FIFO. It observes the recovery FIFO's completed packets and requires the FIFO to be empty at an input packet boundary before requesting the switch. It holds the next input packet until handback. `order_book.sv` is the Part 4 package's Part 3 reference copy with equivalent enum-state assignments that compile with Icarus. The other Part 3 engine files and the four Part 4 recovery modules are copied from the received packages.

## External interfaces

- Each Feed A/B port transfers one UDP payload byte per `TVALID && TREADY` rising edge. Assert `TLAST` on the final byte.
- Configure `cfg_security_id` and `cfg_filter_en` for the instrument being tracked. Keep them stable during a run. `cfg_wait_window` is measured in clock cycles.
- The external snapshot provider responds to `snapshot_request` with `snapshot_seq`, `snapshot_empty`, and `snapshot_valid`, holding them until `snapshot_ready`. A nonempty snapshot then sends one live-order record per `snapshot_data_valid && snapshot_data_ready`, with `snapshot_data_last` on the final record.
- Each 196-bit snapshot record is `{side[0:0], action[2:0], qty[31:0], price[63:0], order_id[63:0], instrument_id[31:0]}`. Use signed PRICE9 for price. The adapter ignores the action field because each snapshot row is a live order.
- Set `top_view_recovery=0` for the active view. Use `top_valid` when reading Top-N. With the default widths, each level has 120 bits `{order_count[15:0], total_qty[39:0], price[63:0]}` and level 0 occupies the least-significant bits.

The snapshot input expects a snapshot that covers the missing sequences and a contiguous FIFO suffix after the snapshot sequence. A remaining replay gap sets `switch_error` and keeps the book invalid. The current Part 2 sequence logic assumes no 32-bit wrap. The snapshot provider and board pin constraints are external to this project.

## Run the full-system simulation

From this directory with Icarus Verilog installed:

```sh
iverilog -g2012 -s tb_hft_system -o /tmp/hft_full_system.vvp \
  rtl/hft_system_top.sv rtl/part1/*.sv rtl/part2/*.sv rtl/part3/*.sv rtl/part4/*.sv \
  sim/tb_hft_system.sv
vvp /tmp/hft_full_system.vvp
```

The testbench sends real byte fixtures from `cme_mdp3_dataset` through Part 1 and supplies deterministic snapshots at the top-level port. Expect `PASS hft_system: 6 full-system scenarios`. The cases cover normal book updates, late backup delivery, consecutive recovery episodes with handback, the snapshot sequence boundary, an insufficient snapshot, and multiple updates in a replayed packet.

## Run the Python CPU implementation and latency comparison

With Python 3.9 or newer, run `python3 -B cpu/benchmark.py --iterations 5000` from this directory. The defaults use the included CME dataset and the saved `vivado_trace.vcd`. Use `--dataset` or `--vcd` to point to another copy of the same fixtures or to a new Vivado run of `tb_hft_system`.

The CPU implementation reads CME payload bytes, produces the same 256-bit event words and `TLAST`, applies the A/B dedup window, and sequences packets through a FIFO. It uses the team's existing Part 3 Python model for both books and the same packed snapshot record and replay boundary as Part 4. The script checks the Part 1 output of every fixture against `expected.mem`. It compares active and replayed packet sequences, gap ranges, resume sequences and final Top-N against the six full-system scenarios recorded in the Vivado VCD.

CPU elapsed time comes from `perf_counter_ns`. Vivado latency comes from signal handshakes and the time at which the active Top-N becomes valid. The normal measurements start at a complete UDP payload, and the late-packet measurement starts at complete packet 101 and ends after 102 is applied. The snapshot row starts at snapshot availability. The full recovery row includes a 4 µs CPU busy-poll window and uses a preloaded snapshot. File I/O and external input delivery are outside the CPU measurements. This benchmark compares CPU elapsed time with simulated RTL time, so it does not establish hardware FPGA latency.

The software operates at complete datagram and packet boundaries. It represents the same orders and price levels with Python objects, and its recovery FIFO exposes packet-level backpressure. It does not emulate AXI beats, RAM cycles or the FPGA hash-table timing. Use the snapshot and sequencing limits described under External interfaces.

## Open in Vivado

In the Vivado Tcl Console, run `source {/absolute/path/to/repository/final/create_vivado_project.tcl}`. This creates `vivado/hft_full_system.xpr` for the `xc7s50csga324-1` device and sets `tb_hft_system` as the simulation top. Open **Run Behavioral Simulation**, then enter `run all` in the simulation Tcl Console. The project script configures `DATASET` using the path to the included dataset.

To record a new trace, use **Tools → Run Tcl Script** and select `export_xsim_vcd.tcl` with the generated project open. The script saves the new trace under a numbered filename when `vivado_trace.vcd` already exists. Pass the new filename to `cpu/benchmark.py --vcd` to compare against that run.

## Verification results and latency

We integrated all four stages of the HFT system, from CME packet ingestion and sequencing through order-book updates, snapshot recovery, and replay. The Python implementation matched all **24,928 decoded events across 311 dataset cases** bit for bit. It also matched the Vivado XSim trace in all **six full-system scenarios** for packet order, gap detection, replay, recovery handoff, and final Top-N output.

Across 5,000 measurements per case, the median Python latency from a complete UDP payload to a Top-N update was **5.291 µs** for packet 100, compared with **0.930 µs** in Vivado simulation. Full recovery, including the gap wait, took **12.584 µs** on the CPU and **5.200 µs** in simulation. The CPU values are elapsed times measured on an arm64 Mac. The Vivado values are simulated times at a 10 ns clock period. FPGA hardware latency remains unmeasured.

In the delayed backup test, Part 2 delivered packets `100`, `101`, and `102` in sequence. In the missing-packet test, the system loaded snapshot `101`, replayed packet `102`, switched the active book, and resumed at packet `103`.

The CPU run below used Python 3.9.6 on an arm64 Mac, with 5,000 measurements per row and 100 warm-up iterations. Times are in microseconds (µs).

| Measurement | Python CPU median | Python CPU p95 | Vivado simulation |
| --- | ---: | ---: | ---: |
| Complete UDP payload to Top-N, packet `100` | 5.291 | 5.500 | 0.930 |
| Complete UDP payload to Top-N, packet `101` | 5.333 | 5.542 | 0.940 |
| Complete UDP payload to Top-N, packet `102` | 5.084 | 5.292 | 0.940 |
| Late packet `101` complete to Top-N at `102` | 7.166 | 7.458 | 1.120 |
| Snapshot available to recovered Top-N | 5.375 | 5.667 | 0.330 |
| Complete UDP payload `102` to recovered Top-N, including gap wait | 12.584 | 12.958 | 5.200 |

The active book was invalid for **0.360 µs** in the first Vivado recovery episode. The CPU recovery benchmark uses a preloaded snapshot, and its last row includes the 4 µs gap wait.
