#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TESTS_DIR/common.sh"

APP_DIR="/AI/idol-sdk"
APP_PORT=7860
APP_LOG="/tmp/idol_server.log"
PROC_PAT="python app.py"
EXAMPLES="${APP_DIR}/demo/examples"
SUBJECT_A="food-strawberry"
SUBJECT_B="fig-panda"
GAUSSIANS="65,536"
STEPS=20
# Shaded reds (the strawberry) sit on histogram bin edges; the cross match below is the real check
COLOUR_MIN=0.50
EXTENT_MIN=0.15
OPACITY_MIN=0.05

_cleanup() {
    stop_app "$PROC_PAT" "$APP_PORT" > /dev/null 2>&1 || true
    reset_container || true
}
trap _cleanup EXIT INT TERM

_field() { printf '%s' "$1" | python3 -c "import sys,json; print(json.load(sys.stdin).get('$2'))"; }

_gate() {
    local label="$1" value="$2" expr="$3"
    python3 -c "import sys; v=float('${value}'); sys.exit(0 if ${expr} else 1)" 2>/dev/null \
        || abort "Idol: ${label} = ${value}, expected ${expr}"
}

_generate() {
    local subject="$1" out="$2" result ply

    local payload="[{\"__file__\": \"${EXAMPLES}/${subject}.webp\"}, \"Synthetic\", ${STEPS}, 3.0, 3.0, 42, false, \"${GAUSSIANS}\"]"
    result=$(ctr "cd ${APP_DIR}/tests && source .venv/bin/activate && \
         python /tmp/gradio6_call.py ${APP_PORT} run 1800 '${payload}'") \
        || { dump_lines "tail -30 '${APP_LOG}'"; abort "Idol: generating ${subject} failed"; }

    ply=$(printf '%s' "$result" | python3 -c "import sys,json; d=json.load(sys.stdin)[0]; print(d['path'] if isinstance(d, dict) else d)")
    [ -n "$ply" ] && container_file_exists "$ply" || abort "Idol: no PLY was returned for ${subject}"
    ctr "cp '${ply}' '${out}'"

    ctr "head -c3 '${out}' | grep -q ply" \
        || abort "Idol: the output for ${subject} is not a PLY"
    pass "PLY written for ${subject} ($(ctr "stat -c%s '${out}'") bytes, PLY header verified)"
}

_compare() {
    ctr "cd ${APP_DIR}/tests && source .venv/bin/activate && \
         python /tmp/splat_compare.py '$1' '${EXAMPLES}/$2.webp' 2>/dev/null | tail -1"
}

_check_subject() {
    local subject="$1" ply="$2" other="$3" m cross own
    m=$(_compare "$ply" "$subject")
    [ -n "$m" ] || abort "Idol: the splat comparer returned nothing for ${subject}"
    info "  ${subject}: ${m}"

    _gate "gaussian count for ${subject}" "$(_field "$m" gaussians)" "v > 1000"
    _gate "extent ratio for ${subject}" "$(_field "$m" extent_ratio)" "v > ${EXTENT_MIN}"
    pass "${subject}: $(_field "$m" gaussians) gaussians spread over three axes (extent ratio $(_field "$m" extent_ratio))"

    _gate "mean opacity for ${subject}" "$(_field "$m" mean_opacity)" "v > ${OPACITY_MIN}"
    pass "${subject}: gaussians are opaque enough to render (mean opacity $(_field "$m" mean_opacity))"

    own=$(_field "$m" colour_match)
    _gate "colour match for ${subject}" "$own" "v > ${COLOUR_MIN}"
    pass "${subject}: colour matches its source image (match ${own})"

    cross=$(_field "$(_compare "$ply" "$other")" colour_match)
    _gate "cross match ${subject} against ${other}" "$cross" "v < ${own}"
    pass "${subject}: matches its own image better than ${other} (${own} vs ${cross})"
}

test_idol() {
    info "============================================="
    info "TEST: Idol (image to 3D gaussians)"
    info "============================================="

    require_container
    require_hf_token "Idol"
    clean_hf_incomplete

    stop_app "$PROC_PAT" "$APP_PORT"
    run_install "Idol" install_idol "$APP_DIR"
    require_gpu_pin "Idol" idol-sdk
    require_tests_venv "$APP_DIR" trimesh pillow numpy httpx

    container_file_exists "${EXAMPLES}/${SUBJECT_A}.webp" \
        || abort "Idol: the source image ${EXAMPLES}/${SUBJECT_A}.webp is missing"
    container_file_exists "${EXAMPLES}/${SUBJECT_B}.webp" \
        || abort "Idol: the source image ${EXAMPLES}/${SUBJECT_B}.webp is missing"

    start_app idol-sdk "$APP_LOG"

    info "Waiting for the server (the first start downloads the weights)..."
    wait_for_http_or_abort "Idol" \
        "curl -sf --max-time 3 http://localhost:${APP_PORT}/gradio_api/info > /dev/null" \
        "$PROC_PAT" "$APP_LOG" 3600 "$APP_DIR"
    pass "Server ready on port ${APP_PORT}"

    if ! listens_on_all_interfaces "$APP_PORT"; then
        fail "  Listening addresses: $(port_listen_addrs "$APP_PORT" | tr '\n' ' ')"
        abort "Idol: not listening on 0.0.0.0:${APP_PORT}"
    fi
    pass "Listening on 0.0.0.0:${APP_PORT}"

    podman cp "${TESTS_DIR}/helpers/gradio6_call.py" "rocm:/tmp/gradio6_call.py" \
        || abort "Idol: could not copy the API helper into the container"
    podman cp "${TESTS_DIR}/helpers/splat_compare.py" "rocm:/tmp/splat_compare.py" \
        || abort "Idol: could not copy the comparer into the container"

    info "--- Generating ${SUBJECT_A} and ${SUBJECT_B} (seed 42, ${STEPS} steps, ${GAUSSIANS} gaussians) ---"
    _generate "$SUBJECT_A" "/tmp/idol_${SUBJECT_A}.ply"
    _generate "$SUBJECT_B" "/tmp/idol_${SUBJECT_B}.ply"

    require_gpu_process "Idol" "$PROC_PAT"

    _check_subject "$SUBJECT_A" "/tmp/idol_${SUBJECT_A}.ply" "$SUBJECT_B"
    _check_subject "$SUBJECT_B" "/tmp/idol_${SUBJECT_B}.ply" "$SUBJECT_A"

    stop_app "$PROC_PAT" "$APP_PORT"
    pass "Idol stopped"

    ctr "rm -f /tmp/idol_*.ply /tmp/gradio6_call.py /tmp/splat_compare.py '${APP_LOG}'"
    info "Test idol DONE"
}

main() { test_idol; }
main "$@"
