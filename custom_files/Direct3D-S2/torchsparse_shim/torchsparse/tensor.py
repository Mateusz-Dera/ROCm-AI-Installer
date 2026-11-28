from typing import Tuple, Union

import torch

from .utils import make_ntuple


class SparseTensor:
    def __init__(self, feats: torch.Tensor, coords: torch.Tensor,
                 stride: Union[int, Tuple[int, ...]] = 1, spatial_range=None) -> None:
        self.feats = feats
        self.coords = coords
        self.stride = make_ntuple(stride, ndim=3)
        self.spatial_range = None if spatial_range is None else tuple(spatial_range)
        self._caches = {}

    @property
    def F(self) -> torch.Tensor:
        return self.feats

    @F.setter
    def F(self, value: torch.Tensor) -> None:
        self.feats = value

    @property
    def C(self) -> torch.Tensor:
        return self.coords

    @C.setter
    def C(self, value: torch.Tensor) -> None:
        self.coords = value

    def cpu(self):
        self.feats, self.coords = self.feats.cpu(), self.coords.cpu()
        return self

    def cuda(self):
        self.feats, self.coords = self.feats.cuda(), self.coords.cuda()
        return self

    def to(self, device, non_blocking: bool = True):
        self.feats = self.feats.to(device, non_blocking=non_blocking)
        self.coords = self.coords.to(device, non_blocking=non_blocking)
        return self

    def dense(self) -> torch.Tensor:
        """[B, X, Y, Z, C] grid holding the features (zeros where there is no point)."""
        c = self.coords.long()
        size = (c[:, 1:].max(0).values + 1).tolist()
        out = self.feats.new_zeros(int(c[:, 0].max()) + 1, *size, *self.feats.shape[1:])
        out[c[:, 0], c[:, 1], c[:, 2], c[:, 3]] = self.feats
        return out
