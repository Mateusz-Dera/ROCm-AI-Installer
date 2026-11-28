#!/usr/bin/env python3
# LATO.2: image or mesh -> mesh with a chosen vertex count (vertex flow, then topology flow)

import argparse
import os
import shutil
import sys
import tempfile
import time

# spconv is CUDA-only: the sparse convolutions run through the torchsparse stand-in. expandable_segments is
# off: with it, MIOpen's first call of each new 3D convolution shape returns garbage (the TRELLIS decoder).
os.environ["SPARSE_BACKEND"] = "torchsparse"
os.environ["PYTORCH_CUDA_ALLOC_CONF"] = "expandable_segments:False"

APP_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, APP_DIR)

import gradio as gr
import numpy as np
import torch
import trimesh
from collections import defaultdict, deque
from PIL import Image

from models import (BackgroundRemover, DinoV2Encoder, OffsetHead, TopoFlowEulerSampler, TopologySiTFlow,
                    TopologyVAE, VertexSLatFlowModel, VertexVAE, VertFlowEulerCfgSampler, VoxelFieldConditioner)
from models.trellis_ss import SS_DECODER_NAME, SS_FLOW_NAME, SSFlowEulerSampler, load_trellis_model
from modules.sparse import SparseTensor
from utils.image import crop_foreground, load_rgba
from utils.inference import build_voxel_fields, decode_vertices, edges_to_faces, pad_verts
from utils.load import load_latov2_model

CKPT = os.path.join(APP_DIR, "ckpt")
OUTPUT_DIR = os.path.join(APP_DIR, "outputs")
IMAGE_EXAMPLES = os.path.join(APP_DIR, "assets", "example_image")
MESH_EXAMPLES = os.path.join(APP_DIR, "assets", "example_mesh")
MESH_TYPES = [".obj", ".glb", ".gltf", ".ply", ".stl", ".off"]


