#!/bin/bash

# ROCM-AI-Installer
# Copyright © 2023-2026 Mateusz Dera

# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.

# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.

# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.

# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# CONTAINER
basic_container(){
    GPU_CLAUSE=""
    [ -n "${GPU_APP:-}" ] && GPU_CLAUSE="$(gpu_pin_clause)"
    unset GPU_APP

    if ! podman ps -a --format "{{.Names}}" | grep -q "^rocm$"; then
        echo "Error: Container 'rocm' does not exist."
        echo "Please create the container first using option '2. Create a container' from the main menu."
        read -p "Press Enter to continue..."
        return 1
    fi

    if ! podman ps --format "{{.Names}}" | grep -q "^rocm$"; then
        echo "Container rocm is not running. Starting..."
        podman start rocm
    fi
}

# GIT
basic_git(){
    local REPO=$1
    local COMMIT=$2
    local SUBFOLDER=${3:-/}
    local FOLDER=$(basename "$REPO")

    podman exec -t rocm bash -c "cd /AI$SUBFOLDER && echo $FOLDER && if [ -d $FOLDER ]; then rm -rf $FOLDER; fi"
    podman exec -it rocm bash -c "cd /AI$SUBFOLDER && git clone $REPO $FOLDER && cd $FOLDER && git checkout $COMMIT"
}

# VENV
basic_venv(){
    local REPO=$1
    local PYTHON=${2:-3.14}
    local FOLDER=${3:-$(basename "$REPO")}

    podman exec -it rocm bash -c "cd /AI/$FOLDER && uv venv --python $PYTHON"
}

# torch for applications without a pinned list. 2.15 has no torchvision on AMD's index yet
ROCM_TORCH="2.14.0+rocm10.2.0"
ROCM_TORCHVISION="0.29.2+rocm10.2.0"

ROCM_WHEEL_ARCHS="gfx1010 gfx1011 gfx1012 gfx1030 gfx1031 gfx1032 gfx1033 \
gfx1034 gfx1035 gfx1036 gfx1100 gfx1101 gfx1102 gfx1103 gfx1150 gfx1151 \
gfx1152 gfx1153 gfx1200 gfx1201 gfx908 gfx90a gfx942 gfx950"

rocm_device_extras() {
    local req=$1 pkg ver arch extras
    for pkg in torch torchvision; do
        ver=$(grep -m1 "^$pkg==" "$req" | cut -d= -f3)
        [ -z "$ver" ] && continue
        extras=""
        for arch in $(echo "${TARGET_GFX_ALL:-${TARGET_GFX:-}}" | tr ';' ' '); do
            case " $ROCM_WHEEL_ARCHS " in
                *" $arch "*) extras="$extras,device-$arch" ;;
            esac
        done
        [ -z "$extras" ] && continue
        echo "$pkg[${extras#,}]==$ver"
    done
}

rocm_torch_spec() {
    local extras="" arch pkg out=""
    for arch in $(echo "${TARGET_GFX_ALL:-${TARGET_GFX:-}}" | tr ';' ' '); do
        case " $ROCM_WHEEL_ARCHS " in
            *" $arch "*) extras="$extras,device-$arch" ;;
        esac
    done
    for pkg in "$@"; do
        case "$pkg" in
            torch|torchvision|torch[=\<\>]*|torchvision[=\<\>]*)
                local name=${pkg%%[=\<\>]*}
                [ -n "$extras" ] && pkg="'$name[${extras#,}]${pkg#"$name"}'"
                ;;
        esac
        out="$out $pkg"
    done
    printf '%s' "${out# }"
}

# REQUIREMENTS
basic_requirements(){
    local REPO=$1
    local FOLDER=${2:-$(basename "$REPO")}
    local BASENAME=$(basename "$REPO")
    local UV_TOML="${3:-$SCRIPT_DIR/uv.toml}"

    local REQ_TMP
    REQ_TMP=$(mktemp)

    # Used by automatic_tests/update_requirements.sh: install the application's own
    # requirements (or the names from our list when it has none) at the newest versions
    # that resolve - torch stays at the version in our list, its newest release may lack a
    # matching torchvision - so a freeze of the venv can replace the list. FRESH_EXTRA adds what
    # the application installs from elsewhere (extra requirement files, custom nodes),
    # FRESH_EXCLUDE (regex of names) drops what cannot be used here, like CUDA-only packages,
    # FRESH_SOURCE=pyproject takes [project].dependencies when there is no requirements.txt,
    # any other FRESH_SOURCE is the list of packages itself
    if [ "${REQUIREMENTS_FRESH:-0}" = 1 ]; then
        local TORCH_PKGS
        TORCH_PKGS=$(grep -iE '^(torch|torchvision|torchaudio)==' "$SCRIPT_DIR/requirements/$BASENAME.txt" | tr '\n' ' ')
        if [ "${FRESH_SOURCE:-}" = pyproject ]; then
            podman exec rocm python3 -c "import tomllib; print('\n'.join(tomllib.load(open('/AI/$FOLDER/pyproject.toml', 'rb'))['project']['dependencies']))" > "$REQ_TMP"
        elif [ -n "${FRESH_SOURCE:-}" ]; then
            printf '%s\n' $FRESH_SOURCE > "$REQ_TMP"
        elif podman exec rocm test -f "/AI/$FOLDER/requirements.txt"; then
            podman exec rocm cat "/AI/$FOLDER/requirements.txt" > "$REQ_TMP"
        else
            sed -E 's/ @ .*//; s/[=<>~!].*//' "$SCRIPT_DIR/requirements/$BASENAME.txt" > "$REQ_TMP"
        fi
        grep -viE '^[[:space:]]*(--(extra-)?index-url|--find-links|-f[[:space:]])|^[[:space:]]*(torch|torchvision|torchaudio|triton)([^a-z0-9_.-]|$)' \
            "$REQ_TMP" | grep -viE "^[[:space:]]*(${FRESH_EXCLUDE:-^})([^a-z0-9_.-]|$)" > "$REQ_TMP.fresh" || true
        podman cp "$UV_TOML" "rocm:/AI/$FOLDER/uv.toml"
        podman cp "$REQ_TMP.fresh" "rocm:/AI/$FOLDER/requirements.fresh.txt"
        rm -f "$REQ_TMP" "$REQ_TMP.fresh"
        podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && uv pip install -r requirements.fresh.txt ${FRESH_EXTRA:-} $(rocm_torch_spec $TORCH_PKGS)"
        return
    fi

    awk 1 "$SCRIPT_DIR/requirements/$BASENAME.txt" > "$REQ_TMP"
    rocm_device_extras "$SCRIPT_DIR/requirements/$BASENAME.txt" >> "$REQ_TMP"

    podman cp "$UV_TOML" "rocm:/AI/$FOLDER/uv.toml"
    podman cp "$REQ_TMP" "rocm:/AI/$FOLDER/requirements.txt"
    rm -f "$REQ_TMP"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && uv pip install --override requirements.txt -r requirements.txt"
}

