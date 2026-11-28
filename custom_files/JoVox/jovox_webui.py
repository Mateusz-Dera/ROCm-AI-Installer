#!/usr/bin/env python3
# JoVox: image -> 64^3 voxel structure (JoVox) -> textured mesh (second stage of TRELLIS.2, run by trellis.cpp)

import argparse
import os
import subprocess
import sys
import time

import numpy as np
import torch
import gradio as gr
import trimesh
from PIL import Image

APP_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, APP_DIR)

from voxelgen.generate.generator import VoxelGenerator, get_spec  # noqa: E402  (voxelgen adds TRELLIS.2 to the path)
from voxelgen.train.dataset import load_rgba_image  # noqa: E402

TRELLIS_DIR = os.path.join(APP_DIR, "trellis.cpp")
CLI = os.path.join(TRELLIS_DIR, "build", "trellis-cli")
MODELS_DIR = os.path.join(TRELLIS_DIR, "models", "q8")
OUTPUT_DIR = os.path.join(APP_DIR, "outputs")
EXAMPLES_DIR = os.path.join(APP_DIR, "assets", "examples")
MESH_TIMEOUT = 3600
FILL = 0.72          # fraction of the 512 frame covered by the longest side of the object (JoVox's prep default)
PREP_SIZE = 512
GRID = 64

_gen = None


def generator():
    global _gen
    if _gen is None:
        _gen = VoxelGenerator(get_spec("voxelgen64"), torch.device("cuda"))
    else:
        _gen.model.to("cuda")
    return _gen


def release_generator():
    """trellis.cpp runs in its own process: give it the VRAM the voxel model holds."""
    if _gen is not None:
        _gen.model.to("cpu")
        _gen.model.image_cond_model.cpu()
        torch.cuda.empty_cache()


def has_alpha(img):
    return img.mode == "RGBA" and not np.all(np.array(img)[:, :, 3] == 255)


def remove_background(img, stem):
    """BiRefNet through trellis-cli --bg-only, which writes <out>_cutout.png (it reads PNG, not WebP)."""
    source = os.path.join(OUTPUT_DIR, f"{stem}_source.png")
    img.convert("RGB").save(source)
    out = os.path.join(OUTPUT_DIR, f"{stem}_bg.glb")
    result = subprocess.run([CLI, "-i", source, "-o", out, "-m", MODELS_DIR, "--bg-removal", "birefnet", "--bg-only"],
                            capture_output=True, text=True, timeout=600)
    cutout = out[:-4] + "_cutout.png"
    if result.returncode != 0 or not os.path.exists(cutout):
        raise gr.Error(f"Background removal failed: {(result.stderr or result.stdout)[-300:]}")
    return Image.open(cutout).convert("RGBA")