class Lato2:
    def __init__(self):
        dev = self.device = torch.device("cuda")
        self.ss_flow = load_trellis_model(SS_FLOW_NAME, os.path.join(CKPT, "trellis"), dev)
        self.ss_decoder = load_trellis_model(SS_DECODER_NAME, os.path.join(CKPT, "trellis"), dev)
        self.vflow, vflow_cfg = load_latov2_model(VertexSLatFlowModel, os.path.join(CKPT, "vflow.pt"), dev)
        self.vvae, vvae_cfg = load_latov2_model(VertexVAE, os.path.join(CKPT, "vvae.pt"), dev)
        self.offset_head, _ = load_latov2_model(OffsetHead, os.path.join(CKPT, "offset_head.pt"), dev)
        self.tflow, tflow_cfg = load_latov2_model(TopologySiTFlow, os.path.join(CKPT, "tflow.pt"), dev)
        self.tvae, _ = load_latov2_model(TopologyVAE, os.path.join(CKPT, "tvae.pt"), dev)
        self.voxel_encoder, venc_cfg = load_latov2_model(VoxelFieldConditioner,
                                                         os.path.join(CKPT, "voxel_encoder.pt"), dev)
        self.res = vvae_cfg["resolution"]
        self.min_res = vvae_cfg["min_resolution"]
        self.latent_dim = vflow_cfg["latent_dim"]
        self.density_max = vflow_cfg["max_vertex_num"]
        self.img_res = vflow_cfg["image_resolution"]
        self.z_dim = int(tflow_cfg["args"]["z_dim"])
        self.max_vertices = int(tflow_cfg["args"]["max_vertices"])
        self.latent_scale = float(tflow_cfg["latent_scale"])
        self.voxel_res = int(venc_cfg["resolution"])
        self.dino = DinoV2Encoder(model_name=vflow_cfg["dino_version"], hub_dir=os.path.join(CKPT, "dinov2"),
                                  img_res=self.img_res).to(dev).eval()
        self.rembg = BackgroundRemover(os.path.join(CKPT, "rembg"), dev)
        self.ss_sampler = SSFlowEulerSampler()
        self.vertex_sampler = VertFlowEulerCfgSampler()
        self.topo_sampler = TopoFlowEulerSampler()

    @torch.no_grad()
    def structure_from_image(self, image, steps, cfg):
        """Image -> conditioning view and the 64^3 voxels TRELLIS's sparse-structure stage puts it in."""
        rgba = load_rgba(image, self.rembg)
        view = crop_foreground(rgba, 1.2, self.img_res)
        cond = self.dino(np.stack([view])).float()
        r = self.ss_flow.resolution
        z = self.ss_sampler.sample(model=self.ss_flow,
                                   noise=torch.randn(1, self.ss_flow.in_channels, r, r, r, device=self.device),
                                   cond=cond, neg_cond=torch.zeros_like(cond), steps=steps, cfg_strength=cfg,
                                   cfg_interval=(0.5, 1.0), rescale_t=3.0)
        occ = self.ss_decoder(z) > 0
        n = occ.shape[-1]                       # 64, the decoder's grid (the flow's latent is 16^3)
        c = torch.argwhere(occ[:, 0])
        # TRELLIS is Z-up, LATO.2 is Y-up
        c = torch.stack([c[:, 0], c[:, 1], c[:, 3], n - 1 - c[:, 2]], dim=1)
        c = c[torch.argsort(((c[:, 0] * n + c[:, 1]) * n + c[:, 2]) * n + c[:, 3])].int().cpu()
        return view, cond, c

    def structure_from_mesh(self, path):
        """Mesh -> white-model render (the conditioning view) and the 64^3 voxels it crosses."""
        from dataset.voxel_dataset import VoxelVertexDataset
        work = tempfile.mkdtemp(prefix="lato2_mesh_")
        try:
            shutil.copyfile(path, os.path.join(work, "input" + os.path.splitext(path)[1].lower()))
            sample = VoxelVertexDataset(root_dir=work, resolution=self.res, min_resolution=self.min_res,
                                        need_encoder_inputs=False, render=True, img_res=self.img_res)[0]
        finally:
            shutil.rmtree(work, ignore_errors=True)
        if "error" in sample:
            raise gr.Error(f"Could not read the mesh: {sample['error'].splitlines()[0]}")
        with torch.no_grad():
            cond = self.dino(np.stack([sample["image"]])).float()
        vox = sample[f"active_voxels_{self.min_res}"]
        coords = torch.cat([torch.zeros(len(vox), 1, dtype=torch.int32), vox.int()], dim=1)
        return sample["image"], cond, coords, int(sample["quantized_vertices"].shape[0])

    @torch.no_grad()
    def mesh(self, cond, coords, vert_num, vflow_steps, cfg, tflow_steps):
        """Vertices for the 64^3 voxels at the requested count, then the edges between them."""
        if len(coords) == 0:
            raise gr.Error("The structure stage produced no voxels - try another seed.")
        density = torch.tensor([float(vert_num) / self.density_max * 1000.0], device=self.device)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            c = coords.to(self.device)
            noise = SparseTensor(coords=c, feats=torch.randn(c.shape[0], self.latent_dim, device=self.device))
            z = self.vertex_sampler.sample(model=self.vflow, noise=noise, cond=cond, neg_cond=torch.zeros_like(cond),
                                           steps=vflow_steps, cfg_strength=cfg, rescale_t=1.0, density=density)
            vert_int, offsets = decode_vertices(self.vvae, self.offset_head, z, 0.5)
        vert_int, offsets = vert_int[:, 1:].long(), offsets
        if not 3 <= len(vert_int) <= self.max_vertices:
            raise gr.Error(f"{len(vert_int)} vertices were generated; the topology stage takes 3 to "
                           f"{self.max_vertices}. Try another vertex count or seed.")

        verts, mask, lengths = pad_verts([vert_int], self.device)
        field = build_voxel_fields([coords[:, 1:].long()], self.voxel_res, self.device)
        z0 = torch.randn(verts.shape[0], verts.shape[1], self.z_dim, device=self.device)
        zf = self.topo_sampler.sample(model=self.tflow, noise=z0, verts=verts, mask=mask,
                                      cond=self.voxel_encoder(field), steps=tflow_steps)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            edges = self.tvae.decode(zf.float() / self.latent_scale, verts=verts, verts_mask=mask,
                                     chunk_size=20000, threshold=0.0)
        faces = edges_to_faces(edges[0], lengths[0], vert_int.numpy(), fill_open_rings=True, max_ring_size=12)
        if faces.shape[0] == 0:
            raise gr.Error("No faces were decoded - try another seed.")
        res = float(self.res)
        v = vert_int.numpy().astype(np.float64) / res - 0.5 + offsets.numpy().astype(np.float64) / (res * 2.0)
        mesh = trimesh.Trimesh(vertices=v, faces=orient_faces(v, faces), process=False)
        # Faces the model leaves open (thin plates, shells) are seen from both sides
        mesh.visual = trimesh.visual.TextureVisuals(material=trimesh.visual.material.PBRMaterial(
            baseColorFactor=[200, 200, 200, 255], metallicFactor=0.0, roughnessFactor=0.8, doubleSided=True))
        return mesh