detect_gpus() {
    local v major minor step props
    for props in /sys/class/kfd/kfd/topology/nodes/*/properties; do
        [ -r "$props" ] || continue
        awk '$1=="simd_count"{s=$2} $1=="gfx_target_version"{v=$2}
             END{if (s+0 > 0 && v+0 > 0) print v}' "$props"
    done | while read -r v; do
        major=$((v / 10000)); minor=$(((v / 100) % 100)); step=$((v % 100))
        printf 'gfx%d%x%x\n' "$major" "$minor" "$step"
    done
}

gpu_pin_clause() {
    local gpus=() cand=() entries=() idx=0 tag desc chosen archs
    mapfile -t gpus < <(detect_gpus)
    [ ${#gpus[@]} -eq 0 ] && return 0

    archs=";${TARGET_GFX_ALL:-${TARGET_GFX:-}};"
    for tag in "${gpus[@]}"; do
        [[ "$archs" == *";$tag;"* ]] && cand+=("$idx|$tag")
        idx=$((idx + 1))
    done

    [ ${#cand[@]} -eq 0 ] && return 0

    if [ -n "${GPU_PIN_INDEX:-}" ]; then
        printf '&& export HIP_VISIBLE_DEVICES=%s' "$GPU_PIN_INDEX"
        return 0
    fi

    if [ ${#cand[@]} -eq 1 ]; then
        printf '&& export HIP_VISIBLE_DEVICES=%s' "${cand[0]%%|*}"
        return 0
    fi

    for entry in "${cand[@]}"; do
        tag="${entry#*|}"; desc="$tag"
        for known in "${KNOWN_GFX[@]}"; do
            [ "${known%%|*}" = "$tag" ] && desc="${known#*|}" && break
        done
        entries+=("${entry%%|*}" "$tag - $desc" "$([ "${entry%%|*}" = "${cand[0]%%|*}" ] && echo ON || echo OFF)")
    done

    chosen=$(whiptail --title "GPU for this application" --separate-output \
        --radiolist "Which card should this application use?\n\nThe answer is written into its run.sh, so different applications can\nuse different cards. Numbers are device indexes as ROCm sees them." \
        18 78 "${#cand[@]}" "${entries[@]}" 2>&1 > /dev/tty) || true

    [ -z "$chosen" ] && chosen="${cand[0]%%|*}"
    printf '&& export HIP_VISIBLE_DEVICES=%s' "$chosen"
}

# RUN
basic_run(){
    local REPO=$1
    local COMMAND="$2"
    local VENV=${3:-"&& source .venv/bin/activate &&"}
    local FOLDER=${4:-$(basename "$REPO")}

    podman exec -t rocm bash -c "cat > /AI/$FOLDER/run.sh << RUNEOF
#!/bin/bash
if ! podman ps -a --format \"{{.Names}}\" | grep -q \"^rocm\\\$\"; then
    echo \"Error: Container 'rocm' does not exist.\"
    echo \"Please create the container first.\"
    exit 1
fi

if ! podman ps --format \"{{.Names}}\" | grep -q \"^rocm\\\$\"; then
    echo \"Container rocm is not running. Starting...\"
    podman start rocm
fi
podman exec -it rocm bash -c \"cd /AI/$FOLDER ${GPU_CLAUSE:-} $VENV $COMMAND\"
RUNEOF
chmod +x /AI/$FOLDER/run.sh"
}

# PIP
basic_pip(){
    local REPO=$1
    local LINK=$2
    local FOLDER=${3:-$(basename "$REPO")}

    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && uv pip install $LINK"
}

# ----- llama.cpp -----

LLAMA_TQ_REPO="https://github.com/TheTom/llama-cpp-turboquant"
LLAMA_TQ_COMMIT="f7c3638e83ff6ee2c8c1ccd7db642dbe2360eccf"

LLAMA_TQ_HF="https://huggingface.co/unsloth/gemma-4-26B-A4B-it-qat-GGUF/resolve/main"
LLAMA_TQ_MODEL="gemma-4-26B-A4B-it-qat-UD-Q4_K_XL.gguf"
LLAMA_TQ_MTP="mtp-gemma-4-26B-A4B-it-Q8_0.gguf"

llama_tq_command() {
    printf '%s' "${1:-}./build/bin/llama-server --host 0.0.0.0 --port 8080 \
        --models-dir user-models --models-preset models.ini \
        --models-max 1 --models-autoload"
}

llama_tq_preset() {
    local FOLDER="$1"
    local FA="${2:-on}"

    podman exec -t rocm bash -c "cat > /AI/$FOLDER/models.ini << INIEOF
version = 1

[*]
c = 262144
n-gpu-layers = 999
flash-attn = $FA
cache-type-k = turbo3
cache-type-v = turbo3

[${LLAMA_TQ_MODEL%.gguf}]
model-draft = /AI/$FOLDER/drafts/$LLAMA_TQ_MTP
INIEOF"
}

llama_tq_models() {
    local FOLDER="$1"
    podman exec -it rocm bash -c "mkdir -p '/AI/$FOLDER/user-models' && \
        wget -q --show-progress -O '/AI/$FOLDER/user-models/$LLAMA_TQ_MODEL' \
            '$LLAMA_TQ_HF/$LLAMA_TQ_MODEL'"
    podman exec -it rocm bash -c "mkdir -p '/AI/$FOLDER/drafts' && \
        wget -q --show-progress -O '/AI/$FOLDER/drafts/$LLAMA_TQ_MTP' \
            '$LLAMA_TQ_HF/MTP/$LLAMA_TQ_MTP'"
}

install_llama_cpp_turboquant() {
    REPO="$LLAMA_TQ_REPO"
    COMMIT="$LLAMA_TQ_COMMIT"
    FOLDER="llama.cpp-turboquant"
    COMMAND="$(llama_tq_command 'GGML_CUDA_DISABLE_GRAPHS=1 ')"

    GPU_APP=1

    basic_container
    podman exec -t rocm bash -c "cd /AI && if [ -d $FOLDER ]; then rm -rf $FOLDER; fi"
    podman exec -it rocm bash -c "cd /AI && git clone $REPO $FOLDER && cd $FOLDER && git checkout $COMMIT"

    podman exec -it rocm bash -c "cd /AI/$FOLDER && \
        HIPCXX=\"\$(hipconfig -l)/clang\" HIP_PATH=\"\$(hipconfig -R)\" \
        cmake -S . -B build -DLLAMA_CURL=OFF -DGGML_HIP=ON \
            -DAMDGPU_TARGETS=\"\${TARGET_GFX_ALL:-\$TARGET_GFX}\" \
            -DCMAKE_BUILD_TYPE=Release && \
        cmake --build build --config Release -- -j\$((\$(nproc) - 1))"

    llama_tq_preset "$FOLDER" on
    llama_tq_models "$FOLDER"

    basic_run "$REPO" "$COMMAND" "&&" "$FOLDER"
}

install_llama_cpp_turboquant_vulkan() {
    REPO="$LLAMA_TQ_REPO"
    COMMIT="$LLAMA_TQ_COMMIT"
    FOLDER="llama.cpp-turboquant-vulkan"
    COMMAND="$(llama_tq_command)"

    GPU_APP=1

    basic_container
    podman exec -it rocm bash -c "apt-get install -y libvulkan-dev vulkan-tools glslc"
    podman exec -t rocm bash -c "cd /AI && if [ -d $FOLDER ]; then rm -rf $FOLDER; fi"
    podman exec -it rocm bash -c "cd /AI && git clone $REPO $FOLDER && cd $FOLDER && git checkout $COMMIT"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && \
        cmake -S . -B build -DLLAMA_CURL=OFF -DGGML_VULKAN=ON -DCMAKE_BUILD_TYPE=Release && \
        cmake --build build --config Release -- -j\$((\$(nproc) - 1))"

    llama_tq_preset "$FOLDER" auto
    llama_tq_models "$FOLDER"

    basic_run "$REPO" "$COMMAND" "&&" "$FOLDER"
}

# ----- KoboldCPP -----

install_koboldcpp() {
    REPO="https://github.com/YellowRoseCx/koboldcpp-rocm"
    COMMIT="d31a4f28eba0e33b867dfcf803efd1dce0e5ce3d"
    COMMAND="DISPLAY=\\\$DISPLAY XAUTHORITY=\\\$XAUTHORITY uv run koboldcpp.py"
    FOLDER=$(basename "$REPO")

    GPU_APP=1

    basic_container
    basic_git "$REPO" "$COMMIT"
    podman exec -t rocm bash -c "cd /AI/$FOLDER && \
        sed -i '/if args.checkforupdates:/,+1d' koboldcpp.py && \
        sed -i '/^runopts = \[opt for lib, opt in lib_option_pairs if file_exists(lib)\]/a antirunopts = [opt.replace(\"Use \", \"\") for lib, opt in lib_option_pairs if opt not in runopts]' koboldcpp.py"
    basic_venv "$REPO"
    basic_requirements "$REPO"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && \
        make LLAMA_HIPBLAS=1 \
            GPU_TARGETS=\"\$(echo \"\${TARGET_GFX_ALL:-\$TARGET_GFX}\" | tr ';' ' ')\" \
            -j\$((\$(nproc) - 1))"
    basic_run "$REPO" "$COMMAND"
}

# ----- vLLM -----

# AMD publishes vLLM for rocm10.1 only so far, so its venv stays on the matching torch (the wheels carry
# their own ROCm libraries and run in the 10.2 container)
VLLM_ROCM_BASE="https://rocm.frameworks.amd.com/whl-multi-arch"
VLLM_ROCM_WHEEL="vllm-0.29.1.dev0%2Brocm10.1.0.g98dff2a81.d20261002-cp314-cp314-linux_x86_64.whl"
VLLM_ROCM_FLASH="flash_attn-2.8.3-cp314-cp314-linux_x86_64.whl"
VLLM_ROCM_TORCH="2.13.0+rocm10.1.0"
VLLM_ROCM_TORCHVISION="0.28.0+rocm10.1.0"
VLLM_ROCM_TORCHAUDIO="2.11.0.2+rocm10.1.0"

# AMD's flash-attn wheel is built against Triton 3.8; Triton 3.9 (torch 2.14) refuses its autotune keys
flash_attn_triton_patch() {
    local FOLDER=$1
    podman cp "$SCRIPT_DIR/custom_files/flash_attn/triton_autotune_keys_patch.py" "rocm:/tmp/fa_autotune_patch.py"
    podman exec -t rocm bash -c "cd /AI/$FOLDER && .venv/bin/python /tmp/fa_autotune_patch.py \
        \$(.venv/bin/python -c 'import sysconfig; print(sysconfig.get_paths()[\"purelib\"])'); \
        rc=\$?; rm -f /tmp/fa_autotune_patch.py; exit \$rc"
}

vllm_rocm_install() {
    local FOLDER=$1

    podman cp "$SCRIPT_DIR/uv.toml" "rocm:/AI/$FOLDER/uv.toml"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && \
        uv pip install $(rocm_torch_spec "torch==$VLLM_ROCM_TORCH" \
            "torchvision==$VLLM_ROCM_TORCHVISION") 'torchaudio==$VLLM_ROCM_TORCHAUDIO'"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && \
        uv pip install $VLLM_ROCM_BASE/vllm/flash-attn/$VLLM_ROCM_FLASH && \
        uv pip install --index $VLLM_ROCM_BASE/vllm/ --index-strategy unsafe-first-match \
            $VLLM_ROCM_BASE/vllm/vllm/$VLLM_ROCM_WHEEL"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && \
        uv pip uninstall tensorizer"

    if podman exec -t rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && \
        python -c 'import tensorizer' 2>/dev/null"; then
        echo "Error: tensorizer is still installed - it does not import on Python 3.14."
        return 1
    fi
}

# SillyTavern
install_sillytavern(){
    REPO="https://github.com/SillyTavern/SillyTavern"
    COMMIT="82b64a45c34facbc98ff4b9f33c067d3ccab6a17"
    COMMAND="bash start.sh"
    FOLDER=$(basename "$REPO")

    basic_container
    basic_git "$REPO" "$COMMIT"
    basic_run "$REPO" "$COMMAND" "&&"

    podman exec -t rocm bash -c "cd $FOLDER/default && sed -i 's/listen: false/listen: true/' config.yaml"
    podman exec -t rocm bash -c "cd $FOLDER/default && sed -i 's/whitelistMode: true/whitelistMode: false/' config.yaml"
    podman exec -t rocm bash -c "cd $FOLDER/default && sed -i 's/basicAuthMode: false/basicAuthMode: true/' config.yaml"
}

_COMFY_DL_QUEUE=()

comfy_download() {
    _COMFY_DL_QUEUE+=("$1|$2|$3|$4")
}

_comfy_fmt_size() {
    local b=$1
    if   (( b >= 1073741824 )); then awk "BEGIN{printf \"%.1f GB\", $b/1073741824}"
    elif (( b >= 1048576    )); then awk "BEGIN{printf \"%.0f MB\",  $b/1048576}"
    else                             awk "BEGIN{printf \"%.0f KB\",  $b/1024}"
    fi
}

comfy_wait() {
    local n=${#_COMFY_DL_QUEUE[@]}
    [[ $n -eq 0 ]] && return 0

    local tmpdir
    tmpdir=$(mktemp -d)
    local -a names=() dirs=() urls=() destpaths=()
    local idx=0

    for entry in "${_COMFY_DL_QUEUE[@]}"; do
        local dir repo commit file filename
        IFS='|' read -r dir repo commit file <<< "$entry"
        filename=$(basename "$file")
        names+=("$filename")
        dirs+=("$dir")
        urls+=("$repo/resolve/$commit/$file")
        destpaths+=("/AI/$dir/$filename")
        (( idx++ )) || true
    done

    printf "\n  Fetching file sizes...\n"
    for (( i=0; i<n; i++ )); do
        ( s=$(podman exec -i rocm bash -c \
                "curl -sIL '${urls[$i]}' 2>/dev/null \
                 | grep -i '^content-length:' | tail -1 \
                 | tr -d '[:space:]\r' | cut -d: -f2")
          [[ "$s" =~ ^[0-9]+$ ]] && echo "$s" || echo 0 ) > "$tmpdir/size$i" &
    done
    wait

    local -a sizes=()
    local total_size=0
    for (( i=0; i<n; i++ )); do
        local s; s=$(cat "$tmpdir/size$i" 2>/dev/null); [[ "$s" =~ ^[0-9]+$ ]] || s=0
        sizes+=("$s")
        total_size=$(( total_size + s ))
    done

    for (( i=0; i<n; i++ )); do
        ( podman exec -i rocm bash -c \
            "wget -q -P \"${dirs[$i]}\" \"${urls[$i]}\""; echo $? > "$tmpdir/s$i" ) &
    done

    local -a spin=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    local si=0 bar_width=40
    local -a done_flags=() statuses=()
    for (( i=0; i<n; i++ )); do done_flags[$i]=0; statuses[$i]=0; done

    local stat_cmd=""
    for (( i=0; i<n; i++ )); do
        stat_cmd+="stat -c%s '${destpaths[$i]}' 2>/dev/null || echo 0; "
    done

    printf "\n  Downloading %d file(s) simultaneously...\n\n" "$n"

    local first=1
    while true; do
        local all_done=1
        for (( i=0; i<n; i++ )); do
            if [[ ${done_flags[$i]} -eq 0 ]]; then
                if [[ -f "$tmpdir/s$i" ]]; then
                    done_flags[$i]=1; statuses[$i]=$(cat "$tmpdir/s$i")
                else
                    all_done=0
                fi
            fi
        done

        local downloaded=0
        local -a cur=()
        while IFS= read -r line; do
            line=$(tr -d '[:space:]' <<< "$line")
            [[ "$line" =~ ^[0-9]+$ ]] || line=0
            cur+=("$line")
            downloaded=$(( downloaded + line ))
        done < <(podman exec -i rocm bash -c "$stat_cmd" 2>/dev/null)
        while (( ${#cur[@]} < n )); do cur+=(0); done

        local pct=0
        [[ $total_size -gt 0 ]] && pct=$(( downloaded * 100 / total_size ))
        [[ $pct -gt 100 ]] && pct=100

        local bar=""
        local filled=$(( pct * bar_width / 100 ))
        for (( j=0; j<bar_width; j++ )); do
            (( j < filled )) && bar+="█" || bar+="░"
        done

        local dl_hr total_hr
        dl_hr=$(_comfy_fmt_size "$downloaded")
        total_hr=$(_comfy_fmt_size "$total_size")

        if [[ $first -eq 1 ]]; then first=0; else printf "\033[%dA" $(( n + 2 )); fi

        printf "  \033[36m[%s]\033[0m  \033[1m%3d%%\033[0m   %s / %s\n" \
               "$bar" "$pct" "$dl_hr" "$total_hr"
        printf "\n"
        for (( i=0; i<n; i++ )); do
            if   [[ ${done_flags[$i]} -eq 1 && ${statuses[$i]} -eq 0 ]]; then
                printf "    \033[32m✓\033[0m %-65s\n" "${names[$i]}"
            elif [[ ${done_flags[$i]} -eq 1 ]]; then
                printf "    \033[31m✗\033[0m %-65s\n" "${names[$i]}"
            else
                printf "    \033[33m%s\033[0m %-65s\n" "${spin[$si]}" "${names[$i]}"
            fi
        done

        [[ $all_done -eq 1 ]] && break
        si=$(( (si + 1) % 10 ))
        sleep 0.5
    done

    printf "\n"
    wait
    rm -rf "$tmpdir"
    _COMFY_DL_QUEUE=()

    for s in "${statuses[@]}"; do [[ "$s" -ne 0 ]] && return 1; done
    return 0
}

# Strata
install_strata() {
    REPO="https://github.com/Niko1221/Strata"
    COMMIT="8db8753d55850a1e36cf61db19faf8f08fa90f30"
    FOLDER=$(basename "$REPO")
    local GPU_IDX

    GPU_APP=1
    basic_container
    basic_git "$REPO" "$COMMIT"

    GPU_IDX=$(printf '%s' "${GPU_CLAUSE:-}" | grep -oE 'HIP_VISIBLE_DEVICES=[0-9]+' | grep -oE '[0-9]+$')

    podman exec -it rocm bash -c "cd /AI/$FOLDER && ./setup.sh --backend hip --yes --no-start --model IQ2_XS --context 262144 --port 8003 --host 0.0.0.0 --data-dir /AI/Strata-data --gpu ${GPU_IDX:-0}"

    if ! podman exec rocm test -d "/AI/Strata-data/models"; then
        echo "Error: Strata did not place the model files in /AI/Strata-data/models."
        read -p "Press Enter to continue..."
        return 1
    fi

    COMMAND="./setup.sh --yes --host 0.0.0.0 --port 8003 --data-dir /AI/Strata-data --gpu ${GPU_IDX:-0}"
    basic_run "$REPO" "$COMMAND" "&&"
}

# ComfyUI
install_comfyui() {
    REPO="https://github.com/Comfy-Org/ComfyUI"
    COMMIT="5f0d863aa0c52425ff27d48747bc45f9ab83c454"
    TUNABLEOP=""
    COMMAND="PYTORCH_CUDA_ALLOC_CONF=max_split_size_mb:512 TORCH_BLAS_PREFER_HIPBLASLT=1 $TUNABLEOP uv run main.py --listen 0.0.0.0 --disable-dynamic-vram --enable-manager --preview-method auto --dont-upcast-attention --bf16-vae --use-pytorch-cross-attention --reserve-vram 2.0"
    FOLDER=$(basename "$REPO")
    ADDONS="$@"

    GPU_APP=1
    basic_container
    basic_git "$REPO" "$COMMIT"
    basic_venv "$REPO"
    FRESH_EXTRA="-r manager_requirements.txt gguf" basic_requirements "$REPO"

    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && uv pip install comfy-aimdo"

    podman exec -t rocm bash -c "mkdir -p /AI/$FOLDER/user/default/workflows /AI/$FOLDER/input"
    for wf in "$SCRIPT_DIR"/workflows/*.json; do
        podman cp "$wf" "rocm:/AI/$FOLDER/user/default/workflows/$(basename "$wf")"
    done
    for img in "$SCRIPT_DIR"/workflows/images/*; do
        podman cp "$img" "rocm:/AI/$FOLDER/input/$(basename "$img")"
    done

    podman exec -t rocm bash -c "python3 - << 'PYEOF'
import pathlib
path = next(pathlib.Path('/AI/$FOLDER/.venv/lib').glob('python3.*/site-packages/torchaudio/_torchcodec.py'))
src = path.read_text()
OLD = '''    # Import torchcodec here to provide clear error if not available
    try:
        from torchcodec.decoders import AudioDecoder
    except ImportError as e:
        raise ImportError(
            \"TorchCodec is required for load_with_torchcodec. \" \"Please install torchcodec to use this function.\"
        ) from e'''
NEW = '''    # Import torchcodec; fall back to soundfile if unavailable (torchcodec is CUDA-only)
    try:
        from torchcodec.decoders import AudioDecoder
        _USE_SF = False
    except (ImportError, RuntimeError):
        _USE_SF = True
    if _USE_SF:
        import soundfile as sf, numpy as np, torch
        data, sr = sf.read(str(uri), dtype=\"float32\", always_2d=True)
        w = torch.from_numpy(data.T)
        if frame_offset > 0: w = w[:, frame_offset:]
        if num_frames != -1: w = w[:, :num_frames]
        if not channels_first: w = w.T
        return w, sr'''
if OLD in src:
    path.write_text(src.replace(OLD, NEW))
    print('torchaudio soundfile patch applied')
else:
    print('WARNING: torchaudio patch target not found - may already be patched')
PYEOF"

    basic_run "$REPO" "$COMMAND"

    podman exec -it rocm bash -c "cd /AI/$FOLDER/custom_nodes && git clone https://github.com/city96/ComfyUI-GGUF && cd ComfyUI-GGUF && git checkout 6ea2651e7df66d7585f6ffee804b20e92fb38b8a"

    if [[ "$ADDONS" == *"1"* ]] || [[ "$ADDONS" == *"2"* ]]; then
        comfy_download "$FOLDER/models/vae/" "https://huggingface.co/Comfy-Org/z_image_turbo" "d24c4cf2a0cd98a42f23467e27e3d76ee9438b8e" "split_files/vae/ae.safetensors"
        comfy_download "$FOLDER/models/text_encoders/" "https://huggingface.co/SeeSee21/Z-Anime" "0f5fb51464638a2f7328a1d74590281e63e1fde2" "text_encoder/qwen_3_4b-bf16.safetensors"
    fi

    if [[ "$ADDONS" == *"1"* ]]; then
        comfy_download "$FOLDER/models/diffusion_models/" "https://huggingface.co/Comfy-Org/z_image_turbo" "d24c4cf2a0cd98a42f23467e27e3d76ee9438b8e" "split_files/diffusion_models/z_image_turbo_bf16.safetensors"
    fi

    if [[ "$ADDONS" == *"2"* ]]; then
        comfy_download "$FOLDER/models/diffusion_models/" "https://huggingface.co/SeeSee21/Z-Anime" "0f5fb51464638a2f7328a1d74590281e63e1fde2" "diffusion_models/z-anime-distill-4step-bf16.safetensors"
    fi

    if [[ "$ADDONS" == *"3"* ]]; then
        WAN_REPO="https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged"
        WAN_COMMIT="fb1388adc906ab39ffc26ee40e96b22886b56bc4"
        comfy_download "$FOLDER/models/text_encoders/" "$WAN_REPO" "$WAN_COMMIT" "split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors"
        comfy_download "$FOLDER/models/vae/" "$WAN_REPO" "$WAN_COMMIT" "split_files/vae/wan_2.1_vae.safetensors"
        comfy_download "$FOLDER/models/vae/" "$WAN_REPO" "$WAN_COMMIT" "split_files/vae/wan2.2_vae.safetensors"
        comfy_download "$FOLDER/models/diffusion_models/" "$WAN_REPO" "$WAN_COMMIT" "split_files/diffusion_models/wan2.2_ti2v_5B_fp16.safetensors"
    fi

    comfy_wait
}

