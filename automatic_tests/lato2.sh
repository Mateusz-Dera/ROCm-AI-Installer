#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TESTS_DIR/common.sh"

APP_DIR="/AI/LATO.2"
APP_PORT=7860
APP_LOG="/tmp/lato2_server.log"
PROC_PAT="python lato2_webui.py"
WORK_DIR="/tmp/lato2_test"
# Bundled examples: a four-legged mech (image to mesh, held against the breastplate image) and the crocodile
# (mesh to mesh, held against the dragon)
IMAGE="${APP_DIR}/assets/example_image/95db3c13622788ec311ae4dfa24dd88732c66ca5e340a0bf3465d2a528204037.webp"
OTHER_IMAGE="${APP_DIR}/assets/example_image/cd3c309f17eee5ad6afe4e001765893ade20b653f611365c93d158286b4cee96.webp"
MESH="${APP_DIR}/assets/example_mesh/crocodile.glb"
OTHER_MESH="${APP_DIR}/assets/example_mesh/dragon.glb"
MESH_VERTS=1500
IOU_MIN=0.55
CHAMFER_MAX=0.02

_cleanup() {
    stop_app "$PROC_PAT" "$APP_PORT" > /dev/null 2>&1 || true
    ctr "rm -rf '${WORK_DIR}'" > /dev/null 2>&1 || true
    reset_container || true
}
trap _cleanup EXIT INT TERM

_field() { printf '%s' "$1" | python3 -c "import sys,json; print(json.load(sys.stdin).get('$2'))"; }

_gate() {
    local label="$1" value="$2" expr="$3"
    python3 -c "import sys; v=float('${value}'); sys.exit(0 if ${expr} else 1)" 2>/dev/null \
        || abort "LATO.2: ${label} = ${value}, expected ${expr}"
}

