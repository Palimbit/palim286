# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Locate and run Icarus Verilog. No downloads; the tool must be installed.

The reference version is Icarus Verilog 13.0. PALIM_IVERILOG_HOME points at
its installation prefix (the directory holding bin/iverilog); otherwise
iverilog and vvp are taken from PATH. Another version runs with a warning.
PALIM_TOOLCHAIN_BIN, when set, is put first on PATH for the tools, so their
runtime libraries are found (on Windows, the MSYS2 ucrt64 bin directory).
"""
import os
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


ENV = dict(os.environ)
_extra = [os.environ.get('PALIM_TOOLCHAIN_BIN')]
if os.environ.get('PALIM_IVERILOG_HOME'):
    _extra.insert(0, str(Path(os.environ['PALIM_IVERILOG_HOME']) / 'bin'))
ENV['PATH'] = os.pathsep.join([p for p in _extra if p] + [ENV.get('PATH', '')])


def _tool(name):
    home = os.environ.get('PALIM_IVERILOG_HOME')
    exe = name + ('.exe' if os.name == 'nt' else '')
    if home:
        p = Path(home) / 'bin' / exe
        if p.is_file():
            return str(p)
    found = shutil.which(name, path=ENV['PATH'])
    if not found:
        raise SystemExit('%s not found: set PALIM_IVERILOG_HOME or PATH' % name)
    return found


REFERENCE_VERSION = 'Icarus Verilog version 13.0'
_checked = []


def _check_version(exe):
    if _checked:
        return
    _checked.append(exe)
    r = subprocess.run([exe, '-V'], capture_output=True, text=True, env=ENV)
    first = (r.stdout or r.stderr).splitlines()[:1]
    if not first or not first[0].startswith(REFERENCE_VERSION):
        print('warning: reference is %s, found: %s'
              % (REFERENCE_VERSION, first[0] if first else 'unknown'))


def compile_and_run(sources, top, work, plusargs=(), defines=(), log=None, params=()):
    """Compile ``sources`` with -g2012 into ``work`` and run ``top``; return stdout."""
    work = Path(work)
    work.mkdir(parents=True, exist_ok=True)
    out = work / (top + '.vvp')
    _check_version(_tool('iverilog'))
    cmd = [_tool('iverilog'), '-g2012', '-s', top, '-o', str(out)]
    cmd += ['-D' + d for d in defines]
    cmd += ['-P%s.%s' % (top, p) for p in params]
    # include files sit next to the sources that include them
    cmd += ['-I' + d for d in dict.fromkeys(str(Path(s).parent) for s in sources)]
    cmd += [str(s) for s in sources]
    r = subprocess.run(cmd, capture_output=True, text=True, env=ENV)
    if r.returncode != 0:
        raise SystemExit('iverilog failed:\n' + r.stdout + r.stderr)
    r = subprocess.run([_tool('vvp'), '-n', str(out)] + ['+' + p for p in plusargs],
                       capture_output=True, text=True, env=ENV)
    text = r.stdout + r.stderr
    if log:
        Path(log).write_text(text, encoding='utf-8')
    if r.returncode != 0:
        raise SystemExit('vvp failed (%d):\n%s' % (r.returncode, text[-4000:]))
    return text
