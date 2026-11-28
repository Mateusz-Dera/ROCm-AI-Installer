from typing import Tuple, Union


def make_ntuple(x: Union[int, Tuple[int, ...], list], ndim: int) -> Tuple[int, ...]:
    if isinstance(x, int):
        return (x,) * ndim
    x = tuple(x)
    if len(x) != ndim:
        raise ValueError(f"expected {ndim} values, got {x}")
    return x
