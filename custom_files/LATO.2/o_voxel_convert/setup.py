# Only the CPU voxeliser of TRELLIS.2's o_voxel (mesh_to_flexible_dual_grid), which is all LATO.2 imports.
# The full package also needs CuMesh, FlexGEMM and nvdiffrast at import time. O_VOXEL_SRC points at a
# TRELLIS.2/o-voxel checkout with its Eigen submodule.
import os

from setuptools import setup
from torch.utils.cpp_extension import BuildExtension, CppExtension

SRC = os.environ["O_VOXEL_SRC"]
HERE = os.path.dirname(os.path.abspath(__file__))

setup(
    name="o_voxel",
    version="0.0.1+cpu.convert",
    description="CPU flexible-dual-grid voxeliser from TRELLIS.2 o_voxel",
    packages=["o_voxel", "o_voxel.convert"],
    ext_modules=[
        CppExtension(
            name="o_voxel._C",
            sources=[os.path.join(SRC, "src/convert/flexible_dual_grid.cpp"), os.path.join(HERE, "ext.cpp")],
            include_dirs=[os.path.join(SRC, "src"), os.path.join(SRC, "third_party/eigen")],
            extra_compile_args=["-O3", "-std=c++17"],
        )
    ],
    cmdclass={"build_ext": BuildExtension},
)