def prepare(path, stem):
    """JoVox's prep stage: cut the object out and center it in a square 512 frame."""
    img = Image.open(path)
    scale = min(1, 1024 / max(img.size))
    if scale < 1:
        img = img.resize((int(img.width * scale), int(img.height * scale)), Image.Resampling.LANCZOS)
    im = img if has_alpha(img) else remove_background(img, stem)
    alpha = np.array(im)[:, :, 3]
    ys, xs = np.nonzero(alpha > 204)
    if len(xs) == 0:
        raise gr.Error("No object was found in the image after background removal.")
    obj = im.crop((xs.min(), ys.min(), xs.max() + 1, ys.max() + 1))
    side = int(np.ceil(max(obj.size) / FILL))
    canvas = Image.new("RGBA", (side, side), (0, 0, 0, 0))
    canvas.paste(obj, ((side - obj.width) // 2, (side - obj.height) // 2))
    canvas = canvas.resize((PREP_SIZE, PREP_SIZE), Image.Resampling.LANCZOS)
    out = os.path.join(OUTPUT_DIR, f"{stem}_input.png")
    canvas.save(out)
    return out


def to_glb(points):
    """JoVox voxel space (normalised to [-0.5, 0.5]) -> the axes of the trellis.cpp GLB."""
    return points[:, [0, 2, 1]] * [1, 1, -1]


def texture_colors(mesh, points, face):
    """Base-colour texture at surface points (trimesh's own sample_color does not read PBR materials)."""
    tex = getattr(mesh.visual.material, "baseColorTexture", None)
    uv = getattr(mesh.visual, "uv", None)
    if tex is None or uv is None:
        return np.full((len(points), 3), 200.0)
    bary = trimesh.triangles.points_to_barycentric(mesh.triangles[face], points)
    uvp = np.einsum("ij,ijk->ik", bary, uv[mesh.faces[face]])
    img = np.asarray(tex.convert("RGB"), np.float64)
    h, w = img.shape[:2]
    x = (uvp[:, 0] % 1.0 * (w - 1)).round().astype(int)
    y = ((1 - uvp[:, 1] % 1.0) * (h - 1)).round().astype(int)
    return img[y, x]


def voxel_colors(coords, mesh_glb, samples=600000):
    """Colour of each cell: the mean texture colour of the mesh surface inside it, or the nearest one."""
    from scipy.spatial import cKDTree
    scene = trimesh.load(mesh_glb)
    meshes = [scene.geometry[g].copy().apply_transform(scene.graph[n][0])
              for n in scene.graph.nodes_geometry for g in [scene.graph[n][1]]]
    points, colors = [], []
    for m in meshes:
        n = max(1, int(samples * m.area / sum(x.area for x in meshes)))
        p, face = trimesh.sample.sample_surface(m, n)
        points.append(p)
        colors.append(texture_colors(m, p, face))
    points, colors = np.concatenate(points), np.concatenate(colors)
    # back to voxel space: GLB (x, y, z) = (x, z, -y)
    cells = np.floor((points[:, [0, 2, 1]] * [1, -1, 1] + 0.5) * GRID).astype(np.int64).clip(0, GRID - 1)
    keys = (cells[:, 0] * GRID + cells[:, 1]) * GRID + cells[:, 2]
    uniq, inv = np.unique(keys, return_inverse=True)
    sums = np.zeros((len(uniq), 3))
    np.add.at(sums, inv, colors)
    means = sums / np.bincount(inv)[:, None]
    ckeys = (coords[:, 0] * GRID + coords[:, 1]) * GRID + coords[:, 2]
    pos = np.searchsorted(uniq, ckeys).clip(0, len(uniq) - 1)
    hit = uniq[pos] == ckeys
    out = np.empty((len(coords), 3))
    out[hit] = means[pos[hit]]
    if (~hit).any():
        centres = to_glb((coords[~hit] + 0.5) / GRID - 0.5)
        out[~hit] = colors[cKDTree(points).query(centres)[1]]
    return out.round().clip(0, 255).astype(np.uint8)


def voxel_mesh(coords, colors=None):
    """The exposed faces of the occupied cells, as a mesh for the preview and the .glb download.
    Every quad keeps its own four vertices, so the per-cell colours do not bleed into each other."""
    grid = np.zeros((GRID + 2,) * 3, bool)
    grid[tuple((coords + 1).T)] = True
    if colors is None:
        colors = np.full((len(coords), 3), 200, np.uint8)
    corners = np.array([[0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0], [0, 0, 1], [1, 0, 1], [1, 1, 1], [0, 1, 1]])
    sides = {(-1, 0, 0): [0, 4, 7, 3], (1, 0, 0): [1, 2, 6, 5], (0, -1, 0): [0, 1, 5, 4],
             (0, 1, 0): [3, 7, 6, 2], (0, 0, -1): [0, 3, 2, 1], (0, 0, 1): [4, 5, 6, 7]}
    vertices, faces, vcolors, base = [], [], [], 0
    for normal, quad in sides.items():
        open_mask = ~grid[tuple((coords + 1 + np.array(normal)).T)]
        open_side = coords[open_mask]
        idx = base + np.arange(len(open_side))[:, None] * 4
        faces.append(np.concatenate([idx + [0, 1, 2], idx + [0, 2, 3]]))
        vertices.append((open_side[:, None, :] + corners[quad][None]).reshape(-1, 3))
        vcolors.append(np.repeat(colors[open_mask], 4, axis=0))
        base += len(open_side) * 4
    vertices = np.concatenate(vertices).astype(np.float32) / GRID - 0.5
    rgba = np.concatenate(vcolors)
    rgba = np.concatenate([rgba, np.full((len(rgba), 1), 255, np.uint8)], axis=1)
    return trimesh.Trimesh(to_glb(vertices), np.concatenate(faces), vertex_colors=rgba, process=False)


def generate(image, seed, texture, faces, colour_voxels=True, progress=gr.Progress()):
    if image is None:
        raise gr.Error("Upload an image first.")
    os.makedirs(OUTPUT_DIR, exist_ok=True)
    seed = int(seed)
    stem = f"jovox_{int(time.time())}_{seed}"
    started = time.time()

    progress(0.05, desc="Preparing the image")
    prepared = prepare(image, stem)

    progress(0.15, desc="Generating the 64³ structure")
    rgb, mask = load_rgba_image(prepared)
    coords = np.asarray(generator().generate(torch.stack([rgb]), torch.stack([mask]), seed)[0]).astype(np.int64)
    if len(coords) == 0:
        raise gr.Error("JoVox produced an empty structure - try another seed.")
    coords_txt = os.path.join(OUTPUT_DIR, f"{stem}_voxels.txt")
    np.savetxt(coords_txt, coords, fmt="%d")
    voxel_time = time.time() - started

    progress(0.35, desc="Meshing with the second stage of TRELLIS.2 (trellis.cpp)")
    release_generator()
    mesh_glb = os.path.join(OUTPUT_DIR, f"{stem}.glb")
    cmd = [CLI, "-i", prepared, "-o", mesh_glb, "-m", MODELS_DIR, "--coords", coords_txt,
           "-s", str(seed), "--faces", str(int(faces))]
    if not texture:
        cmd.append("--no-texture")
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=MESH_TIMEOUT)
    if result.returncode != 0 or not os.path.exists(mesh_glb):
        raise gr.Error(f"Meshing failed: {(result.stderr or result.stdout)[-400:]}")

    colour = texture and colour_voxels
    if colour:
        progress(0.95, desc="Colouring the voxels")
    voxels_glb = os.path.join(OUTPUT_DIR, f"{stem}_voxels.glb")
    voxel_mesh(coords, voxel_colors(coords, mesh_glb) if colour else None).export(voxels_glb)

    stats = (f"{len(coords)} occupied cells at {GRID}³ ({voxel_time:.0f} s), "
             f"mesh in {time.time() - started - voxel_time:.0f} s")
    return prepared, voxels_glb, mesh_glb, stats


def build_ui():
    examples = sorted(os.path.join(EXAMPLES_DIR, f) for f in os.listdir(EXAMPLES_DIR) if f.endswith(".png"))
    with gr.Blocks(title="JoVox") as demo:
        gr.Markdown("# JoVox\nImage → 64³ voxel structure → textured mesh (second stage of TRELLIS.2 via trellis.cpp).")
        with gr.Row():
            with gr.Column(scale=4):
                image = gr.Image(label="Image", type="filepath", image_mode="RGBA", height=360)
                seed = gr.Number(value=42, precision=0, label="Seed")
                texture = gr.Checkbox(value=True, label="Texture")
                colour_voxels = gr.Checkbox(value=True, label="Colour the voxels from the texture")
                faces = gr.Slider(10000, 1000000, value=300000, step=10000, label="Mesh faces")
                run = gr.Button("Generate 3D", variant="primary")
                gr.Examples([[e] for e in examples], inputs=[image], label="Examples")
            with gr.Column(scale=6):
                prepared = gr.Image(label="Model input", height=256, interactive=False)
                voxels = gr.Model3D(label="Voxels (64³)", height=360)
                model = gr.Model3D(label="Mesh", height=480)
                stats = gr.Textbox(label="Stats", interactive=False)
        texture.change(lambda t: gr.update(interactive=t), texture, colour_voxels)
        run.click(generate, [image, seed, texture, faces, colour_voxels], [prepared, voxels, model, stats], api_name="generate")
    return demo


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="JoVox")
    parser.add_argument("--ip", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=7860)
    args = parser.parse_args()
    build_ui().queue().launch(server_name=args.ip, server_port=args.port, allowed_paths=[OUTPUT_DIR])