# ACE-Step-1.5
install_ace_step_1_5() {
    REPO="https://github.com/ace-step/ACE-Step-1.5"
    COMMIT="ca1e85fe9430179831e6bc6be790c332190a3866"
    COMMAND="ACESTEP_LM_BACKEND=pt MIOPEN_FIND_MODE=FAST python -m acestep.acestep_v15_pipeline --server-name 0.0.0.0 --port 7860 --config_path acestep-v15-turbo --lm_model_path acestep-5Hz-lm-4B --init_service true --backend pt"
    FOLDER=$(basename "$REPO")

    GPU_APP=1
    basic_container
    basic_git "$REPO" "$COMMIT"
    basic_venv "$REPO"
    FRESH_EXCLUDE="flash-attn" basic_requirements "$REPO"

    podman cp "$SCRIPT_DIR/custom_files/ACE-Step-1.5/generation_advanced_output_controls.py" \
        "rocm:/AI/$FOLDER/acestep/ui/gradio/interfaces/generation_advanced_output_controls.py"

    podman exec -t rocm bash -c "python3 - << 'PYEOF'
import pathlib
path = next(pathlib.Path('/AI/$FOLDER/.venv/lib').glob('python3.*/site-packages/torchaudio/_torchcodec.py'))
src = path.read_text()
OLD = '''    # Import torchcodec here to provide clear error if not available
    try:
        from torchcodec.decoders import AudioDecoder
    except ImportError as e:
        raise ImportError(
            \"TorchCodec is required for load_with_torchcodec. \" \"Please install torchcodec to use this function.\"
        ) from e'''
NEW = '''    # Import torchcodec; fall back to soundfile if unavailable (torchcodec is CUDA-only)
    try:
        from torchcodec.decoders import AudioDecoder
        _USE_SF = False
    except (ImportError, RuntimeError):
        _USE_SF = True
    if _USE_SF:
        import soundfile as sf, numpy as np, torch
        data, sr = sf.read(str(uri), dtype=\"float32\", always_2d=True)
        w = torch.from_numpy(data.T)
        if frame_offset > 0: w = w[:, frame_offset:]
        if num_frames != -1: w = w[:, :num_frames]
        if not channels_first: w = w.T
        return w, sr'''
if OLD in src:
    path.write_text(src.replace(OLD, NEW))
    print('torchaudio soundfile patch applied')
else:
    print('WARNING: torchaudio patch target not found - may already be patched')
PYEOF"

    basic_run "$REPO" "$COMMAND"
}

