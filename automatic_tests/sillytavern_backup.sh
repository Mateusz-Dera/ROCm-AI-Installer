#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TESTS_DIR/common.sh"

APP_DIR="/AI/SillyTavern"
APP_PORT=8000
APP_LOG="/tmp/sillytavern_server.log"
PROC_PAT="start.sh"
NODE_PAT="node.*server"
ST_USER="default-user"
WORK="/tmp/st_backup_test"          # inside the container; the test never touches /AI/Backups
TOOL="${WORK}/st_backup.py"
CHECK="${WORK}/st_check.py"
D="${APP_DIR}/data/${ST_USER}"

_cleanup() {
    stop_app "$PROC_PAT" "" > /dev/null 2>&1 || true
    stop_app "$NODE_PAT" "$APP_PORT" > /dev/null 2>&1 || true
    ctr "rm -rf '${WORK}'" > /dev/null 2>&1 || true
}
trap _cleanup EXIT INT TERM

_stop_st() {
    stop_app "$PROC_PAT" ""
    stop_app "$NODE_PAT" "$APP_PORT"
}

_start_st() {
    start_app SillyTavern "$APP_LOG"
    wait_for_http_or_abort "SillyTavern" \
        "test \$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -u user:password http://localhost:${APP_PORT}/) = 200" \
        "$PROC_PAT" "$APP_LOG" 900
}

_fresh_install() {
    _stop_st
    run_install "SillyTavern" install_sillytavern "$APP_DIR"
    _copy_tools
}

_copy_tools() {
    ctr "mkdir -p '${WORK}'"
    podman cp "${SCRIPT_DIR}/custom_files/SillyTavern/st_backup.py" "rocm:${TOOL}" \
        && podman cp "${TESTS_DIR}/helpers/st_check.py" "rocm:${CHECK}" \
        || abort "SillyTavern backup: could not copy the tools into the container"
}

# $1 snapshot, $2 conflict mode, $3.. selection lines; prints the tool's report
_restore() {
    local snap="$1" mode="$2"; shift 2
    printf '%s\n' "$@" | podman exec -i rocm python3 "$TOOL" restore "$APP_DIR" "$ST_USER" "$snap" - --conflict "$mode" \
        2>&1 | tr -d '\r' || true
}

# $1 snapshot, $2 mode, $3 selection file inside the container
_restore_file() {
    ctr "python3 '${TOOL}' restore '${APP_DIR}' '${ST_USER}' '$1' '$3' --conflict '$2' 2>&1" || true
}

_py() { ctr "cd '${WORK}' && python3 -c \"$1\""; }

_fingerprint() {
    ctr "python3 '${CHECK}' fingerprint '${TOOL}' '${APP_DIR}' '${ST_USER}' '$1'"
}

_compare() {
    local out
    out=$(ctr "python3 '${CHECK}' compare '$1' '$2'; echo \"exit=\$?\"")
    printf '%s\n' "$out" | grep -v '^exit=' | head -20 | while IFS= read -r l; do info "  $l"; done
    printf '%s' "$out" | grep -q '^exit=0'
}

