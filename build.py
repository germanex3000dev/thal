#!/usr/bin/env python3
"""Hybrid builder for thal: hand-written HEX headers + NASM assembly.

    nasm -f bin thal.asm -> raw code blob
    hex/elf64.hex        -> raw ELF header (with @FILESZ@ / @MEMSZ@ slots)

The two are concatenated into thal.hex (a complete speck.hex-style image)
and into the executable thal.  Only nasm + python3 are needed to rebuild;
installing the result needs nothing but xxd (see Makefile).
"""

import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


def run(cmd):
    try:
        subprocess.run(cmd, cwd=HERE, check=True)
    except FileNotFoundError:
        sys.exit(f"build.py: missing tool: {cmd[0]}")


def decode_hex(path, fields):
    """Strip # comments and whitespace, expand @TOKEN@ placeholders."""
    out = []
    with open(os.path.join(HERE, path), encoding="ascii") as fh:
        for line in fh:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            for token, value in fields.items():
                line = line.replace(token, value)
            if not all(c in "0123456789abcdefABCDEF" for c in line):
                sys.exit(f"build.py: non-hex data left in {path}: {line}")
            out.append(line)
    return bytes.fromhex("".join(out))


def main():
    run(["nasm", "-f", "bin", "-o", "thal.bin", "thal.asm"])
    with open(os.path.join(HERE, "thal.bin"), "rb") as fh:
        code = fh.read()

    filesz = 0x78 + len(code)
    header = decode_hex("hex/elf64.hex", {
        "@FILESZ@": filesz.to_bytes(8, "little").hex(),
        "@MEMSZ@": filesz.to_bytes(8, "little").hex(),
    })
    if len(header) != 0x78:
        sys.exit(f"build.py: ELF header is {len(header)} bytes, expected 120")

    image = header + code

    # speck.hex style: 32 bytes (64 hex chars) per line.
    with open(os.path.join(HERE, "thal.hex"), "w", encoding="ascii") as fh:
        for i in range(0, len(image), 32):
            fh.write(image[i:i + 32].hex() + "\n")

    binary = os.path.join(HERE, "thal")
    with open(binary, "wb") as fh:
        fh.write(image)
    os.chmod(binary, 0o755)

    os.remove(os.path.join(HERE, "thal.bin"))
    print(f"thal: {len(image)} bytes image -> thal + thal.hex")


if __name__ == "__main__":
    main()
