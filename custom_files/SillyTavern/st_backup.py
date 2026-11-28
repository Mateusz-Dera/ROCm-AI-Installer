#!/usr/bin/env python3
"""Object-level backup and restore for SillyTavern.

SillyTavern keeps an object in several places: a persona is an image in "User Avatars" plus its name,
description, lorebook and links inside settings.json; a character is a card plus chats, sprites,
images and its tags, extra lorebooks, author's note and Data Bank files inside settings.json.
This tool packs each object together with its share of settings.json and puts it back by merging,
so restoring one character or persona leaves everything else in place.

  st_backup.py users   ST_ROOT
  st_backup.py running ST_ROOT                            -> pid of a SillyTavern server of this installation
  st_backup.py list    ST_ROOT USER                       -> category<TAB>id<TAB>label<TAB>ON|OFF
  st_backup.py backup  ST_ROOT USER DEST SELECTION [--with-deps]
  st_backup.py contents SNAPSHOT [ST_ROOT USER]           -> like list; label says when it already exists
  st_backup.py restore ST_ROOT USER SNAPSHOT SELECTION --conflict skip|merge|overwrite|copy [--with-deps] [--force]

SELECTION is a file with one "category<TAB>id" per line ("-" reads stdin).
SillyTavern must not be running during a restore: it rewrites settings.json from memory.
"""
import base64
import copy
import datetime
import hashlib
import json
import os
import re
import shutil
import struct
import sys

FORMAT = 1

CATEGORIES = [
    ("characters", "Characters"),
    ("personas", "Personas"),
    ("groups", "Groups"),
    ("worlds", "Lorebooks"),
    ("presets", "Presets, themes and workflows"),
    ("backgrounds", "Backgrounds"),
    ("extensions", "Extensions"),
    ("databank", "Data Bank (global files)"),
    ("settings", "App settings"),
    ("secrets", "API keys (secrets.json)"),
    ("config", "Server config (config.yaml)"),
]
CATEGORY_IDS = [c for c, _ in CATEGORIES]

PRESET_DIRS = ["TextGen Settings", "OpenAI Settings", "KoboldAI Settings", "NovelAI Settings", "instruct",
               "context", "sysprompt", "reasoning", "QuickReplies", "themes", "movingUI", "user/workflows"]

# Parts of settings.json that belong to objects; "App settings" leaves them out and keeps the current ones
ENTITY_PATHS = [
    ("power_user", "personas"),
    ("power_user", "persona_descriptions"),
    ("power_user", "default_persona"),
    ("tag_map",),
    ("world_info_settings", "world_info", "charLore"),
    ("extension_settings", "note", "chara"),
    ("extension_settings", "character_attachments"),
    ("extension_settings", "attachments"),
    ("extension_settings", "expressionOverrides"),
]

CORE_EXTENSION_KEYS = {
    "apiUrl", "apiKey", "autoConnect", "disabledExtensions", "expressionOverrides", "memory", "note", "caption",
    "expressions", "dice", "regex", "regex_presets", "character_allowed_regex", "preset_allowed_regex", "tts", "sd",
    "chromadb", "translate", "objective", "quickReply", "quickReplyV2", "randomizer", "speech_recognition", "rvc",
    "cfg", "attachments", "character_attachments", "disabled_attachments", "gallery", "vectors", "variables",
    "connectionManager", "assets", "tokenizer", "notebook", "token_counter", "hypebot", "idle", "audio", "silence",
}

REF_PATTERN = re.compile(r"user/(?:files|images)/[^\"'\\)\s]+")


# ---------------------------------------------------------------- helpers

