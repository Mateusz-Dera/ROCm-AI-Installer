#!/usr/bin/env python3
"""Symmetric mean surface distance (chamfer) between two meshes, each centred and scaled to a unit box.

Prints one JSON line with the distance and the first mesh's vertex/face counts, faces per vertex and the share
of its edges that two faces run in the same direction (faces of a consistently wound mesh run a shared edge in
opposite directions; a mesh wound at random sits near one half and looks shredded in viewers that cull back faces).
"""

import argparse
import json

import numpy as np
import trimesh


def unit(mesh):
    v = np.asarray(mesh.vertices, dtype=np.float64)
    lo, hi = v.min(0), v.max(0)
    return trimesh.Trimesh((v - (lo + hi) / 2) / max(float((hi - lo).max()), 1e-9), mesh.faces, process=False)


def nearest(a, b, chunk=1024):
    out = np.empty(len(a))
    for i in range(0, len(a), chunk):
        d = ((a[i:i + chunk, None, :] - b[None, :, :]) ** 2).sum(-1)
        out[i:i + chunk] = np.sqrt(d.min(1))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mesh")
    ap.add_argument("reference")
    ap.add_argument("--samples", type=int, default=6000)
    args = ap.parse_args()

    m = trimesh.load(args.mesh, force="mesh")
    r = trimesh.load(args.reference, force="mesh")
    a = trimesh.sample.sample_surface(unit(m), args.samples, seed=0)[0]
    b = trimesh.sample.sample_surface(unit(r), args.samples, seed=1)[0]
    chamfer = (nearest(a, b).mean() + nearest(b, a).mean()) / 2
    directed, counts = np.unique(np.asarray(m.edges), axis=0, return_counts=True)
    undirected = np.unique(np.sort(np.asarray(m.edges), axis=1), axis=0)
    print(json.dumps({
        "vertices": int(len(m.vertices)),
        "faces": int(len(m.faces)),
        "faces_per_vertex": round(len(m.faces) / max(len(m.vertices), 1), 3),
        "chamfer": round(float(chamfer), 4),
        "misoriented_edges": round(float((counts > 1).sum()) / max(len(undirected), 1), 4),
    }))


if __name__ == "__main__":
    main()
