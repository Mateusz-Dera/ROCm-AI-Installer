"""mesh_to_flexible_dual_grid with TRELLIS.2's signature; the voxeliser itself is upstream's C++ (CPU)."""
from typing import Union

import numpy as np
import torch

from .. import _C

__all__ = ["mesh_to_flexible_dual_grid"]


def _vec3(value, dtype):
    if isinstance(value, (int, float)):
        value = [value] * 3
    return torch.as_tensor(np.asarray(value), dtype=dtype).reshape(3)


def mesh_to_flexible_dual_grid(vertices: torch.Tensor, faces: torch.Tensor, voxel_size=None,
                               grid_size=None, aabb=None, face_weight: float = 1.0,
                               boundary_weight: float = 1.0, regularization_weight: float = 0.1,
                               timing: bool = False):
    """Returns (voxel coords [N, 3], dual vertices, intersected flags) of the voxels the mesh crosses."""
    assert voxel_size is not None or grid_size is not None, "Either voxel_size or grid_size must be provided"
    vertices = vertices.detach().float().cpu()
    faces = faces.detach().int().cpu()
    voxel_size = _vec3(voxel_size, torch.float32) if voxel_size is not None else None
    grid_size = _vec3(grid_size, torch.int32) if grid_size is not None else None

    if aabb is None:
        lo, hi = vertices.min(0).values, vertices.max(0).values
        if voxel_size is not None:
            pad = torch.ceil((hi - lo) / voxel_size) * voxel_size - (hi - lo)
        else:
            pad = (hi - lo) / (grid_size - 1)
        aabb = torch.stack([lo - pad * 0.5, hi + pad * 0.5])
    aabb = torch.as_tensor(np.asarray(aabb.cpu() if torch.is_tensor(aabb) else aabb), dtype=torch.float32)

    if voxel_size is None:
        voxel_size = (aabb[1] - aabb[0]) / grid_size
    if grid_size is None:
        grid_size = ((aabb[1] - aabb[0]) / voxel_size).round().int()

    grid_range = torch.stack([torch.zeros_like(grid_size), grid_size]).int()
    return _C.mesh_to_flexible_dual_grid_cpu(vertices - aabb[0].reshape(1, 3), faces, voxel_size, grid_range,
                                             face_weight, boundary_weight, regularization_weight, timing)
