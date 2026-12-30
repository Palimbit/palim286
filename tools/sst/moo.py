#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Reader for MOO test files (SingleStepTests CPU captures).

Written from the published format description "MOO File Format
Specification, Version 1.1" (chunked, little-endian) and the SingleStepTests
80286 README. Standard library only.

A file is a ``MOO `` header chunk followed by top-level chunks (``META``,
optional ``RMSK``/``RM32``, ``TEST``...). Unknown chunks are skipped by their
length, as the specification asks.

Usage as a tool:
    moo.py info FILE.MOO[.gz]
    moo.py dump FILE.MOO[.gz] [--index N] [--count K]
"""
import argparse
import gzip
import hashlib
import json
import struct
import sys

REG16 = ('ax', 'bx', 'cx', 'dx', 'cs', 'ss', 'ds', 'es', 'sp', 'bp', 'si', 'di', 'ip', 'flags')
REG32 = ('cr0', 'cr3', 'eax', 'ebx', 'ecx', 'edx', 'esi', 'edi', 'ebp', 'esp', 'cs', 'ds', 'es',
         'fs', 'gs', 'ss', 'eip', 'eflags', 'dr6', 'dr7')

# 80286 bus status: S0 bit 0, S1 bit 1, M/IO bit 2, COD/INTA bit 3.
BUS286 = {0: 'INTA', 4: 'HALT', 5: 'MEMR', 6: 'MEMW', 9: 'IOR', 10: 'IOW', 13: 'CODE'}
TSTATE286 = {0: 'Ti', 1: 'Ts', 2: 'Tc'}

CYCLE = struct.Struct('<BIBBBBHBBBB')  # 15 bytes
assert CYCLE.size == 15


class MooError(Exception):
    pass


def _chunks(buf, start, end):
    """Yield (tag, payload_start, payload_end) for consecutive chunks."""
    pos = start
    while pos < end:
        if pos + 8 > end:
            raise MooError('truncated chunk header at %d' % pos)
        tag = buf[pos:pos + 4].decode('ascii', 'replace')
        (length,) = struct.unpack_from('<I', buf, pos + 4)
        p0 = pos + 8
        p1 = p0 + length
        if p1 > end:
            raise MooError('chunk %r at %d overruns its parent' % (tag, pos))
        yield tag, p0, p1
        pos = p1


def _regs(buf, p0, names, width):
    fmt = '<H' if width == 2 else '<I'
    (mask,) = struct.unpack_from(fmt, buf, p0)
    out = {}
    pos = p0 + width
    for bit, name in enumerate(names):
        if mask >> bit & 1:
            (out[name],) = struct.unpack_from(fmt, buf, pos)
            pos += width
    return out


def _state(buf, p0, p1):
    st = {'regs': {}, 'ram': [], 'queue': None, 'regs_mask': None}
    for tag, a, b in _chunks(buf, p0, p1):
        if tag == 'REGS':
            st['regs'].update(_regs(buf, a, REG16, 2))
        elif tag == 'RG32':
            st['regs'].update(_regs(buf, a, REG32, 4))
        elif tag == 'RMSK':
            st['regs_mask'] = _regs(buf, a, REG16, 2)
        elif tag == 'RM32':
            st['regs_mask'] = _regs(buf, a, REG32, 4)
        elif tag == 'RAM ':
            (n,) = struct.unpack_from('<I', buf, a)
            st['ram'] = [struct.unpack_from('<IB', buf, a + 4 + 5 * i) for i in range(n)]
        elif tag == 'QUEU':
            (n,) = struct.unpack_from('<I', buf, a)
            st['queue'] = list(buf[a + 4:a + 4 + n])
    return st


def decode_cycle(raw):
    """One 15-byte CYCL entry as a dict (80286 meaning of the fields)."""
    (pins0, addr, seg, mem, io, pins1, data, status, tstate, qop, qbyte) = raw
    return {
        'ale': pins0 & 1,
        'bhe_n': pins0 >> 1 & 1,   # pin level; 0 = upper byte enabled
        'ready': pins0 >> 2 & 1,
        'lock_n': pins0 >> 3 & 1,  # pin level; 0 = locked
        'addr': addr,
        'mem': mem,                # bit 2 read, bit 0 write
        'io': io,
        'data': data,
        'status': status,
        'status_name': BUS286.get(status, 'PASV'),
        't': TSTATE286.get(tstate, 'T%d' % tstate),
    }


def _test(buf, p0, p1):
    (index,) = struct.unpack_from('<I', buf, p0)
    t = {'index': index, 'name': '', 'bytes': b'', 'initial': None, 'final': None,
         'cycles': [], 'exception': None, 'hash': None}
    for tag, a, b in _chunks(buf, p0 + 4, p1):
        if tag == 'NAME':
            (n,) = struct.unpack_from('<I', buf, a)
            t['name'] = buf[a + 4:a + 4 + n].decode('ascii', 'replace')
        elif tag == 'BYTS':
            (n,) = struct.unpack_from('<I', buf, a)
            t['bytes'] = bytes(buf[a + 4:a + 4 + n])
        elif tag == 'INIT':
            t['initial'] = _state(buf, a, b)
        elif tag == 'FINA':
            t['final'] = _state(buf, a, b)
        elif tag == 'CYCL':
            (n,) = struct.unpack_from('<I', buf, a)
            t['cycles'] = [CYCLE.unpack_from(buf, a + 4 + 15 * i) for i in range(n)]
        elif tag == 'EXCP':
            num, flag_addr = struct.unpack_from('<BI', buf, a)
            t['exception'] = {'number': num, 'flag_address': flag_addr}
        elif tag == 'HASH':
            t['hash'] = bytes(buf[a:a + 20]).hex()
        elif tag == 'IDX ':
            pass
    return t


def read_bytes(path):
    with open(path, 'rb') as f:
        data = f.read()
    if data[:2] == b'\x1f\x8b':
        data = gzip.decompress(data)
    return data


class MooFile:
    """Parsed header and metadata; tests are decoded lazily by ``tests()``."""

    def __init__(self, path):
        self.path = path
        self.buf = read_bytes(path)
        self.sha256 = hashlib.sha256(self.buf).hexdigest()
        it = _chunks(self.buf, 0, len(self.buf))
        tag, a, b = next(it, (None, 0, 0))
        if tag != 'MOO ':
            raise MooError('%s: not a MOO file' % path)
        major, minor, _r0, _r1, count = struct.unpack_from('<BBBBI', self.buf, a)
        self.version = (major, minor)
        self.test_count = count
        self.cpu_id = self.buf[a + 8:a + 12].decode('ascii', 'replace')
        self.meta = None
        self.regs_mask = None
        self._test_spans = []
        for tag, a, b in it:
            if tag == 'META':
                f = struct.unpack_from('<BBBI8sIQB', self.buf, a)
                self.meta = {'major': f[0], 'minor': f[1], 'cpu_type': f[2], 'opcode': f[3],
                             'mnemonic': f[4].decode('ascii', 'replace').rstrip(),
                             'test_count': f[5], 'seed': f[6], 'cpu_mode': f[7]}
            elif tag in ('RMSK', 'RM32'):
                self.regs_mask = _regs(self.buf, a, REG16 if tag == 'RMSK' else REG32,
                                       2 if tag == 'RMSK' else 4)
            elif tag == 'TEST':
                self._test_spans.append((a, b))
        if len(self._test_spans) != count:
            raise MooError('%s: header says %d tests, file holds %d'
                           % (path, count, len(self._test_spans)))

    def __len__(self):
        return len(self._test_spans)

    def test(self, i):
        return _test(self.buf, *self._test_spans[i])

    def tests(self):
        for a, b in self._test_spans:
            yield _test(self.buf, a, b)


def load_revocations(path):
    """Hashes (lower-case hex) listed in a revocation_list.txt."""
    out = set()
    with open(path, encoding='utf-8') as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith('#'):
                out.add(line.lower())
    return out


def flags_mask(metadata, form):
    """Mask of defined flags for a test file stem such as '00', 'F6.1' or '0F04'.

    Bits cleared in the mask are undefined after the instruction (metadata
    "flags-mask"); 0xFFFF when the metadata gives none.
    """
    ops = metadata.get('opcodes', {})
    parts = form.upper().split('.')
    entry = ops.get(parts[0])
    if entry and len(parts) > 1 and 'reg' in entry:
        entry = entry['reg'].get(parts[1])
    if not entry:
        return 0xFFFF
    return entry.get('flags-mask', 0xFFFF)


def main(argv=None):
    ap = argparse.ArgumentParser(description='Inspect MOO test files')
    sub = ap.add_subparsers(dest='cmd', required=True)
    p = sub.add_parser('info')
    p.add_argument('file')
    p = sub.add_parser('dump')
    p.add_argument('file')
    p.add_argument('--index', type=int, default=0)
    p.add_argument('--count', type=int, default=1)
    a = ap.parse_args(argv)
    m = MooFile(a.file)
    if a.cmd == 'info':
        print(json.dumps({'file': a.file, 'sha256': m.sha256, 'version': m.version,
                          'cpu': m.cpu_id, 'tests': len(m), 'meta': m.meta,
                          'regs_mask': m.regs_mask}, indent=1))
        return 0
    for i in range(a.index, min(len(m), a.index + a.count)):
        t = m.test(i)
        print('test %d %s bytes=%s hash=%s exception=%s'
              % (t['index'], t['name'], t['bytes'].hex(), t['hash'], t['exception']))
        print('  initial', t['initial']['regs'], 'ram', len(t['initial']['ram']))
        print('  final  ', t['final']['regs'], 'ram', t['final']['ram'])
        for c in t['cycles']:
            d = decode_cycle(c)
            print('   %s %-4s addr=%06X data=%04X bhe_n=%d lock_n=%d mem=%d io=%d'
                  % (d['t'], d['status_name'], d['addr'], d['data'], d['bhe_n'],
                     d['lock_n'], d['mem'], d['io']))
    return 0


if __name__ == '__main__':
    sys.exit(main())
