#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Unit tests of moo.py on a synthetic file built here (no capture data)."""
import gzip
import os
import struct
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import moo  # noqa: E402


def chunk(tag, payload):
    return tag.encode('ascii') + struct.pack('<I', len(payload)) + payload


def regs(values, order=moo.REG16):
    mask = 0
    data = b''
    for bit, name in enumerate(order):
        if name in values:
            mask |= 1 << bit
            data += struct.pack('<H', values[name])
    return struct.pack('<H', mask) + data


def build():
    init = {n: i * 0x111 for i, n in enumerate(moo.REG16)}
    ram = [(0x1000, 0x90), (0x1001, 0xF4)]
    state0 = chunk('REGS', regs(init)) + chunk('RAM ', struct.pack('<I', 2) + b''.join(
        struct.pack('<IB', a, v) for a, v in ram))
    state1 = chunk('REGS', regs({'ip': 0x0002})) + chunk('RAM ', struct.pack('<I', 0))
    cyc = [(0x0D, 0x001000, 0, 0, 0, 0, 0xFFFF, 13, 1, 0, 0),
           (0x0C, 0xFFFFFF, 0, 4, 0, 0, 0xF490, 15, 2, 0, 0),
           (0x0D, 0x000002, 0, 0, 0, 0, 0x0000, 4, 1, 0, 0)]
    test = struct.pack('<I', 0)
    test += chunk('GMET', b'\x00' * 10)        # unknown chunk: must be skipped
    test += chunk('NAME', struct.pack('<I', 3) + b'nop')
    test += chunk('BYTS', struct.pack('<I', 2) + b'\x90\xF4')
    test += chunk('INIT', state0) + chunk('FINA', state1)
    test += chunk('CYCL', struct.pack('<I', len(cyc)) + b''.join(moo.CYCLE.pack(*c) for c in cyc))
    test += chunk('EXCP', struct.pack('<BI', 13, 0x7FFE))
    test += chunk('HASH', bytes(range(20)))
    meta = struct.pack('<BBBI8sIQB3s', 1, 0, 6, 0x90, b'nop     ', 1, 1234, 0, b'\0\0\0')
    head = struct.pack('<BBBBI4s', 1, 1, 0, 0, 1, b'C286')
    return chunk('MOO ', head) + chunk('META', meta) + chunk('TEST', test)


class MooTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, '90.MOO.gz')
        with open(self.path, 'wb') as f:
            f.write(gzip.compress(build()))

    def tearDown(self):
        self.dir.cleanup()

    def test_header_and_meta(self):
        m = moo.MooFile(self.path)
        self.assertEqual(m.version, (1, 1))
        self.assertEqual(m.cpu_id, 'C286')
        self.assertEqual(len(m), 1)
        self.assertEqual(m.meta['mnemonic'], 'nop')
        self.assertEqual(m.meta['opcode'], 0x90)

    def test_test_chunk(self):
        t = moo.MooFile(self.path).test(0)
        self.assertEqual(t['name'], 'nop')
        self.assertEqual(t['bytes'], b'\x90\xF4')
        self.assertEqual(t['initial']['regs']['flags'], 13 * 0x111)
        self.assertEqual(t['initial']['ram'], [(0x1000, 0x90), (0x1001, 0xF4)])
        self.assertEqual(t['final']['regs'], {'ip': 2})
        self.assertEqual(t['exception'], {'number': 13, 'flag_address': 0x7FFE})
        self.assertEqual(t['hash'], bytes(range(20)).hex())
        d = [moo.decode_cycle(c) for c in t['cycles']]
        self.assertEqual([x['t'] for x in d], ['Ts', 'Tc', 'Ts'])
        self.assertEqual([x['status_name'] for x in d], ['CODE', 'PASV', 'HALT'])
        self.assertEqual(d[0]['bhe_n'], 0)
        self.assertEqual(d[0]['lock_n'], 1)
        self.assertEqual(d[1]['mem'], 4)

    def test_count_mismatch_is_an_error(self):
        data = build().replace(struct.pack('<BBBBI4s', 1, 1, 0, 0, 1, b'C286'),
                               struct.pack('<BBBBI4s', 1, 1, 0, 0, 2, b'C286'))
        with open(self.path, 'wb') as f:
            f.write(data)
        with self.assertRaises(moo.MooError):
            moo.MooFile(self.path)

    def test_flags_mask(self):
        meta = {'opcodes': {'F6': {'reg': {'4': {'flags-mask': 65323}}}, '00': {'status': 'normal'}}}
        self.assertEqual(moo.flags_mask(meta, 'F6.4'), 65323)
        self.assertEqual(moo.flags_mask(meta, '00'), 0xFFFF)
        self.assertEqual(moo.flags_mask(meta, '0F04'), 0xFFFF)


if __name__ == '__main__':
    unittest.main()
