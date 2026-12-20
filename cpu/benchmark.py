#!/usr/bin/env python3
"""Validate Python against the CME vectors and the saved Vivado run, then time it."""
from __future__ import annotations

import argparse
import csv
import math
import platform
from pathlib import Path
from statistics import median
from struct import pack
from time import perf_counter_ns

from book_model import make_word
from hft_cpu import BookView, HftCpu, Ingest
from vivado_trace import read_trace


ROOT = Path(__file__).resolve().parents[1]
NAMES = ('normal', 'late_backup', 'repeated_recovery', 'snapshot_boundary',
         'insufficient_snapshot', 'multievent_replay')
PRICE = 123_450_000_000
ORDER_ID = 1152921504606846977
BID10 = ((PRICE, 10, 1),)
BID6 = ((PRICE, 6, 1),)
ASK10 = ((123_460_000_000, 10, 1),)


def new_system():
    # Match tb_hft_system's FIFO and Part 3 configuration.
    return HftCpu(fifo_depth=8, levels=8, topn=2, nodes=64)


def verify_ingest(dataset):
    counts = [0, 0]
    for case in sorted((dataset / 'cases').iterdir()):
        if not (case / 'schedule.csv').is_file():
            continue
        feeds = {feed: (case / f'feed_{feed.lower()}.bin').read_bytes() for feed in ('A', 'B')}
        with (case / 'schedule.csv').open(newline='') as file:
            scheduled = [(int(row['earliest_start_cycle']) + int(row['byte_count']), row['feed'],
                          int(row['mem_word_offset']), int(row['byte_count'])) for row in csv.DictReader(file)]
        ingest = Ingest()
        words = []
        for _, feed, offset, size in sorted(scheduled):
            candidate = ingest.inspect(feeds[feed][offset:offset + size])
            if candidate is not None:
                packet, tag = candidate
                ingest.commit(tag)
                words.extend(packet.records)
        golden = [int(line, 16) for line in (case / 'expected.mem').read_text().splitlines()]
        if words != golden:
            raise AssertionError(f'{case.name}: Part 1 output differs from expected.mem')
        counts[0] += 1
        counts[1] += len(words)
    if counts[0] == 0:
        raise ValueError('no dataset cases found')
    return tuple(counts)


def read_fixtures(dataset):
    turns = (dataset / 'cases' / '001_basic_add_change_delete' / 'feed_a.bin').read_bytes()
    multi = (dataset / 'cases' / '032_stall_multi_output' / 'feed_a.bin').read_bytes()
    if len(turns) != 3 * 76 or len(multi) != 156:
        raise ValueError('unexpected input lengths for the full-system fixtures')
    return {100: turns[:76], 101: turns[76:152], 102: turns[152:],
            103: pack('<I', 103) + turns[4:76], 105: pack('<I', 105) + turns[80:152],
            'multi102': pack('<I', 102) + multi[4:]}


def snapshot(qty):
    return (make_word(0, 501, ORDER_ID, PRICE, qty, 1, 0) >> 48,) if qty else ()


def start_gap(system, fixtures, multi=False):
    system.receive('A', fixtures[100], 0)
    system.receive('A', fixtures['multi102' if multi else 102], 1000)
    system.advance(5000)
    if system.book_valid or system.gaps != [(101, 101)]:
        raise AssertionError('expected gap 101 and an invalid book')


def run_scenarios(fixtures):
    normal = new_system()
    for sequence, bids in zip((100, 101, 102), (BID10, BID6, ())):
        normal.receive('A', fixtures[sequence], (sequence - 100) * 1000)
        if normal.top() != BookView(True, sequence, bids, ()):
            raise AssertionError(f'normal: incorrect book at {sequence}')

    late = new_system()
    late.receive('A', fixtures[100], 0)
    late.receive('A', fixtures[102], 1000)
    late.receive('B', fixtures[101], 2000)

    repeated = new_system()
    start_gap(repeated, fixtures)
    repeated.recover(101, snapshot(6))
    if repeated.top() != BookView(True, 102, (), ()):
        raise AssertionError('recovery did not apply the delete at 102')
    repeated.receive('A', fixtures[103], 6000)
    if repeated.top() != BookView(True, 103, BID10, ()):
        raise AssertionError('post-recovery packet 103 was not applied')
    repeated.receive('A', fixtures[105], 7000)
    repeated.advance(11000)
    repeated.recover(104, snapshot(10))

    boundary = new_system()
    start_gap(boundary, fixtures)
    boundary.receive('B', fixtures[103], 6000)
    boundary.recover(102, ())

    insufficient = new_system()
    start_gap(insufficient, fixtures)
    if insufficient.recover(100, snapshot(10)) or not insufficient.switch_error:
        raise AssertionError('replay accepted a snapshot with a remaining gap')

    multiple = new_system()
    start_gap(multiple, fixtures, multi=True)
    multiple.recover(101, ())
    return normal, late, repeated, boundary, insufficient, multiple


