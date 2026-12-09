"""Reference CAVLC residual_block encoder (H.264 §9.2, Baseline).

Written from the standard's tables (9-5 coeff_token, 9-7/9-8 total_zeros,
9-9 chroma DC total_zeros, 9-10 run_before) and the level coding of
§9.2.2.1. Independent of the hardh264 RTL; used as the bit-exact model for
h264cavlc in test_cavlc.py.

encode_block(coeffs, nc) takes the coefficients in zigzag (scan) order,
lowest frequency first, 16 (4x4), 15 (AC) or 4 (chroma DC) of them, and
returns the code as a string of '0'/'1'. nc is the coeff_token context
(nC); it is ignored for chroma DC (nC = -1).
"""

# Table 9-5, indexed [table][total_coeff * 4 + trailing_ones]; tables are
# 0 <= nC < 2, 2 <= nC < 4, 4 <= nC < 8, 8 <= nC (6-bit FLC).
_CT_LEN = [
    [1, 0, 0, 0,
     6, 2, 0, 0, 8, 6, 3, 0, 9, 8, 7, 5, 10, 9, 8, 6,
     11, 10, 9, 7, 13, 11, 10, 8, 13, 13, 11, 9, 13, 13, 13, 10,
     14, 14, 13, 11, 14, 14, 14, 13, 15, 15, 14, 14, 15, 15, 15, 14,
     16, 15, 15, 15, 16, 16, 16, 15, 16, 16, 16, 16, 16, 16, 16, 16],
    [2, 0, 0, 0,
     6, 2, 0, 0, 6, 5, 3, 0, 7, 6, 6, 4, 8, 6, 6, 4,
     8, 7, 7, 5, 9, 8, 8, 6, 11, 9, 9, 6, 11, 11, 11, 7,
     12, 11, 11, 9, 12, 12, 12, 11, 12, 12, 12, 11, 13, 13, 13, 12,
     13, 13, 13, 13, 13, 14, 13, 13, 14, 14, 14, 13, 14, 14, 14, 14],
    [4, 0, 0, 0,
     6, 4, 0, 0, 6, 5, 4, 0, 6, 5, 5, 4, 7, 5, 5, 4,
     7, 5, 5, 4, 7, 6, 6, 4, 7, 6, 6, 4, 8, 7, 7, 5,
     8, 8, 7, 6, 9, 8, 8, 7, 9, 9, 8, 8, 9, 9, 9, 8,
     10, 9, 9, 9, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10],
]
_CT_BITS = [
    [1, 0, 0, 0,
     5, 1, 0, 0, 7, 4, 1, 0, 7, 6, 5, 3, 7, 6, 5, 3,
     7, 6, 5, 4, 15, 6, 5, 4, 11, 14, 5, 4, 8, 10, 13, 4,
     15, 14, 9, 4, 11, 10, 13, 12, 15, 14, 9, 12, 11, 10, 13, 8,
     15, 1, 9, 12, 11, 14, 13, 8, 7, 10, 9, 12, 4, 6, 5, 8],
    [3, 0, 0, 0,
     11, 2, 0, 0, 7, 7, 3, 0, 7, 10, 9, 5, 7, 6, 5, 4,
     4, 6, 5, 6, 7, 6, 5, 8, 15, 6, 5, 4, 11, 14, 13, 4,
     15, 10, 9, 4, 11, 14, 13, 12, 8, 10, 9, 8, 15, 14, 13, 12,
     11, 10, 9, 12, 7, 11, 6, 8, 9, 8, 10, 1, 7, 6, 5, 4],
    [15, 0, 0, 0,
     15, 14, 0, 0, 11, 15, 13, 0, 8, 12, 14, 12, 15, 10, 11, 11,
     11, 8, 9, 10, 9, 14, 13, 9, 8, 10, 9, 8, 15, 14, 13, 13,
     11, 14, 10, 12, 15, 10, 13, 12, 11, 14, 9, 12, 8, 10, 13, 8,
     13, 7, 9, 12, 9, 12, 11, 10, 5, 8, 7, 6, 1, 4, 3, 2],
]
# Table 9-5, nC = -1 (chroma DC 2x2), indexed [total_coeff * 4 + trailing_ones]
_CDC_CT_LEN = [2, 0, 0, 0, 6, 1, 0, 0, 6, 6, 3, 0, 6, 7, 7, 6, 6, 8, 8, 7]
_CDC_CT_BITS = [1, 0, 0, 0, 7, 1, 0, 0, 4, 6, 1, 0, 3, 3, 2, 5, 2, 3, 2, 0]

