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
source "$SCRIPT_DIR/interfaces.sh"

declare -a successful_backups=()
declare -a failed_backups=()

BACKUP_ROOT="/AI/Backups"
SNAPSHOT_DIR=""
SNAPSHOT_LINK_DEST=""

snapshot_sanitize() {
    printf '%s' "$1" | tr -c 'A-Za-z0-9._ -' '_' | sed 's/^[ .]*//; s/[ ]*$//' | cut -c1-64
}

snapshot_list() {
    local app="$1"
    podman exec -t rocm bash -c "
        [ -d '${BACKUP_ROOT}/${app}' ] || exit 0
        for d in '${BACKUP_ROOT}/${app}'/*/; do
            [ -d \"\$d\" ] || continue
            name=\$(basename \"\$d\")
            size=\$(du -sh \"\$d\" 2>/dev/null | cut -f1)
            when=\$(date -r \"\$d\" '+%Y-%m-%d %H:%M' 2>/dev/null)
            printf '%s|%s|%s\\n' \"\$name\" \"\$when\" \"\$size\"
        done" 2>/dev/null | tr -d '\r'
}

snapshot_pick() {
    local app="$1" title="$2" prompt="$3"
    local entries=() name when size first=""

    while IFS='|' read -r name when size; do
        [ -n "$name" ] || continue
        [ -z "$first" ] && first="$name"
        entries+=("$name" "${when}  ${size}" "$([ "$name" = "$first" ] && echo ON || echo OFF)")
    done < <(snapshot_list "$app" | sort -r)

    if [ ${#entries[@]} -eq 0 ]; then
        whiptail --title "$title" --msgbox "There is no backup of ${app} yet." 10 60
        return 1
    fi

    whiptail --title "$title" --radiolist "$prompt" 20 74 10 "${entries[@]}" 3>&1 1>&2 2>&3
}

snapshot_select() {
    local app="$1" chosen
    chosen=$(snapshot_pick "$app" "Restore" "Which backup of ${app} should be restored?") || return 1
    [ -n "$chosen" ] || return 1
    SNAPSHOT_DIR="${BACKUP_ROOT}/${app}/${chosen}"
    SNAPSHOT_NAME="$chosen"
}

snapshot_contains() {
    podman exec -t rocm bash -c "[ -e '${SNAPSHOT_DIR}/$1' ]" 2>/dev/null
}

snapshot_entries() {
    local -n _out=$1
    shift
    local id label path
    _out=()
    while [ $# -ge 3 ]; do
        id="$1"; label="$2"; path="$3"; shift 3
        snapshot_contains "$path" && _out+=("$id" "$label" ON)
    done
}

snapshot_create() {
    local app="$1"
    local suggested name path

    suggested=$(date '+%Y-%m-%d_%H-%M')
    name=$(whiptail --title "Name this backup" --inputbox \
        "A name for this backup of ${app}.\n\nIt becomes a folder under ${BACKUP_ROOT}/${app}, so earlier backups stay where they are." \
        12 74 "$suggested" 3>&1 1>&2 2>&3) || return 1

    name=$(snapshot_sanitize "$name")
    if [ -z "$name" ]; then
        whiptail --title "Name this backup" --msgbox "That name has no usable characters." 10 60
        return 1
    fi

    path="${BACKUP_ROOT}/${app}/${name}"
    if podman exec -t rocm bash -c "[ -e '$path' ]" 2>/dev/null; then
        whiptail --title "Name already taken" --yesno \
            "A backup named '${name}' already exists.\n\nReplace it? Its current contents are deleted." 12 66 || return 1
        podman exec -t rocm bash -c "rm -rf '$path'" 2>/dev/null || return 1
    fi

    SNAPSHOT_LINK_DEST=""
    local previous
    previous=$(snapshot_list "$app" | sort -r | head -1 | cut -d'|' -f1)
    [ -n "$previous" ] && SNAPSHOT_LINK_DEST="${BACKUP_ROOT}/${app}/${previous}"

    podman exec -t rocm bash -c "mkdir -p '$path'" 2>/dev/null || return 1
    SNAPSHOT_DIR="$path"
    log_message "INFO" "Backup snapshot: $path"
    return 0
}

snapshot_manifest() {
    local app="$1"
    [ -n "$SNAPSHOT_DIR" ] || return 0
    local body="" item
    for item in "${successful_backups[@]}"; do
        body+="${item}"$'\n'
    done
    podman exec -t rocm bash -c "cat > '${SNAPSHOT_DIR}/manifest.txt' << 'MANIFESTEOF'
application: ${app}
created: $(date '+%Y-%m-%d %H:%M:%S')
items:
${body}MANIFESTEOF" 2>/dev/null || true
}

snapshot_delete() {
    local app="$1" name
    name=$(snapshot_pick "$app" "Delete a backup" "Which backup of ${app} should be deleted?") || return 0
    [ -n "$name" ] || return 0

    local path="${BACKUP_ROOT}/${app}/${name}"
    local size
    size=$(podman exec -t rocm bash -c "du -sh '$path' 2>/dev/null | cut -f1" | tr -d '\r')

    whiptail --title "Delete a backup" --defaultno --yesno \
        "Delete the backup '${name}' of ${app}?\n\nSize: ${size}\n\nThis cannot be undone." 13 66 || return 0

    if podman exec -t rocm bash -c "rm -rf '$path'" 2>/dev/null; then
        whiptail --title "Delete a backup" --msgbox "Deleted '${name}'." 10 60
    else
        whiptail --title "Delete a backup" --msgbox "Could not delete '${name}'." 10 60
    fi
}

log_message() {
    local level="$1"
    local message="$2"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $message" >&2
}

snapshot_copy_cmd() {
    local source_path="$1" dest_path="$2" link="" link_arg=""

    if [ -n "$SNAPSHOT_LINK_DEST" ] && [ -n "$SNAPSHOT_DIR" ]; then
        case "$dest_path" in
            "${SNAPSHOT_DIR}"/*) link="${SNAPSHOT_LINK_DEST}/${dest_path#${SNAPSHOT_DIR}/}" ;;
        esac
    fi
    [ -n "$link" ] && link_arg="--link-dest='${link}'"

    printf '%s' "if command -v rsync > /dev/null 2>&1; then mkdir -p '${dest_path}' && rsync -a --delete ${link_arg} '${source_path}/' '${dest_path}/'; else cp -a '${source_path}' '${dest_path}'; fi"
}

backup_directory() {
    local source_path="$1"
    local dest_path="$2"
    local item_name="$3"

    if [[ -z "$source_path" || -z "$dest_path" || -z "$item_name" ]]; then
        log_message "ERROR" "backup_directory: Missing required parameters"
        return 1
    fi

    if ! podman exec -t rocm bash -c "[ -e '$source_path' ]" 2>/dev/null; then
        log_message "WARNING" "Source path does not exist: $source_path"
        failed_backups+=("$item_name (source not found)")
        return 1
    fi

    local dest_parent
    dest_parent="$(dirname "$dest_path")"
    if ! podman exec -t rocm bash -c "mkdir -p '$dest_parent'" 2>/dev/null; then
        log_message "ERROR" "Failed to create parent directory: $dest_parent"
        failed_backups+=("$item_name (parent dir creation failed)")
        return 1
    fi

    if podman exec -t rocm bash -c "[ -e '$dest_path' ]" 2>/dev/null; then
        if ! podman exec -t rocm bash -c "rm -rf '$dest_path'" 2>/dev/null; then
            log_message "ERROR" "Failed to remove existing destination: $dest_path"
            failed_backups+=("$item_name (cleanup failed)")
            return 1
        fi
    fi

    log_message "INFO" "Backing up: $source_path -> $dest_path"

    if podman exec -t rocm bash -c "[ -d '$source_path' ]" 2>/dev/null; then
        if podman exec -t rocm bash -c "$(snapshot_copy_cmd "$source_path" "$dest_path")" 2>/dev/null; then
            log_message "SUCCESS" "Successfully backed up directory: $item_name"
            successful_backups+=("$item_name")
            return 0
        else
            log_message "ERROR" "Failed to backup directory: $source_path"
            failed_backups+=("$item_name (copy failed)")
            return 1
        fi
    else
        if podman exec -t rocm bash -c "cp -p '$source_path' '$dest_path'" 2>/dev/null; then
            log_message "SUCCESS" "Successfully backed up file: $item_name"
            successful_backups+=("$item_name")
            return 0
        else
            log_message "ERROR" "Failed to backup file: $source_path"
            failed_backups+=("$item_name (copy failed)")
            return 1
        fi
    fi
}

backup_file() {
    local source_dir="$1"
    local dest_dir="$2"
    local filename="$3"
    local item_name="$4"

    if [[ -z "$source_dir" || -z "$dest_dir" || -z "$filename" || -z "$item_name" ]]; then
        log_message "ERROR" "backup_file: Missing required parameters"
        return 1
    fi

    local source_path="$source_dir/$filename"
    local dest_path="$dest_dir/$filename"

    if ! podman exec -t rocm bash -c "[ -f '$source_path' ]" 2>/dev/null; then
        log_message "WARNING" "Source file does not exist: $source_path"
        failed_backups+=("$item_name (file not found)")
        return 1
    fi

    if ! podman exec -t rocm bash -c "mkdir -p '$dest_dir'" 2>/dev/null; then
        log_message "ERROR" "Failed to create destination directory: $dest_dir"
        failed_backups+=("$item_name (dest dir creation failed)")
        return 1
    fi

    log_message "INFO" "Backing up file: $source_path -> $dest_path"

    if podman exec -t rocm bash -c "cp '$source_path' '$dest_path'" 2>/dev/null; then
        log_message "SUCCESS" "Successfully backed up file: $item_name"
        successful_backups+=("$item_name")
        return 0
    else
        log_message "ERROR" "Failed to backup file: $source_path"
        failed_backups+=("$item_name (copy failed)")
        return 1
    fi
}

restore_directory() {
    local source_path="$1"
    local dest_path="$2"
    local item_name="$3"

    if [[ -z "$source_path" || -z "$dest_path" || -z "$item_name" ]]; then
        log_message "ERROR" "restore_directory: Missing required parameters"
        return 1
    fi

    if ! podman exec -t rocm bash -c "[ -e '$source_path' ]" 2>/dev/null; then
        log_message "WARNING" "Backup source does not exist: $source_path"
        failed_backups+=("$item_name (backup not found)")
        return 1
    fi

    local dest_parent
    dest_parent="$(dirname "$dest_path")"
    if ! podman exec -t rocm bash -c "mkdir -p '$dest_parent'" 2>/dev/null; then
        log_message "ERROR" "Failed to create parent directory: $dest_parent"
        failed_backups+=("$item_name (parent dir creation failed)")
        return 1
    fi

    if podman exec -t rocm bash -c "[ -e '$dest_path' ]" 2>/dev/null; then
        if ! podman exec -t rocm bash -c "rm -rf '$dest_path'" 2>/dev/null; then
            log_message "ERROR" "Failed to remove existing destination: $dest_path"
            failed_backups+=("$item_name (cleanup failed)")
            return 1
        fi
    fi

    log_message "INFO" "Restoring: $source_path -> $dest_path"

    if podman exec -t rocm bash -c "[ -d '$source_path' ]" 2>/dev/null; then
        if podman exec -t rocm bash -c "cp -r '$source_path' '$dest_path'" 2>/dev/null; then
            log_message "SUCCESS" "Successfully restored directory: $item_name"
            successful_backups+=("$item_name")
            return 0
        else
            log_message "ERROR" "Failed to restore directory: $source_path"
            failed_backups+=("$item_name (copy failed)")
            return 1
        fi
    else
        if podman exec -t rocm bash -c "cp -p '$source_path' '$dest_path'" 2>/dev/null; then
            log_message "SUCCESS" "Successfully restored file: $item_name"
            successful_backups+=("$item_name")
            return 0
        else
            log_message "ERROR" "Failed to restore file: $source_path"
            failed_backups+=("$item_name (copy failed)")
            return 1
        fi
    fi
}

restore_file() {
    local source_dir="$1"
    local dest_dir="$2"
    local filename="$3"
    local item_name="$4"

    if [[ -z "$source_dir" || -z "$dest_dir" || -z "$filename" || -z "$item_name" ]]; then
        log_message "ERROR" "restore_file: Missing required parameters"
        return 1
    fi

    local source_path="$source_dir/$filename"
    local dest_path="$dest_dir/$filename"

    if ! podman exec -t rocm bash -c "[ -f '$source_path' ]" 2>/dev/null; then
        log_message "WARNING" "Backup file does not exist: $source_path"
        failed_backups+=("$item_name (backup not found)")
        return 1
    fi

    if ! podman exec -t rocm bash -c "mkdir -p '$dest_dir'" 2>/dev/null; then
        log_message "ERROR" "Failed to create destination directory: $dest_dir"
        failed_backups+=("$item_name (dest dir creation failed)")
        return 1
    fi

    log_message "INFO" "Restoring file: $source_path -> $dest_path"

    if podman exec -t rocm bash -c "cp '$source_path' '$dest_path'" 2>/dev/null; then
        log_message "SUCCESS" "Successfully restored file: $item_name"
        successful_backups+=("$item_name")
        return 0
    else
        log_message "ERROR" "Failed to restore file: $source_path"
        failed_backups+=("$item_name (copy failed)")
        return 1
    fi
}

reset_backup_tracking() {
    successful_backups=()
    failed_backups=()
}

generate_backup_summary() {
    local operation="$1"  # "Backup" or "Restore"
    local summary_msg=""
    
    if [[ ${#failed_backups[@]} -gt 0 ]]; then
        summary_msg="Failed to ${operation,,}:\n"
        for item in "${failed_backups[@]}"; do
            summary_msg+="• $item\n"
        done
        summary_msg+="\n"
    fi
    
    if [[ ${#successful_backups[@]} -gt 0 ]]; then
        summary_msg+="Successfully ${operation,,}d:\n"
        for item in "${successful_backups[@]}"; do
            summary_msg+="• $item\n"
        done
    fi
    
    local summary_title="$operation Summary"
    if [[ ${#failed_backups[@]} -eq 0 && ${#successful_backups[@]} -gt 0 ]]; then
        summary_title="$operation Summary - All Successful"
    elif [[ ${#successful_backups[@]} -eq 0 ]]; then
        summary_title="$operation Summary - All Failed"
    fi
    
    if [[ -n "$summary_msg" ]]; then
        whiptail --title "$summary_title" --msgbox "$summary_msg" 22 70
    else
        whiptail --title "$operation Summary" --msgbox "No items were selected for $operation." 10 50
    fi
}

perform_llamacpp_backup() {
    local folder="$1"
    local choices="$2"

    basic_container || return 1

    snapshot_create "$folder" || return 0

    reset_backup_tracking

    log_message "INFO" "Starting $folder backup operation"

    for choice in $choices; do
        case $choice in
            1)
                backup_directory "/AI/$folder/user-models" "$SNAPSHOT_DIR/user-models" "models"
                ;;
            2)
                backup_directory "/AI/$folder/drafts" "$SNAPSHOT_DIR/drafts" "drafts"
                ;;
            3)
                backup_file "/AI/$folder" "$SNAPSHOT_DIR" "models.ini" "models.ini"
                ;;
        esac
    done

    snapshot_manifest "$folder"

    log_message "INFO" "$folder backup operation completed"
    generate_backup_summary "Backup"
}

perform_llamacpp_restore() {
    local folder="$1"
    local choices="$2"

    [ -n "${SNAPSHOT_DIR:-}" ] || return 1

    reset_backup_tracking

    log_message "INFO" "Starting $folder restore operation from ${SNAPSHOT_NAME}"

    for choice in $choices; do
        case $choice in
            1)
                restore_directory "$SNAPSHOT_DIR/user-models" "/AI/$folder/user-models" "models"
                ;;
            2)
                restore_directory "$SNAPSHOT_DIR/drafts" "/AI/$folder/drafts" "drafts"
                ;;
            3)
                restore_file "$SNAPSHOT_DIR" "/AI/$folder" "models.ini" "models.ini"
                ;;
        esac
    done

    log_message "INFO" "$folder restore operation completed"
    generate_backup_summary "Restore"
}

# SillyTavern: object-level backup and restore (custom_files/SillyTavern/st_backup.py does the work
# inside the container; these functions are the menus around it)
ST_ROOT="/AI/SillyTavern"
ST_TOOL="/tmp/st_backup.py"
ST_SELECTION="/tmp/st_backup_selection.txt"

st_tool() { podman exec -i rocm python3 "$ST_TOOL" "$@" 2>&1 | tr -d '\r'; }

st_tool_install() {
    podman cp "$SCRIPT_DIR/custom_files/SillyTavern/st_backup.py" "rocm:$ST_TOOL" > /dev/null 2>&1 || {
        whiptail --title "SillyTavern" --msgbox "Could not copy the backup tool into the container." 10 60
        return 1
    }
}

st_category_label() {
    case "$1" in
        characters)  echo "Characters (card, chats, sprites, images, tags, notes)" ;;
        personas)    echo "Personas (avatar, description, lorebook, links)" ;;
        groups)      echo "Groups (with group chats)" ;;
        worlds)      echo "Lorebooks" ;;
        presets)     echo "Presets, themes, Quick Replies, workflows" ;;
        backgrounds) echo "Backgrounds" ;;
        extensions)  echo "Extensions (code and their settings)" ;;
        databank)    echo "Data Bank (global files)" ;;
        settings)    echo "App settings (settings.json without objects)" ;;
        secrets)     echo "API keys (secrets.json) - sensitive" ;;
        config)      echo "Server config (config.yaml)" ;;
        *)           echo "$1" ;;
    esac
}

# $1 listing (category<TAB>id<TAB>label<TAB>ON|OFF), $2 title, $3 action word; fills ST_PICKED with
# "category<TAB>id" lines. Returns 1 when cancelled.
st_pick_objects() {
    local listing="$1" title="$2" action="$3"
    local cats=() cat count on args=() chosen line
    ST_PICKED=()

    while IFS= read -r cat; do
        [ -n "$cat" ] || continue
        count=$(printf '%s\n' "$listing" | awk -F'\t' -v c="$cat" '$1 == c' | wc -l)
        on=ON
        printf '%s\n' "$listing" | awk -F'\t' -v c="$cat" '$1 == c && $4 == "ON"' | grep -q . || on=OFF
        args+=("$cat" "$(st_category_label "$cat") [${count}]" "$on")
    done < <(printf '%s\n' "$listing" | cut -f1 | awk '!seen[$0]++')

    if [ ${#args[@]} -eq 0 ]; then
        whiptail --title "$title" --msgbox "There is nothing to ${action}." 10 60
        return 1
    fi
    chosen=$(whiptail --title "$title" --separate-output --cancel-button "Back" \
        --checklist "What to ${action}:" 22 78 12 "${args[@]}" 3>&1 1>&2 2>&3) || return 1
    [ -n "$chosen" ] || return 1

    while IFS= read -r cat; do
        [ -n "$cat" ] || continue
        count=$(printf '%s\n' "$listing" | awk -F'\t' -v c="$cat" '$1 == c' | wc -l)
        if [ "$count" -eq 1 ] && [[ "$cat" =~ ^(databank|settings|secrets|config)$ ]]; then
            ST_PICKED+=("$(printf '%s\n' "$listing" | awk -F'\t' -v c="$cat" '$1 == c {print $1 "\t" $2}')")
            continue
        fi
        local items=() id label state picked
        while IFS=$'\t' read -r _ id label state; do
            items+=("$id" "$label" "$state")
        done < <(printf '%s\n' "$listing" | awk -F'\t' -v c="$cat" '$1 == c')
        picked=$(whiptail --title "$title" --separate-output --cancel-button "Back" \
            --checklist "$(st_category_label "$cat"):" 24 100 16 "${items[@]}" 3>&1 1>&2 2>&3) || return 1
        while IFS= read -r line; do
            [ -n "$line" ] && ST_PICKED+=("${cat}"$'\t'"${line}")
        done <<< "$picked"
    done <<< "$chosen"

    if [ ${#ST_PICKED[@]} -eq 0 ]; then
        whiptail --title "$title" --msgbox "Nothing was selected." 10 60
        return 1
    fi
}

st_write_selection() {
    printf '%s\n' "${ST_PICKED[@]}" | podman exec -i rocm bash -c "cat > '$ST_SELECTION'"
}

# Turns the tool's report into readable lines; $1 report, $2 title
st_show_report() {
    local text
    text=$(printf '%s\n' "$1" | awk -F'\t' '
        $1 == "OK"        { ok++;   print "  OK        " $2 ": " $3 " - " $4; next }
        $1 == "UNCHANGED" { same++; print "  unchanged " $2 ": " $3; next }
        $1 == "SKIPPED"   { skip++; print "  skipped   " $2 ": " $3 " - " $4; next }
        $1 == "MISSING"   { print "  MISSING   " $2 ": " $3 " " $4; next }
        $1 == "NEEDS"     { print "  NEEDS     " $3 ": " $4; next }
        $1 == "ASIDE"     { print "\n" $4; next }
        $1 == "WARNING"   { print "WARNING: " $4; next }
        $1 == "INFO"      { next }
                          { print }
        END { printf "\n%d done, %d unchanged, %d skipped\n", ok, same, skip }')
    whiptail --title "$2" --scrolltext --msgbox "$text" 24 100
}

st_pick_user() {
    local users=() u args=()
    mapfile -t users < <(st_tool users "$ST_ROOT")
    if [ ${#users[@]} -eq 0 ]; then
        ST_USER="default-user"
        return 0
    fi
    if [ ${#users[@]} -eq 1 ]; then
        ST_USER="${users[0]}"
        return 0
    fi
    for u in "${users[@]}"; do args+=("$u" "" "$([ "$u" = "${1:-default-user}" ] && echo ON || echo OFF)"); done
    ST_USER=$(whiptail --title "SillyTavern" --radiolist "Which SillyTavern user?" 18 60 8 "${args[@]}" \
        3>&1 1>&2 2>&3) || return 1
}

perform_sillytavern_backup() {
    basic_container || return 1
    st_tool_install || return 1
    podman exec rocm bash -c "[ -f '$ST_ROOT/data/default-user/settings.json' ] || ls '$ST_ROOT/data/'*/settings.json" \
        > /dev/null 2>&1 || {
        whiptail --title "Backup" --msgbox "SillyTavern has no user data yet (start it once first)." 10 60
        return 0
    }
    st_pick_user || return 0

    local listing
    listing=$(st_tool list "$ST_ROOT" "$ST_USER")
    st_pick_objects "$listing" "Backup" "back up" || return 0

    local deps=""
    whiptail --title "Backup" --yesno "Also back up what the chosen objects use, even when not ticked?\n\n(lorebooks bound to characters, personas and chats; the members of groups)" 12 70 \
        && deps="--with-deps"

    snapshot_create "SillyTavern" || return 0
    st_write_selection
    echo "Backing up SillyTavern to ${SNAPSHOT_DIR}..."
    local report
    report=$(st_tool backup "$ST_ROOT" "$ST_USER" "$SNAPSHOT_DIR" "$ST_SELECTION" $deps)
    podman exec rocm rm -f "$ST_SELECTION" > /dev/null 2>&1
    st_show_report "$report" "Backup ${SNAPSHOT_DIR##*/}"
}

