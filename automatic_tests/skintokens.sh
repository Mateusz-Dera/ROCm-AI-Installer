#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TESTS_DIR/common.sh"

APP_DIR="/AI/SkinTokens"
APP_PORT=7860
APP_LOG="/tmp/skintokens_server.log"
PROC_PAT="python skintokens_webui.py"
WORK_DIR="/tmp/skintokens_test"
# The humanoid's hands, feet and head, as built by make_humanoid.py
PROBES="--probe rhand=0.85,1.42,0 --probe lhand=-0.85,1.42,0 --probe rfoot=0.12,0.04,0.16 \
--probe lfoot=-0.12,0.04,0.16 --probe head=0,1.72,0"
PROBE_MAX=0.06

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
        || abort "SkinTokens: ${label} = ${value}, expected ${expr}"
}

# $1 label, $2 input mesh, $3 where to keep the rigged GLB
_rig() {
    local label="$1" input="$2" out="$3" result glb stats

    local payload="[{\"__file__\": \"${input}\"}, 42, 5, 0.95, 1.0, 2.0, 10, false, true, false]"
    result=$(ctr "cd ${APP_DIR}/tests && source .venv/bin/activate && \
         python /tmp/gradio6_call.py ${APP_PORT} rig 1800 '${payload}'") \
        || { dump_lines "tail -30 '${APP_LOG}'"; abort "SkinTokens: rigging the ${label} failed"; }

    glb=$(printf '%s' "$result" | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(d[1]['path'] if isinstance(d[1], dict) else d[1])")
    stats=$(printf '%s' "$result" | python3 -c "import sys, json; print(json.load(sys.stdin)[2])")
    info "  ${label}: ${stats}"

    container_file_exists "$glb" || abort "SkinTokens: no rigged GLB was returned for the ${label}"
    ctr "head -c4 '${glb}' | grep -q glTF" || abort "SkinTokens: the result for the ${label} is not a GLB"
    ctr "cp '${glb}' '${out}'"
    pass "${label}: rigged GLB written ($(ctr "stat -c%s '${out}'") bytes)"
}

_check() {
    ctr "cd ${APP_DIR}/tests && source .venv/bin/activate && python /tmp/rig_check.py '$1' ${2:-} 2>/dev/null | tail -1"
}

# $1 label, $2 report, $3 minimum joints
_check_rig() {
    local label="$1" r="$2" min_joints="$3"
    [ -n "$r" ] || abort "SkinTokens: the rig checker returned nothing for the ${label}"
    info "  ${label}: ${r}"
    [ "$(_field "$r" error)" = None ] || abort "SkinTokens: ${label}: $(_field "$r" error)"

    _gate "joints of the ${label}" "$(_field "$r" joints)" "v >= ${min_joints}"
    _gate "skeleton roots of the ${label}" "$(_field "$r" roots)" "v == 1"
    pass "${label}: one connected skeleton of $(_field "$r" joints) joints"

    _gate "smallest weight sum of the ${label}" "$(_field "$r" weight_sum_min)" "abs(v - 1) < 0.01"
    _gate "largest weight sum of the ${label}" "$(_field "$r" weight_sum_max)" "abs(v - 1) < 0.01"
    _gate "joints driving the ${label}" "$(_field "$r" joints_with_influence)" "v >= 0.8 * $(_field "$r" joints)"
    pass "${label}: every vertex is skinned (weights sum to 1), $(_field "$r" joints_with_influence) joints drive the mesh"

    _gate "joints inside the ${label}'s bounds" "$(_field "$r" joints_inside_bbox)" "v >= 0.95"
    _gate "skeleton extent of the ${label}" "$(_field "$r" skeleton_extent_ratio)" "0.6 < v < 1.2"
    pass "${label}: skeleton lies inside the mesh and spans it (extent ratio $(_field "$r" skeleton_extent_ratio))"
}

test_skintokens() {
    info "============================================="
    info "TEST: SkinTokens (mesh to skeleton and skinning weights)"
    info "============================================="

    require_container
    clean_hf_incomplete

    stop_app "$PROC_PAT" "$APP_PORT"
    run_install "SkinTokens" install_skintokens "$APP_DIR"
    require_gpu_pin "SkinTokens" SkinTokens
    require_tests_venv "$APP_DIR" trimesh pillow numpy httpx

    ctr "cd ${APP_DIR} && .venv/bin/python -c 'import bpy'" > /dev/null 2>&1 \
        || abort "SkinTokens: bpy (Blender as a Python module) does not import"
    ctr "grep -q \"host='127.0.0.1'\" ${APP_DIR}/src/server/bpy_server.py" \
        || abort "SkinTokens: the Blender server would listen on every interface - the ROCm patch is missing"
    pass "bpy imports; the Blender server is bound to localhost"

    podman cp "${TESTS_DIR}/helpers/gradio6_call.py" "rocm:/tmp/gradio6_call.py" \
        || abort "SkinTokens: could not copy the API helper into the container"
    podman cp "${TESTS_DIR}/helpers/rig_check.py" "rocm:/tmp/rig_check.py" \
        || abort "SkinTokens: could not copy the rig checker into the container"
    podman cp "${TESTS_DIR}/helpers/make_humanoid.py" "rocm:/tmp/make_humanoid.py" \
        || abort "SkinTokens: could not copy the humanoid builder into the container"
    ctr "mkdir -p '${WORK_DIR}' && cp '${APP_DIR}/examples/giraffe.glb' '${WORK_DIR}/' && \
         cd ${APP_DIR}/tests && source .venv/bin/activate && python /tmp/make_humanoid.py '${WORK_DIR}/humanoid.glb'" \
        > /dev/null || abort "SkinTokens: could not build the test humanoid"

    start_app SkinTokens "$APP_LOG"

    info "Waiting for the server..."
    wait_for_http_or_abort "SkinTokens" \
        "curl -sf --max-time 3 http://localhost:${APP_PORT}/gradio_api/info > /dev/null" \
        "$PROC_PAT" "$APP_LOG" 1800 "$APP_DIR"
    pass "Server ready on port ${APP_PORT}"

    if ! listens_on_all_interfaces "$APP_PORT"; then
        fail "  Listening addresses: $(port_listen_addrs "$APP_PORT" | tr '\n' ' ')"
        abort "SkinTokens: not listening on 0.0.0.0:${APP_PORT}"
    fi
    pass "Listening on 0.0.0.0:${APP_PORT}"

    info "--- Rigging the example giraffe and a capsule humanoid in T-pose, seed 42 ---"
    _rig "giraffe" "${WORK_DIR}/giraffe.glb" "${WORK_DIR}/giraffe_rigged.glb"
    require_gpu_process "SkinTokens" "$PROC_PAT"
    _rig "humanoid" "${WORK_DIR}/humanoid.glb" "${WORK_DIR}/humanoid_rigged.glb"

    _check_rig "giraffe" "$(_check "${WORK_DIR}/giraffe_rigged.glb")" 20

    local r name
    r=$(_check "${WORK_DIR}/humanoid_rigged.glb" "$PROBES")
    _check_rig "humanoid" "$r" 15
    for name in rhand lhand rfoot lfoot head; do
        _gate "distance from the humanoid's ${name} to its closest joint" "$(_field "$r" "probe_${name}")" "v < ${PROBE_MAX}"
    done
    pass "humanoid: joints reach both hands, both feet and the head"

    stop_app "$PROC_PAT" "$APP_PORT"
    pass "SkinTokens stopped"
    sleep 2
    ! ctr "pgrep -f '[b]py_server.py' > /dev/null" || abort "SkinTokens: the Blender server outlived the UI"
    pass "The Blender server stopped with the UI"

    ctr "rm -f /tmp/gradio6_call.py /tmp/rig_check.py /tmp/make_humanoid.py '${APP_LOG}'"
    info "Test skintokens DONE"
}

main() { test_skintokens; }
main "$@"
