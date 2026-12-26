"""Read and write WoW SavedVariables (plain Lua data) with the standard library only.

The file is parsed as data and never executed. Tables whose keys are exactly 1..n become lists, like tools/load_sv.py.
"""
import re

TOK = re.compile(r'''\s*(?:--[^\n]*\n\s*)*(?:
    (?P<str>"(?:[^"\\]|\\.)*") | (?P<num>-?(?:0x[0-9a-fA-F]+|\d+\.?\d*(?:[eE][+-]?\d+)?|\.\d+|inf|nan)) |
    (?P<name>[A-Za-z_]\w*) | (?P<sym>[{}\[\]=,;]) )''', re.X | re.S)
ESC = re.compile(r'\\(\d{1,3}|.)', re.S)
ESCAPES = {'n': '\n', 't': '\t', 'r': '\r', 'a': '\a', 'b': '\b', 'f': '\f', 'v': '\v'}


def _unesc(s):
    if '\\' not in s:
        return s
    return ESC.sub(lambda m: chr(int(m.group(1))) if m.group(1).isdigit() else ESCAPES.get(m.group(1), m.group(1)), s)


class SVError(ValueError):
    pass


def loads(text):
    """{variable name: value} for every top-level assignment. Raises SVError on a cut-off or malformed file."""
    out, pos, end = {}, 0, len(text)
    match = TOK.match

    def tok():
        nonlocal pos
        m = match(text, pos)
        if not m:
            if text[pos:].strip() == '':
                return None, None
            raise SVError('unexpected text at byte %d: %r' % (pos, text[pos:pos + 30]))
        pos = m.end()
        return m.lastgroup, m.group(m.lastgroup)

    def scalar(kind, v):
        if kind == 'str':
            return _unesc(v[1:-1])
        if kind == 'num':
            try:
                return int(v, 0) if not re.search(r'[.eEin]', v) or v.lower().startswith(('0x', '-0x')) else float(v)
            except ValueError:
                return float(v)
        if kind == 'name' and v in ('true', 'false', 'nil'):
            return {'true': True, 'false': False, 'nil': None}[v]
        raise SVError('unexpected %r at byte %d' % (v, pos))

    def value(kind, v):
        if not (kind == 'sym' and v == '{'):
            return scalar(kind, v)
        t, n = {}, 0
        while True:
            kind, v = tok()
            if kind is None:
                raise SVError('file ends inside a table')
            if kind == 'sym' and v == '}':
                break
            if kind == 'sym' and v in ',;':
                continue
            if kind == 'sym' and v == '[':
                key = scalar(*tok())
                if tok()[1] != ']' or tok()[1] != '=':
                    raise SVError('bad key at byte %d' % pos)
                val = value(*tok())
            elif kind == 'name' and v not in ('true', 'false', 'nil'):
                key = v
                if tok()[1] != '=':
                    raise SVError('bad key at byte %d' % pos)
                val = value(*tok())
            else:
                val = value(kind, v)
                n += 1
                key = n
            if val is not None:
                t[key] = val
        if t and all(type(k) is int for k in t) and len(t) == max(t) and min(t) == 1:
            return [t[i] for i in range(1, len(t) + 1)]
        return t

    while pos < end:
        kind, name = tok()
        if kind is None:
            break
        if kind != 'name' or tok()[1] != '=':
            raise SVError('expected an assignment at byte %d' % pos)
        out[name] = value(*tok())
    return out


def load(path):
    with open(path, encoding='utf-8', errors='replace') as f:
        return loads(f.read())


def items(t):
    """(key, value) pairs of a table that may have been turned into a list"""
    if isinstance(t, list):
        return list(enumerate(t, 1))
    return list((t or {}).items())


def quote(s):
    s = s.replace('\\', '\\\\').replace('"', '\\"').replace('\n', '\\n').replace('\r', '\\r')
    return '"' + re.sub(r'[\x00-\x1f]', lambda m: '\\%03d' % ord(m.group()), s) + '"'


def dumps(v):
    """one Lua expression for a value made of dicts, lists, strings, numbers and booleans"""
    if v is None:
        return 'nil'
    if v is True or v is False:
        return 'true' if v else 'false'
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return repr(int(v)) if v == int(v) and abs(v) < 1e15 else repr(v)
    if isinstance(v, str):
        return quote(v)
    if isinstance(v, (list, tuple)):
        return '{' + ','.join(dumps(x) for x in v) + '}'
    if isinstance(v, dict):
        return '{' + ','.join('[%s]=%s' % (dumps(k), dumps(x)) for k, x in v.items() if x is not None) + '}'
    raise TypeError(type(v))