def die(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def read_json(path, default=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def write_json(path, data, indent=4):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=indent, ensure_ascii=False)
    os.replace(tmp, path)


def safe_name(s):
    return re.sub(r"[^A-Za-z0-9._ -]", "_", s).strip(" .")[:96] or "_"


def stem(filename):
    return os.path.splitext(filename)[0]


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def get_path(obj, path):
    for key in path:
        if not isinstance(obj, dict) or key not in obj:
            return None
        obj = obj[key]
    return obj


def set_path(obj, path, value):
    for key in path[:-1]:
        if not isinstance(obj.get(key), dict):
            obj[key] = {}
        obj = obj[key]
    obj[path[-1]] = value


def del_path(obj, path):
    for key in path[:-1]:
        if not isinstance(obj, dict) or key not in obj:
            return
        obj = obj[key]
    if isinstance(obj, dict):
        obj.pop(path[-1], None)


def card_data(png_path):
    """The character card JSON embedded in a PNG (ccv3 preferred, else chara)."""
    try:
        with open(png_path, "rb") as f:
            b = f.read()
    except OSError:
        return None
    found, i = {}, 8
    while i + 8 <= len(b):
        n = struct.unpack(">I", b[i:i + 4])[0]
        t = b[i + 4:i + 8]
        if t == b"tEXt":
            k, _, v = b[i + 8:i + 8 + n].partition(b"\0")
            if k in (b"ccv3", b"chara"):
                try:
                    found[k] = json.loads(base64.b64decode(v))
                except ValueError:
                    pass
        i += 12 + n
    return found.get(b"ccv3") or found.get(b"chara")


def card_name(card, fallback):
    if not card:
        return fallback
    return (card.get("data") or {}).get("name") or card.get("name") or fallback


def card_world(card):
    if not card:
        return None
    return ((card.get("data") or {}).get("extensions") or {}).get("world") or None


class Store:
    def __init__(self, root, user):
        self.root = os.path.abspath(root)
        self.user = user
        self.data = os.path.join(self.root, "data", user)
        if not os.path.isdir(self.data):
            die(f"no SillyTavern user directory {self.data}")
        self.settings_path = os.path.join(self.data, "settings.json")
        self.settings = read_json(self.settings_path, {}) or {}
        self.stats_path = os.path.join(self.data, "stats.json")
        self._defaults = None

    def p(self, *parts):
        return os.path.join(self.data, *parts)

    def defaults(self):
        """Hashes of the files SillyTavern ships, so untouched defaults are not offered by default."""
        if self._defaults is None:
            self._defaults = set()
            base = os.path.join(self.root, "default", "content")
            for dirpath, _, files in os.walk(base):
                for f in files:
                    try:
                        self._defaults.add(sha256(os.path.join(dirpath, f)))
                    except OSError:
                        pass
        return self._defaults

    def is_default(self, path):
        try:
            return sha256(path) in self.defaults()
        except OSError:
            return False

    # ------------------------------------------------ objects

    def characters(self):
        d = self.p("characters")
        if not os.path.isdir(d):
            return []
        return sorted(f for f in os.listdir(d) if f.lower().endswith(".png") and os.path.isfile(os.path.join(d, f)))

    def personas(self):
        pu = self.settings.get("power_user") or {}
        ids = set((pu.get("personas") or {}).keys())
        d = self.p("User Avatars")
        if os.path.isdir(d):
            ids |= {f for f in os.listdir(d) if os.path.isfile(os.path.join(d, f)) and f != "user-default.png"}
        return sorted(ids)

    def groups(self):
        d = self.p("groups")
        if not os.path.isdir(d):
            return []
        return sorted(stem(f) for f in os.listdir(d) if f.endswith(".json"))

    def worlds(self):
        d = self.p("worlds")
        if not os.path.isdir(d):
            return []
        return sorted(stem(f) for f in os.listdir(d) if f.endswith(".json"))

    def presets(self):
        out = []
        for sub in PRESET_DIRS:
            d = self.p(sub)
            if not os.path.isdir(d):
                continue
            for f in sorted(os.listdir(d)):
                full = os.path.join(d, f)
                if os.path.isfile(full) and not f.startswith("."):
                    out.append(f"{sub}/{f}")
        return out

    def backgrounds(self):
        d = self.p("backgrounds")
        if not os.path.isdir(d):
            return []
        return sorted(f for f in os.listdir(d) if os.path.isfile(os.path.join(d, f)))

    def extensions(self):
        out = []
        for scope, d in (("user", self.p("extensions")),
                         ("global", os.path.join(self.root, "public", "scripts", "extensions", "third-party"))):
            if os.path.isdir(d):
                out += [f"{scope}:{e}" for e in sorted(os.listdir(d))
                        if os.path.isdir(os.path.join(d, e)) and not e.startswith(".")]
        return out

    def extension_dir(self, ext_id):
        scope, name = ext_id.split(":", 1)
        if scope == "global":
            return os.path.join(self.root, "public", "scripts", "extensions", "third-party", name)
        return self.p("extensions", name)

    def extension_keys(self, ext_id):
        """extension_settings keys that look like they belong to this extension."""
        name = ext_id.split(":", 1)[1]
        norm = lambda s: re.sub(r"[^a-z0-9]", "", s.lower())
        target = norm(name.removeprefix("SillyTavern-").removeprefix("st-"))
        keys = []
        for k in (self.settings.get("extension_settings") or {}):
            if k in CORE_EXTENSION_KEYS:
                continue
            nk = norm(k)
            if nk and target and (nk == target or nk in target or target in nk):
                keys.append(k)
        return keys

    def label(self, cat, oid):
        if cat == "characters":
            name = card_name(card_data(self.p("characters", oid)), stem(oid))
            return name if name == stem(oid) else f"{name}  [{oid}]"
        if cat == "personas":
            name = ((self.settings.get("power_user") or {}).get("personas") or {}).get(oid)
            return f"{name or '(no name)'}  [{oid}]"
        if cat == "groups":
            g = read_json(self.p("groups", oid + ".json"), {}) or {}
            return f"{g.get('name', oid)}  ({len(g.get('members', []))} members)"
        return oid

    def listing(self):
        """category -> [(id, label, on)]"""
        out = {}
        for c in self.characters():
            out.setdefault("characters", []).append((c, self.label("characters", c), True))
        for pid in self.personas():
            out.setdefault("personas", []).append((pid, self.label("personas", pid), True))
        for g in self.groups():
            out.setdefault("groups", []).append((g, self.label("groups", g), True))
        for w in self.worlds():
            out.setdefault("worlds", []).append((w, w, True))
        for pr in self.presets():
            default = self.is_default(self.p(*pr.split("/")))
            out.setdefault("presets", []).append((pr, pr + ("  (unchanged default)" if default else ""), not default))
        for bg in self.backgrounds():
            default = self.is_default(self.p("backgrounds", bg))
            out.setdefault("backgrounds", []).append((bg, bg + ("  (default)" if default else ""), not default))
        for e in self.extensions():
            keys = self.extension_keys(e)
            out.setdefault("extensions", []).append(
                (e, e + (f"  (settings: {', '.join(keys)})" if keys else "  (no settings found)"), True))
        if get_path(self.settings, ("extension_settings", "attachments")):
            out["databank"] = [("global", f"{len(self.settings['extension_settings']['attachments'])} files", True)]
        if self.settings:
            out["settings"] = [("settings", "settings.json without personas, tags and per-character data", True)]
        if os.path.isfile(self.p("secrets.json")):
            out["secrets"] = [("secrets", "API keys - sensitive", False)]
        if os.path.isfile(os.path.join(self.root, "config.yaml")):
            out["config"] = [("config.yaml", "server config (listen, auth, ...)", True)]
        return out


# ---------------------------------------------------------------- what an object consists of
# An item is: files (paths relative to the user directory, or "@root/..." relative to the ST root) and
# fragment operations on settings.json / stats.json:
#   {"file": "settings"|"stats", "op": "set", "path": [...], "value": v}
#   {"file": ..., "op": "upsert", "path": [...], "key": "name", "value": {...}}     (list entry matched by key)
#   {"file": ..., "op": "add", "path": [...], "value": v}                           (list membership)

def files_under(store, rel):
    full = store.p(*rel.split("/"))
    if os.path.isfile(full):
        return [rel]
    out = []
    for dirpath, _, files in os.walk(full):
        for f in files:
            out.append(os.path.relpath(os.path.join(dirpath, f), store.data).replace(os.sep, "/"))
    return sorted(out)


def referenced_files(store, rels):
    """user/files and user/images paths mentioned inside the given text files (chats, groups)."""
    refs = set()
    for rel in rels:
        if not rel.endswith((".jsonl", ".json")):
            continue
        try:
            with open(store.p(*rel.split("/")), encoding="utf-8", errors="replace") as f:
                text = f.read()
        except OSError:
            continue
        for m in REF_PATTERN.findall(text):
            m = m.rstrip(".,;")
            if os.path.isfile(store.p(*m.split("/"))):
                refs.add(m)
    return refs


def character_item(store, avatar):
    s = store.settings
    card = card_data(store.p("characters", avatar))
    name = card_name(card, stem(avatar))
    key = stem(avatar)
    files = [f"characters/{avatar}"]
    files += files_under(store, f"chats/{key}")
    sprite_dir = name
    for o in get_path(s, ("extension_settings", "expressionOverrides")) or []:
        if o.get("name") in (key, avatar) and o.get("path"):
            sprite_dir = o["path"]
    if os.path.isdir(store.p("characters", sprite_dir)):
        files += files_under(store, f"characters/{sprite_dir}")
    if os.path.isdir(store.p("user", "images", name)):
        files += files_under(store, f"user/images/{name}")
    ops = []
    tag_ids = (s.get("tag_map") or {}).get(avatar)
    if tag_ids is not None:
        ops.append({"file": "settings", "op": "set", "path": ["tag_map", avatar], "value": tag_ids})
        for t in s.get("tags") or []:
            if t.get("id") in tag_ids:
                ops.append({"file": "settings", "op": "upsert", "path": ["tags"], "key": "id", "value": t})
    extra_books = []
    for e in get_path(s, ("world_info_settings", "world_info", "charLore")) or []:
        if e.get("name") in (key, avatar):
            ops.append({"file": "settings", "op": "upsert", "path": ["world_info_settings", "world_info", "charLore"],
                        "key": "name", "value": e})
            extra_books += e.get("extraBooks") or []
    for e in get_path(s, ("extension_settings", "note", "chara")) or []:
        if e.get("name") in (key, avatar):
            ops.append({"file": "settings", "op": "upsert", "path": ["extension_settings", "note", "chara"],
                        "key": "name", "value": e})
    for e in get_path(s, ("extension_settings", "expressionOverrides")) or []:
        if e.get("name") in (key, avatar):
            ops.append({"file": "settings", "op": "upsert", "path": ["extension_settings", "expressionOverrides"],
                        "key": "name", "value": e})
    att = get_path(s, ("extension_settings", "character_attachments", avatar))
    if att is not None:
        ops.append({"file": "settings", "op": "set", "path": ["extension_settings", "character_attachments", avatar],
                    "value": att})
        for a in att:
            url = (a.get("url") or "").lstrip("/")
            if url and os.path.isfile(store.p(*url.split("/"))):
                files.append(url)
    stats = (read_json(store.stats_path, {}) or {}).get(avatar)
    if stats is not None:
        ops.append({"file": "stats", "op": "set", "path": [avatar], "value": stats})
    files += sorted(referenced_files(store, files) - set(files))
    deps = set()
    if card_world(card):
        deps.add(("worlds", card_world(card)))
    deps |= {("worlds", b) for b in extra_books}
    for rel in files:
        if rel.startswith("chats/") and rel.endswith(".jsonl"):
            w = chat_world(store.p(*rel.split("/")))
            if w:
                deps.add(("worlds", w))
    return {"name": name, "files": files, "ops": ops, "deps": sorted(deps)}


def chat_world(path):
    try:
        with open(path, encoding="utf-8") as f:
            head = json.loads(f.readline() or "{}")
    except (OSError, ValueError):
        return None
    return (head.get("chat_metadata") or {}).get("world_info") or None


def persona_item(store, pid):
    pu = store.settings.get("power_user") or {}
    files = [f"User Avatars/{pid}"] if os.path.isfile(store.p("User Avatars", pid)) else []
    ops = []
    if pid in (pu.get("personas") or {}):
        ops.append({"file": "settings", "op": "set", "path": ["power_user", "personas", pid],
                    "value": pu["personas"][pid]})
    desc = (pu.get("persona_descriptions") or {}).get(pid)
    if desc is not None:
        ops.append({"file": "settings", "op": "set", "path": ["power_user", "persona_descriptions", pid],
                    "value": desc})
    if pu.get("default_persona") == pid:
        ops.append({"file": "settings", "op": "set", "path": ["power_user", "default_persona"], "value": pid,
                    "only_if_empty": True})
    deps = []
    if desc and desc.get("lorebook"):
        deps.append(("worlds", desc["lorebook"]))
    return {"name": (pu.get("personas") or {}).get(pid, pid), "files": files, "ops": ops, "deps": deps}


def group_item(store, gid):
    g = read_json(store.p("groups", gid + ".json"), {}) or {}
    files = [f"groups/{gid}.json"]
    for chat in g.get("chats") or []:
        rel = f"group chats/{chat}.jsonl"
        if os.path.isfile(store.p(*rel.split("/"))):
            files.append(rel)
    files += sorted(referenced_files(store, files) - set(files))
    ops = []
    tag_ids = (store.settings.get("tag_map") or {}).get(gid)
    if tag_ids is not None:
        ops.append({"file": "settings", "op": "set", "path": ["tag_map", gid], "value": tag_ids})
        for t in store.settings.get("tags") or []:
            if t.get("id") in tag_ids:
                ops.append({"file": "settings", "op": "upsert", "path": ["tags"], "key": "id", "value": t})
    deps = [("characters", m) for m in g.get("members") or [] if os.path.isfile(store.p("characters", m))]
    for rel in files:
        if rel.startswith("group chats/"):
            w = chat_world(store.p(*rel.split("/")))
            if w:
                deps.append(("worlds", w))
    return {"name": g.get("name", gid), "files": files, "ops": ops, "deps": deps}


def world_item(store, name):
    ops = []
    if name in (get_path(store.settings, ("world_info_settings", "world_info", "globalSelect")) or []):
        ops.append({"file": "settings", "op": "add", "path": ["world_info_settings", "world_info", "globalSelect"],
                    "value": name})
    return {"name": name, "files": [f"worlds/{name}.json"], "ops": ops, "deps": []}


def extension_item(store, ext_id):
    d = store.extension_dir(ext_id)
    files = []
    for dirpath, dirnames, fs in os.walk(d):
        for f in fs:
            rel = os.path.relpath(os.path.join(dirpath, f), store.root if ext_id.startswith("global:") else store.data)
            files.append(("@root/" if ext_id.startswith("global:") else "") + rel.replace(os.sep, "/"))
    ops = [{"file": "settings", "op": "set", "path": ["extension_settings", k],
            "value": store.settings["extension_settings"][k]} for k in store.extension_keys(ext_id)]
    return {"name": ext_id, "files": sorted(files), "ops": ops, "deps": []}


def databank_item(store):
    att = get_path(store.settings, ("extension_settings", "attachments")) or []
    files = []
    for a in att:
        url = (a.get("url") or "").lstrip("/")
        if url and os.path.isfile(store.p(*url.split("/"))):
            files.append(url)
    ops = [{"file": "settings", "op": "upsert", "path": ["extension_settings", "attachments"], "key": "url",
            "value": a} for a in att]
    return {"name": "Data Bank", "files": files, "ops": ops, "deps": []}


def settings_item(store):
    s = copy.deepcopy(store.settings)
    for path in ENTITY_PATHS:
        del_path(s, path)
    return {"name": "App settings", "files": [], "ops": [], "deps": [], "settings": s}


def build_item(store, cat, oid):
    if cat == "characters":
        return character_item(store, oid)
    if cat == "personas":
        return persona_item(store, oid)
    if cat == "groups":
        return group_item(store, oid)
    if cat == "worlds":
        return world_item(store, oid)
    if cat == "presets":
        return {"name": oid, "files": [oid], "ops": [], "deps": []}
    if cat == "backgrounds":
        return {"name": oid, "files": [f"backgrounds/{oid}"], "ops": [], "deps": []}
    if cat == "extensions":
        return extension_item(store, oid)
    if cat == "databank":
        return databank_item(store)
    if cat == "settings":
        return settings_item(store)
    if cat == "secrets":
        return {"name": "API keys", "files": ["secrets.json"], "ops": [], "deps": []}
    if cat == "config":
        return {"name": "config.yaml", "files": ["@root/config.yaml"], "ops": [], "deps": []}
    die(f"unknown category {cat}")


def exists(store, cat, oid):
    if cat == "characters":
        return os.path.isfile(store.p("characters", oid))
    if cat == "personas":
        return oid in ((store.settings.get("power_user") or {}).get("personas") or {}) \
            or os.path.isfile(store.p("User Avatars", oid))
    if cat == "groups":
        return os.path.isfile(store.p("groups", oid + ".json"))
    if cat == "worlds":
        return os.path.isfile(store.p("worlds", oid + ".json"))
    if cat == "presets":
        return os.path.isfile(store.p(*oid.split("/")))
    if cat == "backgrounds":
        return os.path.isfile(store.p("backgrounds", oid))
    if cat == "extensions":
        return os.path.isdir(store.extension_dir(oid))
    if cat == "secrets":
        return os.path.isfile(store.p("secrets.json"))
    if cat == "config":
        return os.path.isfile(os.path.join(store.root, "config.yaml"))
    return False


# ---------------------------------------------------------------- selection

def read_selection(path):
    text = sys.stdin.read() if path == "-" else open(path, encoding="utf-8").read()
    sel = []
    for line in text.splitlines():
        line = line.rstrip("\r")
        if not line.strip():
            continue
        cat, _, oid = line.partition("\t")
        if cat not in CATEGORY_IDS or not oid:
            die(f"bad selection line: {line!r}")
        sel.append((cat, oid))
    return sel


def item_dir(snapshot, cat, oid):
    return os.path.join(snapshot, cat, safe_name(oid) + "-" + hashlib.sha1(oid.encode()).hexdigest()[:8])


# ---------------------------------------------------------------- backup

def cmd_backup(root, user, dest, selection, with_deps):
    store = Store(root, user)
    todo = list(dict.fromkeys(read_selection(selection)))
    done, missing = [], []
    seen = set()
    while todo:
        cat, oid = todo.pop(0)
        if (cat, oid) in seen:
            continue
        seen.add((cat, oid))
        if cat not in ("databank", "settings") and not exists(store, cat, oid):
            missing.append((cat, oid))
            continue
        item = build_item(store, cat, oid)
        d = item_dir(dest, cat, oid)
        os.makedirs(d, exist_ok=True)
        for rel in item["files"]:
            src = os.path.join(root, rel[6:]) if rel.startswith("@root/") else store.p(*rel.split("/"))
            dst = os.path.join(d, "files", rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
        meta = {"category": cat, "id": oid, "name": item["name"], "files": item["files"],
                "deps": [list(x) for x in item["deps"]]}
        write_json(os.path.join(d, "item.json"), meta)
        write_json(os.path.join(d, "fragment.json"), item["ops"])
        if "settings" in item:
            write_json(os.path.join(d, "settings.json"), item["settings"])
        done.append((cat, oid, item["name"], len(item["files"])))
        if with_deps:
            todo += [tuple(x) for x in item["deps"] if tuple(x) not in seen]
    version = (read_json(os.path.join(root, "package.json"), {}) or {}).get("version", "?")
    write_json(os.path.join(dest, "manifest.json"), {
        "format": FORMAT, "application": "SillyTavern", "sillytavern_version": version, "user": user,
        "created": datetime.datetime.now().isoformat(timespec="seconds"),
        "items": [{"category": c, "id": i, "name": n} for c, i, n, _ in done],
    })
    for c, i, n, nf in done:
        print(f"OK\t{c}\t{n}\t{nf} files")
    for c, i in missing:
        print(f"MISSING\t{c}\t{i}")


# ---------------------------------------------------------------- restore
#
# Modes, for an object that is already there:
#   skip       leave it alone
#   merge      add what the backup has and the installation lacks (deleted chats, lost tags, ...); keep the rest
#   overwrite  put the backup's version back; whatever is replaced is moved aside first
#   copy       characters, personas and groups are written as a copy next to the original; other objects merge
# An object that already holds everything the backup has is reported UNCHANGED in every mode, so running the
# same restore twice changes nothing - including copy mode, which recognises a copy it made before.
# Every file that is replaced, and settings.json/stats.json, are first saved under backups/before_restore_<time>/.

MODES = ("skip", "merge", "overwrite", "copy")
COPYABLE = ("characters", "personas", "groups")


def load_snapshot(snapshot):
    m = read_json(os.path.join(snapshot, "manifest.json"))
    if not m or m.get("format") != FORMAT or m.get("application") != "SillyTavern":
        die(f"{snapshot} is not a backup made by this tool (the old folder-copy backups are not supported)")
    return m


def version_tuple(v):
    return tuple(int(x) for x in re.findall(r"\d+", str(v))[:3]) or (0,)


def st_running(root):
    """A SillyTavern server whose working directory is this installation."""
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            cmd = open(f"/proc/{pid}/cmdline", "rb").read().split(b"\0")
            cwd = os.readlink(f"/proc/{pid}/cwd")
        except OSError:
            continue
        if any(c.endswith(b"server.js") for c in cmd) and os.path.realpath(cwd) == os.path.realpath(root):
            return int(pid)
    return None


def snapshot_item(snapshot, cat, oid):
    d = item_dir(snapshot, cat, oid)
    meta = read_json(os.path.join(d, "item.json"))
    if not meta:
        return None
    return {"dir": d, "meta": meta, "ops": read_json(os.path.join(d, "fragment.json"), []) or [],
            "settings": read_json(os.path.join(d, "settings.json")) if cat == "settings" else None}


def cmd_contents(snapshot, root=None, user=None):
    m = load_snapshot(snapshot)
    store = Store(root, user) if root else None
    for it in m["items"]:
        cat, oid = it["category"], it["id"]
        label = it["name"] if cat not in ("personas", "characters") or it["name"] == stem(oid) \
            else f"{it['name']}  [{oid}]"
        if store and cat not in ("settings", "databank"):
            si = snapshot_item(snapshot, cat, oid)
            if si and exists(store, cat, oid):
                label += "  (unchanged)" if not differences(store, store.settings, si, {}, oid) else "  (exists, differs)"
        print(f"{cat}\t{oid}\t{label}\tON")


def op_satisfied(target, op):
    cur = get_path(target, op["path"])
    if op["op"] == "set":
        return cur == op["value"] or (op.get("only_if_empty") and bool(cur))
    if op["op"] == "upsert":
        return isinstance(cur, list) and op["value"] in cur
    if op["op"] == "add":
        return isinstance(cur, list) and op["value"] in cur
    return False


def apply_ops(target, ops, overwrite):
    for op in ops:
        path = op["path"]
        if op["op"] == "set":
            cur = get_path(target, path)
            if op.get("only_if_empty") and cur:
                continue
            if cur is not None and not overwrite:
                continue
            set_path(target, path, copy.deepcopy(op["value"]))
        elif op["op"] in ("upsert", "add"):
            lst = get_path(target, path)
            if not isinstance(lst, list):
                lst = []
                set_path(target, path, lst)
            if op["op"] == "add":
                if op["value"] not in lst:
                    lst.append(op["value"])
                continue
            key = op["key"]
            idx = next((i for i, e in enumerate(lst) if isinstance(e, dict) and e.get(key) == op["value"].get(key)), None)
            if idx is None:
                lst.append(copy.deepcopy(op["value"]))
            elif overwrite:
                lst[idx] = copy.deepcopy(op["value"])


def map_rel(rel, mapping):
    for a, b in mapping.items():
        if a.endswith("/") and rel.startswith(a):
            return b + rel[len(a):]
        if rel == a:
            return b
    return rel


def target_path(store, rel):
    return os.path.join(store.root, rel[6:]) if rel.startswith("@root/") else store.p(*rel.split("/"))


def group_json(g, new_id, mapping, copies):
    """The group file as it is written: a copy gets its own id and chat names, copied members are swapped in."""
    g = copy.deepcopy(g)
    if new_id:
        g["id"] = new_id
        chats = [stem(os.path.basename(map_rel(f"group chats/{c}.jsonl", mapping))) for c in g.get("chats", [])]
        if g.get("chat_id") in g.get("chats", []):
            g["chat_id"] = chats[g["chats"].index(g["chat_id"])]
        g["chats"] = chats
    for k in ("members", "disabled_members"):
        if k in g:
            g[k] = [copies.get(m, m) for m in g[k]]
    return g


def differences(store, settings, si, mapping, oid, rename=None, copies=None):
    """What the backup holds that the installation does not have the same way (files, settings entries)."""
    diff = []
    cat = si["meta"]["category"]
    if cat == "settings":
        cur = copy.deepcopy(settings)
        for path in ENTITY_PATHS:
            del_path(cur, path)
        return [] if cur == si["settings"] else ["settings.json"]
    for rel in si["meta"]["files"]:
        dst = target_path(store, map_rel(rel, mapping))
        src = os.path.join(si["dir"], "files", rel)
        if not os.path.isfile(dst):
            diff.append(rel)
        elif cat == "groups" and rel.startswith("groups/"):
            if read_json(dst) != group_json(read_json(src, {}), rename, mapping, copies or {}):
                diff.append(rel)
        elif sha256(dst) != sha256(src):
            diff.append(rel)
    ops = rename_ops(si["ops"], oid, rename) if rename else si["ops"]
    for op in ops:
        if op["file"] == "settings" and not op_satisfied(settings, op):
            diff.append("settings:" + "/".join(map(str, op["path"])))
    return diff


def copy_name(store, cat, oid, n):
    base, ext = (stem(oid), os.path.splitext(oid)[1]) if cat != "groups" else (oid, "")
    return f"{base}_restored{'' if n == 1 else n}{ext}"


def copy_mapping(cat, oid, new, si):
    if cat == "characters":
        return {f"characters/{oid}": f"characters/{new}", f"chats/{stem(oid)}/": f"chats/{stem(new)}/"}
    if cat == "personas":
        return {f"User Avatars/{oid}": f"User Avatars/{new}"}
    if cat == "groups":
        m = {f"groups/{oid}.json": f"groups/{new}.json"}
        for rel in si["meta"]["files"]:
            if rel.startswith("group chats/"):
                m[rel] = f"group chats/{stem(os.path.basename(rel))}_{new}.jsonl"
        return m
    return {}


def rename_ops(ops, old, new):
    """Fragment operations of a copy: keyed by the copy's id instead of the original's."""
    if not new:
        return ops
    old_key, new_key = stem(old), stem(new)
    out = []
    for op in copy.deepcopy(ops):
        op["path"] = [new if p == old else p for p in op["path"]]
        v = op.get("value")
        if op["op"] == "upsert" and isinstance(v, dict) and v.get(op["key"]) in (old, old_key):
            v[op["key"]] = new if v[op["key"]] == old else new_key
        if op["path"] == ["power_user", "default_persona"]:
            continue
        out.append(op)
    return out


def remap_tags(settings, ops):
    """A tag recreated under another id but with the same name is reused instead of duplicated."""
    by_id = {t.get("id") for t in settings.get("tags") or []}
    by_name = {t.get("name"): t.get("id") for t in settings.get("tags") or []}
    remap = {}
    for op in ops:
        if op["path"] == ["tags"] and op["op"] == "upsert":
            t = op["value"]
            if t.get("id") not in by_id and t.get("name") in by_name:
                remap[t["id"]] = by_name[t["name"]]
    if not remap:
        return ops
    out = []
    for op in copy.deepcopy(ops):
        if op["path"] == ["tags"] and op["value"].get("id") in remap:
            continue
        if op["path"][:1] == ["tag_map"] and isinstance(op.get("value"), list):
            op["value"] = [remap.get(t, t) for t in op["value"]]
        out.append(op)
    return out


class Restorer:
    def __init__(self, store, snapshot, mode):
        self.store, self.snapshot, self.mode = store, snapshot, mode
        self.settings = copy.deepcopy(store.settings)
        self.stats = read_json(store.stats_path, {}) or {}
        self.stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        self.aside = None
        self.copies = {}      # original id -> id of the copy, for groups restored with their members
        self.report = []

    def put_aside(self, path):
        """Keep what is about to be replaced."""
        if not os.path.exists(path):
            return
        if self.aside is None:      # one folder per restore run, created on first use
            base = self.store.p("backups", f"before_restore_{self.stamp}")
            self.aside, n = base, 2
            while os.path.exists(self.aside):
                self.aside, n = f"{base}-{n}", n + 1
        rel = os.path.relpath(path, self.store.data)
        if rel.startswith(".."):
            rel = os.path.join("_root", os.path.relpath(path, self.store.root))
        dest = os.path.join(self.aside, rel)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        if os.path.isdir(path):
            shutil.move(path, dest)
        else:
            shutil.copy2(path, dest)

    def write_files(self, si, mapping, overwrite):
        written = 0
        for rel in si["meta"]["files"]:
            src = os.path.join(si["dir"], "files", rel)
            dst = target_path(self.store, map_rel(rel, mapping))
            if os.path.isfile(dst):
                if sha256(dst) == sha256(src):
                    continue
                if not overwrite:
                    continue            # merge: what is here stays (a continued chat, a shared sprite)
                self.put_aside(dst)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
            written += 1
        return written

    def restore(self, cat, oid, si):
        name = si["meta"]["name"]
        present = cat in ("settings", "databank") or exists(self.store, cat, oid)
        mode = self.mode
        if mode == "copy" and cat not in COPYABLE:
            mode = "merge"

        if present and not differences(self.store, self.settings, si, {}, oid, copies=self.copies):
            return self.report.append(f"UNCHANGED\t{cat}\t{name}\talready the same as in the backup")

        new_id, mapping = None, {}
        if present and mode == "copy":
            n = 1
            while True:
                cand = copy_name(self.store, cat, oid, n)
                cand_map = copy_mapping(cat, oid, cand, si)
                if not exists(self.store, cat, cand):
                    new_id, mapping = cand, cand_map
                    break
                if not differences(self.store, self.settings, si, cand_map, oid, cand, self.copies):
                    self.copies[oid] = cand
                    return self.report.append(f"UNCHANGED\t{cat}\t{name}\talready restored as {cand}")
                n += 1
            self.copies[oid] = new_id
        elif present and mode == "skip":
            return self.report.append(f"SKIPPED\t{cat}\t{name}\texists and differs from the backup")

        overwrite = (not present) or mode in ("overwrite", "copy")

        if cat == "settings":
            return self.restore_settings(si, mode)
        if cat == "secrets" and present and mode == "merge":
            cur = read_json(self.store.p("secrets.json"), {}) or {}
            added = [k for k in (read_json(os.path.join(si["dir"], "files", "secrets.json"), {}) or {}) if k not in cur]
            if added:
                self.put_aside(self.store.p("secrets.json"))
                for k, v in read_json(os.path.join(si["dir"], "files", "secrets.json"), {}).items():
                    cur.setdefault(k, v)
                write_json(self.store.p("secrets.json"), cur)
            return self.report.append(f"OK\t{cat}\t{name}\tadded {len(added)} keys, kept the current ones")
        if cat == "config" and present and mode == "merge":
            return self.report.append(f"SKIPPED\t{cat}\t{name}\tconfig.yaml cannot be merged; use overwrite")
        if cat == "extensions" and present and mode == "overwrite":
            self.put_aside(self.store.extension_dir(oid))   # no mix of two versions of an extension

        written = self.write_files(si, mapping, overwrite)

        if cat == "groups":
            self.fix_group(oid, new_id, mapping)

        ops = rename_ops(si["ops"], oid, new_id) if new_id else si["ops"]
        ops = remap_tags(self.settings, ops)
        apply_ops(self.settings, [o for o in ops if o["file"] == "settings"], overwrite)
        apply_ops(self.stats, [o for o in ops if o["file"] == "stats"], False)

        how = {"merge": "merged", "overwrite": "replaced", "copy": f"copied as {new_id}"}.get(mode) if present \
            else "restored"
        self.report.append(f"OK\t{cat}\t{name}\t{how}, {written} files written")

    def fix_group(self, oid, new_id, mapping):
        gpath = self.store.p("groups", f"{new_id or oid}.json")
        g = read_json(gpath, {}) or {}
        fixed = group_json(g, new_id, mapping, self.copies)
        if fixed != g:
            write_json(gpath, fixed)

    def restore_settings(self, si, mode):
        new = copy.deepcopy(si["settings"])
        cur = self.settings
        if mode == "merge":
            def fill(dst, src):
                for k, v in src.items():
                    if k not in dst:
                        dst[k] = copy.deepcopy(v)
                    elif isinstance(dst[k], dict) and isinstance(v, dict):
                        fill(dst[k], v)
            fill(cur, new)
            return self.report.append("OK\tsettings\tApp settings\tadded the settings missing here, kept the rest")
        for path in ENTITY_PATHS:
            v = get_path(cur, path)
            if v is not None:
                set_path(new, path, v)
            else:
                del_path(new, path)
        ids = {t.get("id") for t in new.get("tags") or []}
        new["tags"] = (new.get("tags") or []) + [t for t in cur.get("tags") or [] if t.get("id") not in ids]
        self.settings = new
        self.report.append("OK\tsettings\tApp settings\treplaced; personas, tags and per-character data kept")

    def finish(self):
        if self.settings != self.store.settings:
            self.put_aside(self.store.settings_path)
            write_json(self.store.settings_path, self.settings)
        if self.stats != (read_json(self.store.stats_path, {}) or {}):
            self.put_aside(self.store.stats_path)
            write_json(self.store.stats_path, self.stats)
        if self.aside:
            self.report.append(f"ASIDE\t-\t-\treplaced files kept in {os.path.relpath(self.aside, self.store.data)}")


def initialize(root, user):
    """A fresh installation has no user data until SillyTavern first starts: start it once on a spare
    port, wait for the default user's files, stop it."""
    import signal
    import subprocess
    import time
    if user != "default-user":
        die(f"SillyTavern has no user '{user}'; create the account in SillyTavern first")
    print(f"INFO\t-\t-\tfirst start of SillyTavern to create its user data", flush=True)
    proc = subprocess.Popen(["bash", "start.sh", "--port", "18099", "--listen", "false"], cwd=root,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    target = os.path.join(root, "data", user, "settings.json")
    try:
        for _ in range(600):
            if os.path.isfile(target) and os.path.isfile(os.path.join(root, "data", user, "content.log")):
                time.sleep(3)   # let it finish copying the default content
                break
            if proc.poll() is not None:
                die("SillyTavern exited during its first start")
            time.sleep(1)
        else:
            die("SillyTavern did not create its user data within 10 minutes")
    finally:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
            proc.wait(timeout=30)
        except (OSError, subprocess.TimeoutExpired):
            os.killpg(proc.pid, signal.SIGKILL)


def cmd_restore(root, user, snapshot, selection, mode, with_deps=False, force=False):
    manifest = load_snapshot(snapshot)
    pid = st_running(root)
    if pid and not force:
        die(f"SillyTavern is running (pid {pid}); stop it first - it would overwrite settings.json")
    if not os.path.isfile(os.path.join(root, "data", user, "settings.json")):
        initialize(root, user)
    store = Store(root, user)
    current = (read_json(os.path.join(root, "package.json"), {}) or {}).get("version", "0")
    if version_tuple(manifest.get("sillytavern_version")) > version_tuple(current):
        print(f"WARNING\t-\t-\tthe backup comes from SillyTavern {manifest.get('sillytavern_version')}, "
              f"this is {current}")
    sel = list(dict.fromkeys(read_selection(selection)))
    if with_deps:
        i = 0
        while i < len(sel):
            si = snapshot_item(snapshot, *sel[i])
            for dcat, did in (si["meta"].get("deps", []) if si else []):
                if (dcat, did) not in sel and snapshot_item(snapshot, dcat, did):
                    sel.append((dcat, did))
            i += 1
    first = ["worlds", "characters", "personas", "groups"]
    order = {c: i for i, c in enumerate(first + [c for c in CATEGORY_IDS if c not in first and c != "settings"]
                                        + ["settings"])}
    r = Restorer(store, snapshot, mode)
    for cat, oid in sorted(sel, key=lambda x: order[x[0]]):
        si = snapshot_item(snapshot, cat, oid)
        if not si:
            r.report.append(f"MISSING\t{cat}\t{oid}\tnot in this backup")
            continue
        r.restore(cat, oid, si)
    r.finish()
    for cat, oid in sel:
        si = snapshot_item(snapshot, cat, oid)
        for dcat, did in (si["meta"].get("deps", []) if si else []):
            if not exists(store, dcat, did) and not (dcat == "characters" and did in r.copies.values()):
                r.report.append(f"NEEDS\t{cat}\t{si['meta']['name']}\t{dcat.rstrip('s')} '{did}' is missing")
    print("\n".join(r.report))


# ---------------------------------------------------------------- main

def main(argv):
    if len(argv) < 2:
        die(__doc__)
    cmd = argv[1]
    if cmd == "users" and len(argv) == 3:
        d = os.path.join(argv[2], "data")
        for u in sorted(os.listdir(d)) if os.path.isdir(d) else []:
            if not u.startswith("_") and os.path.isfile(os.path.join(d, u, "settings.json")):
                print(u)
    elif cmd == "list" and len(argv) == 4:
        store = Store(argv[2], argv[3])
        for cat, items in store.listing().items():
            for oid, label, on in items:
                print(f"{cat}\t{oid}\t{label}\t{'ON' if on else 'OFF'}")
    elif cmd == "running" and len(argv) == 3:
        pid = st_running(argv[2])
        if pid:
            print(pid)
    elif cmd == "categories":
        for c, label in CATEGORIES:
            print(f"{c}\t{label}")
    elif cmd == "backup" and len(argv) in (6, 7):
        cmd_backup(argv[2], argv[3], argv[4], argv[5], "--with-deps" in argv[6:])
    elif cmd == "contents" and len(argv) in (3, 5):
        cmd_contents(*argv[2:])
    elif cmd == "restore" and len(argv) >= 8 and argv[6] == "--conflict" and argv[7] in MODES:
        extra = argv[8:]
        if any(x not in ("--with-deps", "--force") for x in extra):
            die(__doc__)
        cmd_restore(argv[2], argv[3], argv[4], argv[5], argv[7], "--with-deps" in extra, "--force" in extra)
    else:
        die(__doc__)


if __name__ == "__main__":
    main(sys.argv)
