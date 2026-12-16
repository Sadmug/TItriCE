#!/usr/bin/env python3
"""
Two-pass eZ80 ADL (24-bit mode) Assembler & TI .8xp Protected Program Packager
Assembles titrice.asm -> TITRICE.8xp for TI-82 Advanced Edition Python / CE family.
"""
import re
import struct
import sys
from pathlib import Path

REG8 = {"b": 0, "c": 1, "d": 2, "e": 3, "h": 4, "l": 5, "(hl)": 6, "a": 7}
REG24 = {"bc": 0, "de": 1, "hl": 2, "sp": 3}
COND = {"nz": 0, "z": 1, "nc": 2, "c": 3, "po": 4, "pe": 5, "p": 6, "m": 7}
JR_COND = {"nz": 0x20, "z": 0x28, "nc": 0x30, "c": 0x38}
ALU_OP = {"add": 0, "adc": 1, "sub": 2, "sbc": 3, "and": 4, "xor": 5, "or": 6, "cp": 7}


def split_operands(s: str):
    out, cur, depth, in_str = [], [], 0, False
    for ch in s:
        if ch == '"':
            in_str = not in_str
            cur.append(ch)
        elif not in_str and ch == "(":
            depth += 1
            cur.append(ch)
        elif not in_str and ch == ")":
            depth -= 1
            cur.append(ch)
        elif not in_str and depth == 0 and ch == ",":
            out.append("".join(cur).strip())
            cur = []
        else:
            cur.append(ch)
    if cur:
        out.append("".join(cur).strip())
    return out


def strip_comment(line: str) -> str:
    in_str = False
    for i, ch in enumerate(line):
        if ch == '"':
            in_str = not in_str
        elif ch == ";" and not in_str:
            return line[:i]
    return line


def eval_expr(expr: str, syms: dict, pc: int, pass_num: int) -> int:
    expr = expr.strip()

    def repl_hex(m):
        return str(int(m.group(1), 16))

    # Convert 0ABCDh style hex literals
    s = re.sub(r"\b([0-9][0-9A-Fa-f]*)h\b", repl_hex, expr)
    # Replace $ current PC if used
    s = re.sub(r"\$", str(pc), s)

    def repl_ident(m):
        name = m.group(0)
        if name in syms:
            return str(syms[name])
        if pass_num == 1:
            return "0"
        raise ValueError(f"Undefined symbol: {name} in '{expr}'")

    s = re.sub(r"\b[A-Za-z_][A-Za-z0-9_]*\b", repl_ident, s)
    return int(eval(s, {"__builtins__": {}}, {}))


def is_indirect(op: str) -> bool:
    op = op.strip()
    if not (op.startswith("(") and op.endswith(")")):
        return False
    depth = 0
    for i, c in enumerate(op):
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0 and i != len(op) - 1:
                return False
    return True


