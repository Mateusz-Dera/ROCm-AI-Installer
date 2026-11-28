#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TESTS_DIR/common.sh"

APP_DIR="/AI/Direct3D-S2"
APP_PORT=7860
APP_LOG="/tmp/direct3d_s2_server.log"
PROC_PAT="python direct3d_s2_webui.py"
EXAMPLES="${APP_DIR}/assets/test"
WORK_DIR="/tmp/direct3d_s2_test"
# A wide car (kept with its alpha, 512^3) and a standing figure (on a white background, so BiRefNet has to cut
# it out, at the full 1024^3)
SUBJECT_A="0"
SUBJECT_B="11"
IOU_MIN=0.60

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
        || abort "Direct3D-S2: ${label} = ${value}, expected ${expr}"
}

# $1 label, $2 input image, $3 resolution, $4 where to keep the mesh
_generate() {
    local label="$1" input="$2" resolution="$3" out="$4" result glb obj stats

    local payload="[{\"__file__\": \"${input}\"}, 42, \"${resolution}\", true, 0.95]"
    result=$(ctr "cd ${APP_DIR}/tests && source .venv/bin/activate && \
         python /tmp/gradio6_call.py ${APP_PORT} generate 2400 '${payload}'") \
        || { dump_lines "tail -30 '${APP_LOG}'"; abort "Direct3D-S2: generating ${label} failed"; }

    read -r glb obj < <(printf '%s' "$result" | python3 -c "
import sys, json
d = json.load(sys.stdin)
p = lambda x: x['path'] if isinstance(x, dict) else x
print(p(d[0]), p(d[1]))")
    stats=$(printf '%s' "$result" | python3 -c "import sys, json; print(json.load(sys.stdin)[2])")
    info "  ${label}: ${stats}"

    container_file_exists "$glb" || abort "Direct3D-S2: no GLB was returned for ${label}"
    ctr "head -c4 '${glb}' | grep -q glTF" || abort "Direct3D-S2: the mesh for ${label} is not a GLB"
    ctr "cp '${glb}' '${out}'"
    pass "${label}: mesh written at ${resolution}^3 ($(ctr "stat -c%s '${out}'") bytes, glTF header verified)"

    container_file_exists "$obj" || abort "Direct3D-S2: no OBJ was returned for ${label}"
    ctr "grep -q '^f ' '${obj}'" || abort "Direct3D-S2: the OBJ for ${label} has no faces"
    pass "${label}: OBJ written"
}

_compare() {
    ctr "cd ${APP_DIR}/tests && source .venv/bin/activate && \
         python /tmp/mesh_compare.py '$1' '$2' 2>/dev/null | tail -1"
}

_check_subject() {
    local label="$1" mesh="$2" image="$3" other_image="$4" other="$5" m own cross
    m=$(_compare "$mesh" "$image")
    [ -n "$m" ] || abort "Direct3D-S2: the mesh comparer returned nothing for ${label}"
    info "  ${label}: ${m}"

    _gate "faces in the ${label} mesh" "$(_field "$m" faces)" "v > 10000"
    pass "${label}: mesh has geometry ($(_field "$m" vertices) vertices, $(_field "$m" faces) faces)"

    own=$(_field "$m" silhouette_iou)
    _gate "silhouette IoU for ${label}" "$own" "v > ${IOU_MIN}"
    cross=$(_field "$(_compare "$mesh" "$other_image")" silhouette_iou)
    _gate "cross IoU ${label} against ${other}" "$cross" "v < ${own}"
    pass "${label}: shape matches its own image better than the ${other} (IoU ${own} vs ${cross})"
}

test_direct3d_s2() {
    info "============================================="
    info "TEST: Direct3D-S2 (image to a sparse SDF mesh at 512^3 and 1024^3)"
    info "============================================="

    require_container
    clean_hf_incomplete

    stop_app "$PROC_PAT" "$APP_PORT"
    run_install "Direct3D-S2" install_direct3d_s2 "$APP_DIR"
    require_gpu_pin "Direct3D-S2" Direct3D-S2
    require_tests_venv "$APP_DIR" trimesh pillow numpy httpx

    ctr "cd ${APP_DIR} && .venv/bin/python -c 'import torch, udf_ext'" \
        || abort "Direct3D-S2: udf_ext (the 1024 voxeliser) does not import"
    ctr "cd ${APP_DIR} && .venv/bin/python -c \"from importlib.metadata import version; assert 'shim' in version('torchsparse')\"" \
        || abort "Direct3D-S2: the torchsparse stand-in is not installed"
    pass "udf_ext built and the torchsparse stand-in installed"

    ctr "mkdir -p '${WORK_DIR}' && cp '${EXAMPLES}/${SUBJECT_A}.png' '${WORK_DIR}/car.png' && \
         cd ${APP_DIR}/tests && source .venv/bin/activate && python -c \"
from PIL import Image
im = Image.open('${EXAMPLES}/${SUBJECT_B}.png').convert('RGBA')
bg = Image.new('RGBA', im.size, (255, 255, 255, 255))
Image.alpha_composite(bg, im).convert('RGB').save('${WORK_DIR}/figure_white.png')
\""

    start_app Direct3D-S2 "$APP_LOG"

    info "Waiting for the server..."
    wait_for_http_or_abort "Direct3D-S2" \
        "curl -sf --max-time 3 http://localhost:${APP_PORT}/gradio_api/info > /dev/null" \
        "$PROC_PAT" "$APP_LOG" 1800 "$APP_DIR"
    pass "Server ready on port ${APP_PORT}"

    if ! listens_on_all_interfaces "$APP_PORT"; then
        fail "  Listening addresses: $(port_listen_addrs "$APP_PORT" | tr '\n' ' ')"
        abort "Direct3D-S2: not listening on 0.0.0.0:${APP_PORT}"
    fi
    pass "Listening on 0.0.0.0:${APP_PORT}"

    podman cp "${TESTS_DIR}/helpers/gradio6_call.py" "rocm:/tmp/gradio6_call.py" \
        || abort "Direct3D-S2: could not copy the API helper into the container"
    podman cp "${TESTS_DIR}/helpers/mesh_compare.py" "rocm:/tmp/mesh_compare.py" \
        || abort "Direct3D-S2: could not copy the comparer into the container"

    info "--- Generating the car (alpha, 512) and the figure (white background, 1024), seed 42 ---"
    _generate "car" "${WORK_DIR}/car.png" 512 "${WORK_DIR}/car.glb"
    require_gpu_process "Direct3D-S2" "$PROC_PAT"
    _generate "figure" "${WORK_DIR}/figure_white.png" 1024 "${WORK_DIR}/figure.glb"

    _check_subject "car" "${WORK_DIR}/car.glb" "${EXAMPLES}/${SUBJECT_A}.png" "${EXAMPLES}/${SUBJECT_B}.png" "figure"
    _check_subject "figure" "${WORK_DIR}/figure.glb" "${EXAMPLES}/${SUBJECT_B}.png" "${EXAMPLES}/${SUBJECT_A}.png" "car"

    stop_app "$PROC_PAT" "$APP_PORT"
    pass "Direct3D-S2 stopped"

    ctr "rm -f /tmp/gradio6_call.py /tmp/mesh_compare.py '${APP_LOG}'"
    info "Test direct3d_s2 DONE"
}

main() { test_direct3d_s2; }
main "$@"
