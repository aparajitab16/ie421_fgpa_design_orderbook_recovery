# CME MDP 3.0 v13 — Part 1 FPGA fixtures

Synthetic UDP payloads for one CME Globex market-data channel and an order-level
Part 1 output. The input uses CME MDP 3.0 Core schema v13, schema ID 1.
The 12-byte UDP payload prefix is little-endian uint32 packet sequence followed
by uint64 sending time. Send the payload bytes directly to Part 1's 8-bit AXI
stream. Ethernet, IP and UDP headers are outside this interface.

## Run a case

Start with cases/001_basic_add_change_delete, cases/024_a_missing_b_fills,
and cases/026_both_drop_single. See index.csv for the full inventory.

| File | Contents |
| --- | --- |
| feed_a.mem, feed_b.mem | One hex word per input transfer for SystemVerilog $readmemh. Load into a 9-bit word array. Bit 8 is TLAST; [7:0] is TDATA. |
| feed_a.bin, feed_b.bin | Concatenated UDP payload bytes. Split at the offsets and lengths in the schedule. |
| schedule.csv | Earliest start cycle from reset release, lane, zero-based word offset, datagram byte count, source sequence label and wire-valid fixture flag. The label in a short truncated datagram may not be recoverable from the bytes. |
| output_ready_stalls.csv | Hold output TREADY low in each interval [first_cycle, first_cycle + cycle_count). |
| expected.mem | One 257-bit expected transfer per line. Bit 256 is TLAST; bits [255:0] are TDATA. |
| expected.csv | The same expected transfers as named fields and hex. |
| case.json | Input and output counts, comparison mode, packet sequence list for short runs, and missing ranges between received sequences. |

Skip readmemh on zero-byte files. Drive each lane starting at or after its
scheduled cycle, hold TVALID/TDATA/TLAST while stalled, and advance only on a
rising edge with TVALID && TREADY. For serialized cases, also wait for the prior
scheduled datagram to finish if input backpressure pushes it past the next
scheduled cycle. Case 022 deliberately starts both lanes together. Compare
only completed output transfers, including the exact number of transfers.
During output stalls check that TVALID, TDATA and TLAST stay stable.

## Part 1 output contract

| TDATA bits | Value |
| --- | --- |
| [31:0] | CME packet sequence |
| [47:32] | Channel ID, fixed at 0 |
| [79:48] | 32-bit SecurityID bit pattern |
| [143:80] | 64-bit OrderID |
| [207:144] | Signed 64-bit CME PRICE9 mantissa, i.e. price × 10^9 |
| [239:208] | Display quantity, zero for Delete |
| [242:240] | 0=No Book Update, 1=Add, 2=Change, 3=Delete |
| [243] | 0=Bid, 1=Ask |
| [244] | First record of the packet |
| [255:245] | Zero |

The vectors preserve PRICE9 precision. They use nine decimal places rather
than the earlier illustrative four-decimal example. CME action codes 0/1/2
map to project 1/2/3. CME ASCII '0'/'1' map to the output side bit.
Template 46 resolves each MBO entry's 1-based ReferenceID within its MBP group.
Order priority is present on the wire and omitted from this project port.

Keep records from one packet contiguous with the same sequence. Only the
first has SOP set and only the last has TLAST set. An MBP-only, heartbeat-only
or well-framed unsupported message with no MBO updates gives one project
NO_BOOK_UPDATE record with sequence, SOP and TLAST. Heartbeat12 is a standalone
parser fixture; it does not model exchange-session heartbeat timing. The
synthetic unknown-template tests use the unassigned ID 0x7ffe.

The project reject policy validates the entire datagram before publishing
any records and before entering its sequence in the deduplication window.
A corrupt A copy therefore cannot block the valid B copy. A reject-only
case checks that a complete first message cannot escape when the second
message is truncated. The validity flag in schedule.csv is for the
testbench and is not a DUT input.

For cases 028 and 029, expected.mem lists arrival order 100, 102, 101. A
Part 1 design that reorders before forwarding should emit the complete packet
groups as 100, 101, 102. Pick the team's policy and check exact records,
per-packet order and one group per sequence. Other cases use strict order.
Part 2 can use the missing sequence ranges in case.json as reference.

## Scope and reproduction

311 cases cover templates 12, 46 and 47, one v12 layout fixture, A/B loss
and duplication, reordering, backpressure, malformed headers and groups,
every nonempty truncation point of a 76-byte Template 47 datagram both
with and without backup, 96 seeded random tests, and a stress case
generated from 4,096 logical packets. The stress and random cases have
intentional packet loss. Coverage is limited to Part 1 and the stated
templates. Snapshot feed, TCP replay, channel reset, and full recovery
are outside this dataset. No Vivado DUT simulation was run.

The included Python verifier independently decodes all fixtures using the
official XML, checks malformed fixtures, and compares the binary and memory
data with the golden output. The schema is linked below. Scripts use Python 3
and its standard library.

    python3 generate.py new_vectors --seeds 96
    python3 verify.py . /path/to/templates_FixBinary.xml

- [CME production schema directory](https://www.cmegroup.com/ftp/SBEFix/Production/Templates/)
- Official source used: ftp://ftp.cmegroup.com/SBEFix/Production/Templates/templates_FixBinary.xml
- XML: version 13, description 20230411, SHA-256 f45ebadf65ccb1a2d416f00ee755480072ecff030970cc170a78540541d78d60
- [CME UDP packet header](https://cmegroupclientsite.atlassian.net/wiki/spaces/EPICSANDBOX/pages/457638617)
- [CME message header](https://cmegroupclientsite.atlassian.net/wiki/spaces/EPICSANDBOX/pages/457325932)
- [CME templates 46 and 47](https://cmegroupclientsite.atlassian.net/wiki/spaces/EPICSANDBOX/pages/457095907)
- [CME A/B arbitration](https://cmegroupclientsite.atlassian.net/wiki/spaces/EPICSANDBOX/pages/457672396)