# Soprano
install_soprano(){
    REPO="https://github.com/Mateusz-Dera/soprano-rocm"
    COMMIT="e4b3dd66641cc22c8f97f167ad1bfd75e04292e5"
    COMMAND="PYTHONPATH=/AI/soprano-rocm/.venv/lib/python3.14/site-packages/_rocm_sdk_core/share/amd_smi TORCH_BLAS_PREFER_HIPBLASLT=1 soprano-webui --backend vllm"
    FOLDER=$(basename "$REPO")

    GPU_APP=1
    basic_container
    podman exec -it rocm bash -c "apt-get install -y libopenmpi40"
    podman exec -t rocm bash -c "
cat > /tmp/mpi_cxx_stub.cpp << 'EOF'
// Stub libmpi_cxx.so.40 for OpenMPI 4.x on Ubuntu 26.04
// These symbols were removed from OpenMPI 4.x but torch lw builds still link against them.
// None are called during single-GPU inference.
extern \"C\" {
    void ompi_mpi_cxx_op_intercept(void*, void*, int*, void*) {}
    void ompi_op_set_cxx_callback(void*, void*) {}
}
namespace MPI {
    class Datatype { public: void Free(); };
    class Win      { public: void Free(); };
    class Comm     { public: Comm(); };
    void Datatype::Free() {}
    void Win::Free()      {}
    Comm::Comm()          {}
}
EOF
g++ -shared -fPIC -Wl,-soname,libmpi_cxx.so.40 \
    -o /usr/lib/x86_64-linux-gnu/libmpi_cxx.so.40 \
    /tmp/mpi_cxx_stub.cpp && ldconfig"
    basic_git "$REPO" "$COMMIT"
    basic_venv "$REPO"

    vllm_rocm_install "$FOLDER"

    # Fresh mode: the dependencies come from vLLM and Soprano's pyproject alone
    [ "${REQUIREMENTS_FRESH:-0}" = 1 ] || basic_requirements "$REPO"

    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && uv pip install -e ."

    basic_run "$REPO" "$COMMAND"
}

