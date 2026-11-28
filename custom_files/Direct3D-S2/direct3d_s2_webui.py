#!/usr/bin/env python3
# Direct3D-S2: image -> sparse SDF at 512^3, refined at 1024^3 -> mesh

import argparse
import os

# MIOpen's GEMM (im2col) solvers ask for a 14 GiB workspace on the refiner's 192^3 patches; the direct and
# implicit-GEMM solvers need none. Do not enable expandable_segments: with it MIOpen's first call for each new
# convolution shape returns garbage, which turns the dense stage's occupancy into a full 64^3 grid.
os.environ.setdefault("MIOPEN_DEBUG_CONV_GEMM", "0")
import time

import numpy as np
import torch
import gradio as gr
import trimesh
from PIL import Image

from direct3d_s2.pipeline import Direct3DS2Pipeline

APP_DIR = os.path.dirname(os.path.abspath(__file__))
OUTPUT_DIR = os.path.join(APP_DIR, "outputs")
EXAMPLES_DIR = os.path.join(APP_DIR, "assets", "test")
MODEL = os.environ.get("DIRECT3D_S2_MODEL", "wushuang98/Direct3D-S2")
SUBFOLDER = os.environ.get("DIRECT3D_S2_SUBFOLDER", "direct3d-s2-v-1-1")

_pipe = None

STAGE_REFINER = {"sparse512": "refiner", "sparse1024": "refiner_1024"}
MODULES = ("dense_vae", "dense_dit", "sparse_vae_512", "sparse_dit_512", "sparse_vae_1024", "sparse_dit_1024",
           "refiner", "refiner_1024", "dense_image_encoder", "sparse_image_encoder")


def _offloaded_inference(original):
    """Upstream keeps every model of all three stages on the GPU; MIOpen's 3D convolutions in the refiner
    need far more workspace than cuDNN's, so only the models of the running stage stay there."""
    def inference(self, image, vae, dit, conditioner, scheduler, *args, mode="dense", **kwargs):
        active = [vae, dit, conditioner]
        if mode in STAGE_REFINER and kwargs.get("remove_interior", False):
            active.append(getattr(self, STAGE_REFINER[mode]))
        for m in active:
            m.to("cuda")
        try:
            return original(self, image, vae, dit, conditioner, scheduler, *args, mode=mode, **kwargs)
        finally:
            for m in active:
                m.to("cpu")
            torch.cuda.empty_cache()
    return inference


def pipeline():
    global _pipe
    if _pipe is None:
        Direct3DS2Pipeline.inference = _offloaded_inference(Direct3DS2Pipeline.inference)
        _pipe = Direct3DS2Pipeline.from_pretrained(MODEL, subfolder=SUBFOLDER)
        _pipe.device = torch.device("cuda")   # tensors go to the GPU; the weights wait in RAM for their stage
    return _pipe


def load_image(path):
    img = Image.open(path)
    has_alpha = img.mode in ("RGBA", "LA") and np.array(img.convert("RGBA"))[:, :, 3].min() < 255
    # RGBA goes in as it is; anything else has its background removed by BiRefNet inside the pipeline
    return img.convert("RGBA") if has_alpha else img.convert("RGB")


def generate(image, seed, resolution, simplify, simplify_ratio, progress=gr.Progress()):
    if image is None:
        raise gr.Error("Upload an image first.")
    os.makedirs(OUTPUT_DIR, exist_ok=True)
    seed, resolution = int(seed), int(resolution)
    stem = f"direct3d_s2_{int(time.time())}_{seed}_{resolution}"
    started = time.time()

    progress(0.05, desc="Loading the models" if _pipe is None else "Generating")
    pipe = pipeline()
    torch.cuda.empty_cache()
    progress(0.1, desc=f"Generating at {resolution}³")
    generator = torch.Generator(device="cuda").manual_seed(seed)
    mesh = pipe(load_image(image), sdf_resolution=resolution, generator=generator, mc_threshold=0.2,
                remesh=bool(simplify), simplify_ratio=float(simplify_ratio))["mesh"]
    torch.cuda.empty_cache()

    if len(mesh.faces) == 0:
        raise gr.Error("The model produced an empty mesh - try another seed.")
    glb = os.path.join(OUTPUT_DIR, f"{stem}.glb")
    obj = os.path.join(OUTPUT_DIR, f"{stem}.obj")
    mesh.export(glb)
    mesh.export(obj, include_normals=True)
    stats = f"{len(mesh.vertices)} vertices, {len(mesh.faces)} faces at {resolution}³ in {time.time() - started:.0f} s"
    return glb, obj, stats


def build_ui():
    examples = sorted((os.path.join(EXAMPLES_DIR, f) for f in os.listdir(EXAMPLES_DIR) if f.endswith(".png")),
                      key=lambda p: int(os.path.splitext(os.path.basename(p))[0]) if
                      os.path.splitext(os.path.basename(p))[0].isdigit() else 0) if os.path.isdir(EXAMPLES_DIR) else []
    with gr.Blocks(title="Direct3D-S2") as demo:
        gr.Markdown("# Direct3D-S2\nImage → high-resolution mesh (sparse SDF, 512³ refined to 1024³).")
        with gr.Row():
            with gr.Column(scale=4):
                image = gr.Image(label="Image", type="filepath", image_mode="RGBA", height=360)
                seed = gr.Number(value=42, precision=0, label="Seed")
                resolution = gr.Radio(["512", "1024"], value="1024", label="SDF resolution",
                                      info="1024 needs about 24 GB of VRAM; 512 is the faster, coarser stage")
                simplify = gr.Checkbox(value=True, label="Simplify the mesh")
                ratio = gr.Slider(0.1, 0.95, value=0.95, step=0.05, label="Faces to remove (ratio)")
                run = gr.Button("Generate 3D", variant="primary")
                if examples:
                    gr.Examples([[e] for e in examples], inputs=[image], label="Examples", examples_per_page=12)
            with gr.Column(scale=6):
                model = gr.Model3D(label="Mesh", height=560)
                obj = gr.File(label="OBJ")
                stats = gr.Textbox(label="Stats", interactive=False)
        run.click(generate, [image, seed, resolution, simplify, ratio], [model, obj, stats], api_name="generate")
    return demo


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Direct3D-S2")
    parser.add_argument("--ip", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=7860)
    args = parser.parse_args()
    build_ui().queue().launch(server_name=args.ip, server_port=args.port, allowed_paths=[OUTPUT_DIR])