def encode_instruction(mnem: str, ops: list, syms: dict, pc: int, pass_num: int) -> bytes:
    m = mnem.lower()
    lops = [o.lower().strip() for o in ops]

    if m == "nop":
        return b"\x00"
    if m == "di":
        return b"\xF3"
    if m == "ei":
        return b"\xFB"
    if m == "ex" and lops == ["de", "hl"]:
        return b"\xEB"
    if m == "ldir":
        return b"\xED\xB0"
    if m == "cpl":
        return b"\x2F"
    if m == "rrca":
        return b"\x0F"
    if m == "rlca":
        return b"\x07"
    if m == "rra":
        return b"\x1F"
    if m == "rla":
        return b"\x17"
    if m == "scf":
        return b"\x37"
    if m == "ccf":
        return b"\x3F"

    if m == "ret":
        if not ops:
            return b"\xC9"
        c = COND[lops[0]]
        return bytes([0xC0 | (c << 3)])

    if m in ("push", "pop"):
        r = lops[0]
        base = 0xC5 if m == "push" else 0xC1
        if r in ("bc", "de", "hl", "af"):
            idx = {"bc": 0, "de": 1, "hl": 2, "af": 3}[r]
            return bytes([base | (idx << 4)])
        if r == "ix":
            return bytes([0xDD, base | 0x20])
        if r == "iy":
            return bytes([0xFD, base | 0x20])
        raise ValueError(f"Unsupported {m} {ops}")

    if m == "mlt":
        idx = REG24[lops[0]]
        return bytes([0xED, 0x4C | (idx << 4)])

    if m in ("inc", "dec"):
        r = lops[0]
        if r in REG24:
            base = 0x03 if m == "inc" else 0x0B
            return bytes([base | (REG24[r] << 4)])
        if r in ("ix", "iy"):
            pref = 0xDD if r == "ix" else 0xFD
            return bytes([pref, 0x23 if m == "inc" else 0x2B])
        if r in REG8:
            base = 0x04 if m == "inc" else 0x05
            return bytes([base | (REG8[r] << 3)])
        raise ValueError(f"Unsupported {m} {ops}")

    if m in ("srl", "sla", "rr", "rl"):
        r = REG8[lops[0]]
        op_base = {"rl": 0x10, "rr": 0x18, "sla": 0x20, "srl": 0x38}[m]
        return bytes([0xCB, op_base | r])

    if m == "bit":
        b = eval_expr(ops[0], syms, pc, pass_num)
        r = REG8[lops[1]]
        return bytes([0xCB, 0x40 | (b << 3) | r])

    if m == "djnz":
        target = eval_expr(ops[0], syms, pc, pass_num)
        rel = target - (pc + 2)
        if pass_num == 2 and not (-128 <= rel <= 127):
            raise ValueError(f"DJNZ out of range ({rel}) to {ops[0]}")
        return bytes([0x10, rel & 0xFF])

    if m == "jr":
        if len(ops) == 1:
            op_byte, target_expr = 0x18, ops[0]
        else:
            op_byte, target_expr = JR_COND[lops[0]], ops[1]
        target = eval_expr(target_expr, syms, pc, pass_num)
        rel = target - (pc + 2)
        if pass_num == 2 and not (-128 <= rel <= 127):
            raise ValueError(f"JR out of range ({rel}) to {target_expr}")
        return bytes([op_byte, rel & 0xFF])

    if m in ("jp", "call"):
        if m == "jp" and len(ops) == 1 and lops[0] == "(hl)":
            return b"\xE9"
        if len(ops) == 1:
            op_byte = 0xC3 if m == "jp" else 0xCD
            target_expr = ops[0]
        else:
            c = COND[lops[0]]
            op_byte = (0xC2 if m == "jp" else 0xC4) | (c << 3)
            target_expr = ops[1]
        addr = eval_expr(target_expr, syms, pc, pass_num) & 0xFFFFFF
        return bytes([op_byte, addr & 0xFF, (addr >> 8) & 0xFF, (addr >> 16) & 0xFF])

    if m in ALU_OP:
        # 24-bit ADD/SBC/ADC HL, rr
        if len(ops) == 2 and lops[0] == "hl" and lops[1] in REG24:
            rr = REG24[lops[1]]
            if m == "add":
                return bytes([0x09 | (rr << 4)])
            if m == "sbc":
                return bytes([0xED, 0x42 | (rr << 4)])
            if m == "adc":
                return bytes([0xED, 0x4A | (rr << 4)])
        # 8-bit ALU on A: accepts either `add a, X` or `add X`
        rhs_raw = ops[1] if (len(ops) == 2 and lops[0] == "a") else ops[0]
        rhs_low = rhs_raw.lower().strip()
        alu_idx = ALU_OP[m]
        if rhs_low in REG8:
            return bytes([0x80 | (alu_idx << 3) | REG8[rhs_low]])
        imm = eval_expr(rhs_raw, syms, pc, pass_num) & 0xFF
        return bytes([0xC6 | (alu_idx << 3), imm])

    if m == "ld":
        dst, src = ops[0].strip(), ops[1].strip()
        ldst, lsrc = dst.lower(), src.lower()

        if ldst == "a" and lsrc == "r":
            return b"\xED\x5F"
        if ldst == "(ix)" and lsrc in REG8 and lsrc != "(hl)":
            return bytes([0xDD, 0x70 | REG8[lsrc], 0x00])
        if lsrc == "(ix)" and ldst in REG8 and ldst != "(hl)":
            return bytes([0xDD, 0x46 | (REG8[ldst] << 3), 0x00])
        if ldst in REG8 and lsrc in REG8:
            if ldst == "(hl)" and lsrc == "(hl)":
                raise ValueError("Invalid LD (HL), (HL)")
            return bytes([0x40 | (REG8[ldst] << 3) | REG8[lsrc]])
        if ldst == "a" and lsrc in ("(bc)", "(de)"):
            return b"\x0A" if lsrc == "(bc)" else b"\x1A"
        if lsrc == "a" and ldst in ("(bc)", "(de)"):
            return b"\x02" if ldst == "(bc)" else b"\x12"

        # Indirect memory loads/stores (addr24)
        if is_indirect(dst) and ldst not in ("(hl)", "(bc)", "(de)", "(ix)", "(iy)"):
            addr = eval_expr(dst[1:-1], syms, pc, pass_num) & 0xFFFFFF
            a_bytes = bytes([addr & 0xFF, (addr >> 8) & 0xFF, (addr >> 16) & 0xFF])
            if lsrc == "a":
                return b"\x32" + a_bytes
            if lsrc == "hl":
                return b"\x22" + a_bytes
            if lsrc in REG24:
                return bytes([0xED, 0x43 | (REG24[lsrc] << 4)]) + a_bytes
            raise ValueError(f"Unsupported store LD {dst}, {src}")

        if is_indirect(src) and lsrc not in ("(hl)", "(bc)", "(de)", "(ix)", "(iy)"):
            addr = eval_expr(src[1:-1], syms, pc, pass_num) & 0xFFFFFF
            a_bytes = bytes([addr & 0xFF, (addr >> 8) & 0xFF, (addr >> 16) & 0xFF])
            if ldst == "a":
                return b"\x3A" + a_bytes
            if ldst == "hl":
                return b"\x2A" + a_bytes
            if ldst in REG24:
                return bytes([0xED, 0x4B | (REG24[ldst] << 4)]) + a_bytes
            raise ValueError(f"Unsupported load LD {dst}, {src}")

        # Immediate 24-bit register load
        if ldst in REG24:
            val = eval_expr(src, syms, pc, pass_num) & 0xFFFFFF
            return bytes([0x01 | (REG24[ldst] << 4), val & 0xFF, (val >> 8) & 0xFF, (val >> 16) & 0xFF])
        if ldst in ("ix", "iy"):
            pref = 0xDD if ldst == "ix" else 0xFD
            val = eval_expr(src, syms, pc, pass_num) & 0xFFFFFF
            return bytes([pref, 0x21, val & 0xFF, (val >> 8) & 0xFF, (val >> 16) & 0xFF])

        # Immediate 8-bit register load
        if ldst in REG8:
            val = eval_expr(src, syms, pc, pass_num) & 0xFF
            return bytes([0x06 | (REG8[ldst] << 3), val])

    raise ValueError(f"Unhandled instruction: {mnem} {ops}")