# OmniVoice
install_omnivoice(){
    REPO="https://github.com/k2-fsa/OmniVoice"
    COMMIT="4d5ed0f0621507e8aebd4560bde316549e85c553"
    COMMAND="omnivoice-demo --ip 0.0.0.0 --port 7860"
    FOLDER=$(basename "$REPO")

    GPU_APP=1
    basic_container
    basic_git "$REPO" "$COMMIT"
    basic_venv "$REPO"
    FRESH_SOURCE=pyproject basic_requirements "$REPO"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && uv pip install --no-deps  -e ."

    podman exec -t rocm bash -c "python3 - << 'PYEOF'
import glob
path = glob.glob('/AI/$FOLDER/.venv/lib/python3.*/site-packages/torchaudio/_torchcodec.py')[0]
with open(path) as f:
    c = f.read()
old = '''    # Import torchcodec here to provide clear error if not available
    try:
        from torchcodec.decoders import AudioDecoder
    except ImportError as e:
        raise ImportError(
            \"TorchCodec is required for load_with_torchcodec. \" \"Please install torchcodec to use this function.\"
        ) from e'''
new = '''    try:
        from torchcodec.decoders import AudioDecoder
        _USE_SF = False
    except (ImportError, RuntimeError):
        _USE_SF = True
    if _USE_SF:
        import soundfile as sf, numpy as np, torch
        data, sr = sf.read(str(uri), dtype=\"float32\", always_2d=True)
        w = torch.from_numpy(data.T)
        if frame_offset > 0: w = w[:, frame_offset:]
        if num_frames != -1: w = w[:, :num_frames]
        if not channels_first: w = w.T
        return w, sr'''
if old in c:
    c = c.replace(old, new)
    print('torchaudio patch applied')
else:
    print('WARNING: torchaudio patch not found')
with open(path, 'w') as f:
    f.write(c)
PYEOF"

    podman exec -t rocm bash -c "sed -i 's/dtype=torch\.float16/dtype=torch.float32/' /AI/$FOLDER/omnivoice/cli/demo.py"

    basic_run "$REPO" "$COMMAND"
}

# Parakeet
install_parakeet(){
    FOLDER="parakeet"
    COMMAND="python app.py --ip 0.0.0.0 --port 7860"

    GPU_APP=1
    basic_container

    podman exec -t rocm bash -c "rm -rf /AI/$FOLDER && mkdir -p /AI/$FOLDER"
    podman cp "$SCRIPT_DIR/custom_files/parakeet/app.py" "rocm:/AI/$FOLDER/app.py"

    basic_venv "$FOLDER" "3.13"
    FRESH_SOURCE="gradio librosa transformers" basic_requirements "$FOLDER"

    basic_run "$FOLDER" "$COMMAND"
}

# PartCrafter
install_partcrafter(){
    REPO="https://github.com/wgsxm/PartCrafter"
    COMMIT="3d773bf02fad51c7ab31a5615573fec93b287b30"
    COMMAND="uv run partcrafter_webui.py"
    FOLDER=$(basename "$REPO")

    GPU_APP=1
    basic_container
    basic_git "$REPO" "$COMMIT"
    basic_venv "$REPO"

    podman cp "$SCRIPT_DIR/custom_files/partcrafter/inference_partcrafter.py" "rocm:/AI/$FOLDER/scripts/inference_partcrafter.py"
    podman cp "$SCRIPT_DIR/custom_files/partcrafter/render_utils.py" "rocm:/AI/$FOLDER/src/utils/render_utils.py"
    podman cp "$SCRIPT_DIR/custom_files/partcrafter/partcrafter_webui.py" "rocm:/AI/$FOLDER/partcrafter_webui.py"
    podman cp "$SCRIPT_DIR/custom_files/partcrafter/autoencoder_kl_triposg.py" "rocm:/AI/$FOLDER/src/models/autoencoders/autoencoder_kl_triposg.py"
    # diffusers no longer re-exports LayerNorm (it was an alias of torch's)
    podman exec -t rocm bash -c "cd /AI/$FOLDER && \
        sed -i '/^from diffusers.models.normalization import (/,/^)/{/^    LayerNorm,\$/d}' src/models/transformers/partcrafter_transformer.py && \
        sed -i 's/^from diffusers.models.modeling_utils import ModelMixin\$/&\nfrom torch.nn import LayerNorm/' src/models/transformers/partcrafter_transformer.py && \
        grep -q '^from torch.nn import LayerNorm' src/models/transformers/partcrafter_transformer.py"

    FRESH_SOURCE="accelerate diffusers einops gradio huggingface_hub imageio numpy omegaconf opencv-python pyrender scikit-image scikit-learn transformers trimesh" \
        basic_requirements "$REPO"

    podman exec -it rocm bash -c "cd /AI/$FOLDER && git clone https://github.com/Mateusz-Dera/pytorch_cluster_rocm && cd pytorch_cluster_rocm && git checkout 6be490d08df52755684b7ccfe10d55463070f13d"
    podman exec -it rocm bash -c "cd /AI/$FOLDER/pytorch_cluster_rocm && rm -rf requirements.txt && touch requirements.txt && source ../.venv/bin/activate && uv pip install ."

    basic_run "$REPO" "$COMMAND"
}

# ----- trellis.cpp -----

TRELLIS_CPP_REPO="https://github.com/pwilkin/trellis.cpp"
TRELLIS_CPP_COMMIT="7c600c64b547fddb989c66df0b1cb045add788ed"
TRELLIS_CPP_HF="ilintar/trellis2-gguf"
TRELLIS_CPP_PORT="8081"
TRELLIS_CPP_UI_PORT="7860"

trellis_cpp_weights() {
    local FOLDER="$1"
    local MODELS="/AI/$FOLDER/models"
    local VARIANT HF_FILTER

    for VARIANT in q8 full q4; do
        if podman exec rocm test -f "$MODELS/$VARIANT/ss_flow.gguf"; then
            echo "trellis.cpp: the $VARIANT weights are already present - reusing"
            continue
        fi
        if [ "$VARIANT" = "full" ]; then
            HF_FILTER="--include '*.gguf' --exclude 'q4/*' --exclude 'q8/*'"
        else
            HF_FILTER="--include '$VARIANT/*'"
        fi
        podman exec -t rocm bash -c "HF_HUB_DISABLE_UPDATE_CHECK=1 \
            hf download $TRELLIS_CPP_HF --local-dir $MODELS/$VARIANT $HF_FILTER && \
            if [ -d $MODELS/$VARIANT/$VARIANT ]; then \
                mv $MODELS/$VARIANT/$VARIANT/*.gguf $MODELS/$VARIANT/ && \
                rmdir $MODELS/$VARIANT/$VARIANT; \
            fi"
        if ! podman exec rocm test -f "$MODELS/$VARIANT/ss_flow.gguf"; then
            echo "Error: the trellis.cpp $VARIANT weights were not downloaded to $MODELS/$VARIANT."
            read -p "Press Enter to continue..."
            return 1
        fi
    done
}

trellis_cpp_install() {
    local BACKEND="$1"
    local FOLDER="$2"
    local APP_DIR="/AI/$FOLDER"
    local GPU_IDX RUN_LAUNCH

    GPU_APP=1
    basic_container

    podman exec -it rocm bash -c "cd /AI && \
        if [ ! -d $FOLDER/.git ]; then \
            git clone $TRELLIS_CPP_REPO $FOLDER; \
        fi && \
        cd $FOLDER && git fetch --all && git checkout $TRELLIS_CPP_COMMIT && \
        git submodule update --init --recursive"

    if [ "$BACKEND" = "hip" ]; then
        podman exec -it rocm bash -c "cd $APP_DIR && \
            export ROCM_PATH=/opt/rocm PATH=/opt/rocm/bin:\$PATH && \
            cmake -B build -DCMAKE_BUILD_TYPE=Release -DGGML_HIP=ON \
                -DAMDGPU_TARGETS=\"${TARGET_GFX_ALL:-${TARGET_GFX:-}}\" && \
            cmake --build build -j\$(nproc)"
    else
        podman exec -it rocm bash -c "apt-get install -y libvulkan-dev vulkan-tools glslc"
        podman exec -it rocm bash -c "cd $APP_DIR && \
            cmake -B build -DCMAKE_BUILD_TYPE=Release -DGGML_VULKAN=ON && \
            cmake --build build -j\$(nproc)"
    fi

    podman exec -t rocm bash -c "mkdir -p $APP_DIR/examples"
    podman cp "$SCRIPT_DIR/workflows/images/bottle.png" \
        "rocm:$APP_DIR/examples/bottle.png"
    podman cp "$SCRIPT_DIR/custom_files/trellis.cpp/app.py" "rocm:$APP_DIR/app.py"

    podman exec -it rocm bash -c "cd $APP_DIR && uv venv --clear --python 3.13"
    FRESH_SOURCE="gradio requests" basic_requirements "$TRELLIS_CPP_REPO" "$FOLDER"

    trellis_cpp_weights "$FOLDER" || return 1

    GPU_IDX=$(printf '%s' "${GPU_CLAUSE:-}" | grep -oE 'HIP_VISIBLE_DEVICES=[0-9]+' | grep -oE '[0-9]+$')

    if [ "$BACKEND" = "hip" ]; then
        RUN_LAUNCH="export ROCM_PATH=/opt/rocm GGML_CUDA_DISABLE_GRAPHS=1 HIP_VISIBLE_DEVICES=${GPU_IDX:-0}"
    else
        RUN_LAUNCH="export VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/radeon_icd.json \
GGML_VK_VISIBLE_DEVICES=${GPU_IDX:-0} HIP_VISIBLE_DEVICES=${GPU_IDX:-0}"
    fi

    podman exec -t rocm bash -c "cat > $APP_DIR/run.sh << 'RUNEOF'
#!/bin/bash
if ! podman ps -a --format '{{.Names}}' | grep -q '^rocm\$'; then
    echo 'Error: Container rocm does not exist.'
    exit 1
fi
if ! podman ps --format '{{.Names}}' | grep -q '^rocm\$'; then
    echo 'Container rocm is not running. Starting...'
    podman start rocm
fi
podman exec -it rocm bash -c 'cd $APP_DIR && $RUN_LAUNCH && mkdir -p output && \\
    export TRELLIS_DIR=$APP_DIR TRELLIS_BUILD_DIR=build TRELLIS_PORT=$TRELLIS_CPP_PORT && \\
    source .venv/bin/activate && python app.py --ip 0.0.0.0 --port $TRELLIS_CPP_UI_PORT'
RUNEOF
chmod +x $APP_DIR/run.sh"
}

