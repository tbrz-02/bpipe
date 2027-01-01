#!/usr/bin/env python3
"""Independent, stdlib-only reference oracle for `bpipe` (SYSTEM_DESIGN.md v2.5).

This file is the *truth* for the 8-case edge-case truth table in SYSTEM_DESIGN.md §6 and
for the CLI grammar in §4/§5. It is deliberately written from the prose contract only:
no float arithmetic is used anywhere (D1), the amount is parsed lexically into exact
i64 minor units, and the strict 4-key schema (D2) is enforced structurally.

Contract implemented here (and only here):

  exit 0  ... success
  exit 2  ... INVALID_USAGE
  exit 3  ... EMPTY_INPUT (case 1), IO_ERROR (case 8)
  exit 4  ... MALFORMED_JSON (case 2), INVALID_UTF8 (case 3)
  exit 5  ... LINE_TOO_LONG (case 4), INTEGER_OVERFLOW (case 5)

  stdout (filter)  {"id":..,"category":..,"amount_minor":..,"ok":..}\\n   per matching row, immediately
  stdout (summary) {"rows":..,"sum_minor":..,"ok_count":..,"bad_count":..}\\n
  stderr           {"error":"CODE","detail":"..."}\\n  (single line, on every non-zero exit)

Usage: ref_oracle.py --mode <summary|filter> [--field ..] [--op ..] [--value ..] [--input ..]
"""

import json
import re
import sys

EXIT_OK = 0
EXIT_USAGE = 2
EXIT_IO = 3
EXIT_JSON = 4
EXIT_LIMIT = 5

LINE_CAP = 1048576
I64_MAX = (1 << 63) - 1
I64_MIN = -(1 << 63)

# D1: the ONLY numeric form accepted. No sign other than '-', digits required on both
# sides of the point, at most two decimals, no exponent, no whitespace, no '+' sign.
AMOUNT_PATTERN = re.compile(r"-?[0-9]+(?:\.[0-9]{1,2})?")

FIELDS = ("id", "category", "amount", "ok")
OPS = ("eq", "ne", "gt", "lt", "gte", "lte")
STRING_OPS = ("eq", "ne")
NUMBER_OPS = ("eq", "ne", "gt", "lt", "gte", "lte")
BOOL_OPS = ("eq", "ne")

KNOWN_KEYS = frozenset(FIELDS)

ESCAPES = {
    '"': '"',
    "\\": "\\",
    "/": "/",
    "b": "\b",
    "f": "\f",
    "n": "\n",
    "r": "\r",
    "t": "\t",
}
HEX = "0123456789abcdefABCDEF"


class SchemaFail(Exception):
    """A line that violates the strict 4-key schema (case 2)."""


class UsageFail(Exception):
    """Bad command line (exit 2)."""


# --------------------------------------------------------------------------------------
# CLI (§4)
# --------------------------------------------------------------------------------------
def parse_cli(argv):
    cfg = {"mode": None, "field": None, "op": None, "value": None, "input": None}
    seen = set()
    i = 0
    while i < len(argv):
        flag = argv[i]
        if flag not in ("--mode", "--field", "--op", "--value", "--input"):
            raise UsageFail("unknown argument %r" % (flag,))
        if flag in seen:
            raise UsageFail("duplicate flag %s" % flag)
        seen.add(flag)
        if i + 1 >= len(argv):
            raise UsageFail("missing value for %s" % flag)
        val = argv[i + 1]
        cfg[flag[2:]] = val
        i += 2

    if cfg["mode"] is None:
        raise UsageFail("missing --mode")
    if cfg["mode"] not in ("summary", "filter"):
        raise UsageFail("invalid --mode %r" % (cfg["mode"],))

    if cfg["mode"] == "summary":
        for stray in ("field", "op", "value"):
            if cfg[stray] is not None:
                raise UsageFail("--%s is not allowed in summary mode" % stray)
        return cfg

    # filter mode
    if cfg["field"] is None:
        raise UsageFail("filter mode requires --field")
    if cfg["field"] not in FIELDS:
        raise UsageFail("invalid --field %r" % (cfg["field"],))
    if cfg["value"] is None:
        raise UsageFail("filter mode requires --value")
    op = cfg["op"] if cfg["op"] is not None else "eq"
    if op not in OPS:
        raise UsageFail("invalid --op %r" % (cfg["op"],))

    if cfg["field"] in ("id", "category"):
        if op not in STRING_OPS:
            raise UsageFail("op %r is not valid for the string field %r" % (op, cfg["field"]))
    elif cfg["field"] == "ok":
        if op not in BOOL_OPS:
            raise UsageFail("op %r is not valid for the boolean field 'ok'" % (op,))
        if cfg["value"] not in ("true", "false"):
            raise UsageFail("--value for the boolean field 'ok' must be true or false")
    else:  # amount
        if op not in NUMBER_OPS:
            raise UsageFail("op %r is not valid for the numeric field 'amount'" % (op,))
        try:
            cfg["value_minor"] = parse_amount_minor(cfg["value"].encode("utf-8", "surrogatepass"))
        except SchemaFail:
            raise UsageFail("--value for the numeric field 'amount' is not a fixed-point decimal")

    cfg["op"] = op
    return cfg