# $1 label, $2 API name, $3 JSON payload, $4 where to keep the mesh
_generate() {
    local label="$1" api="$2" payload="$3" out="$4" result glb stats

    result=$(ctr "cd ${APP_DIR}/tests && source .venv/bin/activate && \
         python /tmp/gradio6_call.py ${APP_PORT} ${api} 1800 '${payload}'") \
        || { dump_lines "tail -30 '${APP_LOG}'"; abort "LATO.2: generating the ${label} failed"; }

    glb=$(printf '%s' "$result" | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(d[1]['path'] if isinstance(d[1], dict) else d[1])")
    stats=$(printf '%s' "$result" | python3 -c "import sys, json; print(json.load(sys.stdin)[3])")
    info "  ${label}: ${stats}"

    container_file_exists "$glb" || abort "LATO.2: no mesh was returned for the ${label}"
    ctr "head -c4 '${glb}' | grep -q glTF" || abort "LATO.2: the mesh for the ${label} is not a GLB"
    ctr "cp '${glb}' '${out}'"
    pass "${label}: mesh written ($(ctr "stat -c%s '${out}'") bytes, glTF header verified)"
}

_py() { ctr "cd ${APP_DIR}/tests && source .venv/bin/activate && python $* 2>/dev/null | tail -1"; }

# A closed triangle mesh has about two faces per vertex; scattered or unconnected vertices fall well below.
# A mesh made from an image keeps open thin parts (gun barrels, plates), whose border vertices lower it
_check_topology() {
    local label="$1" r="$2" min_verts="$3" max_verts="$4" min_fpv="$5"
    _gate "vertices of the ${label}" "$(_field "$r" vertices)" "${min_verts} <= v <= ${max_verts}"
    _gate "faces per vertex of the ${label}" "$(_field "$r" faces_per_vertex)" "${min_fpv} <= v <= 2.3"
    pass "${label}: $(_field "$r" vertices) vertices joined by $(_field "$r" faces) faces ($(_field "$r" faces_per_vertex) per vertex)"
    # The model closes its edge rings into triangles in no particular order - the web UI has to wind them
    _gate "edges of the ${label} run the same way by two faces" "$(_field "$r" misoriented_edges)" "v < 0.05"
    pass "${label}: faces wound consistently ($(_field "$r" misoriented_edges) of the edges misoriented)"
}

test_lato2() {
    info "============================================="
    info "TEST: LATO.2 (image or mesh to a mesh with a chosen vertex count)"
    info "============================================="

    require_container
    clean_hf_incomplete

    stop_app "$PROC_PAT" "$APP_PORT"
    run_install "LATO.2" install_lato2 "$APP_DIR"
    require_gpu_pin "LATO.2" LATO.2
    require_tests_venv "$APP_DIR" trimesh pillow numpy httpx

    ctr "cd ${APP_DIR} && .venv/bin/python -c 'from o_voxel.convert import mesh_to_flexible_dual_grid; import torch_scatter, torchsparse'" \
        > /dev/null 2>&1 || abort "LATO.2: o_voxel, torch_scatter or torchsparse does not import"
    pass "o_voxel voxeliser and the torch_scatter / torchsparse stand-ins import"

    for helper in gradio6_call.py mesh_compare.py surface_distance.py; do
        podman cp "${TESTS_DIR}/helpers/${helper}" "rocm:/tmp/${helper}" \
            || abort "LATO.2: could not copy ${helper} into the container"
    done
    ctr "mkdir -p '${WORK_DIR}'"

    start_app LATO.2 "$APP_LOG"

    info "Waiting for the server..."
    wait_for_http_or_abort "LATO.2" \
        "curl -sf --max-time 3 http://localhost:${APP_PORT}/gradio_api/info > /dev/null" \
        "$PROC_PAT" "$APP_LOG" 1800 "$APP_DIR"
    pass "Server ready on port ${APP_PORT}"

    if ! listens_on_all_interfaces "$APP_PORT"; then
        fail "  Listening addresses: $(port_listen_addrs "$APP_PORT" | tr '\n' ' ')"
        abort "LATO.2: not listening on 0.0.0.0:${APP_PORT}"
    fi
    pass "Listening on 0.0.0.0:${APP_PORT}"

    info "--- Image to mesh (the mech, 2000 vertices) and mesh to mesh (the crocodile, ${MESH_VERTS}), seed 42 ---"
    _generate "mech" image_to_mesh "[{\"__file__\": \"${IMAGE}\"}, 42, 2000, 25, 24, 50, 3.0]" "${WORK_DIR}/mech.glb"
    require_gpu_process "LATO.2" "$PROC_PAT"
    _generate "crocodile" mesh_to_mesh \
        "[{\"__file__\": \"${MESH}\"}, 42, ${MESH_VERTS}, false, 0.5, 24, 50, 3.0]" "${WORK_DIR}/crocodile.glb"

    local r own cross
    r=$(_py /tmp/surface_distance.py "${WORK_DIR}/mech.glb" "${WORK_DIR}/mech.glb")
    _check_topology "mech" "$r" 1000 4000 1.55
    own=$(_field "$(_py /tmp/mesh_compare.py "${WORK_DIR}/mech.glb" "'${IMAGE}'")" silhouette_iou)
    cross=$(_field "$(_py /tmp/mesh_compare.py "${WORK_DIR}/mech.glb" "'${OTHER_IMAGE}'")" silhouette_iou)
    _gate "silhouette IoU of the mech" "$own" "v > ${IOU_MIN}"
    _gate "cross IoU of the mech against the breastplate" "$cross" "v < ${own}"
    pass "mech: shape matches its image better than the breastplate (IoU ${own} vs ${cross})"

    r=$(_py /tmp/surface_distance.py "${WORK_DIR}/crocodile.glb" "'${MESH}'")
    info "  crocodile: ${r}"
    _check_topology "crocodile" "$r" $((MESH_VERTS / 2)) $((MESH_VERTS * 2)) 1.9
    own=$(_field "$r" chamfer)
    cross=$(_field "$(_py /tmp/surface_distance.py "${WORK_DIR}/crocodile.glb" "'${OTHER_MESH}'")" chamfer)
    _gate "surface distance of the remeshed crocodile to the input" "$own" "v < ${CHAMFER_MAX}"
    _gate "surface distance of the remeshed crocodile to the dragon" "$cross" "v > 2 * ${own}"
    pass "crocodile: remesh follows the input surface (distance ${own}, ${cross} to the dragon)"

    stop_app "$PROC_PAT" "$APP_PORT"
    pass "LATO.2 stopped"

    ctr "rm -f /tmp/gradio6_call.py /tmp/mesh_compare.py /tmp/surface_distance.py '${APP_LOG}'"
    info "Test lato2 DONE"
}

main() { test_lato2; }
main "$@"