install_trellis_cpp() {
    trellis_cpp_install hip "trellis.cpp"
}

install_trellis_cpp_vulkan() {
    trellis_cpp_install vulkan "trellis.cpp-vulkan"
}

# ARDY
install_ardy() {
    REPO="https://github.com/nv-tlabs/ardy"
    COMMIT="e706e27acc88070918308a10922b8f7174d0825e"
    FOLDER=$(basename "$REPO")

    GPU_APP=1
    basic_container
    basic_git "$REPO" "$COMMIT"
    basic_venv "$REPO" "3.11"

    podman cp "$SCRIPT_DIR/uv.toml" "rocm:/AI/$FOLDER/uv.toml"

    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && \
        uv pip install -e '.[demo]'"

    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && \
        uv pip install --reinstall $(rocm_torch_spec "torch==$ROCM_TORCH" "torchvision==$ROCM_TORCHVISION") && uv pip install 'numpy<2'"

    podman exec -t rocm bash -c "chown -R root:root /AI/$FOLDER/ 2>/dev/null || true"

    podman exec -t rocm bash -c "cat > /AI/$FOLDER/run.sh << 'RUNEOF'
#!/bin/bash
if ! podman ps -a --format '{{.Names}}' | grep -q '^rocm\$'; then
    echo 'Error: Container rocm does not exist.'
    exit 1
fi
if ! podman ps --format '{{.Names}}' | grep -q '^rocm\$'; then
    echo 'Container rocm is not running. Starting...'
    podman start rocm
fi
podman exec -t rocm bash -c 'chown -R root:root /AI/ardy/ 2>/dev/null || true'
podman exec -it rocm bash -c 'cd /AI/ardy ${GPU_CLAUSE:-} && source .venv/bin/activate && \
    { CUDA_VISIBLE_DEVICES= HIP_VISIBLE_DEVICES= python scripts/run_text_encoder_server.py --device cpu & } && \
    n=0; until curl -sf --max-time 2 http://localhost:9550/ > /dev/null 2>&1 || [ \$n -ge 120 ]; do n=\$((n+1)); sleep 5; done && \
    python scripts/run_demo.py --no-compile'
podman exec -t rocm bash -c 'chown -R root:root /AI/ardy/ 2>/dev/null || true'
RUNEOF
chmod +x /AI/$FOLDER/run.sh"
}

# TripoSplat
install_triposplat(){
    REPO="https://github.com/VAST-AI-Research/TripoSplat"
    COMMIT="d8db9e018b413dd9c4a9fe22463781bf98e8e68d"
    COMMAND="python run_gradio.py"
    FOLDER=$(basename "$REPO")

    GPU_APP=1
    basic_container
    basic_git "$REPO" "$COMMIT"
    basic_venv "$REPO"
    FRESH_SOURCE="gradio huggingface_hub numpy pillow safetensors tqdm" basic_requirements "$REPO"

    # torch 2.13+rocm10.1: the fused attention kernels fail on head sizes above 256 instead of
    # falling back, and the VAE attends with a single 512-wide head - route those to the math kernel
    podman exec -t rocm bash -c "python3 - << 'PYEOF'
import pathlib
path = pathlib.Path('/AI/$FOLDER/model.py')
src = path.read_text()
OLD = 'from torchvision.ops import deform_conv2d\n'
NEW = OLD + '''import torch.nn.attention

_sdpa = F.scaled_dot_product_attention


def _sdpa_rocm(*args, **kwargs):
    if (args[0] if args else kwargs['query']).shape[-1] > 256:
        with torch.nn.attention.sdpa_kernel(torch.nn.attention.SDPBackend.MATH):
            return _sdpa(*args, **kwargs)
    return _sdpa(*args, **kwargs)


F.scaled_dot_product_attention = _sdpa_rocm
'''
if OLD in src and '_sdpa_rocm' not in src:
    path.write_text(src.replace(OLD, NEW, 1))
    print('attention head-size patch applied')
else:
    print('WARNING: attention patch target not found')
PYEOF"

    basic_run "$REPO" "$COMMAND"

    podman exec -t rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && HF_HUB_DISABLE_UPDATE_CHECK=1 hf download VAST-AI/TripoSplat --local-dir ckpts/ --exclude 'vae/triposplat_vae_encoder_fp16.safetensors'"

    triposplat_vendor_viewer "$FOLDER"
}

triposplat_vendor_viewer() {
    local folder="$1"
    local three="https://cdnjs.cloudflare.com/ajax/libs/three.js/0.180.0"
    local unpkg="https://unpkg.com"

    podman exec -t rocm bash -c "cd /AI/${folder}/static/viewer && mkdir -p vendor/controls && \
        wget -q -O vendor/three.module.js ${three}/three.module.js && \
        wget -q -O vendor/three.core.js ${three}/three.core.js && \
        wget -q -O vendor/controls/OrbitControls.js ${unpkg}/three@0.180.0/examples/jsm/controls/OrbitControls.js && \
        wget -q -O vendor/spark.module.js ${unpkg}/@sparkjsdev/spark@2.0.0/dist/spark.module.js && \
        sed -i 's#${three}/three.module.js#./vendor/three.module.js#; \
                s#${unpkg}/three@0.180.0/examples/jsm/#./vendor/#; \
                s#${unpkg}/@sparkjsdev/spark@2.0.0/dist/spark.module.js#./vendor/spark.module.js#' viewer.html"

    if podman exec -t rocm bash -c "sed -n '/<script type=\"importmap\">/,/<\/script>/p' /AI/${folder}/static/viewer/viewer.html | grep -q 'https\?://'"; then
        echo "Error: the TripoSplat viewer still points at a remote host."
        return 1
    fi
}

# Idol
install_idol(){
    REPO="https://github.com/speridlabs/idol-sdk"
    COMMIT="52e558a77b8a4d5a59c68dcf1472a3b4f9ecd11a"
    COMMAND="cd demo && GRADIO_SERVER_NAME=0.0.0.0 GRADIO_SERVER_PORT=7860 python app.py"
    FOLDER=$(basename "$REPO")

    GPU_APP=1
    basic_container
    basic_git "$REPO" "$COMMIT"
    # gradio 5 pins a pydantic without Python 3.14 wheels
    basic_venv "$REPO" "3.13"
    FRESH_SOURCE=pyproject FRESH_EXTRA="gradio==5.49.1" basic_requirements "$REPO"
    basic_pip "$REPO" "--no-deps -e ."

    # The fast sampling path restricts attention to the cuDNN kernel, which ROCm does not have.
    # torch 2.13+rocm10.1: the fused attention kernels fail on head sizes above 256 instead of
    # falling back, and the FLUX.2 VAE attends with a single 512-wide head - route those to the math kernel
    podman exec -t rocm bash -c "python3 - << 'PYEOF'
import pathlib
root = pathlib.Path('/AI/$FOLDER/idol')

path = root / 'pipeline.py'
src = path.read_text()
OLD = 'self.cudnn_attention = self.optimize and '
NEW = 'self.cudnn_attention = self.optimize and torch.version.hip is None and '
if OLD in src and NEW not in src:
    path.write_text(src.replace(OLD, NEW, 1))
    print('cuDNN attention patch applied')
else:
    print('WARNING: cuDNN attention patch target not found')

path = root / '__init__.py'
src = path.read_text()
PATCH = '''import torch
import torch.nn.attention

_sdpa = torch.nn.functional.scaled_dot_product_attention


def _sdpa_rocm(*args, **kwargs):
    if (args[0] if args else kwargs['query']).shape[-1] > 256:
        with torch.nn.attention.sdpa_kernel(torch.nn.attention.SDPBackend.MATH):
            return _sdpa(*args, **kwargs)
    return _sdpa(*args, **kwargs)


torch.nn.functional.scaled_dot_product_attention = _sdpa_rocm

'''
if '_sdpa_rocm' not in src:
    path.write_text(PATCH + src)
    print('attention head-size patch applied')

# FLUX.2-klein-4B ships the same VAE as FLUX.2-dev without the gated licence
path = pathlib.Path('/AI/$FOLDER/demo/model.py')
src = path.read_text()
OLD = \"device='cuda' if zero_gpu else None, optimize=not zero_gpu)\"
NEW = \"device='cuda' if zero_gpu else None, optimize=not zero_gpu,\\n                                        image_encoders={'flux2_vae': 'black-forest-labs/FLUX.2-klein-4B'})\"
if OLD in src and 'FLUX.2-klein' not in src:
    path.write_text(src.replace(OLD, NEW, 1))
    print('FLUX.2 VAE source patch applied')
else:
    print('WARNING: FLUX.2 VAE source patch target not found')
PYEOF"

    basic_run "$REPO" "$COMMAND"
}

