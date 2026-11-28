#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TESTS_DIR/common.sh"

APP_DIR="/AI/autoremesher"
WORK_DIR="/tmp/autoremesher_test"

_cleanup() {
    ctr "rm -rf '${WORK_DIR}'" > /dev/null 2>&1 || true
}
trap _cleanup EXIT INT TERM

test_autoremesher() {
    info "============================================="
    info "TEST: AutoRemesher (quad-remeshes a triangle mesh)"
    info "============================================="

    require_container

    run_install "AutoRemesher" install_autoremesher "$APP_DIR"

    container_file_exists "${APP_DIR}/autoremesher" \
        || abort "AutoRemesher: the binary was not built"
    pass "Binary built"

    # A UV sphere made of triangles only: the remesher must turn it into quads
    ctr "mkdir -p '${WORK_DIR}' && python3 - << 'PYEOF'
import math
n, m = 40, 20
v = [(math.sin(math.pi * i / m) * math.cos(2 * math.pi * j / n), math.cos(math.pi * i / m),
      math.sin(math.pi * i / m) * math.sin(2 * math.pi * j / n)) for i in range(m + 1) for j in range(n)]
f = []
for i in range(m):
    for j in range(n):
        a, b = i * n + j, i * n + (j + 1) % n
        f += [(a, a + n, b), (b, a + n, b + n)]
with open('${WORK_DIR}/sphere.obj', 'w') as o:
    o.writelines('v %f %f %f\n' % p for p in v)
    o.writelines('f %d %d %d\n' % (x + 1, y + 1, z + 1) for x, y, z in f)
PYEOF"

    info "Remeshing a triangulated sphere..."
    ctr "cd '${APP_DIR}' && QT_QPA_PLATFORM=offscreen timeout 300 ./autoremesher \
        -i '${WORK_DIR}/sphere.obj' -o '${WORK_DIR}/sphere_quad.obj' \
        --report '${WORK_DIR}/report.txt' --target-quads 2000 > '${WORK_DIR}/run.log' 2>&1" \
        || { dump_lines "tail -20 '${WORK_DIR}/run.log'"; abort "AutoRemesher: remeshing failed"; }

    container_file_exists "${WORK_DIR}/sphere_quad.obj" \
        || { dump_lines "tail -20 '${WORK_DIR}/run.log'"; abort "AutoRemesher: no output mesh written"; }

    local quads non_quads
    quads=$(ctr "awk '/^ *Quads:/ {print \$2}' '${WORK_DIR}/report.txt'")
    non_quads=$(ctr "awk '/^ *Non-quads:/ {print \$2}' '${WORK_DIR}/report.txt'")
    [ "${quads:-0}" -gt 50 ] 2>/dev/null \
        || abort "AutoRemesher: only '${quads}' quads in the result"
    [ "${non_quads:-0}" -lt $((quads / 10)) ] 2>/dev/null \
        || abort "AutoRemesher: ${non_quads} non-quads against ${quads} quads - not a quad mesh"
    pass "Quad mesh written (${quads} quads, ${non_quads} non-quads)"

    local faces four_sided
    faces=$(ctr "grep -c '^f ' '${WORK_DIR}/sphere_quad.obj'")
    four_sided=$(ctr "awk '/^f / && NF == 5' '${WORK_DIR}/sphere_quad.obj' | wc -l")
    [ "${four_sided:-0}" -eq "${quads}" ] 2>/dev/null \
        || abort "AutoRemesher: the OBJ has ${four_sided} four-sided faces, the report says ${quads}"
    pass "OBJ agrees with the report (${four_sided} of ${faces} faces are quads)"

    info "Test autoremesher DONE"
}

test_autoremesher "$@"