test_sillytavern_backup() {
    info "============================================="
    info "TEST: SillyTavern object backup and restore"
    info "============================================="

    require_container
    _fresh_install

    # --- seed through SillyTavern's own API ---
    _start_st
    pass "SillyTavern running"
    local ids
    ids=$(python3 "${TESTS_DIR}/helpers/st_seed.py" "http://localhost:${APP_PORT}" user password) \
        || abort "SillyTavern backup: seeding test objects through the API failed"
    local knight witch mage rogue group
    knight=$(printf '%s' "$ids" | python3 -c "import sys,json; print(json.load(sys.stdin)['knight'])")
    witch=$(printf '%s' "$ids" | python3 -c "import sys,json; print(json.load(sys.stdin)['witch'])")
    mage=$(printf '%s' "$ids" | python3 -c "import sys,json; print(json.load(sys.stdin)['mage'])")
    rogue=$(printf '%s' "$ids" | python3 -c "import sys,json; print(json.load(sys.stdin)['rogue'])")
    group=$(printf '%s' "$ids" | python3 -c "import sys,json; print(json.load(sys.stdin)['group'])")
    pass "Seeded 5 characters, 2 personas, a group, 6 lorebooks, Data Bank files, a preset, a background, an API key"
    _stop_st
    ctr "mkdir -p '${D}/extensions/SillyTavern-TestExt' && \
         echo '{\"display_name\":\"Test Ext\",\"js\":\"index.js\"}' > '${D}/extensions/SillyTavern-TestExt/manifest.json' && \
         echo '// test' > '${D}/extensions/SillyTavern-TestExt/index.js'"
    ctr "grep -q testExt '${D}/settings.json'" \
        || abort "SillyTavern backup: SillyTavern dropped the seeded extension settings on shutdown"

    # --- listing ---
    local listing
    listing=$(ctr "python3 '${TOOL}' list '${APP_DIR}' '${ST_USER}'")
    for want in "characters	${knight}" "characters	${witch}" "personas	${mage}	Mage" "personas	${rogue}	Rogue" \
                "groups	${group}	Test Party" "worlds	PersonaLore" "extensions	user:SillyTavern-TestExt" \
                "presets	TextGen Settings/Backup Test Preset.json" "backgrounds	my background.png" "databank	global"; do
        printf '%s\n' "$listing" | grep -qF "$want" || abort "SillyTavern backup: the listing misses '${want}'"
    done
    printf '%s\n' "$listing" | grep -qP '^secrets\t.*\tOFF$' \
        || abort "SillyTavern backup: API keys should be offered unticked"
    printf '%s\n' "$listing" | grep -qP '^presets\tinstruct/ChatML.json\t.*\tOFF$' \
        || abort "SillyTavern backup: unchanged default presets should be offered unticked"
    printf '%s\n' "$listing" | grep -q 'settings: testExt' \
        || abort "SillyTavern backup: the extension's settings key was not found"
    pass "Listing finds every object; API keys and unchanged defaults are unticked"

    # --- backups ---
    _fingerprint "${WORK}/before.json" > /dev/null || abort "SillyTavern backup: fingerprinting failed"
    ctr "python3 '${TOOL}' list '${APP_DIR}' '${ST_USER}' | cut -f1,2 > '${WORK}/all.txt' && \
         python3 '${TOOL}' backup '${APP_DIR}' '${ST_USER}' '${WORK}/full' '${WORK}/all.txt' --with-deps > '${WORK}/full.log'" \
        || abort "SillyTavern backup: the full backup failed"
    ctr "grep -q '^MISSING' '${WORK}/full.log'" && abort "SillyTavern backup: the full backup missed objects"
    container_file_exists "${WORK}/full/manifest.json" || abort "SillyTavern backup: no manifest was written"
    pass "Full backup: $(ctr "grep -c '^OK' '${WORK}/full.log'") objects"

    printf 'personas\t%s\n' "$mage" | podman exec -i rocm python3 "$TOOL" backup "$APP_DIR" "$ST_USER" "${WORK}/mage" - \
        > /dev/null || abort "SillyTavern backup: backing up one persona failed"
    [ "$(_py "import json; print(len(json.load(open('mage/manifest.json'))['items']))")" = "1" ] \
        || abort "SillyTavern backup: a one-persona backup without dependencies holds more than the persona"
    printf 'characters\t%s\n' "$knight" | podman exec -i rocm python3 "$TOOL" backup "$APP_DIR" "$ST_USER" "${WORK}/knight" - --with-deps \
        > /dev/null || abort "SillyTavern backup: backing up one character failed"
    [ "$(_py "import json; print(sorted(i['id'] for i in json.load(open('knight/manifest.json'))['items']))")" \
        = "['ChatLore', 'ExtraLore', 'KnightLore', '${knight}']" ] \
        || abort "SillyTavern backup: the knight's backup with dependencies should hold him and his three lorebooks"
    pass "Single-object backups: a persona alone, a character with its bound, extra and chat lorebooks"

    # --- full restore into a fresh install ---
    _fresh_install
    local report
    report=$(_restore_file "${WORK}/full" overwrite "${WORK}/all.txt")
    printf '%s\n' "$report" | grep -q '^NEEDS' && abort "SillyTavern backup: a full restore reported missing dependencies: ${report}"
    _fingerprint "${WORK}/after.json" > /dev/null || abort "SillyTavern backup: fingerprinting after the restore failed"
    _compare "${WORK}/before.json" "${WORK}/after.json" \
        || abort "SillyTavern backup: the restored objects differ from the originals"
    pass "Full restore into a fresh install: every object is identical (files and settings.json share)"

    # --- the same restore again, in every mode: nothing may change ---
    local mode settings_hash
    for mode in skip merge overwrite copy; do
        settings_hash=$(ctr "sha256sum '${D}/settings.json' | cut -c1-64")
        report=$(_restore_file "${WORK}/full" "$mode" "${WORK}/all.txt")
        printf '%s\n' "$report" | grep -vE '^(UNCHANGED|SKIPPED	config)' | grep -q . \
            && abort "SillyTavern backup: restoring the same backup again in ${mode} mode changed something: $(printf '%s' "$report" | grep -vE '^UNCHANGED' | head -3)"
        [ "$(ctr "sha256sum '${D}/settings.json' | cut -c1-64")" = "$settings_hash" ] \
            || abort "SillyTavern backup: a repeated ${mode} restore rewrote settings.json"
    done
    [ "$(ctr "ls '${D}/characters' | grep -c _restored")" = "0" ] \
        || abort "SillyTavern backup: a repeated restore in copy mode made a copy of an identical character"
    pass "Restoring the same backup again changes nothing in skip, merge, overwrite or copy mode"

    _start_st
    local api
    api=$(python3 - "http://localhost:${APP_PORT}" <<'PYEOF'
import base64, json, sys, urllib.request, http.cookiejar
url = sys.argv[1]
auth = "Basic " + base64.b64encode(b"user:password").decode()
op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
def call(path, body=None):
    h = {"Authorization": auth}
    if body is not None:
        h["Content-Type"] = "application/json"; h["X-CSRF-Token"] = token
    r = op.open(urllib.request.Request(url + path, json.dumps(body).encode() if body is not None else None, h))
    return json.loads(r.read())
token = call("/csrf-token")["token"]
chars = sorted(c["avatar"] for c in call("/api/characters/all", {}))
s = json.loads(call("/api/settings/get", {})["settings"])
groups = [g["name"] for g in call("/api/groups/all", {})]
print(json.dumps({"chars": chars, "personas": sorted(s["power_user"]["personas"].values()),
                  "default": s["power_user"].get("default_persona"), "groups": groups,
                  "max_context": s.get("max_context")}))
PYEOF
) || abort "SillyTavern backup: SillyTavern's API did not answer after the restore"
    report=$(_restore "${WORK}/full" overwrite "worlds	UnusedLore")
    printf '%s' "$report" | grep -q "SillyTavern is running" \
        || abort "SillyTavern backup: a restore went ahead while SillyTavern was running"
    _stop_st
    info "  API after restore: ${api}"
    printf '%s' "$api" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert {'${knight}', '${witch}', 'Bard.png', 'Twin.png', 'Twin1.png'} <= set(d['chars']), d['chars']
assert d['personas'] == ['Mage', 'Rogue'], d['personas']
assert d['default'] == '${mage}', d['default']
assert d['groups'] == ['Test Party'], d['groups']
assert d['max_context'] == 12345, d['max_context']
" || abort "SillyTavern backup: SillyTavern does not see the restored objects"
    ctr "grep -q '\"Rogue\"' '${D}/settings.json'" \
        || abort "SillyTavern backup: SillyTavern dropped the restored personas when it saved its settings"
    pass "SillyTavern loads the restored objects; a restore is refused while it runs"

    local k="${knight%.png}" chat1="${D}/chats/${knight%.png}/Knight - first.jsonl"

    # --- skip ---
    ctr "echo '{\"name\":\"Mage\",\"is_user\":true,\"mes\":\"a newer message\"}' >> '${chat1}'"
    report=$(_restore "${WORK}/full" skip "characters	${knight}")
    printf '%s\n' "$report" | grep -q "^SKIPPED	characters" \
        || abort "SillyTavern backup: skip mode did not skip a changed character (${report})"
    pass "Skip: a character that changed since the backup is left alone"

    # --- merge: a continued chat stays, a deleted chat and lost tags come back ---
    ctr "rm '${D}/chats/${k}/Knight - second.jsonl'"
    _py "
import json; p = '${D}/settings.json'; s = json.load(open(p))
s['tag_map']['${knight}'] = ['tag-hero']
json.dump(s, open(p, 'w'))"
    report=$(_restore "${WORK}/full" merge "characters	${knight}")
    ctr "grep -q 'a newer message' '${chat1}'" || abort "SillyTavern backup: merge mode overwrote a continued chat"
    container_file_exists "${D}/chats/${k}/Knight - second.jsonl" \
        || abort "SillyTavern backup: merge mode did not bring back a deleted chat"
    _py "
import json; s = json.load(open('${D}/settings.json'))
assert s['tag_map']['${knight}'] == ['tag-hero'], s['tag_map']['${knight}']
print('ok')" | grep -q ok || abort "SillyTavern backup: merge mode replaced tags that were already set"
    pass "Merge: a continued chat is kept, a deleted chat comes back, tags set since stay"

    # --- overwrite: the backup's version comes back, the replaced chat is kept aside ---
    report=$(_restore "${WORK}/full" overwrite "characters	${knight}")
    _fingerprint "${WORK}/after2.json" > /dev/null
    _py "
import json; a = json.load(open('before.json')); b = json.load(open('after2.json'))
k = 'characters/${knight}'
assert a[k] == b[k], (a[k], b[k])
print('ok')" | grep -q ok || abort "SillyTavern backup: overwrite mode did not bring the character back"
    ctr "grep -rl 'a newer message' '${D}/backups/' | grep -q 'before_restore_.*Knight - first.jsonl'" \
        || abort "SillyTavern backup: the chat replaced by overwrite was not kept aside"
    pass "Overwrite: the character is as in the backup; the replaced chat is kept in backups/before_restore_*"

    # --- copy, twice ---
    ctr "echo '{\"name\":\"Mage\",\"is_user\":true,\"mes\":\"diverged\"}' >> '${chat1}'"
    _py "
import json; p = '${D}/settings.json'; s = json.load(open(p))
s['power_user']['persona_descriptions']['${mage}']['description'] = 'changed'
json.dump(s, open(p, 'w'))"
    ctr "echo '{\"name\":\"x\",\"mes\":\"diverged\"}' >> '${D}/group chats/Test Party - camp.jsonl'"
    report=$(_restore "${WORK}/full" copy "characters	${knight}" "personas	${mage}" "groups	${group}")
    info "  ${report//$'\n'/ | }"
    container_file_exists "${D}/characters/${k}_restored.png" \
        || abort "SillyTavern backup: copy mode did not write the character as a copy"
    [ "$(ctr "ls '${D}/chats/${k}_restored' | wc -l")" = "2" ] \
        || abort "SillyTavern backup: the copy's chats are not under its own name"
    ctr "grep -q diverged '${chat1}'" || abort "SillyTavern backup: copy mode touched the original's chat"
    _py "
import json; s = json.load(open('${D}/settings.json'))
assert s['tag_map']['${k}_restored.png'] == ['tag-hero', 'tag-melee']
assert any(e['name'] == '${k}_restored' for e in s['world_info_settings']['world_info']['charLore'])
assert any(e['name'] == '${k}_restored' for e in s['extension_settings']['note']['chara'])
p = s['power_user']; new = [a for a in p['personas'] if a.endswith('_restored.png')]
assert len(new) == 1 and p['personas'][new[0]] == 'Mage' and p['persona_descriptions'][new[0]]['description'] == 'A mage persona.'
assert p['persona_descriptions']['${mage}']['description'] == 'changed'
assert p['default_persona'] == '${mage}'
g = json.load(open('${D}/groups/${group}_restored.json'))
assert g['id'] == '${group}_restored' and g['members'][0] == '${k}_restored.png', g
assert g['chats'] == ['Test Party - camp_${group}_restored'], g['chats']
import os; assert os.path.isfile('${D}/group chats/' + g['chats'][0] + '.jsonl')
assert 'diverged' in open('${D}/group chats/Test Party - camp.jsonl').read()
print('ok')" | grep -q ok || abort "SillyTavern backup: copy mode did not write proper copies"
    report=$(_restore "${WORK}/full" copy "characters	${knight}" "personas	${mage}" "groups	${group}")
    [ "$(printf '%s\n' "$report" | grep -c 'already restored as')" = "3" ] \
        || abort "SillyTavern backup: a second copy restore made more copies: ${report}"
    [ "$(ctr "ls '${D}/characters' | grep -c '_restored.*png'")" = "1" ] \
        || abort "SillyTavern backup: a second copy restore made a second copy"
    pass "Copy: character, persona and group come back next to the changed originals; doing it again adds nothing"

    # --- a tag recreated under another id is reused, not duplicated ---
    _py "
import json; p = '${D}/settings.json'; s = json.load(open(p))
for t in s['tags']:
    if t['id'] == 'tag-hero': t['id'] = 'tag-hero-new'
for k, v in s['tag_map'].items(): s['tag_map'][k] = ['tag-hero-new' if x == 'tag-hero' else x for x in v]
del s['tag_map']['${witch}']
json.dump(s, open(p, 'w'))"
    _restore "${WORK}/full" merge "characters	${witch}" > /dev/null
    _py "
import json; s = json.load(open('${D}/settings.json'))
assert [t['name'] for t in s['tags']].count('Hero') == 1, s['tags']
assert s['tag_map']['${witch}'] == ['tag-hero-new'], s['tag_map']['${witch}']
print('ok')" | grep -q ok || abort "SillyTavern backup: a tag with the same name was duplicated"
    pass "A tag recreated under a new id is reused instead of duplicated"

    # --- an extension is replaced as a whole ---
    ctr "echo stale > '${D}/extensions/SillyTavern-TestExt/stale.js' && echo '// changed' > '${D}/extensions/SillyTavern-TestExt/index.js'"
    _restore "${WORK}/full" overwrite "extensions	user:SillyTavern-TestExt" > /dev/null
    container_file_exists "${D}/extensions/SillyTavern-TestExt/stale.js" \
        && abort "SillyTavern backup: an overwritten extension still has a file its backup does not"
    [ "$(ctr "cat '${D}/extensions/SillyTavern-TestExt/index.js'")" = "// test" ] \
        || abort "SillyTavern backup: the extension was not restored"
    pass "Overwrite replaces an extension as a whole (no mix of two versions)"

    # --- one persona into a fresh install, its lorebook pulled in on request, then app settings ---
    _fresh_install
    report=$(_restore "${WORK}/mage" skip "personas	${mage}")
    printf '%s\n' "$report" | grep -q "^NEEDS	personas	Mage	world 'PersonaLore' is missing" \
        || abort "SillyTavern backup: the missing persona lorebook was not reported (${report})"
    _py "
import json; s = json.load(open('${D}/settings.json')); p = s['power_user']
assert p['personas'] == {'${mage}': 'Mage'}, p['personas']
assert p['persona_descriptions']['${mage}']['connections'][0]['id'] == '${knight}'
print('ok')" | grep -q ok || abort "SillyTavern backup: the persona was not restored on its own"
    container_file_exists "${D}/User Avatars/${mage}" || abort "SillyTavern backup: the persona's avatar is missing"
    container_file_exists "${D}/characters/${knight}" \
        && abort "SillyTavern backup: restoring one persona brought a character along"
    report=$(printf 'personas\t%s\n' "$mage" | podman exec -i rocm python3 "$TOOL" restore "$APP_DIR" "$ST_USER" \
             "${WORK}/full" - --conflict merge --with-deps 2>&1 | tr -d '\r' || true)
    container_file_exists "${D}/worlds/PersonaLore.json" \
        || abort "SillyTavern backup: --with-deps did not bring the persona's lorebook from the backup"
    pass "One persona restores on its own and reports its missing lorebook; --with-deps brings it"

    ctr "python3 -c \"import json; p='${D}/settings.json'; s=json.load(open(p)); s['max_context']=999; json.dump(s, open(p,'w'))\""
    _restore "${WORK}/full" merge "settings	settings" > /dev/null
    [ "$(_py "import json; print(json.load(open('${D}/settings.json'))['max_context'])")" = "999" ] \
        || abort "SillyTavern backup: merging app settings replaced a value that was set"
    _restore "${WORK}/full" overwrite "settings	settings" > /dev/null
    _py "
import json; s = json.load(open('${D}/settings.json'))
assert s['max_context'] == 12345, s['max_context']
assert s['power_user']['personas'] == {'${mage}': 'Mage'}, s['power_user']['personas']
assert s['extension_settings']['testExt']['level'] == 3
print('ok')" | grep -q ok || abort "SillyTavern backup: restoring app settings replaced the personas already there"
    ctr "ls '${D}/backups/' | grep -q before_restore_" \
        || abort "SillyTavern backup: no copy of settings.json was kept before the restore"
    pass "App settings: merge keeps values set here, overwrite brings the backup's back and keeps personas"

    _fresh_install
    pass "SillyTavern reinstalled clean"
    info "Test sillytavern_backup DONE"
}

main() { test_sillytavern_backup; }
main "$@"