# JoVox
JOVOX_TRELLIS2_COMMIT="5565d24"

install_jovox(){
    REPO="https://github.com/yuyujunjun/JoVox"
    COMMIT="ef8d3a2364773d76c1ec5b935f68159c253a14cf"
    FOLDER=$(basename "$REPO")

    GPU_APP=1
    basic_container
    basic_git "$REPO" "$COMMIT"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && \
        git clone https://github.com/microsoft/TRELLIS.2.git third_party/TRELLIS.2 && \
        git -C third_party/TRELLIS.2 checkout $JOVOX_TRELLIS2_COMMIT"
    basic_venv "$REPO"
    # Inference only: the training and evaluation packages (accelerate, lpips, tensorboard, utils3d) are left out.
    # flash-attn is AMD's ROCm build, the sparse attention of TRELLIS.2 needs its varlen kernels
    FRESH_SOURCE="easydict flow-matching gradio huggingface_hub imageio kornia numpy omegaconf opencv-python-headless pandas pillow plyfile safetensors timm tqdm transformers trimesh zstandard" \
        FRESH_EXTRA="$VLLM_ROCM_BASE/vllm/flash-attn/$VLLM_ROCM_FLASH" basic_requirements "$REPO"
    flash_attn_triton_patch "$FOLDER" || return 1

    # The model opens an nvdiffrast context it only uses for training renders
    podman exec -t rocm bash -c "python3 - << 'PYEOF'
import pathlib
path = pathlib.Path('/AI/$FOLDER/voxelgen/network/model.py')
src = path.read_text()
OLD = \"        import nvdiffrast.torch as dr\\n        self.glctx = dr.RasterizeCudaContext()\\n\"
NEW = \"        self.glctx = None\\n\"
if OLD in src:
    path.write_text(src.replace(OLD, NEW, 1))
    print('nvdiffrast patch applied')
else:
    print('WARNING: nvdiffrast patch target not found')

# transformers 5 keeps the DINOv3 layers in an inner encoder module
path = pathlib.Path('/AI/$FOLDER/third_party/TRELLIS.2/trellis2/modules/image_feature_extractor.py')
src = path.read_text()
OLD = 'enumerate(self.model.layer)'
NEW = \"enumerate(self.model.layer if hasattr(self.model, 'layer') else self.model.model.layer)\"
if OLD in src:
    path.write_text(src.replace(OLD, NEW, 1))
    print('DINOv3 layers patch applied')
else:
    print('WARNING: DINOv3 layers patch target not found')
PYEOF"

    podman exec -t rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && HF_HUB_DISABLE_UPDATE_CHECK=1 \
        hf download xiangjuntang/JoVox-64 model.safetensors --local-dir checkpoints/voxelgen64"

    # The mesh stage of JoVox is the second stage of TRELLIS.2, whose CUDA extensions (CuMesh, FlexGEMM,
    # o-voxel, nvdiffrast) have no ROCm port - trellis.cpp runs that stage instead, patched to take
    # the JoVox structure (--coords) in place of its own sparse-structure flow
    podman cp "$SCRIPT_DIR/custom_files/JoVox/trellis_coords_patch.py" "rocm:/tmp/trellis_coords_patch.py"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && \
        git clone $TRELLIS_CPP_REPO trellis.cpp && cd trellis.cpp && \
        git checkout $TRELLIS_CPP_COMMIT && git submodule update --init --recursive && \
        python3 /tmp/trellis_coords_patch.py . && rm -f /tmp/trellis_coords_patch.py && \
        export ROCM_PATH=/opt/rocm PATH=/opt/rocm/bin:\$PATH && \
        cmake -B build -DCMAKE_BUILD_TYPE=Release -DGGML_HIP=ON \
            -DAMDGPU_TARGETS=\"${TARGET_GFX_ALL:-${TARGET_GFX:-}}\" && \
        cmake --build build -j\$(nproc) --target trellis-cli"
    if ! podman exec rocm test -x "/AI/$FOLDER/trellis.cpp/build/trellis-cli"; then
        echo "Error: trellis-cli was not built for JoVox."
        return 1
    fi

    # q8 weights without the sparse-structure stage; hard links when trellis.cpp already has them
    podman exec -t rocm bash -c "MODELS=/AI/$FOLDER/trellis.cpp/models/q8 && mkdir -p \$MODELS && \
        if [ -f /AI/trellis.cpp/models/q8/shape_flow_1024.gguf ]; then \
            for f in /AI/trellis.cpp/models/q8/*.gguf; do \
                case \$(basename \$f) in ss_*) ;; *) ln -f \$f \$MODELS/ || cp \$f \$MODELS/ ;; esac; \
            done; \
        else \
            HF_HUB_DISABLE_UPDATE_CHECK=1 /AI/$FOLDER/.venv/bin/hf download $TRELLIS_CPP_HF --local-dir \$MODELS \
                --include 'q8/*' --exclude 'q8/ss_*' && mv \$MODELS/q8/*.gguf \$MODELS/ && rmdir \$MODELS/q8; \
        fi"
    if ! podman exec rocm test -f "/AI/$FOLDER/trellis.cpp/models/q8/shape_flow_1024.gguf"; then
        echo "Error: the trellis.cpp q8 weights were not downloaded for JoVox."
        return 1
    fi

    podman cp "$SCRIPT_DIR/custom_files/JoVox/jovox_webui.py" "rocm:/AI/$FOLDER/jovox_webui.py"
    basic_run "$REPO" "export ROCM_PATH=/opt/rocm GGML_CUDA_DISABLE_GRAPHS=1 && python jovox_webui.py --ip 0.0.0.0 --port 7860"
}

# Direct3D-S2
install_direct3d_s2(){
    REPO="https://github.com/DreamTechAI/Direct3D-S2"
    COMMIT="a1cf235b2881cff04a91900060a9546b40e7ee5d"
    FOLDER=$(basename "$REPO")

    GPU_APP=1
    basic_container
    basic_git "$REPO" "$COMMIT"
    basic_venv "$REPO"
    # torchsparse and udf_ext come from below; flash-attn is AMD's ROCm build (the sparse attention needs its
    # varlen kernels); setuptools and ninja build udf_ext; utils3d at the commit TRELLIS uses
    FRESH_SOURCE="diffusers einops gradio huggingface_hub igraph kornia ninja numpy omegaconf pillow pymeshfix pyvista scikit-image setuptools timm tqdm transformers>=4.57,<5 trimesh utils3d@git+https://github.com/EasternJournalist/utils3d.git@9a4eb15e4021b67b12c460c7057d642626897ec8" \
        FRESH_EXTRA="$VLLM_ROCM_BASE/vllm/flash-attn/$VLLM_ROCM_FLASH" basic_requirements "$REPO"
    flash_attn_triton_patch "$FOLDER" || return 1

    # The spatial sparse attention kernels use block pointers, which Triton 3.9 no longer has
    podman cp "$SCRIPT_DIR/custom_files/Direct3D-S2/triton_block_ptr_patch.py" "rocm:/tmp/triton_block_ptr_patch.py"
    if ! podman exec -t rocm bash -c "cd /AI/$FOLDER/direct3d_s2/modules/sparse/attention/spatial_sparse_attention/ops && \
        python3 /tmp/triton_block_ptr_patch.py compressed_attention.py selection_attention.py"; then
        podman exec rocm rm -f /tmp/triton_block_ptr_patch.py
        echo "Error: the Triton block pointer patch did not apply to Direct3D-S2."
        return 1
    fi
    podman exec rocm rm -f /tmp/triton_block_ptr_patch.py

    # torchsparse is CUDA with inline PTX - a pure-PyTorch stand-in with the same layout takes its place
    podman cp "$SCRIPT_DIR/custom_files/Direct3D-S2/torchsparse_shim" "rocm:/tmp/torchsparse_shim"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && \
        uv pip install --reinstall /tmp/torchsparse_shim && rm -rf /tmp/torchsparse_shim"

    # udf_ext (the 1024 stage's voxeliser) is hipified by torch's extension builder; clang refuses the
    # implicit double-to-float narrowing nvcc accepts, so the cast is written out (same value)
    podman exec -t rocm bash -c "sed -i 's|Point3D queryPoint = {(float)i/(DIM-1) - 0.5, (float)j/(DIM-1) - 0.5, (float)k/(DIM-1) -0.5};|Point3D queryPoint = {(float)((float)i/(DIM-1) - 0.5), (float)((float)j/(DIM-1) - 0.5), (float)((float)k/(DIM-1) - 0.5)};|' \
        /AI/$FOLDER/third_party/voxelize/src/udf_kernel.cu"
    podman exec -it rocm bash -c "cd /AI/$FOLDER/third_party/voxelize && source ../../.venv/bin/activate && \
        export ROCM_PATH=/opt/rocm PYTORCH_ROCM_ARCH=\"${TARGET_GFX_ALL:-${TARGET_GFX:-}}\" MAX_JOBS=\$(nproc) && \
        uv pip install --no-build-isolation ."
    if ! podman exec rocm bash -c "cd /AI/$FOLDER && .venv/bin/python -c 'import torch, udf_ext'" > /dev/null 2>&1; then
        echo "Error: udf_ext was not built for Direct3D-S2."
        return 1
    fi
    basic_pip "$REPO" "--no-deps -e ."

    podman exec -t rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && HF_HUB_DISABLE_UPDATE_CHECK=1 \
        hf download wushuang98/Direct3D-S2 --include 'direct3d-s2-v-1-1/*'"

    podman cp "$SCRIPT_DIR/custom_files/Direct3D-S2/direct3d_s2_webui.py" "rocm:/AI/$FOLDER/direct3d_s2_webui.py"
    basic_run "$REPO" "python direct3d_s2_webui.py --ip 0.0.0.0 --port 7860"
}