# --------------------------------------------------------------------------------------
# D1 lexical fixed point -> exact i64 minor units (never f64)
# --------------------------------------------------------------------------------------
def parse_amount_minor(raw):
    try:
        text = raw.decode("ascii")
    except UnicodeDecodeError:
        raise SchemaFail("amount is not ASCII digits")
    if not AMOUNT_PATTERN.fullmatch(text):
        raise SchemaFail("amount is not a fixed-point decimal with at most 2 decimal places")
    negative = text.startswith("-")
    body = text[1:] if negative else text
    if "." in body:
        whole, frac = body.split(".")
        frac = (frac + "00")[:2]
    else:
        whole, frac = body, "00"
    total = int(whole) * 100 + int(frac)
    if negative:
        total = -total
    if total > I64_MAX or total < I64_MIN:
        raise SchemaFail("amount_minor is out of i64 range")
    return total


# --------------------------------------------------------------------------------------
# Strict JSON (D2): a single flat object, exactly the 4 keys, each exactly once
# --------------------------------------------------------------------------------------
class Scanner(object):
    def __init__(self, text):
        self.text = text
        self.i = 0
        self.n = len(text)

    def skip_ws(self):
        while self.i < self.n and self.text[self.i] in " \t":
            self.i += 1

    def peek(self):
        if self.i >= self.n:
            return ""
        return self.text[self.i]

    def take(self):
        ch = self.text[self.i]
        self.i += 1
        return ch

    def expect(self, ch, what):
        if self.i >= self.n or self.text[self.i] != ch:
            raise SchemaFail("expected %s" % what)
        self.i += 1

    def string(self):
        self.expect('"', "a string")
        out = []
        while True:
            if self.i >= self.n:
                raise SchemaFail("unterminated string")
            ch = self.take()
            if ch == '"':
                return "".join(out)
            if ch < " ":
                raise SchemaFail("raw control character in string")
            if ch != "\\":
                out.append(ch)
                continue
            if self.i >= self.n:
                raise SchemaFail("unterminated escape")
            esc = self.take()
            if esc in ESCAPES:
                out.append(ESCAPES[esc])
                continue
            if esc != "u":
                raise SchemaFail("invalid string escape")
            out.append(self.unicode_escape())

    def unicode_escape(self):
        if self.i + 4 > self.n:
            raise SchemaFail("truncated \\u escape")
        digits = self.text[self.i:self.i + 4]
        for ch in digits:
            if ch not in HEX:
                raise SchemaFail("invalid \\u escape")
        self.i += 4
        code = int(digits, 16)
        if 0xD800 <= code <= 0xDBFF:
            # high surrogate: must be followed by a low surrogate pair
            if self.i + 6 > self.n or self.text[self.i:self.i + 2] != "\\u":
                raise SchemaFail("lone high surrogate")
            low_digits = self.text[self.i + 2:self.i + 6]
            for ch in low_digits:
                if ch not in HEX:
                    raise SchemaFail("invalid \\u escape")
            low = int(low_digits, 16)
            if not (0xDC00 <= low <= 0xDFFF):
                raise SchemaFail("lone high surrogate")
            self.i += 6
            return chr(0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00))
        if 0xDC00 <= code <= 0xDFFF:
            raise SchemaFail("lone low surrogate")
        return chr(code)

    def literal(self, word):
        if self.text[self.i:self.i + len(word)] != word:
            raise SchemaFail("expected %s" % word)
        self.i += len(word)

    def number_token(self):
        start = self.i
        while self.i < self.n and self.text[self.i] not in " \t,}":
            self.i += 1
        if start == self.i:
            raise SchemaFail("expected a number")
        return self.text[start:self.i]


def parse_record(line_bytes):
    """line_bytes: one UTF-8-validated line (LF and one trailing CR already stripped)."""
    try:
        text = line_bytes.decode("utf-8")
    except UnicodeDecodeError:
        raise SchemaFail("invalid utf-8")
    sc = Scanner(text)
    sc.skip_ws()
    if sc.peek() != "{":
        raise SchemaFail("expected a JSON object")
    sc.take()
    seen = set()
    rec = {"id": None, "category": None, "amount_minor": None, "ok": None}
    sc.skip_ws()
    if sc.peek() == "}":
        raise SchemaFail("missing keys: id, category, amount, ok")
    while True:
        sc.skip_ws()
        key = sc.string()
        if key not in KNOWN_KEYS:
            raise SchemaFail("unknown key %r" % (key,))
        if key in seen:
            raise SchemaFail("duplicate key %r" % (key,))
        seen.add(key)
        sc.skip_ws()
        sc.expect(":", "':' after a key")
        sc.skip_ws()
        if key in ("id", "category"):
            val = sc.string()
            if val == "":
                raise SchemaFail("key %r must be a non-empty string" % (key,))
            rec[key] = val
        elif key == "amount":
            token = sc.number_token()
            rec["amount_minor"] = parse_amount_minor(token.encode("utf-8", "surrogatepass"))
        else:
            if sc.peek() == "t":
                sc.literal("true")
                rec["ok"] = True
            elif sc.peek() == "f":
                sc.literal("false")
                rec["ok"] = False
            else:
                raise SchemaFail("'ok' must be true or false")
        sc.skip_ws()
        ch = sc.peek()
        if ch == ",":
            sc.take()
            continue
        if ch == "}":
            sc.take()
            break
        raise SchemaFail("expected ',' or '}' after a member")
    sc.skip_ws()
    if sc.i != sc.n:
        raise SchemaFail("trailing data after the object")
    missing = [k for k in FIELDS if k not in seen]
    if missing:
        raise SchemaFail("missing keys: %s" % ", ".join(missing))
    return rec


