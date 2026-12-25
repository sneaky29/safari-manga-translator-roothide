#!/usr/bin/env python3
"""Regenerates Sources/SMTUserScript.h and Sources/SMTBuildInfo.h with exact control Version."""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parent.parent
control_text = (ROOT / "control").read_text(encoding="utf-8")
m = re.search(r"^Version:\s*(\S+)", control_text, re.MULTILINE)
version = m.group(1) if m else "1.2.0"

build_info_h = ROOT / "Sources" / "SMTBuildInfo.h"
build_info_h.write_text(
    f'#ifndef SMT_BUILD_INFO_H\n#define SMT_BUILD_INFO_H\n#define SMT_INSTALLED_VERSION @"{version}"\n#endif\n',
    encoding="utf-8",
)

js_path = ROOT / "Sources" / "SMTUserScript.js"
out_h = ROOT / "Sources" / "SMTUserScript.h"

js_str = js_path.read_text(encoding="utf-8").replace("__SMT_VERSION__", version)
data = js_str.encode("utf-8")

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
print(f"Embedded {js_path.name} (version {version}) -> {out_h.name} ({len(data)} bytes)")