# LATO.2
install_lato2(){
    REPO="https://github.com/LoHhhha/LATO.2"
    COMMIT="650b48fb1257c83ec1358f0c9f1d95d5cb9c7468"
    FOLDER=$(basename "$REPO")
    # o_voxel's voxeliser (mesh input) is built from this TRELLIS.2 checkout
    local TRELLIS2_REPO="https://github.com/microsoft/TRELLIS.2"
    local TRELLIS2_COMMIT="5565d240c4a494caaf9ece7a554542b76ffa36d3"

    GPU_APP=1
    basic_container
    basic_git "$REPO" "$COMMIT"
    basic_venv "$REPO"
    # spconv, torch-scatter and o_voxel's CUDA parts come from below; flash-attn is AMD's ROCm build
    FRESH_SOURCE="easydict einops gradio huggingface_hub kornia ninja numpy open3d opencv-python-headless pillow plyfile psutil safetensors setuptools timm tqdm transformers>=4.57,<5 trimesh zstandard" \
        FRESH_EXTRA="$VLLM_ROCM_BASE/vllm/flash-attn/$VLLM_ROCM_FLASH" basic_requirements "$REPO"
    flash_attn_triton_patch "$FOLDER" || return 1

    # spconv and torch_scatter are CUDA-only: pure-PyTorch stand-ins with the same API (the sparse convolutions
    # run through the torchsparse one, selected with SPARSE_BACKEND=torchsparse in the UI; it reads the
    # checkpoints' spconv kernels)
    podman cp "$SCRIPT_DIR/custom_files/Direct3D-S2/torchsparse_shim" "rocm:/tmp/torchsparse_shim"
    podman cp "$SCRIPT_DIR/custom_files/LATO.2/torch_scatter_shim" "rocm:/tmp/torch_scatter_shim"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && \
        uv pip install --reinstall /tmp/torchsparse_shim /tmp/torch_scatter_shim && \
        rm -rf /tmp/torchsparse_shim /tmp/torch_scatter_shim"

    # o_voxel: only its CPU voxeliser, the rest needs CuMesh, FlexGEMM and nvdiffrast
    podman cp "$SCRIPT_DIR/custom_files/LATO.2/o_voxel_convert" "rocm:/tmp/o_voxel_convert"
    podman exec -it rocm bash -c "rm -rf /tmp/trellis2_src && git clone --filter=blob:none --no-checkout $TRELLIS2_REPO /tmp/trellis2_src && \
        cd /tmp/trellis2_src && git checkout $TRELLIS2_COMMIT -- o-voxel .gitmodules && \
        git submodule update --init --depth 1 o-voxel/third_party/eigen && \
        cd /AI/$FOLDER && source .venv/bin/activate && \
        O_VOXEL_SRC=/tmp/trellis2_src/o-voxel MAX_JOBS=\$(nproc) uv pip install --no-build-isolation /tmp/o_voxel_convert; \
        rm -rf /tmp/trellis2_src /tmp/o_voxel_convert"
    if ! podman exec rocm bash -c "cd /AI/$FOLDER && .venv/bin/python -c 'from o_voxel.convert import mesh_to_flexible_dual_grid'" > /dev/null 2>&1; then
        echo "Error: o_voxel was not built for LATO.2."
        return 1
    fi

    podman exec -t rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && export HF_HUB_DISABLE_UPDATE_CHECK=1 && \
        hf download 0x4c48/LATO.2 --include '*.pt' --local-dir ckpt && \
        hf download microsoft/TRELLIS-image-large ckpts/ss_flow_img_dit_L_16l8_fp16.json ckpts/ss_flow_img_dit_L_16l8_fp16.safetensors \
            ckpts/ss_dec_conv3d_16l8_fp16.json ckpts/ss_dec_conv3d_16l8_fp16.safetensors --local-dir ckpt/trellis && \
        hf download ZhengPeng7/BiRefNet --include '*.json' --include '*.py' --include '*.safetensors' --local-dir ckpt/rembg/BiRefNet"

    podman cp "$SCRIPT_DIR/custom_files/LATO.2/lato2_webui.py" "rocm:/AI/$FOLDER/lato2_webui.py"
    basic_run "$REPO" "python lato2_webui.py --ip 0.0.0.0 --port 7860"
}

# AutoRemesher
install_autoremesher() {
    REPO="https://github.com/huxingyi/autoremesher"
    COMMIT="4a49f82f720f647691c09a7d8a16fa63be208aad"
    FOLDER=$(basename "$REPO")

    basic_container

    podman exec -t rocm bash -c "apt-get update && apt-get install -y \
        qt5-qmake qtbase5-dev qttools5-dev-tools libqt5svg5-dev libqt5opengl5-dev \
        libtbb-dev libgl1-mesa-dev"

    basic_git "$REPO" "$COMMIT"

    podman exec -it rocm bash -c "cd /AI/$FOLDER && qmake && make -j\$(nproc)"

    local RUNSH
    RUNSH=$(mktemp)
    cat > "$RUNSH" << 'RUNEOF'
#!/bin/bash
if ! podman ps -a --format '{{.Names}}' | grep -q '^rocm$'; then
    echo 'Error: Container rocm does not exist.'
    exit 1
fi
if ! podman ps --format '{{.Names}}' | grep -q '^rocm$'; then
    echo 'Container rocm is not running. Starting...'
    podman start rocm
fi
command -v xhost >/dev/null 2>&1 && xhost +local: >/dev/null 2>&1 || true
podman exec -it rocm bash -c "cd /AI/autoremesher && ./autoremesher"
RUNEOF
    podman cp "$RUNSH" "rocm:/AI/$FOLDER/run.sh"
    podman exec -t rocm bash -c "chmod +x /AI/$FOLDER/run.sh"
    rm -f "$RUNSH"
}

# Krea 2 Turbo
install_krea2() {
    FOLDER="Krea-2-Turbo"
    COMMAND="PYTORCH_CUDA_ALLOC_CONF=max_split_size_mb:512 TORCH_BLAS_PREFER_HIPBLASLT=1 python app.py"

    GPU_APP=1
    basic_container

    podman exec -t rocm bash -c "if [ -d /AI/$FOLDER ]; then rm -rf /AI/$FOLDER; fi && mkdir -p /AI/$FOLDER/loras"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && uv venv --python 3.14"

    podman cp "$SCRIPT_DIR/uv.toml" "rocm:/AI/$FOLDER/uv.toml"
    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && \
        uv pip install $(rocm_torch_spec "torch==$ROCM_TORCH" "torchvision==$ROCM_TORCHVISION")"

    podman exec -it rocm bash -c "cd /AI/$FOLDER && source .venv/bin/activate && \
        uv pip install 'git+https://github.com/huggingface/diffusers' \
        'transformers>=4.57.0' accelerate sentencepiece bitsandbytes peft gradio"

    podman cp "$SCRIPT_DIR/custom_files/Krea-2-Turbo/app.py" "rocm:/AI/$FOLDER/app.py"

    basic_run "$FOLDER" "$COMMAND"
}

# Backup and Restore Manager
run_backup() {
    bash "$SCRIPT_DIR/backup.sh"
}
