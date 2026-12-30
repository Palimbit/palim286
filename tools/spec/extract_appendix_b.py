#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Draft the clock table of Intel 210498-005 Appendix B from its text layer.

Input: the text that poppler ``pdftotext -layout`` produces from the local
copy of "80286 and 80287 Programmer's Reference Manual" (210498-005), one
page per form feed. The manual is not part of this repository; pass the text
file as an argument.

Output: JSON rows, one per printed row of an instruction table, with the PDF
page, the printed page (B-n), the opcode, the instruction, the clock field
as printed, the parsed counts and the short case text where one form has
several rows (protected-mode cases). The text layer is OCR of a scan: every
row keeps ``raw`` and a ``review`` list naming what the normaliser changed.
A row is promoted to ``checked`` only by spec/clocks_review.json, after the
page image has been looked at (see spec/README.md).
"""
import argparse
import json
import re
import sys

HEADER = re.compile(r'Op\s*code.*In[s8]tr\w*.*Cl\w*ck', re.I)
STOP = re.compile(r'^\s*(FLAGS|OPERATION|PROTECTED MODE|REAL ADDRESS|NOTE\b|[^\w\s(]*(Add|When|If)\b|\(\d\)\s*=)', re.I)
CLOCKS = re.compile(r"^[.']?([0-9]|S\+)[0-9A-Za-z,=()+*'.\-]*$")
FIRST_PAGE_B = 209  # PDF page of printed page B-1


GROUP = {'80', '81', '83', '8F', 'C0', 'C1', 'C6', 'C7', 'D0', 'D1', 'D2', 'D3',
         'F6', 'F7', 'FE', 'FF'}


def fix_hex(fields):
    """OCR in the opcode column: O->0, I/l->1 inside hex tokens; /n after group opcodes."""
    out = []
    for tok in ' '.join(fields).replace(',', ' ').split():
        if tok in ('Ir', 'If', 'lr', '/f', 'If'):
            tok = '/r'
        elif re.fullmatch(r'[I/l1][0-7]', tok) and out and (out[-1] in GROUP or out[-2:-1] == ['0F']):
            tok = '/' + tok[1]
        elif len(tok) == 2 and re.fullmatch(r'[0-9A-FOIlS]{2}', tok) and re.search(r'[0-9OIl]', tok):
            tok = tok.replace('O', '0').replace('I', '1').replace('l', '1').replace('S', '5')
        elif re.fullmatch(r'[0-9A-F]{2}\+', tok):
            pass
        out.append(tok)
    return re.sub(r'\s*\+\s*', '+', ' '.join(out))


MNEMONIC_FIX = {'AAO': 'AAD', 'C8W': 'CBW', 'CLO': 'CLD', 'CWO': 'CWD', 'SEE': 'SBB',
                'LLDT': 'LLDT', 'SLOT': 'SIDT', 'IM,LJL': 'IMUL'}


def fix_instruction(text):
    """Normalise OCR in the instruction column; the result is reviewed against the image."""
    t = re.sub(r'\s+', ' ', text.strip(" .'")).replace('IM,lJL', 'IMUL')
    first, _, rest = t.partition(' ')
    first = first.replace('.', ' ').strip()
    if ' ' in first:
        first, more = first.split(' ', 1)
        rest = (more + ' ' + rest).strip()
    m = re.fullmatch(r'([A-Z][A-Z0-9]+)([a-z].*)', first)
    if m:
        first, rest = m.group(1), (m.group(2) + ' ' + rest).strip()
    up = first.upper()
    if first == 'LlDT':
        up = 'LIDT'
    if up.endswith('8'):
        up = up[:-1] + 'B'
    up = MNEMONIC_FIX.get(up, up)
    rest = re.sub(r'\b[fF]([bw])\b', r'r\1', rest)
    rest = re.sub(r'\b([ermdx])W\b', r'\1w', rest)
    rest = re.sub(r'\b[fF]W\b', 'rw', rest)
    rest = re.sub(r'\bOX\b', 'DX', rest)
    rest = re.sub(r'\bOS\b', 'DS', rest)
    rest = rest.replace('AL.,', 'AL,').replace(' ,', ',')
    rest = re.sub(r',O$', ',0', rest)
    return (up + ' ' + rest).strip()


def parse_clocks(field):
    """Split a printed clock field such as '7,noj=3', '2,mem=7' or '17,pm=19'."""
    review = []
    f = field.strip().strip("'.").replace(' ', '')
    g = re.sub(r'(?<=[\d,=])[Oo]|[Oo](?=[\d,])', '0', f)
    g = re.sub(r'(?<=\d)t|t(?=[\d,])', '1', g)
    g = re.sub(r'^S(?=\+)', '5', g)
    g = g.replace('not=', 'noj=').replace('nol=', 'noj=').replace('rnem', 'mem')
    if g != f:
        review.append('ocr-normalised:%s->%s' % (f, g))
    parts = {}
    for piece in g.split(','):
        if not piece:
            continue
        m = re.fullmatch(r'(mem|pm|noj)=(.+)', piece, re.I)
        if m:
            parts[m.group(1).lower()] = m.group(2)
        elif 'base' not in parts:
            parts['base'] = piece
        else:
            review.append('extra-piece:' + piece)
    for k, v in parts.items():
        if not re.fullmatch(r'[0-9]+(\([0-9]\))?(\+[0-9]*\*?[A-Za-z]+|\+[0-9]+)*\*?', v):
            review.append('unusual-count:%s=%s' % (k, v))
    return parts, review


def split_row(line):
    """Fields separated by two or more spaces: opcode..., instruction, clocks, description."""
    fields = [f for f in re.split(r'\s{2,}', line.strip()) if f]
    for k in range(1, len(fields)):
        prev = fields[k - 1]
        if re.fullmatch(r'[0-9A-FOIl]{2}(\s+\S+)*', prev) and not re.search(r'[a-z]{2}|[A-Z]{3}', prev):
            continue  # still in the opcode column
        if CLOCKS.match(fields[k]) and re.search(r'[A-Za-z]', prev):
            return fields[:k - 1], fields[k - 1], fields[k], ' '.join(fields[k + 1:])
    return None


def extract(text):
    pages = text.split('\f')
    rows = []
    for index, page in enumerate(pages, 1):
        lines = page.splitlines()
        h = next((i for i, l in enumerate(lines) if HEADER.search(l)), None)
        if h is None:
            continue
        title = next((l.strip() for l in reversed(lines[:h]) if l.strip()
                      and 'INSTRUCTION SET' not in l.upper()), '')
        for line in lines[h + 1:]:
            if not line.strip():
                continue
            if STOP.match(line):
                break
            parts = split_row(line)
            if parts is None:
                if rows and rows[-1]['pdf_page'] == index and not re.match(r'^\s{0,4}\S', line[:5] + 'x'):
                    rows[-1]['case'] = (rows[-1]['case'] + ' ' + line.strip()).strip()
                continue
            opcode, instr, clocks, desc = parts
            parsed, review = parse_clocks(clocks)
            if 'base' not in parsed:
                review.append('no-clock-count')
            rows.append({
                'pdf_page': index,
                'printed_page': 'B-%d' % (index - FIRST_PAGE_B + 1),
                'section': title,
                'opcode': fix_hex(opcode),
                'instruction': fix_instruction(instr),
                'clocks_raw': clocks,
                'clocks': parsed,
                'case': desc[:70],
                'raw': line.rstrip(),
                'review': review,
                'status': 'ocr-draft',
            })
    return rows


def apply_review(rows, review):
    """Apply corrections made by reading the page image.

    ``pages`` maps a PDF page to its check: ``rows`` (when present) replaces
    every row of that page with the transcription given; ``fix`` maps a row
    index on the page to corrected fields. Every row of a listed page becomes
    ``checked`` with the date of the check.
    """
    out = []
    pages = review.get('pages', {})
    by_page = {}
    for r in rows:
        by_page.setdefault(r['pdf_page'], []).append(r)
    for key in sorted(set(by_page) | {int(k) for k in pages}):
        page_rows = by_page.get(key, [])
        check = pages.get(str(key))
        if check is None:
            out.extend(page_rows)
            continue
        if 'rows' in check:
            page_rows = []
            for t in check['rows']:
                page_rows.append({
                    'pdf_page': key,
                    'printed_page': 'B-%d' % (key - FIRST_PAGE_B + 1),
                    'section': check.get('section', ''),
                    'opcode': t[0], 'instruction': t[1], 'clocks_raw': t[2],
                    'clocks': parse_clocks(t[2])[0], 'case': t[3] if len(t) > 3 else '',
                    'raw': '', 'review': ['transcribed-from-image'],
                })
        for idx, fields in check.get('fix', {}).items():
            r = page_rows[int(idx)]
            for k, v in fields.items():
                r['review'].append('image-fix:%s:%s->%s' % (k, r.get(k) if k != 'clocks_raw' else r['clocks_raw'], v))
                r[k] = v
            if 'clocks_raw' in fields:
                r['clocks'] = parse_clocks(fields['clocks_raw'])[0]
        for r in page_rows:
            if 'section' in check:
                r['section'] = check['section']
            if 'note' in check:
                r['page_note'] = check['note']
            r['status'] = 'checked'
            r['checked'] = check['date']
        out.extend(page_rows)
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('text', help='pdftotext -layout output of 210498-005')
    ap.add_argument('--review', help='spec/clocks_review.json: rows added or corrected by looking at the page image')
    ap.add_argument('--output', required=True)
    a = ap.parse_args()
    with open(a.text, encoding='utf-8', errors='replace') as f:
        rows = extract(f.read())
    if a.review:
        with open(a.review, encoding='utf-8') as f:
            rows = apply_review(rows, json.load(f))
    for r in rows:
        r.pop('raw', None)  # verbatim OCR lines stay in the local draft only
    doc = {
        'schema': 'palim286-spec-clocks-v1',
        'source': {
            'document': "Intel 80286 and 80287 Programmer's Reference Manual",
            'order_number': '210498-005',
            'year': 1987,
            'part': 'Appendix B, "The 80286 Instruction Set", Clocks column',
            'notes_page': {'pdf_page': 214, 'printed_page': 'B-6'},
        },
        'rows': rows,
    }
    with open(a.output, 'w', encoding='utf-8', newline='\n') as f:
        json.dump(doc, f, indent=1, ensure_ascii=True)
        f.write('\n')
    flagged = sum(1 for r in rows if r['review'])
    print('%d rows, %d with review notes' % (len(rows), flagged))
    return 0


if __name__ == '__main__':
    sys.exit(main())
