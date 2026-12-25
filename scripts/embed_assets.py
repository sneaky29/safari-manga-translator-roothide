#!/usr/bin/env python3
"""Regenerates Sources/SMTUserScript.h from Sources/SMTUserScript.js."""
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
js_path = ROOT / "Sources" / "SMTUserScript.js"
out_h = ROOT / "Sources" / "SMTUserScript.h"

data = js_path.read_bytes()
lines = [
    "#ifndef SMT_USER_SCRIPT_H",
    "#define SMT_USER_SCRIPT_H",
    "#include <stdint.h>",
    "#include <stddef.h>",
    f"static const size_t kSMTUserScriptJSLen = {len(data)};",
    "static const uint8_t kSMTUserScriptJS[] = {",
]
for i in range(0, len(data), 16):
    chunk = ", ".join(f"0x{b:02x}" for b in data[i : i + 16])
    lines.append(f"    {chunk},")
lines.append("};")
lines.append("#endif /* SMT_USER_SCRIPT_H */")
out_h.write_text("\n".join(lines) + "\n", encoding="utf-8")
print(f"Embedded {js_path.name} -> {out_h.name} ({len(data)} bytes)")
