"""Pure-PyTorch stand-in for the parts of torchsparse that Direct3D-S2 uses.

torchsparse's kernels are CUDA with inline PTX, so they do not build for ROCm. Direct3D-S2 only needs
a sparse tensor container and stride-1 (submanifold) 3D convolutions with odd kernels; those are done
here with a sorted-key neighbour lookup, a gather and a matmul per kernel offset.

The layout matches torchsparse 2.1, so its checkpoints load unchanged:
  coords   int [N, 4] as (batch, x, y, z)
  kernel   [K, C_in, C_out] (or [C_in, C_out] for a 1x1x1 kernel), offsets ordered x fastest,
           offset k reads the input at output + (dx, dy, dz)
"""
from .tensor import SparseTensor
from . import nn, utils

__version__ = "2.1.0+rocm-shim"
__all__ = ["SparseTensor", "nn", "utils"]
