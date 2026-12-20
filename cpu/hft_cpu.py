"""Packet-level CPU implementation of the four RTL stages."""
from __future__ import annotations

from collections import deque
from dataclasses import dataclass
from struct import Struct

from book_model import EngineModel, M32, M64, event_from_word, make_word, s32, s64


PACKET_HEADER = Struct('<IQ')
MESSAGE_HEADER = Struct('<5H')
SHORT_GROUP = Struct('<HB')
MBO_47 = Struct('<Q8xqiIBB')
MBO_46 = Struct('<Q8xiBB')
MBP_46 = Struct('<q4xI10xB')
UINT64 = Struct('<Q')
TLAST = 1 << 256


class MalformedPacket(ValueError):
    """A bad datagram must never publish a partially decoded event."""


class Backpressure(BufferError):
    """Retry the same datagram when the recovery queue has room."""


@dataclass(frozen=True)
class Packet:
    seq: int
    # Bit 256 is TLAST. Bits 255:0 are the same TDATA sent by RTL.
    records: tuple[int, ...]


def group(payload, offset, end, stride, header=3):
    if offset + header > end:
        raise MalformedPacket('truncated group header')
    actual_stride, count = SHORT_GROUP.unpack_from(payload, offset)
    if header == 8:
        count = payload[offset + 7]
    start = offset + header
    stop = start + count * stride
    if actual_stride != stride or stop > end:
        raise MalformedPacket('bad group stride or count')
    return range(start, stop, stride), stop


def order_word(seq, oid, price, qty, instrument, action, side, sop):
    if (action not in (0, 1, 2) or side not in (48, 49) or oid == M64 or
            (action != 2 and (price == (1 << 63) - 1 or not 0 <= qty < (1 << 31) - 1))):
        raise MalformedPacket('invalid order fields')
    return make_word(seq, instrument, oid, price, 0 if action == 2 else qty, action + 1, side - 48, sop)


def decode(payload: bytes, max_packet_bytes=1472) -> Packet:
    """Decode one complete UDP payload using the offsets and checks in cme_ingest."""
    if not PACKET_HEADER.size + MESSAGE_HEADER.size <= len(payload) <= max_packet_bytes:
        raise MalformedPacket('packet length')
    seq, sending_time = PACKET_HEADER.unpack_from(payload)
    pos = PACKET_HEADER.size
    words = []
    while pos < len(payload):
        if pos + MESSAGE_HEADER.size > len(payload):
            raise MalformedPacket('truncated message header')
        size, block, template, schema, version = MESSAGE_HEADER.unpack_from(payload, pos)
        root = pos + MESSAGE_HEADER.size
        end = pos + size
        if root + block > end or end > len(payload) or schema != 1 or version not in (12, 13):
            raise MalformedPacket('message length or schema')
        if template == 12 and root != end:
            raise MalformedPacket('heartbeat length')
        if template in (46, 47):
            if block != 11 or root + block + SHORT_GROUP.size > end:
                raise MalformedPacket('update root length')
            if UINT64.unpack_from(payload, root)[0] > sending_time:
                raise MalformedPacket('event time exceeds sending time')
            first, stop = group(payload, root + block, end, 40 if template == 47 else 32)
            if template == 47:
                for offset in first:
                    words.append(order_word(seq, *MBO_47.unpack_from(payload, offset), not words))
            else:
                second, stop = group(payload, stop, end, 24, header=8)
                for offset in second:
                    oid, qty, ref, action = MBO_46.unpack_from(payload, offset)
                    if not 1 <= ref <= len(first):
                        raise MalformedPacket('out-of-range MBP reference')
                    price, instrument, side = MBP_46.unpack_from(payload, first[ref - 1])
                    words.append(order_word(seq, oid, price, qty, instrument, action, side, not words))
            if stop != end or len(words) > max_packet_bytes // 24:
                raise MalformedPacket('group length or record capacity')
        pos = end

    if not words:
        words.append(make_word(seq, 0, 0, 0, 0, 0, 0, 1))
    words[-1] |= TLAST
    return Packet(seq, tuple(words))


class Ingest:
    """Part 1 validation and tagged A/B duplicate window."""

    def __init__(self, max_packet_bytes=1472, dedup_index_bits=10):
        self.max_packet_bytes = max_packet_bytes
        self.tags = [None] * (1 << dedup_index_bits)
        self.mask = len(self.tags) - 1
        self.highest = None

    def inspect(self, payload):
        try:
            packet = decode(payload, self.max_packet_bytes)
        except MalformedPacket:
            return None
        if self.highest is None:
            sequence = packet.seq
        else:
            distance = s32(packet.seq - self.highest)
            if distance < -self.mask:
                return None
            sequence = self.highest + distance
        if self.tags[packet.seq & self.mask] == sequence:
            return None
        return packet, sequence

    def commit(self, sequence):
        self.tags[sequence & self.mask] = sequence
        if self.highest is None or sequence > self.highest:
            self.highest = sequence