def assemble(asm_text: str):
    lines = asm_text.splitlines()
    syms = {}

    for pass_num in (1, 2):
        pc = 0
        out = bytearray()
        for lineno, raw_line in enumerate(lines, 1):
            line = strip_comment(raw_line).strip()
            if not line:
                continue

            # EQU definition
            m_equ = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s+EQU\s+(.+)$", line, re.I)
            if m_equ:
                syms[m_equ.group(1)] = eval_expr(m_equ.group(2), syms, pc, pass_num)
                continue

            # Label definition (optional instruction on same line)
            if ":" in line:
                q_pos = line.find('"')
                c_pos = line.find(":")
                if q_pos == -1 or c_pos < q_pos:
                    lbl = line[:c_pos].strip()
                    syms[lbl] = pc
                    line = line[c_pos + 1 :].strip()
                    if not line:
                        continue

            parts = line.split(None, 1)
            mnem = parts[0]
            rest = parts[1] if len(parts) > 1 else ""
            ops = split_operands(rest) if rest else []
            um = mnem.upper()

            try:
                if um == "ORG":
                    pc = eval_expr(ops[0], syms, pc, pass_num)
                    continue
                elif um == "DB":
                    for op in ops:
                        if op.startswith('"') and op.endswith('"'):
                            b = op[1:-1].encode("ascii")
                            out.extend(b)
                            pc += len(b)
                        else:
                            out.append(eval_expr(op, syms, pc, pass_num) & 0xFF)
                            pc += 1
                elif um == "DW":
                    for op in ops:
                        v = eval_expr(op, syms, pc, pass_num) & 0xFFFF
                        out.extend((v & 0xFF, (v >> 8) & 0xFF))
                        pc += 2
                elif um == "DL":
                    for op in ops:
                        v = eval_expr(op, syms, pc, pass_num) & 0xFFFFFF
                        out.extend((v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF))
                        pc += 3
                elif um == "DS":
                    cnt = eval_expr(ops[0], syms, pc, pass_num)
                    out.extend(b"\x00" * cnt)
                    pc += cnt
                else:
                    enc = encode_instruction(mnem, ops, syms, pc, pass_num)
                    out.extend(enc)
                    pc += len(enc)
            except Exception as exc:
                raise RuntimeError(f"Line {lineno}: {raw_line.strip()} -> {exc}") from exc

    return bytes(out), syms


