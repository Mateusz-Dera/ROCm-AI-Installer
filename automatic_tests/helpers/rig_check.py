#!/usr/bin/env python3
"""Checks a rigged GLB: its skeleton, its skinning weights and where the joints sit relative to the mesh.

Prints one JSON line. With --render, also draws the mesh points and the bones from the front and the side.
"""

import argparse
import json
import struct

import numpy as np

COMPONENTS = {5120: np.int8, 5121: np.uint8, 5122: np.int16, 5123: np.uint16, 5125: np.uint32, 5126: np.float32}
WIDTH = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}


def load_glb(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"glTF":
        raise SystemExit(json.dumps({"error": "not a GLB"}))
    gltf, binary, offset = None, b"", 12
    while offset < len(data):
        length, kind = struct.unpack_from("<II", data, offset)
        chunk = data[offset + 8:offset + 8 + length]
        if kind == 0x4E4F534A:
            gltf = json.loads(chunk)
        elif kind == 0x004E4942:
            binary = chunk
        offset += 8 + length
    return gltf, binary


def accessor(gltf, binary, index):
    acc = gltf["accessors"][index]
    view = gltf["bufferViews"][acc["bufferView"]]
    dtype = np.dtype(COMPONENTS[acc["componentType"]])
    width = WIDTH[acc["type"]]
    start = view.get("byteOffset", 0) + acc.get("byteOffset", 0)
    stride = view.get("byteStride", 0) or dtype.itemsize * width
    rows = [np.frombuffer(binary, dtype, width, start + i * stride) for i in range(acc["count"])] \
        if stride != dtype.itemsize * width else \
        [np.frombuffer(binary, dtype, acc["count"] * width, start).reshape(acc["count"], width)]
    out = np.vstack(rows).astype(np.float64)
    if acc.get("normalized") and dtype.kind in "iu":
        out /= np.iinfo(dtype).max
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("glb")
    ap.add_argument("--render")
    ap.add_argument("--probe", action="append", default=[],
                    help="name=x,y,z: report how far the closest joint is from this point (over the mesh size)")
    args = ap.parse_args()

    gltf, binary = load_glb(args.glb)
    skins = gltf.get("skins", [])
    if not skins:
        return print(json.dumps({"joints": 0, "error": "no skin"}))
    skin = skins[0]
    joints = skin["joints"]
    nodes = gltf["nodes"]

    # bind-pose joint positions, in the skinned meshes' space
    ibm = accessor(gltf, binary, skin["inverseBindMatrices"]).reshape(-1, 4, 4).transpose(0, 2, 1)
    joint_pos = np.linalg.inv(ibm)[:, :3, 3]

    joint_set = set(joints)
    parent = {c: i for i, n in enumerate(nodes) for c in n.get("children", [])}
    roots = [j for j in joints if parent.get(j) not in joint_set]
    bones = [(joints.index(parent[j]), joints.index(j)) for j in joints if parent.get(j) in joint_set]

    verts, weight_sums, influenced = [], [], np.zeros(len(joints), bool)
    for mesh in gltf.get("meshes", []):
        for prim in mesh["primitives"]:
            a = prim.get("attributes", {})
            if "JOINTS_0" not in a or "WEIGHTS_0" not in a:
                continue
            verts.append(accessor(gltf, binary, a["POSITION"]))
            j, w = accessor(gltf, binary, a["JOINTS_0"]).astype(int), accessor(gltf, binary, a["WEIGHTS_0"])
            weight_sums.append(w.sum(1))
            influenced[np.unique(j[w > 1e-3])] = True
    if not verts:
        return print(json.dumps({"joints": len(joints), "error": "no skinned primitive"}))
    v = np.vstack(verts)
    ws = np.concatenate(weight_sums)

    lo, hi = v.min(0), v.max(0)
    pad = (hi - lo) * 0.05
    inside = ((joint_pos >= lo - pad) & (joint_pos <= hi + pad)).all(1)
    # every joint should sit near the surface it drives: distance to the closest vertex over the mesh size
    sample = v[np.random.default_rng(0).choice(len(v), min(len(v), 20000), replace=False)]
    nearest = np.sqrt(((joint_pos[:, None] - sample[None]) ** 2).sum(-1)).min(1) / np.linalg.norm(hi - lo)

    out = {
        "joints": len(joints),
        "roots": len(roots),
        "bones": len(bones),
        "vertices": int(len(v)),
        "weight_sum_min": round(float(ws.min()), 4),
        "weight_sum_max": round(float(ws.max()), 4),
        "joints_with_influence": int(influenced.sum()),
        "joints_inside_bbox": round(float(inside.mean()), 3),
        "joint_surface_distance_max": round(float(nearest.max()), 3),
        "skeleton_extent_ratio": round(float(np.linalg.norm(joint_pos.max(0) - joint_pos.min(0)) /
                                             np.linalg.norm(hi - lo)), 3),
    }
    for probe in args.probe:
        name, xyz = probe.split("=")
        point = np.array([float(c) for c in xyz.split(",")])
        out[f"probe_{name}"] = round(float(np.linalg.norm(joint_pos - point, axis=1).min() / np.linalg.norm(hi - lo)), 3)
    print(json.dumps(out))

    if args.render:
        from PIL import Image, ImageDraw
        size, panels = 512, []
        for axes in ((0, 1), (2, 1)):
            img = Image.new("RGB", (size, size), "white")
            d = ImageDraw.Draw(img)
            p2, j2 = v[:, axes], joint_pos[:, axes]
            lo2, span = p2.min(0), (p2.max(0) - p2.min(0)).max()
            to = lambda p: ((p - lo2) / span * (size - 40) + 20) * [1, -1] + [0, size]
            for x, y in to(p2[::max(1, len(p2) // 30000)]):
                d.point((x, y), fill=(170, 170, 170))
            jp = to(j2)
            for a, b in bones:
                d.line([tuple(jp[a]), tuple(jp[b])], fill=(220, 40, 40), width=3)
            for x, y in jp:
                d.ellipse([x - 4, y - 4, x + 4, y + 4], fill=(30, 60, 200))
            panels.append(img)
        canvas = Image.new("RGB", (size * 2, size), "white")
        for i, p in enumerate(panels):
            canvas.paste(p, (i * size, 0))
        canvas.save(args.render)


if __name__ == "__main__":
    main()
