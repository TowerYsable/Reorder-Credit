#!/usr/bin/env python3
"""Host-only static consistency checks for rc_leaf.p4.

These checks do NOT replace BF-SDE/T2NA compilation.  They catch common
submission drift that is visible in source: BFRT action-signature changes,
const-entry/key arity mistakes, and stale hard-coded control context.
"""
import os
import re

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
P4 = os.path.join(ROOT, "src", "rc_leaf.p4")
SETUP = os.path.join(ROOT, "scripts", "bfrt_leaf_setup.py")


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def split_top(text, sep=","):
    parts, start, depth, quote = [], 0, 0, ""
    i = 0
    while i < len(text):
        ch = text[i]
        if quote:
            if ch == quote and (i == 0 or text[i - 1] != "\\"):
                quote = ""
        elif ch in "\"'":
            quote = ch
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        elif ch == sep and depth == 0:
            parts.append(text[start:i])
            start = i + 1
        i += 1
    parts.append(text[start:])
    return parts


def matching_paren(text, open_pos):
    depth = 0
    for i in range(open_pos, len(text)):
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
            if depth == 0:
                return i
    raise ValueError("unbalanced parenthesis")


def strip_comments(text):
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    text = re.sub(r"//[^\n]*", "", text)
    return text


def table_blocks(text):
    for match in re.finditer(r"(?m)^\s*table\s+(\w+)\s*\{", text):
        start = text.find("{", match.start())
        end = matching_paren_brace(text, start)
        yield match.group(1), text[start + 1:end]


def matching_paren_brace(text, open_pos):
    depth = 0
    for i in range(open_pos, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return i
    raise ValueError("unbalanced brace")


def action_arity(text, name):
    m = re.search(r"(?m)^\s*action\s+" + re.escape(name) + r"\s*\(([^)]*)\)",
                  text, flags=re.S)
    if not m:
        raise AssertionError("missing action %s" % name)
    params = [x.strip() for x in m.group(1).split(",") if x.strip()]
    return len(params)


def check_entry_arity(p4):
    text = strip_comments(p4)
    checked = 0
    for name, body in table_blocks(text):
        am = re.search(r"actions\s*=\s*\{([^}]*)\}", body, flags=re.S)
        if not am:
            continue
        action_names = set(re.findall(r"([A-Za-z_]\w*)\s*;", am.group(1)))
        arity = {a: action_arity(text, a) for a in action_names}
        cm = re.search(r"const\s+entries\s*=\s*\{", body)
        if not cm:
            continue
        open_pos = body.find("{", cm.start())
        const_body = body[open_pos + 1:matching_paren_brace(body, open_pos)]
        for stmt in const_body.split(";"):
            if ":" not in stmt:
                continue
            left, right = stmt.rsplit(":", 1)
            left = left.strip()
            right = right.strip()
            if not left.startswith("("):
                continue
            key_tuple = left[:matching_paren(left, 0) + 1]
            key_fields = re.search(r"key\s*=\s*\{(.*?)\}", body, flags=re.S)
            key_count = len([
                x for x in split_top(key_fields.group(1), ";") if x.strip()
            ]) if key_fields else 0
            entry_key_count = len([
                x for x in split_top(key_tuple[1:-1]) if x.strip()
            ])
            assert entry_key_count == key_count, (
                "%s: entry has %d keys, table has %d: %s"
                % (name, entry_key_count, key_count, stmt.strip()))
            am2 = re.search(r"(\w+)\s*\(", right)
            assert am2, "%s: action call missing: %s" % (name, stmt)
            act = am2.group(1)
            if act in arity:
                ap = right.find("(", am2.start())
                args_text = right[ap + 1:matching_paren(right, ap)]
                args = [x for x in split_top(args_text) if x.strip()]
                assert len(args) == arity[act], (
                    "%s: %s expects %d params, entry passes %d"
                    % (name, act, arity[act], len(args)))
            checked += 1
    assert checked >= 120, "too few const entries checked: %d" % checked
    print("P4_STATIC_ENTRY_ARITY_OK entries=%d" % checked)


def main():
    p4 = read(P4)
    setup = read(SETUP)

    # CP path/cost context must be plumbed through both P4 and BFRT installer.
    for marker in (
        "bit<8> expected_old_path",
        "bit<8> expected_new_path",
        "bit<16> expected_cost",
        "m.cfg_old_path",
        "m.cfg_new_path",
        "m.cfg_cost",
    ):
        assert marker in p4, marker
    for marker in (
        "RC_OLD_PATH",
        "RC_NEW_PATH",
        "RC_COST",
        "expected_old_path=OLD_PATH",
        "expected_new_path=NEW_PATH",
        "expected_cost=COST",
    ):
        assert marker in setup, marker

    # uint16 control fields must not be admitted through silent low-byte casts.
    assert "hdr.rc_control.holding_credits[15:8]" in p4
    assert "t_control_cap" in p4

    # Kmax must be fail-closed: d>Kmax and half-space violations hit default.
    span = re.search(r"table t_control_span \{.*?\n    \}", p4, flags=re.S)
    assert span, "t_control_span not found"
    span_body = span.group(0)
    assert "default_action = a_control_span_bad();" in span_body
    assert "CTRL_SPEND_CLAIM, 1w0, 8w0," in span_body
    assert "8w0x80 &&& 8w0x80" in span_body

    # RETURN_UNUSED is owner-grant authorized, not a claim-context digest.
    assert "if (m.subtype != CTRL_RETURN_UNUSED)" in p4

    # The source rewrite must no longer hard-code cost zero.
    assert "hdr.rc_data.committed_cost = 16w0" not in p4
    assert "action a_rcdata_const_hi(bit<16> expected_cost)" in p4

    check_entry_arity(p4)
    print("ALL P4 STATIC TESTS PASSED")


if __name__ == "__main__":
    main()