# Tables 9-7 and 9-8: total_zeros for 4x4 blocks, [total_coeff - 1][total_zeros]
_TZ_LEN = [
    [1, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 9],
    [3, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 6, 6, 6, 6],
    [4, 3, 3, 3, 4, 4, 3, 3, 4, 5, 5, 6, 5, 6],
    [5, 3, 4, 4, 3, 3, 3, 4, 3, 4, 5, 5, 5],
    [4, 4, 4, 3, 3, 3, 3, 3, 4, 5, 4, 5],
    [6, 5, 3, 3, 3, 3, 3, 3, 4, 3, 6],
    [6, 5, 3, 3, 3, 2, 3, 4, 3, 6],
    [6, 4, 5, 3, 2, 2, 3, 3, 6],
    [6, 6, 4, 2, 2, 3, 2, 5],
    [5, 5, 3, 2, 2, 2, 4],
    [4, 4, 3, 3, 1, 3],
    [4, 4, 2, 1, 3],
    [3, 3, 1, 2],
    [2, 2, 1],
    [1, 1],
]
_TZ_BITS = [
    [1, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 1],
    [7, 6, 5, 4, 3, 5, 4, 3, 2, 3, 2, 3, 2, 1, 0],
    [5, 7, 6, 5, 4, 3, 4, 3, 2, 3, 2, 1, 1, 0],
    [3, 7, 5, 4, 6, 5, 4, 3, 3, 2, 2, 1, 0],
    [5, 4, 3, 7, 6, 5, 4, 3, 2, 1, 1, 0],
    [1, 1, 7, 6, 5, 4, 3, 2, 1, 1, 0],
    [1, 1, 5, 4, 3, 3, 2, 1, 1, 0],
    [1, 1, 1, 3, 3, 2, 2, 1, 0],
    [1, 0, 1, 3, 2, 1, 1, 1],
    [1, 0, 1, 3, 2, 1, 1],
    [0, 1, 1, 2, 1, 3],
    [0, 1, 1, 1, 1],
    [0, 1, 1, 1],
    [0, 1, 1],
    [0, 1],
]
# Table 9-9 (a): total_zeros for chroma DC 2x2, [total_coeff - 1][total_zeros]
_CDC_TZ_LEN = [[1, 2, 3, 3], [1, 2, 2], [1, 1]]
_CDC_TZ_BITS = [[1, 1, 1, 0], [1, 1, 0], [1, 0]]

# Table 9-10: run_before, [min(zeros_left, 7) - 1][run_before]
_RB_LEN = [
    [1, 1],
    [1, 2, 2],
    [2, 2, 2, 2],
    [2, 2, 2, 3, 3],
    [2, 2, 3, 3, 3, 3],
    [2, 3, 3, 3, 3, 3, 3],
    [3, 3, 3, 3, 3, 3, 3, 4, 5, 6, 7, 8, 9, 10, 11],
]
_RB_BITS = [
    [1, 0],
    [1, 1, 0],
    [3, 2, 1, 0],
    [3, 2, 1, 1, 0],
    [3, 2, 3, 2, 1, 0],
    [3, 0, 1, 3, 2, 5, 4],
    [7, 6, 5, 4, 3, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1],
]


def _u(value, length):
    assert length > 0 and 0 <= value < (1 << length), (value, length)
    return format(value, "0%db" % length)


def _level(level_code, suffix_length):
    """level_prefix + level_suffix for one levelCode (§9.2.2.1, Baseline)."""
    if suffix_length == 0:
        if level_code < 14:
            return "0" * level_code + "1"
        if level_code < 30:
            return "0" * 14 + "1" + _u(level_code - 14, 4)
        return "0" * 15 + "1" + _u(level_code - 30, 12)
    if level_code < (15 << suffix_length):
        return ("0" * (level_code >> suffix_length) + "1"
                + _u(level_code & ((1 << suffix_length) - 1), suffix_length))
    return "0" * 15 + "1" + _u(level_code - (15 << suffix_length), 12)


def encode_block(coeffs, nc=0):
    max_coeffs = len(coeffs)
    assert max_coeffs in (4, 15, 16)
    chroma_dc = max_coeffs == 4
    # nonzero coefficients from the highest frequency down: (position, value)
    nz = [(i, c) for i, c in reversed(list(enumerate(coeffs))) if c != 0]
    total = len(nz)
    t1 = 0
    for _, c in nz:
        if abs(c) != 1 or t1 == 3:
            break
        t1 += 1
    out = []
    # coeff_token
    k = total * 4 + t1
    if chroma_dc:
        out.append(_u(_CDC_CT_BITS[k], _CDC_CT_LEN[k]))
    elif nc >= 8:
        out.append(_u(((total - 1) << 2 | t1) if total else 3, 6))
    else:
        t = 0 if nc < 2 else 1 if nc < 4 else 2
        out.append(_u(_CT_BITS[t][k], _CT_LEN[t][k]))
    if total == 0:
        return "".join(out)
    # trailing ones signs, highest frequency first
    for _, c in nz[:t1]:
        out.append("1" if c < 0 else "0")
    # levels
    suffix_length = 1 if total > 10 and t1 < 3 else 0
    for n, (_, c) in enumerate(nz[t1:]):
        level_code = 2 * c - 2 if c > 0 else -2 * c - 1
        if n == 0 and t1 < 3:
            level_code -= 2
        out.append(_level(level_code, suffix_length))
        if suffix_length == 0:
            suffix_length = 1
        if abs(c) > (3 << (suffix_length - 1)) and suffix_length < 6:
            suffix_length += 1
    # total_zeros: zeros below the highest nonzero coefficient
    total_zeros = nz[0][0] + 1 - total
    if total < max_coeffs:
        if chroma_dc:
            out.append(_u(_CDC_TZ_BITS[total - 1][total_zeros],
                          _CDC_TZ_LEN[total - 1][total_zeros]))
        else:
            out.append(_u(_TZ_BITS[total - 1][total_zeros],
                          _TZ_LEN[total - 1][total_zeros]))
    # run_before for every nonzero coefficient but the last, while zeros remain
    zeros_left = total_zeros
    for n in range(total - 1):
        if zeros_left == 0:
            break
        run = nz[n][0] - nz[n + 1][0] - 1
        r = min(zeros_left, 7) - 1
        out.append(_u(_RB_BITS[r][run], _RB_LEN[r][run]))
        zeros_left -= run
    return "".join(out)


if __name__ == "__main__":
    # HH-1 block 1 (docs/vendor-bugs.md): +-1 at scan positions 0, 2, 15
    b = [-1, 0, -1] + [0] * 12 + [-1]
    print(encode_block(b, 3))