def pack_8xp(prog_name: str, payload: bytes) -> bytes:
    """Package raw program payload (starting with EF 7B) into a TI .8xp container."""
    assert payload[:2] == b"\xEF\x7B", "Payload must start with 0xEF 0x7B (tAsm84CeCmp)"
    name8 = prog_name.upper().encode("ascii")[:8].ljust(8, b"\x00")
    var_data = struct.pack("<H", len(payload)) + payload
    var_len = len(var_data)

    # 17-byte variable header + var_data
    entry = struct.pack(
        "<HHB8sBBH",
        0x000D,     # variable header size (13)
        var_len,    # data length
        0x06,       # 0x06 = Protected (Edit-Locked) ASM Program
        name8,
        0x00,       # version
        0x00,       # flags (0x00 = RAM, works universally with TI Connect CE & arTIfiCE)
        var_len,    # data length repeated
    ) + var_data

    comment = b"TITRICE - Real-Time eZ80 ASM (TI-82 AEP)".ljust(42, b"\x00")[:42]
    header = b"**TI83F*\x1A\x0A\x00" + comment + struct.pack("<H", len(entry))
    checksum = sum(entry) & 0xFFFF
    return header + entry + struct.pack("<H", checksum)


def main():
    base = Path(__file__).resolve().parent
    asm_path = base / "titrice.asm"
    out_path = base / "TITRICE.8xp"

    payload, syms = assemble(asm_path.read_text(encoding="ascii"))
    assert syms["entry_point"] == 0xD1A881, f"Entry point misaligned: {hex(syms['entry_point'])}"

    pkg = pack_8xp("TITRICE", payload)
    out_path.write_bytes(pkg)
    print(f"Assembled {asm_path.name}: payload={len(payload)} bytes, entry=0x{syms['entry_point']:06X}")
    print(f"Created {out_path.name}: {len(pkg)} bytes (Protected eZ80 ASM .8xp)")


if __name__ == "__main__":
    main()
