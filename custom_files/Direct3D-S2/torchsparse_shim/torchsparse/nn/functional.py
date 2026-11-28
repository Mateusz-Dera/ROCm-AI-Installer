import torch

from ..tensor import SparseTensor
from ..utils import make_ntuple

__all__ = ["conv3d", "kernel_offsets", "kernel_map"]


def kernel_offsets(kernel_size, dilation, device) -> torch.Tensor:
    """[K, 3] offsets in torchsparse's order for odd kernels: x fastest, then y, then z."""
    r = [torch.arange(-(k // 2), k // 2 + 1, device=device) * d for k, d in zip(kernel_size, dilation)]
    z, y, x = torch.meshgrid(r[2], r[1], r[0], indexing="ij")
    return torch.stack([x.flatten(), y.flatten(), z.flatten()], dim=1)


KMAP_CACHE_BYTES = 768 << 20      # a full [K, N] int32 map is kept only below this size


class _Lookup:
    """Sorted point keys of one coordinate set, to find the neighbour at any offset."""

    def __init__(self, coords: torch.Tensor, reach: int) -> None:
        c = coords.long()
        self.pad = reach + 1
        self.span = int(c[:, 1:].max()) + 2 * self.pad + 1
        span, pad = self.span, self.pad
        self.base = c[:, 0] * span ** 3 + (c[:, 1] + pad) * span ** 2 + (c[:, 2] + pad) * span + (c[:, 3] + pad)
        self.keys, self.order = torch.sort(self.base)

    def neighbours(self, offset) -> torch.Tensor:
        """[N] index of the point at each point + offset, or -1."""
        dx, dy, dz = (int(v) for v in offset)
        query = self.base + (dx * self.span ** 2 + dy * self.span + dz)
        pos = torch.searchsorted(self.keys, query).clamp_(max=self.keys.numel() - 1)
        found = self.keys[pos] == query
        del query
        return torch.where(found, self.order[pos], -1)


def kernel_map(coords: torch.Tensor, kernel_size, dilation) -> torch.Tensor:
    """[K, N] index of the input point at output + offset[k], or -1."""
    offsets = kernel_offsets(kernel_size, dilation, "cpu")
    look = _Lookup(coords, int(offsets.abs().max()))
    return torch.stack([look.neighbours(o).int() for o in offsets.tolist()])


def _maps(input: SparseTensor, kernel_size, dilation):
    """A function k -> [N] neighbour indices, cached per coordinate tensor."""
    offsets = kernel_offsets(kernel_size, dilation, "cpu").tolist()
    caches = getattr(input, "_caches", None)
    if not isinstance(caches, dict):
        caches = {}
    coords = input.coords
    key = ("kmap", id(coords), kernel_size, dilation)
    hit = caches.get(key)
    if hit is not None and hit[0] is coords:       # the same tensor object, not a reused address
        entry = hit[1]
    else:
        look = _Lookup(coords, max(abs(v) for o in offsets for v in o))
        full = None
        if len(offsets) * coords.shape[0] * 4 <= KMAP_CACHE_BYTES:
            full = torch.stack([look.neighbours(o).int() for o in offsets])
        entry = (look, full)
        caches[key] = (coords, entry)
    look, full = entry
    if full is not None:
        return lambda k: full[k]
    return lambda k: look.neighbours(offsets[k])


def conv3d(input: SparseTensor, weight: torch.Tensor, kernel_size, bias=None, stride=1, dilation=1,
           padding=0, transposed: bool = False, training: bool = False, **_) -> SparseTensor:
    kernel_size = make_ntuple(kernel_size, ndim=3)
    stride = make_ntuple(stride, ndim=3)
    dilation = make_ntuple(dilation, ndim=3)
    if stride != (1, 1, 1):
        raise NotImplementedError("torchsparse shim: only stride-1 (submanifold) convolution is implemented")
    if any(k % 2 == 0 for k in kernel_size):
        raise NotImplementedError("torchsparse shim: only odd kernel sizes are implemented")

    feats = input.feats
    if weight.dim() == 2:
        out = feats @ weight.to(feats.dtype)
    else:
        neighbours = _maps(input, kernel_size, dilation)
        w = weight.to(feats.dtype)
        centre = weight.shape[0] // 2
        acc = (feats @ w[centre]).float()
        for k in range(weight.shape[0]):
            if k == centre:
                continue
            idx = neighbours(k)
            valid = (idx >= 0).nonzero(as_tuple=True)[0]
            if valid.numel():
                acc.index_add_(0, valid, (feats[idx[valid]] @ w[k]).float())
        out = acc.to(feats.dtype)
    if bias is not None:
        out = out + bias.to(out.dtype)
    result = SparseTensor(out, input.coords, input.stride, input.spatial_range)
    result._caches = input._caches
    return result
