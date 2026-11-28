#!/usr/bin/env python3
"""Fills a fresh SillyTavern with test objects through its own API, so every place an object can live
in is used: cards with bound and extra lorebooks, tags, author's notes, several chats and a chat
lorebook, sprites, gallery images, Data Bank files, two characters sharing a name, personas with a
lorebook and a character link, a group with a group chat, a global lorebook, a preset, a background
and an API key.

  st_seed.py URL USER PASSWORD
"""
import base64
import http.cookiejar
import json
import struct
import sys
import urllib.request
import uuid
import zlib

URL, USER, PASSWORD = sys.argv[1].rstrip("/"), sys.argv[2], sys.argv[3]
AUTH = "Basic " + base64.b64encode(f"{USER}:{PASSWORD}".encode()).decode()
jar = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
TOKEN = None


def png(rgb, size=48):
    raw = b"".join(b"\x00" + bytes(rgb) * size for _ in range(size))

    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def request(path, body=None, ctype="application/json", raw=False):
    headers = {"Authorization": AUTH}
    if TOKEN:
        headers["X-CSRF-Token"] = TOKEN
    data = None
    if body is not None:
        data = json.dumps(body).encode() if ctype == "application/json" else body
        headers["Content-Type"] = ctype
    req = urllib.request.Request(URL + path, data=data, headers=headers, method="POST" if body is not None else "GET")
    with opener.open(req, timeout=60) as r:
        out = r.read()
    if raw:
        return out.decode(errors="replace")
    try:
        return json.loads(out)
    except ValueError:
        return out.decode(errors="replace")


def multipart(path, fields, files):
    boundary = uuid.uuid4().hex
    parts = []
    for k, v in fields.items():
        parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
    for k, (fname, content, ctype) in files.items():
        parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"; filename="{fname}"\r\n'
                     f'Content-Type: {ctype}\r\n\r\n'.encode() + content + b"\r\n")
    parts.append(f"--{boundary}--\r\n".encode())
    return request(path, b"".join(parts), f"multipart/form-data; boundary={boundary}", raw=True)


def world(name, key):
    r = request("/api/worldinfo/edit", {"name": name, "data": {"entries": {"0": {
        "uid": 0, "key": [key], "keysecondary": [], "comment": name, "content": f"{name}: {key} lore.",
        "constant": False, "selective": True, "order": 100, "position": 0, "disable": False}}}})
    assert r.get("ok"), r


def character(name, colour, world_name=""):
    avatar = multipart("/api/characters/create", {
        "ch_name": name, "description": f"{name} description.", "first_mes": f"{name} greets you.",
        "personality": "test", "scenario": "backup test", "mes_example": "", "creator_notes": "seeded",
        "tags": "", "talkativeness": "0.5", "fav": "false", "world": world_name,
    }, {"avatar": ("a.png", png(colour), "image/png")}).strip()
    assert avatar.endswith(".png"), avatar
    return avatar


def chat(avatar, name, file_name, messages, metadata=None):
    lines = [{"user_name": "Mage", "character_name": name, "create_date": "2026-11-20",
              "chat_metadata": metadata or {}}]
    for who, text in messages:
        lines.append({"name": who, "is_user": who == "Mage", "mes": text, "send_date": "2026-11-20"})
    r = request("/api/chats/save", {"ch_name": name, "file_name": file_name, "avatar_url": avatar, "chat": lines})
    assert r.get("ok") or r.get("result") == "ok", r


def upload_file(name, text):
    r = request("/api/files/upload", {"name": name, "data": base64.b64encode(text.encode()).decode()})
    return r["path"]