perform_sillytavern_restore() {
    [ -n "${SNAPSHOT_DIR:-}" ] || return 1
    st_tool_install || return 1

    if ! podman exec rocm test -f "${SNAPSHOT_DIR}/manifest.json"; then
        whiptail --title "Restore" --msgbox "${SNAPSHOT_NAME} was made by the old backup system, which this restore cannot read.\n\nIts files are in ~/AI/Backups/SillyTavern/${SNAPSHOT_NAME}." 12 70
        return 0
    fi

    local pid
    pid=$(st_tool running "$ST_ROOT")
    if [ -n "$pid" ]; then
        whiptail --title "Restore" --yesno "SillyTavern is running. It has to be stopped for a restore (it would overwrite settings.json).\n\nStop it now?" 12 70 \
            || return 0
        podman exec rocm kill "$pid" > /dev/null 2>&1
        sleep 3
    fi

    local from_user
    from_user=$(podman exec rocm python3 -c "import json; print(json.load(open('${SNAPSHOT_DIR}/manifest.json'))['user'])" 2>/dev/null | tr -d '\r')
    st_pick_user "$from_user" || return 0

    local listing
    if podman exec rocm test -f "$ST_ROOT/data/$ST_USER/settings.json"; then
        listing=$(st_tool contents "$SNAPSHOT_DIR" "$ST_ROOT" "$ST_USER")
    else
        listing=$(st_tool contents "$SNAPSHOT_DIR")
    fi
    st_pick_objects "$listing" "Restore from ${SNAPSHOT_NAME}" "restore" || return 0

    local mode
    mode=$(whiptail --title "Restore" --radiolist \
        "When an object is already there and differs from the backup:\n(objects identical to the backup are left alone in every mode)" 18 100 4 \
        merge     "add what is missing (deleted chats, lost tags); keep everything else" ON \
        skip      "leave it as it is" OFF \
        overwrite "put the backup's version back (replaced files are kept in backups/)" OFF \
        copy      "characters, personas, groups: restore as a copy next to it" OFF \
        3>&1 1>&2 2>&3) || return 0

    local deps=""
    whiptail --title "Restore" --yesno "Also restore what the chosen objects use, when the backup has it?\n\n(lorebooks, group members)" 12 70 \
        && deps="--with-deps"

    st_write_selection
    echo "Restoring SillyTavern from ${SNAPSHOT_NAME} (a SillyTavern that was never started is started once to create its data)..."
    local report
    report=$(st_tool restore "$ST_ROOT" "$ST_USER" "$SNAPSHOT_DIR" "$ST_SELECTION" --conflict "$mode" $deps)
    podman exec rocm rm -f "$ST_SELECTION" > /dev/null 2>&1
    st_show_report "$report" "Restore from ${SNAPSHOT_NAME}"
}
