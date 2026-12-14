"""Read the real XSim handshakes and Top-N outputs from vivado_trace.vcd."""
from __future__ import annotations

import re
from dataclasses import dataclass, field

from book_model import M32, s64
from hft_cpu import BookView


SIGNALS = '''aclk aresetn s_axis_a_tvalid s_axis_a_tready s_axis_a_tlast s_axis_a_tdata
    s_axis_b_tvalid s_axis_b_tready s_axis_b_tlast s_axis_b_tdata
    ingest_valid ingest_ready ingest_last ingest_data active_valid active_ready active_last active_data
    replay_valid replay_ready replay_last replay_data snapshot_request gap_first_seq gap_last_seq
    snapshot_valid snapshot_ready snapshot_seq recovery_done resume_seq
    active_seq_valid active_last_seq top_valid book_valid top_bids top_asks top_bid_n top_ask_n'''.split()
UNIT_NS = dict(s=10**9, ms=10**6, us=1000, ns=1, ps=0.001, fs=0.000001)


@dataclass
class Run:
    frames: dict = field(default_factory=dict)
    active: list = field(default_factory=list)
    replay: list = field(default_factory=list)
    gaps: list = field(default_factory=list)
    resumes: list = field(default_factory=list)
    book_updates: dict = field(default_factory=dict)
    snapshot_headers: dict = field(default_factory=dict)
    invalid_at: list = field(default_factory=list)
    valid_again: list = field(default_factory=list)
    final_book: BookView | None = None


def level_rows(value, count):
    return tuple((s64(value >> (120 * level)),
                  (value >> (120 * level + 64)) & ((1 << 40) - 1),
                  (value >> (120 * level + 104)) & 0xffff)
                 for level in range(count))


def read_trace(path):
    raw = path.read_text(encoding='ascii')
    scale = re.search(r'\$timescale\s+(\d+)\s*(ms|us|ns|ps|fs|s)\s+\$end', raw)
    boundary = re.search(r'\$enddefinitions\s+\$end', raw)
    if scale is None or boundary is None:
        raise ValueError('VCD is missing its timescale or header')
    tick_ns = int(scale[1]) * UNIT_NS[scale[2]]
    aliases = {}
    scope = []
    for command, text in re.findall(r'\$(scope|upscope|var)\s+([\s\S]*?)\$end', raw[:boundary.start()]):
        tokens = text.split()
        if command == 'scope':
            scope.append(tokens[1])
        elif command == 'upscope':
            scope.pop()
        elif scope[-2:] == ['tb_hft_system', 'dut'] and tokens[3] in SIGNALS:
            aliases.setdefault(tokens[2], []).append(tokens[3])
    missing = set(SIGNALS) - {name for names in aliases.values() for name in names}
    if missing:
        raise ValueError('VCD is missing DUT signals: ' + ', '.join(sorted(missing)))

    runs = []
    now = 0
    changes = {}
    state = {}
    lanes = {}

    def flush():
        if not changes:
            return
        prior = state.copy()
        state.update(changes)
        changes.clear()
        if state.get('aresetn') != 1:
            return
        if prior.get('aresetn') != 1:
            runs.append(Run())
            lanes.clear()
        run = runs[-1]
        ns = round(now * tick_ns, 6)

        if prior.get('aclk') == 0 and state.get('aclk') == 1 and prior.get('aresetn') == 1:
            for lane in ('a', 'b'):
                prefix = f's_axis_{lane}_t'
                if prior.get(prefix + 'valid') != 1 or prior.get(prefix + 'ready') != 1:
                    continue
                first_ns, count, seq = lanes.get(lane, (ns, 0, 0))
                if count < 4:
                    seq |= prior[prefix + 'data'] << (8 * count)
                if prior.get(prefix + 'last') == 1:
                    run.frames.setdefault(seq, {}).update(first_ns=first_ns, last_ns=ns)
                    lanes.pop(lane, None)
                else:
                    lanes[lane] = first_ns, count + 1, seq
            for stream in ('ingest', 'active', 'replay'):
                if all(prior.get(f'{stream}_{part}') == 1 for part in ('valid', 'ready', 'last')):
                    seq = prior[f'{stream}_data'] & M32
                    if stream == 'ingest':
                        run.frames.setdefault(seq, {})['ingest_ns'] = ns
                    else:
                        getattr(run, stream).append(seq)
            if prior.get('snapshot_valid') == prior.get('snapshot_ready') == 1:
                run.snapshot_headers[prior['snapshot_seq']] = ns

        if prior.get('snapshot_request') != 1 and state.get('snapshot_request') == 1:
            run.gaps.append((state['gap_first_seq'], state['gap_last_seq']))
        if prior.get('recovery_done') != 1 and state.get('recovery_done') == 1:
            run.resumes.append(state['resume_seq'])
        if prior.get('book_valid') == 1 and state.get('book_valid') == 0:
            run.invalid_at.append(ns)
        if prior.get('book_valid') == 0 and state.get('book_valid') == 1 and run.gaps:
            run.valid_again.append(ns)

        seq = state.get('active_last_seq') if state.get('active_seq_valid') == 1 else None
        valid = state.get('book_valid') == state.get('top_valid') == 1
        if valid:
            run.book_updates.setdefault(seq, ns)
            run.final_book = BookView(True, seq, level_rows(state['top_bids'], state['top_bid_n']),
                                      level_rows(state['top_asks'], state['top_ask_n']))
        else:
            run.final_book = BookView(False, seq, (), ())

    tokens = iter(raw[boundary.end():].split())
    for token in tokens:
        if re.fullmatch(r'#\d+', token):
            time = int(token[1:])
            if time != now:
                flush()
                now = time
        elif re.fullmatch(r'[bB][01xzXZ]+', token):
            symbol = next(tokens)
            if symbol in aliases:
                value = int(token[1:], 2) if re.fullmatch('[01]+', token[1:]) else None
                for name in aliases[symbol]:
                    changes[name] = value
        elif token[0] in '01xXzZ':
            for name in aliases.get(token[1:], []):
                changes[name] = int(token[0]) if token[0] in '01' else None
    flush()
    return runs
