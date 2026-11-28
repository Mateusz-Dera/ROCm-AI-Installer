#!/usr/bin/env python3
"""A T-pose humanoid built from capsules (feet towards +z), for rigging tests: limbs at known places."""
import sys, numpy as np, trimesh
def capsule(a, b, r):
    a, b = np.array(a, float), np.array(b, float)
    c = trimesh.creation.capsule(height=np.linalg.norm(b - a), radius=r, count=[24, 24])
    z = np.array([0, 0, 1.0]); d = (b - a) / np.linalg.norm(b - a)
    c.apply_transform(trimesh.geometry.align_vectors(z, d)); c.apply_translation((a + b) / 2)
    return c
parts = [
    capsule([0, 0.95, 0], [0, 1.45, 0], 0.17),            # torso
    trimesh.creation.icosphere(subdivisions=3, radius=0.13).apply_translation([0, 1.72, 0]),  # head
    capsule([0, 1.5, 0], [0, 1.62, 0], 0.06),             # neck
    capsule([0.15, 1.42, 0], [0.85, 1.42, 0], 0.055),     # right arm
    capsule([-0.15, 1.42, 0], [-0.85, 1.42, 0], 0.055),   # left arm
    capsule([0.1, 0.92, 0], [0.12, 0.05, 0], 0.075),      # right leg
    capsule([-0.1, 0.92, 0], [-0.12, 0.05, 0], 0.075),    # left leg
    capsule([0.12, 0.04, 0], [0.12, 0.04, 0.16], 0.05),   # right foot
    capsule([-0.12, 0.04, 0], [-0.12, 0.04, 0.16], 0.05), # left foot
]
m = trimesh.util.concatenate(parts)
m.export(sys.argv[1]); print(len(m.vertices), "verts")