def main():
    global TOKEN
    TOKEN = request("/csrf-token")["token"]

    for name, key in (("KnightLore", "sword"), ("ExtraLore", "tower"), ("ChatLore", "inn"),
                      ("PersonaLore", "staff"), ("GlobalLore", "moon"), ("UnusedLore", "nothing")):
        world(name, key)

    knight = character("Sir Test Knight", (200, 60, 60), "KnightLore")
    witch = character("Witch Ąłę", (60, 160, 60))
    bard = character("Bard", (200, 200, 60))
    twin_a = character("Twin", (90, 90, 90))
    twin_b = character("Twin", (150, 150, 150))
    assert twin_a != twin_b, "two characters with one name got the same file"

    chat(knight, "Sir Test Knight", "Knight - first", [("Sir Test Knight", "Hail."), ("Mage", "Hello.")])
    chat(knight, "Sir Test Knight", "Knight - second", [("Sir Test Knight", "Again?")],
         {"world_info": "ChatLore", "note_prompt": "chat note"})
    chat(bard, "Bard", "Bard - song", [("Bard", "La la.")])
    chat(twin_b, "Twin", "Twin B - talk", [("Twin", "I am the second twin.")])

    # Witch: sprites, a gallery image referenced from her chat, a Data Bank file of her own
    for label, colour in (("joy", (255, 220, 0)), ("anger", (255, 0, 0))):
        r = multipart("/api/sprites/upload", {"name": "Witch Ąłę", "label": label},
                      {"avatar": (f"{label}.png", png(colour), "image/png")})
        assert "count" in r or "ok" in r.lower() or r.strip().startswith("{"), r
    img = request("/api/images/upload", {"image": base64.b64encode(png((0, 0, 255))).decode(), "format": "png",
                                         "ch_name": "Witch Ąłę", "filename": "cauldron"})
    img_path = img["path"].lstrip("/")
    chat(witch, "Witch Ąłę", "Witch - brew", [("Witch Ąłę", f"Look: ![cauldron]({img_path})")])
    witch_file = upload_file("witch_recipes.txt", "eye of newt")
    global_file = upload_file("world_notes.txt", "the world is round")

    # Personas: avatars, then their share of settings.json
    mage_avatar = json.loads(multipart("/api/avatars/upload", {}, {"avatar": ("m.png", png((60, 60, 200)), "image/png")}))["path"]
    rogue_avatar = json.loads(multipart("/api/avatars/upload", {}, {"avatar": ("r.png", png((40, 40, 40)), "image/png")}))["path"]

    # Group with a group chat
    group = request("/api/groups/create", {
        "name": "Test Party", "members": [knight, witch], "avatar_url": "", "allow_self_responses": False,
        "activation_strategy": 0, "generation_mode": 0, "disabled_members": [], "chat_metadata": {},
        "fav": False, "chat_id": "Test Party - camp", "chats": ["Test Party - camp"]})
    r = request("/api/chats/group/save", {"id": "Test Party - camp", "chat": [
        {"chat_metadata": {}},
        {"name": "Sir Test Knight", "is_user": False, "mes": "We camp here.", "send_date": "2026-11-20"}]})
    assert r.get("ok") or r.get("result") == "ok", r

    # A preset, a background, an API key
    request("/api/presets/save", {"apiId": "textgenerationwebui", "name": "Backup Test Preset",
                                  "preset": {"temp": 0.77, "top_p": 0.9, "rep_pen": 1.1}})
    multipart("/api/backgrounds/upload", {}, {"avatar": ("my background.png", png((10, 120, 200), 64), "image/png")})
    request("/api/secrets/write", {"key": "api_key_openai", "value": "sk-backup-test", "label": "test"})

    # settings.json: personas, tags, extra books, notes, attachments, a global lorebook
    s = json.loads(request("/api/settings/get", {})["settings"])
    pu = s.setdefault("power_user", {})
    pu.setdefault("personas", {}).update({mage_avatar: "Mage", rogue_avatar: "Rogue"})
    pu.setdefault("persona_descriptions", {}).update({
        mage_avatar: {"description": "A mage persona.", "position": 0, "depth": 2, "role": 0,
                      "lorebook": "PersonaLore", "title": "Mage",
                      "connections": [{"type": "character", "id": knight}]},
        rogue_avatar: {"description": "A rogue persona.", "position": 0, "depth": 2, "role": 0,
                       "lorebook": "", "title": ""}})
    pu["default_persona"] = mage_avatar
    s["user_avatar"] = mage_avatar
    s.setdefault("tags", []).extend([{"id": "tag-hero", "name": "Hero", "color": "", "color2": ""},
                                     {"id": "tag-melee", "name": "Melee", "color": "", "color2": ""},
                                     {"id": "tag-party", "name": "Party", "color": "", "color2": ""}])
    s.setdefault("tag_map", {}).update({knight: ["tag-hero", "tag-melee"], witch: ["tag-hero"],
                                        group["id"]: ["tag-party"]})
    wi = s.setdefault("world_info_settings", {}).setdefault("world_info", {})
    wi["globalSelect"] = ["GlobalLore"]
    wi["charLore"] = [{"name": knight[:-4], "extraBooks": ["ExtraLore"]}]
    ext = s.setdefault("extension_settings", {})
    ext.setdefault("note", {}).setdefault("chara", []).append(
        {"name": knight[:-4], "prompt": "Knight author's note", "useChara": True, "depth": 4, "position": 1})
    attachment = lambda url, name: {"url": url, "size": 10, "name": name, "created": 1795167600000}
    ext.setdefault("character_attachments", {})[witch] = [attachment(witch_file, "witch_recipes.txt")]
    ext.setdefault("attachments", []).append(attachment(global_file, "world_notes.txt"))
    ext["testExt"] = {"enabled": True, "level": 3}
    s["max_context"] = 12345
    r = request("/api/settings/save", s)
    assert r.get("result") == "ok", r

    print(json.dumps({"knight": knight, "witch": witch, "bard": bard, "twins": [twin_a, twin_b],
                      "mage": mage_avatar, "rogue": rogue_avatar, "group": group["id"]}))


if __name__ == "__main__":
    main()
