"""AMD's flash-attn ROCm wheel (Triton backend) lists autotune keys that are not arguments of some of
its kernels. Triton 3.9 (torch 2.14) rejects that at import time, so the keys are filtered to the
kernel's own arguments - the same configs are tuned, just without the unused cache keys.
Running it again changes nothing.
Usage: python triton_autotune_keys_patch.py <site-packages dir>"""
import ast
import pathlib
import sys

root = pathlib.Path(sys.argv[1]) / "flash_attn" / "flash_attn_triton_amd"
if not root.is_dir():
    sys.exit(f"no {root}")
changed = 0
for path in sorted(root.glob("*.py")):
    src = path.read_text()
    tree = ast.parse(src)
    lines = src.splitlines(keepends=True)
    offsets = [0]
    for line in lines:
        offsets.append(offsets[-1] + len(line))
    edits = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.FunctionDef):
            continue
        args = {a.arg for a in node.args.args + node.args.kwonlyargs}
        for dec in node.decorator_list:
            if not (isinstance(dec, ast.Call) and getattr(dec.func, "attr", getattr(dec.func, "id", "")) == "autotune"):
                continue
            key = next((k.value for k in dec.keywords if k.arg == "key"), None)
            if key is None and len(dec.args) > 1:
                key = dec.args[1]
            if key is None:
                continue
            start = offsets[key.lineno - 1] + key.col_offset
            end = offsets[key.end_lineno - 1] + key.end_col_offset
            expr = src[start:end]
            if expr.startswith("[k for k in ("):
                continue  # already patched
            edits.append((start, end, f"[k for k in ({expr}) if k in {sorted(args)!r}]"))
    if edits:
        for start, end, text in sorted(edits, reverse=True):
            src = src[:start] + text + src[end:]
        path.write_text(src)
        changed += len(edits)
        print(f"{path.name}: {len(edits)} autotune key list(s) filtered")
print(f"flash-attn autotune keys: {changed} list(s) filtered")
