"""Keep actool's Any/Dark entries in key order before signing the app.

Xcode 27 sorts the APPEARANCEKEYS leaf but allocates its name/value blocks
in either order. Reproduce its Any-first layout without moving any other
block or changing the appearance IDs used by the renditions.
"""
from pathlib import Path
from struct import pack_into, unpack_from
import sys


def order(data):
    def check(ok):
        if not ok:
            raise ValueError("unexpected actool appearance table")

    def block(number):
        offset, size = unpack_from(">II", data, index + 4 + 8 * number)
        check(offset + size <= len(data))
        return offset, data[offset:offset + size]

    magic, version, _, index, _, names, _ = unpack_from(">8s6I", data)
    check((magic, version) == (b"BOMStore", 1))
    pos = names + 4
    for _ in range(unpack_from(">I", data, names)[0]):
        number, size = unpack_from(">IB", data, pos)
        pos += 5
        if data[pos:pos + size] == b"APPEARANCEKEYS":
            break
        pos += size
    else:
        raise ValueError("missing APPEARANCEKEYS")

    _, tree = block(number)
    tag, version, root, _, count = unpack_from(">4s4I", tree)
    check((tag, version, count) == (b"tree", 1, 2))
    offset, leaf = block(root)
    check(unpack_from(">HHII", leaf) == (1, 2, 0, 0))
    # A leaf stores (value block, key block) pairs sorted by name.
    any_id, any_key, dark_id, dark_key = unpack_from(">4I", leaf, 12)
    check(block(any_key)[1] == b"UIAppearanceAny" and block(any_id)[1] == b"\0\0")
    check(block(dark_key)[1] == b"UIAppearanceDark" and block(dark_id)[1] == b"\1\0")
    if any_key < dark_key:
        return
    check([dark_key, dark_id, any_key, any_id] == list(range(dark_key, dark_key + 4)))
    # Both records occupy two 16-byte aligned slots including zero padding.
    start = block(dark_key)[0]
    for i in range(4):
        at, payload = block(dark_key + i)
        check(at == start + 16 * i and data[at:at + 16] == payload.ljust(16, b"\0"))
    data[start:start + 64] = data[start + 32:start + 64] + data[start:start + 32]
    pack_into(">4I", data, offset + 12, dark_id, dark_key, any_id, any_key)
    for key, name in ((dark_key, b"UIAppearanceAny"), (any_key, b"UIAppearanceDark")):
        pack_into(">I", data, index + 4 + 8 * key + 4, len(name))


if __name__ == "__main__":
    path = Path(sys.argv[1])
    catalog = bytearray(path.read_bytes())
    order(catalog)
    path.write_bytes(catalog)