def orient_faces(vertices, faces):
    """Consistent winding inside every edge-connected piece, each piece turned to face outwards.

    LATO.2 predicts edges and closes their rings into triangles without any order, so about half of
    the triangles face inwards and viewers cull them.
    """
    v = np.asarray(vertices, dtype=np.float64)
    f = np.unique(np.sort(faces, axis=1), axis=0, return_index=True)[1]
    faces = np.asarray(faces)[np.sort(f)].copy()          # drop repeated triangles
    edge_faces = defaultdict(list)
    for i, (a, b, c) in enumerate(faces):
        for x, y in ((a, b), (b, c), (c, a)):
            edge_faces[(min(x, y), max(x, y))].append(i)

    def directed(i):
        a, b, c = faces[i]
        return {(a, b), (b, c), (c, a)}

    model_centre = (v.min(0) + v.max(0)) / 2
    seen = np.zeros(len(faces), dtype=bool)
    for start in range(len(faces)):
        if seen[start]:
            continue
        seen[start] = True
        piece, queue = [start], deque([start])
        while queue:
            i = queue.popleft()
            own = directed(i)
            for x, y in own:
                shared = edge_faces[(min(x, y), max(x, y))]
                if len(shared) != 2:                      # border or non-manifold edge: do not propagate
                    continue
                j = shared[0] if shared[1] == i else shared[1]
                if seen[j]:
                    continue
                if (x, y) in directed(j):                 # neighbour runs the edge the same way: flip it
                    faces[j] = faces[j][::-1]
                seen[j] = True
                piece.append(j)
                queue.append(j)
        tri = v[faces[piece]]
        cross = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
        closed = all(len(edge_faces[(min(x, y), max(x, y))]) == 2 for i in piece for x, y in directed(i))
        if closed:
            outward = np.einsum("ij,ij->", tri[:, 0], cross)              # 6 x signed volume
        else:
            # open shell: area-weighted, away from the centre of the whole model
            outward = np.einsum("ij,ij->", tri.mean(1) - model_centre, cross)
        if outward < 0:
            faces[piece] = faces[piece][:, ::-1]
    return faces


_model = None


def model():
    global _model
    if _model is None:
        _model = Lato2()
    return _model


def _save(mesh, view, stem, started, extra=""):
    os.makedirs(OUTPUT_DIR, exist_ok=True)
    glb, obj = os.path.join(OUTPUT_DIR, f"{stem}.glb"), os.path.join(OUTPUT_DIR, f"{stem}.obj")
    # No vertex normals: viewers then shade the low-poly faces flat instead of smoothing across them
    mesh.export(glb, include_normals=False)
    mesh.export(obj, include_normals=False)
    stats = (f"{len(mesh.vertices)} vertices, {len(mesh.faces)} faces{extra}, "
             f"watertight: {'yes' if mesh.is_watertight else 'no'}, {time.time() - started:.0f} s")
    return Image.fromarray(view), glb, obj, stats


def _seed(seed):
    torch.manual_seed(int(seed))
    np.random.seed(int(seed) % 2 ** 32)


def generate_from_image(image, seed, vert_num, ss_steps, vflow_steps, tflow_steps, cfg, progress=gr.Progress()):
    if image is None:
        raise gr.Error("Upload an image first.")
    started = time.time()
    progress(0.05, desc="Loading the models" if _model is None else "Generating")
    m = model()
    _seed(seed)
    progress(0.2, desc="Sparse structure")
    view, cond, coords = m.structure_from_image(image, int(ss_steps), 5.0)
    progress(0.5, desc="Vertices and topology")
    mesh = m.mesh(cond, coords, int(vert_num), int(vflow_steps), float(cfg), int(tflow_steps))
    torch.cuda.empty_cache()
    return _save(mesh, view, f"lato2_image_{int(time.time())}_{int(seed)}", started)