@dataclass(frozen=True)
class BookView:
    valid: bool
    seq: int | None
    bids: tuple[tuple[int, int, int], ...]
    asks: tuple[tuple[int, int, int], ...]


class HftCpu:
    """Parts 1–4 with complete datagrams and a caller-supplied arrival clock.

    Feed inputs share an Ingest window. Calls are in datagram completion order
    (Feed A first on a tie). now_ns is the logical arrival/timeout clock, while
    the benchmark measures CPU elapsed time separately with perf_counter_ns.
    """

    def __init__(self, wait_ns=4000, fifo_depth=512, kill_on_suspect=False, **book_config):
        self.ingest = Ingest()
        self.engine = EngineModel(**book_config)
        self.wait_ns, self.fifo_depth = wait_ns, fifo_depth
        self.kill_on_suspect = kill_on_suspect
        self.kill_quotes = False
        self.clock = 0
        self.expected = None
        self.deadline = None
        self.pending = deque()
        self.queued_records = 0
        self.book_valid = False
        self.recovering = False
        self.switch_error = False
        self.active_packets = []
        self.replay_packets = []
        self.gaps = []
        self.resumes = []

    def _confirm_gap(self):
        self.gaps.append((self.expected, self.pending[0].seq - 1))
        self.deadline = None
        self.book_valid = False
        self.recovering = True
        self.kill_quotes = True

    def _advance(self, now_ns, arriving=None):
        if now_ns < self.clock:
            raise ValueError('arrival times must be nondecreasing')
        self.clock = now_ns
        self.kill_quotes = False
        if self.deadline is not None and now_ns >= self.deadline:
            if now_ns > self.deadline or arriving != self.expected:
                self._confirm_gap()

    def advance(self, now_ns):
        """Poll the wait window even when no datagram arrives."""
        self._advance(now_ns)

    @staticmethod
    def _apply(book, packet):
        for record in packet.records:
            book.event(event_from_word(record & (TLAST - 1), record >> 256))

    def _forward(self, packet):
        self._apply(self.engine.books[self.engine.act], packet)
        self.expected = (packet.seq + 1) & M32
        self.book_valid = True
        self.active_packets.append(packet.seq)

    def _pop(self):
        packet = self.pending.popleft()
        self.queued_records -= len(packet.records)
        return packet

    def _drain(self):
        while self.pending and self.pending[0].seq <= self.expected:
            packet = self._pop()
            if packet.seq == self.expected:
                self._forward(packet)
        if not self.pending:
            self.deadline = None

    def receive(self, feed, payload, now_ns):
        """Accept a complete UDP payload and route its packed order events."""
        if feed not in ('A', 'B'):
            raise ValueError('feed must be A or B')
        result = self.ingest.inspect(payload)
        if result is None:
            self._advance(now_ns)
            return None
        packet, tag = result
        self._advance(now_ns, packet.seq)
        buffered = self.recovering or (self.expected is not None and packet.seq > self.expected)
        if buffered and self.queued_records + len(packet.records) > self.fifo_depth:
            if self.deadline is not None:
                self._confirm_gap()
            raise Backpressure('recovery FIFO cannot accept the complete packet')
        self.ingest.commit(tag)

        if buffered:
            self.pending.append(packet)
            self.queued_records += len(packet.records)
            if not self.recovering and self.deadline is None:
                self.deadline = now_ns + self.wait_ns
                self.kill_quotes = self.kill_on_suspect
            if self.deadline is not None and (self.wait_ns == 0 or self.queued_records == self.fifo_depth):
                self._confirm_gap()
        elif self.expected is None or packet.seq == self.expected:
            self._forward(packet)
            self._drain()
        return packet

    def recover(self, snapshot_seq, records):
        """Load 196-bit live orders, replay the FIFO, and atomically switch books."""
        if not self.recovering or self.switch_error:
            raise RuntimeError('no recovery episode accepting a snapshot')
        recovery = self.engine.books[self.engine.rec]
        recovery.begin(snapshot_seq)
        for row in records:
            recovery.snap_record((row >> 32) & M64, (row >> 195) & 1, s64(row >> 96),
                                 (row >> 160) & M32, row & M32)
        recovery.end(snapshot_seq)
        last = snapshot_seq
        while self.pending:
            packet = self.pending[0]
            if s32(packet.seq - snapshot_seq) <= 0:
                self._pop()
                continue
            if packet.seq != ((last + 1) & M32):
                self.switch_error = True
                return False
            self._apply(recovery, self._pop())
            last = packet.seq
            self.replay_packets.append(last)

        if not self.engine.switch():
            self.switch_error = True
            return False
        self.expected = (last + 1) & M32
        self.resumes.append(self.expected)
        self.recovering = False
        self.book_valid = True
        return True

    def top(self):
        book = self.engine.books[self.engine.act]
        valid = self.book_valid and book.last_valid
        bids, asks = book.top() if valid else ((), ())
        return BookView(valid, book.last_seq if book.last_valid else None, tuple(bids), tuple(asks))