def compare(systems, rtl):
    if len(rtl) != len(systems):
        raise ValueError(f'expected {len(systems)} Vivado test runs, got {len(rtl)}')
    for name, cpu, fpga in zip(NAMES, systems, rtl):
        for label, actual, expected in (
            ('active packet sequence', cpu.active_packets, fpga.active),
            ('replayed packet sequence', cpu.replay_packets, fpga.replay),
            ('missing ranges', cpu.gaps, fpga.gaps),
            ('resume sequences', cpu.resumes, fpga.resumes),
            ('final Top-N', cpu.top(), fpga.final_book),
        ):
            if actual != expected:
                raise AssertionError(f'{name} {label}: CPU={actual}, Vivado={expected}')
        print(f'PASS {name}: active/replay order, gap/resume and final Top-N match Vivado')


def time_cpu(fixtures, iterations, warmup=100):
    normal = {seq: [] for seq in (100, 101, 102)}
    late = []
    recovery = []
    recovery_with_wait = []
    rows = snapshot(6)
    p100, p101, p102 = (fixtures[100], fixtures[101], fixtures[102])
    for i in range(iterations + warmup):
        system = new_system()
        for seq in normal:
            payload = fixtures[seq]
            now_ns = (seq - 100) * 1000
            start = perf_counter_ns()
            system.receive('A', payload, now_ns)
            top = system.top()
            elapsed = perf_counter_ns() - start
            if not top.valid or top.seq != seq:
                raise AssertionError(f'benchmark: packet {seq} did not reach the book')
            if i >= warmup:
                normal[seq].append(elapsed)

        system = new_system()
        system.receive('A', p100, 0)
        system.receive('A', p102, 1000)
        start = perf_counter_ns()
        system.receive('B', p101, 2000)
        top = system.top()
        elapsed = perf_counter_ns() - start
        if top != BookView(True, 102, (), ()) or system.gaps:
            raise AssertionError('benchmark: late backup did not release the ordered stream')
        if i >= warmup:
            late.append(elapsed)

        system = new_system()
        start_gap(system, fixtures)
        start = perf_counter_ns()
        success = system.recover(101, rows)
        top = system.top()
        elapsed = perf_counter_ns() - start
        if not success or top.seq != 102 or not top.valid:
            raise AssertionError('benchmark: snapshot handback failed')
        if i >= warmup:
            recovery.append(elapsed)

        system = new_system()
        system.receive('A', p100, 0)
        start = perf_counter_ns()
        system.receive('A', p102, 1000)
        deadline = perf_counter_ns() + system.wait_ns
        # Busy-poll the clock instead of rounding a microsecond wait to the
        # host OS sleep/timer scheduling granularity.
        while perf_counter_ns() < deadline:
            pass
        system.advance(1000 + system.wait_ns)
        success = system.recover(101, rows)
        top = system.top()
        elapsed = perf_counter_ns() - start
        if not success or top != BookView(True, 102, (), ()):
            raise AssertionError('benchmark: full missing-packet recovery failed')
        if i >= warmup:
            recovery_with_wait.append(elapsed)
    return normal, late, recovery, recovery_with_wait


def report_timing(rtl, normal, late, recovery, recovery_with_wait):
    print('\nStage                                          CPU median    CPU p95   Vivado sim')
    print('                                               (wall µs)    (wall µs)   (sim µs)')

    def show(label, samples, sim_ns):
        p95 = sorted(samples)[math.ceil(len(samples) * 0.95) - 1]
        print(f'{label:44} {median(samples) / 1000:10.3f} {p95 / 1000:11.3f} {sim_ns / 1000:11.3f}')

    for seq, samples in normal.items():
        show(f'UDP complete -> Top-N, packet {seq}', samples,
             rtl[0].book_updates[seq] - rtl[0].frames[seq]['last_ns'])
    show('Late 101 complete -> Top-N at 102', late, rtl[1].book_updates[102] - rtl[1].frames[101]['last_ns'])
    first_recovery = rtl[2]
    show('Snapshot available -> recovered Top-N', recovery,
         first_recovery.valid_again[0] - first_recovery.snapshot_headers[101])
    show('UDP 102 complete -> recovered, with wait', recovery_with_wait,
         first_recovery.valid_again[0] - first_recovery.frames[102]['last_ns'])
    print(f'\nVivado book invalid interval: '
          f'{(first_recovery.valid_again[0] - first_recovery.invalid_at[0]) / 1000:.3f} µs')
    print('CPU results exclude file I/O and external input delivery. The last row busy-polls a 4 µs gap window.')
    print('Vivado reports simulated time, not measured FPGA hardware latency.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dataset', type=Path, default=ROOT / 'CME_MDP3_Vivado_dataset')
    parser.add_argument('--vcd', type=Path, default=ROOT / 'hft_wave.vcd')
    parser.add_argument('--iterations', type=int, default=2000)
    args = parser.parse_args()
    if args.iterations < 1:
        parser.error('--iterations must be positive')
    cases, words = verify_ingest(args.dataset)
    print(f'PASS Part 1: {cases} cases, {words} packed events matched bit-for-bit')
    fixtures = read_fixtures(args.dataset)
    rtl = read_trace(args.vcd)
    compare(run_scenarios(fixtures), rtl)
    print(f'\nPython {platform.python_version()}, {platform.machine()}, {args.iterations} samples per row + 100 warmup')
    report_timing(rtl, *time_cpu(fixtures, args.iterations))


if __name__ == '__main__':
    main()