def generate_from_mesh(path, seed, vert_num, use_input_count, scaler, vflow_steps, tflow_steps, cfg,
                       progress=gr.Progress()):
    if path is None:
        raise gr.Error("Upload a mesh first.")
    if os.path.splitext(path)[1].lower() not in MESH_TYPES:
        raise gr.Error(f"Unsupported mesh type - use one of {', '.join(MESH_TYPES)}.")
    started = time.time()
    progress(0.05, desc="Loading the models" if _model is None else "Generating")
    m = model()
    _seed(seed)
    progress(0.2, desc="Voxelising and rendering the mesh")
    view, cond, coords, input_count = m.structure_from_mesh(path)
    target = int(min(max(input_count * float(scaler), 200), 5000)) if use_input_count else int(vert_num)
    progress(0.5, desc="Vertices and topology")
    mesh = m.mesh(cond, coords, target, int(vflow_steps), float(cfg), int(tflow_steps))
    torch.cuda.empty_cache()
    return _save(mesh, view, f"lato2_mesh_{int(time.time())}_{int(seed)}", started,
                 f" (asked for {target}, input had {input_count})")


def _examples(folder, types):
    if not os.path.isdir(folder):
        return []
    return sorted(os.path.join(folder, f) for f in os.listdir(folder) if os.path.splitext(f)[1].lower() in types)


def build_ui():
    with gr.Blocks(title="LATO.2") as ui:
        gr.Markdown("# LATO.2\nImage or mesh → mesh with a chosen vertex count: a vertex flow places the "
                    "vertices, a topology flow connects them.")
        with gr.Row():
            with gr.Column(scale=4):
                with gr.Tab("Image to mesh"):
                    image = gr.Image(label="Image", type="filepath", height=320)
                    ss_steps = gr.Slider(10, 50, value=25, step=1, label="Structure steps")
                    run_image = gr.Button("Generate from the image", variant="primary")
                    ex = _examples(IMAGE_EXAMPLES, {".png", ".jpg", ".jpeg", ".webp"})
                    if ex:
                        gr.Examples([[e] for e in ex], inputs=[image], label="Examples")
                with gr.Tab("Mesh to mesh"):
                    mesh_in = gr.File(label="Mesh", file_types=MESH_TYPES, type="filepath")
                    use_input = gr.Checkbox(False, label="Scale the input's vertex count instead")
                    scaler = gr.Slider(0.1, 2.0, value=0.5, step=0.05, label="Scale of the input's vertex count")
                    run_mesh = gr.Button("Remesh", variant="primary")
                    ex = _examples(MESH_EXAMPLES, set(MESH_TYPES))
                    if ex:
                        gr.Examples([[e] for e in ex], inputs=[mesh_in], label="Examples")
                seed = gr.Number(value=42, precision=0, label="Seed")
                vert_num = gr.Slider(200, 5000, value=2000, step=50, label="Vertex count")
                with gr.Accordion("Sampling", open=False):
                    vflow_steps = gr.Slider(8, 50, value=24, step=1, label="Vertex flow steps")
                    tflow_steps = gr.Slider(10, 100, value=50, step=1, label="Topology flow steps")
                    cfg = gr.Slider(0.0, 10.0, value=3.0, step=0.5, label="Vertex flow guidance")
            with gr.Column(scale=6):
                preview = gr.Model3D(label="Mesh", height=480)
                with gr.Row():
                    view = gr.Image(label="Conditioning view", height=200, interactive=False)
                    obj = gr.File(label="OBJ")
                stats = gr.Textbox(label="Stats", interactive=False)
        outputs = [view, preview, obj, stats]
        run_image.click(generate_from_image, [image, seed, vert_num, ss_steps, vflow_steps, tflow_steps, cfg],
                        outputs, api_name="image_to_mesh")
        run_mesh.click(generate_from_mesh, [mesh_in, seed, vert_num, use_input, scaler, vflow_steps, tflow_steps,
                                            cfg], outputs, api_name="mesh_to_mesh")
    return ui


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="LATO.2")
    parser.add_argument("--ip", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=7860)
    args = parser.parse_args()
    os.chdir(APP_DIR)
    build_ui().queue().launch(server_name=args.ip, server_port=args.port, allowed_paths=[OUTPUT_DIR])
