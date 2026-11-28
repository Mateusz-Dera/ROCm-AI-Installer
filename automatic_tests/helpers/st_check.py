#!/usr/bin/env python3
"""Fingerprints of SillyTavern objects, built the way st_backup.py sees them (files with their hashes
plus their share of settings.json), so a restore can be checked object by object.

  st_check.py fingerprint ST_BACKUP_PY ST_ROOT USER OUT.json
  st_check.py compare BEFORE.json AFTER.json          every object of BEFORE must be identical in AFTER
"""
import hashlib
import importlib.util
import json
import os
import sys


def load_tool(path):
    spec = importlib.util.spec_from_file_location("st_backup", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def fingerprint(tool_path, root, user, out):
    st = load_tool(tool_path)
    store = st.Store(root, user)
    result = {}
    for cat, items in store.listing().items():
        for oid, _, _ in items:
            item = st.build_item(store, cat, oid)
            files = {}
            for rel in item["files"]:
                path = os.path.join(root, rel[6:]) if rel.startswith("@root/") else store.p(*rel.split("/"))
                with open(path, "rb") as f:
                    files[rel] = hashlib.sha256(f.read()).hexdigest()
            ops = sorted(json.dumps(o, sort_keys=True, ensure_ascii=False) for o in item["ops"])
            entry = {"files": files, "ops": ops}
            if "settings" in item:
                entry["settings"] = hashlib.sha256(
                    json.dumps(item["settings"], sort_keys=True).encode()).hexdigest()
            result[f"{cat}/{oid}"] = entry
    with open(out, "w", encoding="utf-8") as f:
        json.dump(result, f, indent=1, ensure_ascii=False)
    print(len(result))


def compare(before_path, after_path):
    before = json.load(open(before_path, encoding="utf-8"))
    after = json.load(open(after_path, encoding="utf-8"))
    bad = 0
    for key, b in before.items():
        a = after.get(key)
        if a is None:
            print(f"MISSING {key}")
            bad += 1
            continue
        for rel in sorted(set(b["files"]) | set(a["files"])):
            if b["files"].get(rel) != a["files"].get(rel):
                print(f"FILE {key}: {rel} {'differs' if rel in a['files'] and rel in b['files'] else 'missing' if rel in b['files'] else 'extra'}")
                bad += 1
        for op in sorted(set(b["ops"]) ^ set(a["ops"])):
            print(f"SETTINGS {key}: {'lost' if op in b['ops'] else 'extra'} {op[:160]}")
            bad += 1
        if b.get("settings") != a.get("settings"):
            print(f"SETTINGS {key}: app settings differ")
            bad += 1
    print(f"{len(before)} objects compared, {bad} differences")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    if len(sys.argv) == 6 and sys.argv[1] == "fingerprint":
        fingerprint(*sys.argv[2:])
    elif len(sys.argv) == 4 and sys.argv[1] == "compare":
        compare(*sys.argv[2:])
    else:
        sys.exit(__doc__)
