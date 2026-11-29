"""Triton 3.9 (torch 2.14) removed block pointers (tl.make_block_ptr / tl.advance), which the spatial
sparse attention kernels of Direct3D-S2 are written with. This rewrites them into plain pointer
arithmetic with masks: every block pointer becomes scalar variables (base, shape, strides, offsets),
and the loads and stores through it call small helpers that build the offsets and the bounds mask.
Out-of-bounds elements load as zero, as the kernels ask for with padding_option="zero".
Usage: python triton_block_ptr_patch.py <file.py> [...]   (running it again changes nothing)"""
import ast
import sys

HELPERS = '''

# --- block pointer replacement (Triton 3.9 no longer has block pointers) ---
@triton.jit
def _bp1_load(base, n0, s0, o0, B0: tl.constexpr):
    r = o0 + tl.arange(0, B0)
    return tl.load(base + r * s0, mask=(r >= 0) & (r < n0), other=0)


@triton.jit
def _bp1_store(base, n0, s0, o0, value, B0: tl.constexpr):
    r = o0 + tl.arange(0, B0)
    tl.store(base + r * s0, value, mask=(r >= 0) & (r < n0))


@triton.jit
def _bp2_load(base, n0, n1, s0, s1, o0, o1, B0: tl.constexpr, B1: tl.constexpr):
    r = o0 + tl.arange(0, B0)
    c = o1 + tl.arange(0, B1)
    m = ((r >= 0) & (r < n0))[:, None] & ((c >= 0) & (c < n1))[None, :]
    return tl.load(base + r[:, None] * s0 + c[None, :] * s1, mask=m, other=0)


@triton.jit
def _bp2_store(base, n0, n1, s0, s1, o0, o1, value, B0: tl.constexpr, B1: tl.constexpr):
    r = o0 + tl.arange(0, B0)
    c = o1 + tl.arange(0, B1)
    m = ((r >= 0) & (r < n0))[:, None] & ((c >= 0) & (c < n1))[None, :]
    tl.store(base + r[:, None] * s0 + c[None, :] * s1, value, mask=m)
'''

MARK = "# --- block pointer replacement"


def is_tl(node, name):
    return (isinstance(node, ast.Attribute) and node.attr == name
            and isinstance(node.value, ast.Name) and node.value.id == "tl")


def patch(path):
    src = open(path).read()
    if MARK in src:
        print(f"{path}: already patched")
        return
    tree = ast.parse(src)
    lines = src.splitlines(keepends=True)
    offs = [0]
    for line in lines:
        offs.append(offs[-1] + len(line))

    def span(n):
        return offs[n.lineno - 1] + n.col_offset, offs[n.end_lineno - 1] + n.end_col_offset

    def seg(n):
        a, b = span(n)
        return src[a:b]

    edits = []
    ptrs = {}  # variable name -> block shape sources, per function
    for fn in [n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)]:
        ptrs.clear()
        for node in ast.walk(fn):
            if (isinstance(node, ast.Assign) and isinstance(node.value, ast.Call)
                    and is_tl(node.value.func, "make_block_ptr")):
                name = node.targets[0].id
                kw = {k.arg: k.value for k in node.value.keywords}
                shape, strides, offsets, block = (kw[k].elts for k in ("base", "shape", "strides", "offsets", "block_shape")[1:])
                rank = len(block)
                ptrs[name] = [seg(b) for b in block]
                indent = " " * node.col_offset
                vals = [("b", seg(kw["base"]))]
                vals += [(f"n{i}", seg(e)) for i, e in enumerate(shape)]
                vals += [(f"s{i}", seg(e)) for i, e in enumerate(strides)]
                vals += [(f"o{i}", seg(e)) for i, e in enumerate(offsets)]
                text = ("\n" + indent).join(f"{name}_{k} = ({v})" for k, v in vals)
                a = offs[node.lineno - 1] + node.col_offset
                b = offs[node.end_lineno - 1] + node.end_col_offset
                edits.append((a, b, text))
                assert rank in (1, 2), f"{path}:{node.lineno}: rank {rank}"
        for node in ast.walk(fn):
            if not (isinstance(node, ast.Call) and (is_tl(node.func, "load") or is_tl(node.func, "store"))):
                continue
            first = node.args[0] if node.args else None
            delta = None
            if isinstance(first, ast.Call) and is_tl(first.func, "advance"):
                delta = [seg(e) for e in first.args[1].elts]
                first = first.args[0]
            if not (isinstance(first, ast.Name) and first.id in ptrs):
                continue
            name = first.id
            block = ptrs[name]
            rank = len(block)
            o = [f"{name}_o{i}" + (f" + ({delta[i]})" if delta else "") for i in range(rank)]
            args = [f"{name}_b"] + [f"{name}_n{i}" for i in range(rank)] + [f"{name}_s{i}" for i in range(rank)] + o
            if is_tl(node.func, "store"):
                args.append(seg(node.args[1]))
                fname = f"_bp{rank}_store"
            else:
                fname = f"_bp{rank}_load"
            edits.append((*span(node), f"{fname}({', '.join(args + block)})"))
    if not edits:
        print(f"{path}: no block pointers")
        return
    for a, b, text in sorted(edits, reverse=True):
        src = src[:a] + text + src[b:]
    # helpers go after the imports, before the first kernel
    first_def_line = next(i for i, l in enumerate(src.splitlines(keepends=True))
                          if l.startswith("@") or l.startswith("def ") or l.startswith("class "))
    head = "".join(src.splitlines(keepends=True)[:first_def_line])
    tail = "".join(src.splitlines(keepends=True)[first_def_line:])
    src = head.rstrip("\n") + "\n" + HELPERS + "\n\n" + tail
    ast.parse(src)
    assert "tl.make_block_ptr" not in src and "tl.advance" not in src, path
    open(path, "w").write(src)
    print(f"{path}: {len(edits)} block pointer uses rewritten")


for p in sys.argv[1:]:
    patch(p)
