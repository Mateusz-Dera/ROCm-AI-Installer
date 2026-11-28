#!/usr/bin/env python3
# SkinTokens (TokenRig): 3D mesh -> skeleton + skinning weights, exported as a rigged GLB

import argparse
import json
import os
import ctypes
import shutil
import signal
import struct
import subprocess
import sys
import atexit
import time
from pathlib import Path

import gradio as gr

import demo  # upstream demo: model loading, the bpy (Blender) export server and the rigging loop

APP_DIR = os.path.dirname(os.path.abspath(__file__))
OUTPUT_DIR = os.path.join(APP_DIR, "outputs")
EXAMPLES_DIR = os.path.join(APP_DIR, "examples")
MODEL_CKPT = demo.MODEL_CKPTS[0]
SUPPORTED = (".glb", ".fbx", ".obj")


def start_bpy_server():
    """The Blender export server, tied to this process: upstream detaches it (setsid), so a killed UI left it
    running on its port, where the next UI would reach the stale copy, whose output pipe was gone."""
    libc = ctypes.CDLL("libc.so.6", use_errno=True)

    def child():
        os.setsid()
        libc.prctl(1, signal.SIGTERM)       # PR_SET_PDEATHSIG: die with the UI process

    proc = subprocess.Popen([sys.executable, "bpy_server.py"], cwd=APP_DIR, preexec_fn=child)
    atexit.register(lambda: proc.poll() is None and os.killpg(proc.pid, signal.SIGTERM))
    return proc


def glb_rig_stats(path):
    """Joints of the first skin and whether the meshes carry joint indices and weights."""
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"glTF":
        return {"joints": 0, "weighted_primitives": 0}
    length, kind = struct.unpack_from("<II", data, 12)
    gltf = json.loads(data[20:20 + length]) if kind == 0x4E4F534A else {}
    skins = gltf.get("skins", [])
    weighted = sum(1 for m in gltf.get("meshes", []) for p in m.get("primitives", [])
                   if "JOINTS_0" in p.get("attributes", {}) and "WEIGHTS_0" in p.get("attributes", {}))
    return {"joints": len(skins[0]["joints"]) if skins else 0, "weighted_primitives": weighted}


def rig(mesh, seed, top_k, top_p, temperature, repetition_penalty, num_beams, use_skeleton, use_transfer,
        use_postprocess, progress=gr.Progress()):
    if mesh is None:
        raise gr.Error("Upload a mesh first (.glb, .fbx or .obj).")
    src = Path(mesh)
    if src.suffix.lower() not in SUPPORTED:
        raise gr.Error(f"Unsupported file type {src.suffix} - use .glb, .fbx or .obj.")
    os.makedirs(OUTPUT_DIR, exist_ok=True)
    stem = f"skintokens_{int(time.time())}_{int(seed)}_{src.stem}"
    # a copy with a plain name: the bpy server loads the file by path
    work = Path(OUTPUT_DIR) / f"{stem}_input{src.suffix.lower()}"
    shutil.copyfile(src, work)
    out = Path(OUTPUT_DIR) / f"{stem}.glb"

    started = time.time()
    progress(0.1, desc="Loading the model" if demo.model is None else "Rigging")
    import torch
    torch.manual_seed(int(seed))
    try:
        demo.run_rig([work], int(top_k), float(top_p), float(temperature), float(repetition_penalty),
                     int(num_beams), bool(use_skeleton), bool(use_transfer), bool(use_postprocess), [out],
                     MODEL_CKPT, None)
    finally:
        work.unlink(missing_ok=True)
        torch.cuda.empty_cache()
    if not out.exists():
        raise gr.Error("The rig was not exported - see the server log.")
    s = glb_rig_stats(out)
    stats = f"{s['joints']} joints, {s['weighted_primitives']} skinned mesh part(s) in {time.time() - started:.0f} s"
    return str(out), str(out), stats


def build_ui():
    examples = sorted(str(p) for p in Path(EXAMPLES_DIR).glob("*") if p.suffix.lower() in SUPPORTED) \
        if os.path.isdir(EXAMPLES_DIR) else []
    with gr.Blocks(title="SkinTokens") as ui:
        gr.Markdown("# SkinTokens\nMesh → skeleton and skinning weights (TokenRig), exported as a rigged GLB.")
        with gr.Row():
            with gr.Column(scale=4):
                mesh = gr.File(label="Mesh (.glb, .fbx, .obj)", file_types=list(SUPPORTED), type="filepath")
                seed = gr.Number(value=42, precision=0, label="Seed")
                with gr.Accordion("Generation", open=False):
                    top_k = gr.Slider(1, 200, value=5, step=1, label="top_k")
                    top_p = gr.Slider(0.1, 1.0, value=0.95, step=0.01, label="top_p")
                    temperature = gr.Slider(0.1, 2.0, value=1.0, step=0.1, label="Temperature")
                    repetition_penalty = gr.Slider(0.5, 3.0, value=2.0, step=0.1, label="Repetition penalty")
                    num_beams = gr.Slider(1, 20, value=10, step=1, label="Beams")
                use_skeleton = gr.Checkbox(False, label="Keep the mesh's own skeleton (generate the skin only)")
                use_transfer = gr.Checkbox(True, label="Keep the original texture and scale")
                use_postprocess = gr.Checkbox(False, label="Voxel-based skin clean-up")
                run = gr.Button("Rig", variant="primary")
                if examples:
                    gr.Examples([[e] for e in examples], inputs=[mesh], label="Examples")
            with gr.Column(scale=6):
                preview = gr.Model3D(label="Rigged mesh", height=560)
                glb = gr.File(label="Rigged GLB")
                stats = gr.Textbox(label="Stats", interactive=False)
        run.click(rig, [mesh, seed, top_k, top_p, temperature, repetition_penalty, num_beams, use_skeleton,
                        use_transfer, use_postprocess], [preview, glb, stats], api_name="rig")
    return ui


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="SkinTokens")
    parser.add_argument("--ip", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=7860)
    args = parser.parse_args()
    os.chdir(APP_DIR)                       # checkpoints and the Qwen3 config are relative paths
    start_bpy_server()
    demo.wait_for_bpy_server(timeout=120)
    build_ui().queue().launch(server_name=args.ip, server_port=args.port, allowed_paths=[OUTPUT_DIR])
