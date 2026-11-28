#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TESTS_DIR/common.sh"

APP_DIR="/AI/JoVox"
APP_PORT=7860
APP_LOG="/tmp/jovox_server.log"
PROC_PAT="python jovox_webui.py"
EXAMPLES="${APP_DIR}/assets/examples"
WORK_DIR="/tmp/jovox_test"
SUBJECT_A="cup"
SUBJECT_B="robot"
IOU_MIN=0.60
# The cup is plain white, so only the multicoloured robot is held to a texture variation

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
        || abort "JoVox: ${label} = ${value}, expected ${expr}"
}

# $1 subject, $2 input image, $3 where to keep the mesh
_generate() {
    local subject="$1" input="$2" out="$3" result paths

    local payload="[{\"__file__\": \"${input}\"}, 42, true, 200000, true]"
    result=$(ctr "cd ${APP_DIR}/tests && source .venv/bin/activate && \
         python /tmp/gradio6_call.py ${APP_PORT} generate 1800 '${payload}'") \
        || { dump_lines "tail -30 '${APP_LOG}'"; abort "JoVox: generating ${subject} failed"; }

    paths=$(printf '%s' "$result" | python3 -c "
import sys, json
d = json.load(sys.stdin)
p = lambda x: x['path'] if isinstance(x, dict) else x
print(p(d[1]), p(d[2]))
print(d[3])")
    local voxels mesh stats
    voxels=$(printf '%s\n' "$paths" | sed -n 1p | cut -d' ' -f1)
    mesh=$(printf '%s\n' "$paths" | sed -n 1p | cut -d' ' -f2)
    stats=$(printf '%s\n' "$paths" | sed -n 2p)
    info "  ${subject}: ${stats}"

    container_file_exists "$voxels" || abort "JoVox: no voxel preview was returned for ${subject}"
    ctr "head -c4 '${voxels}' | grep -q glTF" || abort "JoVox: the voxel preview for ${subject} is not a GLB"
    ctr "cp '${voxels}' '${out%.glb}_voxels.glb'"
    pass "${subject}: voxel structure returned as a GLB"

    container_file_exists "$mesh" || abort "JoVox: no mesh was returned for ${subject}"
    ctr "head -c4 '${mesh}' | grep -q glTF" || abort "JoVox: the mesh for ${subject} is not a GLB"
    ctr "cp '${mesh}' '${out}'"
    pass "${subject}: mesh written ($(ctr "stat -c%s '${out}'") bytes, glTF header verified)"
}

_compare() {
    ctr "cd ${APP_DIR}/tests && source .venv/bin/activate && \
         python /tmp/mesh_compare.py '$1' '$2' 2>/dev/null | tail -1"
}

# Spread of the per-cell colours in the voxel GLB, or -1 when it is still the plain grey of an uncoloured preview
_voxel_colour_std() {
    ctr "cd ${APP_DIR}/tests && source .venv/bin/activate && python -c \"
import trimesh, numpy as np
s = trimesh.load('$1')
c = np.concatenate([g.visual.vertex_colors[:, :3] for g in s.geometry.values()]).astype(float)
print(-1 if (c == 200).all() else round(float(c.std(0).mean()), 2))
\" 2>/dev/null | tail -1"
}

_check_subject() {
    local subject="$1" mesh="$2" image="$3" other_image="$4" other="$5" std_min="$6" m own cross
    m=$(_compare "$mesh" "$image")
    [ -n "$m" ] || abort "JoVox: the mesh comparer returned nothing for ${subject}"
    info "  ${subject}: ${m}"

    _gate "faces in the ${subject} mesh" "$(_field "$m" faces)" "v > 10000"
    pass "${subject}: mesh has geometry ($(_field "$m" vertices) vertices, $(_field "$m" faces) faces)"

    _gate "texture of the ${subject} mesh" "$(_field "$m" has_texture)" "v == 1"
    _gate "texture variation of the ${subject} mesh" "$(_field "$m" texture_std)" "v > ${std_min}"
    pass "${subject}: mesh is textured ($(_field "$m" texture_width)x$(_field "$m" texture_height) atlas, std $(_field "$m" texture_std))"

    local vstd
    vstd=$(_voxel_colour_std "${mesh%.glb}_voxels.glb")
    _gate "voxel colour variation of ${subject}" "$vstd" "v > ${std_min} and v >= 0"
    pass "${subject}: voxels are coloured from the texture (std ${vstd})"

    own=$(_field "$m" silhouette_iou)
    _gate "silhouette IoU for ${subject}" "$own" "v > ${IOU_MIN}"
    cross=$(_field "$(_compare "$mesh" "$other_image")" silhouette_iou)
    _gate "cross IoU ${subject} against ${other}" "$cross" "v < ${own}"
    pass "${subject}: shape matches its own image better than ${other} (IoU ${own} vs ${cross})"
}

test_jovox() {
    info "============================================="
    info "TEST: JoVox (image to coloured 64^3 voxels and a textured mesh)"
    info "============================================="

    require_container
    require_hf_token "JoVox"
    clean_hf_incomplete

    stop_app "$PROC_PAT" "$APP_PORT"
    run_install "JoVox" install_jovox "$APP_DIR"
    require_gpu_pin "JoVox" JoVox
    require_tests_venv "$APP_DIR" trimesh pillow numpy httpx

    container_file_exists "${APP_DIR}/trellis.cpp/build/trellis-cli" \
        || abort "JoVox: the patched trellis-cli was not built"
    ctr "'${APP_DIR}/trellis.cpp/build/trellis-cli' --help 2>&1 | grep -q -- '--coords'" \
        || abort "JoVox: trellis-cli has no --coords option - the patch did not apply"
    pass "trellis-cli built with --coords"

    # The cup keeps its alpha; the robot goes in on a white background, so BiRefNet has to cut it out
    ctr "mkdir -p '${WORK_DIR}' && cp '${EXAMPLES}/${SUBJECT_A}.png' '${WORK_DIR}/' && \
         cd ${APP_DIR}/tests && source .venv/bin/activate && python -c \"
from PIL import Image
im = Image.open('${EXAMPLES}/${SUBJECT_B}.png').convert('RGBA')
bg = Image.new('RGBA', im.size, (255, 255, 255, 255))
Image.alpha_composite(bg, im).convert('RGB').save('${WORK_DIR}/${SUBJECT_B}_white.png')
\""

    start_app JoVox "$APP_LOG"

    info "Waiting for the server..."
    wait_for_http_or_abort "JoVox" \
        "curl -sf --max-time 3 http://localhost:${APP_PORT}/gradio_api/info > /dev/null" \
        "$PROC_PAT" "$APP_LOG" 1800 "$APP_DIR"
    pass "Server ready on port ${APP_PORT}"

    if ! listens_on_all_interfaces "$APP_PORT"; then
        fail "  Listening addresses: $(port_listen_addrs "$APP_PORT" | tr '\n' ' ')"
        abort "JoVox: not listening on 0.0.0.0:${APP_PORT}"
    fi
    pass "Listening on 0.0.0.0:${APP_PORT}"

    podman cp "${TESTS_DIR}/helpers/gradio6_call.py" "rocm:/tmp/gradio6_call.py" \
        || abort "JoVox: could not copy the API helper into the container"
    podman cp "${TESTS_DIR}/helpers/mesh_compare.py" "rocm:/tmp/mesh_compare.py" \
        || abort "JoVox: could not copy the comparer into the container"

    info "--- Generating ${SUBJECT_A} (alpha) and ${SUBJECT_B} (white background), seed 42 ---"
    _generate "$SUBJECT_A" "${WORK_DIR}/${SUBJECT_A}.png" "${WORK_DIR}/${SUBJECT_A}.glb"
    require_gpu_process "JoVox" "$PROC_PAT"
    _generate "$SUBJECT_B" "${WORK_DIR}/${SUBJECT_B}_white.png" "${WORK_DIR}/${SUBJECT_B}.glb"

    _check_subject "$SUBJECT_A" "${WORK_DIR}/${SUBJECT_A}.glb" \
        "${EXAMPLES}/${SUBJECT_A}.png" "${EXAMPLES}/${SUBJECT_B}.png" "$SUBJECT_B" 0
    _check_subject "$SUBJECT_B" "${WORK_DIR}/${SUBJECT_B}.glb" \
        "${EXAMPLES}/${SUBJECT_B}.png" "${EXAMPLES}/${SUBJECT_A}.png" "$SUBJECT_A" 20

    stop_app "$PROC_PAT" "$APP_PORT"
    pass "JoVox stopped"

    ctr "rm -f /tmp/gradio6_call.py /tmp/mesh_compare.py '${APP_LOG}'"
    info "Test jovox DONE"
}

main() { test_jovox; }
main "$@"
