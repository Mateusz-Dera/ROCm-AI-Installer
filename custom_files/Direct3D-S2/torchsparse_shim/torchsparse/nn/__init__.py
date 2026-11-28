import math

import torch
from torch import nn

from ..tensor import SparseTensor
from ..utils import make_ntuple
from . import functional

__all__ = ["Conv3d", "functional"]


class Conv3d(nn.Module):
    def __init__(self, in_channels: int, out_channels: int, kernel_size=3, stride=1, padding=0, dilation=1,
                 bias: bool = False, transposed: bool = False, generative: bool = False, config=None) -> None:
        super().__init__()
        self.in_channels = in_channels
        self.out_channels = out_channels
        self.kernel_size = make_ntuple(kernel_size, ndim=3)
        self.stride = make_ntuple(stride, ndim=3)
        self.dilation = make_ntuple(dilation, ndim=3)
        self.padding = make_ntuple(padding, ndim=3)
        self.transposed = transposed
        self.kernel_volume = int(math.prod(self.kernel_size))
        if self.kernel_volume > 1 or self.stride != (1, 1, 1):
            self.kernel = nn.Parameter(torch.zeros(self.kernel_volume, in_channels, out_channels))
        else:
            self.kernel = nn.Parameter(torch.zeros(in_channels, out_channels))
        if bias:
            self.bias = nn.Parameter(torch.zeros(out_channels))
        else:
            self.register_parameter("bias", None)
        self.reset_parameters()

    def reset_parameters(self) -> None:
        std = 1 / math.sqrt((self.out_channels if self.transposed else self.in_channels) * self.kernel_volume)
        self.kernel.data.uniform_(-std, std)
        if self.bias is not None:
            self.bias.data.uniform_(-std, std)

    def _load_from_state_dict(self, state_dict, prefix, *args, **kwargs):
        # spconv checkpoints (SubMConv3d) keep the kernel as `weight` [Cout, kx, ky, kz, Cin], with the offsets
        # read like a dense conv3d; here it is `kernel` [K, Cin, Cout] with x fastest
        spconv_key, key = prefix + "weight", prefix + "kernel"
        if spconv_key in state_dict and key not in state_dict:
            w = state_dict.pop(spconv_key)
            if self.kernel.dim() == 2:
                # spconv runs 1x1x1 kernels as a plain matmul that reinterprets the [Cout, 1, 1, 1, Cin]
                # buffer as [Cin, Cout] instead of transposing it; checkpoints are trained through that
                state_dict[key] = w.reshape(w.shape[-1], w.shape[0])
            else:
                state_dict[key] = w.permute(3, 2, 1, 4, 0).reshape(-1, w.shape[-1], w.shape[0])
        super()._load_from_state_dict(state_dict, prefix, *args, **kwargs)

    def forward(self, input: SparseTensor) -> SparseTensor:
        return functional.conv3d(input, self.kernel, kernel_size=self.kernel_size, bias=self.bias,
                                 stride=self.stride, dilation=self.dilation, transposed=self.transposed)