# --------------------------------------------------------------------------------------
# Canonical JSON output (§5)
# --------------------------------------------------------------------------------------
def encode(obj):
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False)


def filter_line(rec):
    ordered = {
        "id": rec["id"],
        "category": rec["category"],
        "amount_minor": rec["amount_minor"],
        "ok": rec["ok"],
    }
    return encode(ordered)


def summary_line(rows, sum_minor, ok_count, bad_count):
    ordered = {
        "rows": rows,
        "sum_minor": sum_minor,
        "ok_count": ok_count,
        "bad_count": bad_count,
    }
    return encode(ordered)


# --------------------------------------------------------------------------------------
# Predicate (§4)
# --------------------------------------------------------------------------------------
def matches(rec, cfg):
    field = cfg["field"]
    op = cfg["op"]
    if field in ("id", "category"):
        left, right = rec[field], cfg["value"]
        if op == "eq":
            return left == right
        return left != right
    if field == "ok":
        left, right = rec["ok"], (cfg["value"] == "true")
        if op == "eq":
            return left == right
        return left != right
    left, right = rec["amount_minor"], cfg["value_minor"]
    if op == "eq":
        return left == right
    if op == "ne":
        return left != right
    if op == "gt":
        return left > right
    if op == "lt":
        return left < right
    if op == "gte":
        return left >= right
    return left <= right


# --------------------------------------------------------------------------------------
# Driver
# --------------------------------------------------------------------------------------
def emit_error(code, detail):
    sys.stderr.write(encode({"error": code, "detail": detail}) + "\n")
    sys.stderr.flush()


def read_input(cfg):
    path = cfg["input"]
    if path is None or path == "-":
        return sys.stdin.buffer.read()
    with open(path, "rb") as handle:
        return handle.read()


def iter_lines(data):
    """Yield (1-based line number, raw line bytes without the LF, one trailing CR kept)."""
    start = 0
    lineno = 1
    total = len(data)
    while True:
        nl = data.find(b"\n", start)
        if nl < 0:
            if start < total:
                yield lineno, data[start:]
            return
        yield lineno, data[start:nl]
        lineno += 1
        start = nl + 1


def strip_cr(line):
    if line.endswith(b"\r"):
        return line[:-1]
    return line


def run(argv):
    try:
        cfg = parse_cli(argv)
    except UsageFail as exc:
        emit_error("INVALID_USAGE", str(exc))
        return EXIT_USAGE

    try:
        data = read_input(cfg)
    except OSError as exc:
        emit_error("IO_ERROR", "cannot read %s: %s" % (cfg["input"], exc.strerror or exc.__class__.__name__))
        return EXIT_IO

    if len(data) == 0:
        emit_error("EMPTY_INPUT", "0 bytes received")
        return EXIT_IO

    out = sys.stdout.buffer
    rows = 0
    sum_minor = 0
    ok_count = 0
    bad_count = 0

    for lineno, raw in iter_lines(data):
        if len(raw) > LINE_CAP:
            emit_error("LINE_TOO_LONG", "line %d exceeded %d bytes" % (lineno, LINE_CAP))
            return EXIT_LIMIT
        line = strip_cr(raw)
        try:
            line.decode("utf-8")
        except UnicodeDecodeError:
            emit_error("INVALID_UTF8", "line %d: invalid utf-8 byte sequence" % lineno)
            return EXIT_JSON
        try:
            rec = parse_record(line)
        except SchemaFail as exc:
            emit_error("MALFORMED_JSON", "line %d: %s" % (lineno, exc))
            return EXIT_JSON

        if cfg["mode"] == "filter":
            if matches(rec, cfg):
                out.write(filter_line(rec).encode("utf-8") + b"\n")
                out.flush()
            continue

        rows += 1
        if rec["ok"]:
            ok_count += 1
        else:
            bad_count += 1
        sum_minor += rec["amount_minor"]
        if sum_minor > I64_MAX or sum_minor < I64_MIN:
            emit_error("INTEGER_OVERFLOW", "line %d: sum_minor overflow" % lineno)
            return EXIT_LIMIT

    if cfg["mode"] == "summary":
        out.write(summary_line(rows, sum_minor, ok_count, bad_count).encode("utf-8") + b"\n")
        out.flush()
    return EXIT_OK


def main(argv):
    try:
        return run(argv)
    except BrokenPipeError:
        return EXIT_OK


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
