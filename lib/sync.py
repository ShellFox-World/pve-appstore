#!/usr/bin/env python3
"""pve-appstore : construit le catalogue d'apps (community-scripts.org + scripts locaux).

Sortie :
  /var/lib/pve-appstore/catalog.json            (référence utilisée par le runner)
  /usr/share/pve-manager/js/pve-appstore-catalog.json  (copie lue par l'interface)
"""
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor

PB = "https://db.community-scripts.org/api/collections"
REPO_RAW = "https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main"
TREE_API = "https://api.github.com/repos/community-scripts/ProxmoxVE/git/trees/main?recursive=1"
CS_SITE = "https://community-scripts.org/scripts?id="
ICONS = "https://cdn.jsdelivr.net/gh/selfhst/icons@main/webp/"

ETC = "/etc/pve-appstore"
VAR = "/var/lib/pve-appstore"
PUBLIC = "/usr/share/pve-manager/js/pve-appstore-catalog.json"
LOCAL_DIR = os.path.join(ETC, "scripts")
REPOS_LIST = os.path.join(ETC, "repos.list")
REPOS_DIR = os.path.join(VAR, "repos")

SAFE = re.compile(r"[^a-z0-9-]+")

try:  # la console / le service ne sont pas toujours en UTF-8
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass


def log(msg):
    print(msg, flush=True)


def get_json(url, timeout=30):
    req = urllib.request.Request(url, headers={"User-Agent": "pve-appstore/1.0",
                                               "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def pb_all(collection, extra=""):
    items, page = [], 1
    while True:
        d = get_json(f"{PB}/{collection}/records?perPage=500&page={page}{extra}")
        items += d.get("items", [])
        if page >= d.get("totalPages", 1):
            return items
        page += 1


def repo_paths():
    try:
        tree = get_json(TREE_API, timeout=60)
        return {e["path"] for e in tree.get("tree", []) if e.get("type") == "blob"}
    except Exception as e:  # limite GitHub atteinte, etc.
        log(f"  ! arborescence GitHub indisponible ({e}) : chemins déduits sans vérification")
        return None


def candidates(slug, typ, variant):
    if typ == "lxc":
        return [f"ct/alpine-{slug}.sh"] if variant == "alpine" else [f"ct/{slug}.sh"]
    if typ == "vm":
        return [f"vm/{slug}.sh"]
    if typ == "addon":
        return [f"tools/addon/{slug}.sh", f"tools/pve/{slug}.sh"]
    if typ == "pve":
        return [f"tools/pve/{slug}.sh", f"tools/addon/{slug}.sh"]
    if typ == "turnkey":
        return ["turnkey/turnkey.sh"]
    return []


def resolve(method, slug, typ, paths):
    if method.get("script"):
        s = method["script"].lstrip("/")
        if paths is None or s in paths:
            return s
    for c in candidates(slug, typ, method.get("type")):
        if paths is None or c in paths:
            return c
    return None


def community():
    log("» community-scripts.org : catégories, types, scripts…")
    cats = {c["id"]: c for c in pb_all("script_categories")}
    types = {t["id"]: t["type"] for t in pb_all("z_ref_script_types")}
    scripts = pb_all("script_scripts")
    paths = repo_paths()
    apps, skipped = [], 0
    for s in scripts:
        if s.get("is_deleted") or s.get("is_disabled") or s.get("is_dev"):
            continue
        typ = types.get(s.get("type"), "lxc")
        ex = set(s.get("execute_in") or [])
        if ex and not ex & {"pve", "lxc", "vm"}:
            continue  # scripts pour PBS / PMG / PDM
        if typ == "addon" and ex and "pve" not in ex:
            continue  # add-ons à lancer dans un conteneur, pas sur l'hôte
        variants = {}
        for m in s.get("install_methods") or []:
            path = resolve(m, s["slug"], typ, paths)
            if path:
                variants[m.get("type") or "default"] = {
                    "script": path,
                    "resources": m.get("resources") or {},
                }
        if not variants:
            skipped += 1
            continue
        apps.append({
            "key": "cs:" + s["slug"],
            "source": "community",
            "slug": s["slug"],
            "name": s.get("name") or s["slug"],
            "description": s.get("description") or "",
            "type": typ,
            "categories": [cats[c]["name"] for c in s.get("categories") or [] if c in cats],
            "logo": s.get("logo") or "",
            "website": s.get("website") or "",
            "documentation": s.get("documentation") or "",
            "page": CS_SITE + s["slug"],
            "port": s.get("port") or None,
            "privileged": bool(s.get("privileged")),
            "default_user": s.get("default_user") or "",
            "default_passwd": s.get("default_passwd") or "",
            "notes": [{"type": n.get("type", "info"), "text": n.get("text", "")}
                      for n in s.get("notes") or [] if n.get("text")],
            "version": (s.get("repository_data") or {}).get("version") or "",
            "updated": (s.get("script_updated") or "")[:10],
            "variants": variants,
            "quick": typ == "lxc",
        })
    categories = sorted(({"name": c["name"], "icon": c.get("icon") or "",
                          "sort": c.get("sort_order") or 999} for c in cats.values()),
                        key=lambda c: c["sort"])
    log(f"  {len(apps)} apps ({skipped} sans script résolu ignorées)")
    return apps, categories


VAR_RE = re.compile(r'^var_([a-z_]+)="\$\{var_[a-z_]+:-([^}]*)\}"', re.M)
APP_RE = re.compile(r'^APP="([^"]+)"', re.M)
SRC_RE = re.compile(r'^#\s*Source:\s*(\S+)', re.M)


def get_text(url, timeout=30):
    req = urllib.request.Request(url, headers={"User-Agent": "pve-appstore/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read(16384).decode("utf-8", "replace")


def github():
    """Catalogue de secours construit depuis le dépôt GitHub de community-scripts
    (en-têtes des scripts ct/, vm/ et tools/pve/), quand leur base est vide ou injoignable."""
    log("» secours : dépôt GitHub community-scripts/ProxmoxVE…")
    paths = repo_paths()
    if not paths:
        raise RuntimeError("arborescence GitHub indisponible")
    entries = {}
    for path in sorted(paths):
        m = re.fullmatch(r"(ct|vm|tools/pve)/([a-z0-9][a-z0-9._-]*)\.sh", path)
        if not m:
            continue
        folder, name = m.groups()
        typ = {"ct": "lxc", "vm": "vm", "tools/pve": "pve"}[folder]
        variant = "default"
        if typ == "lxc" and name.startswith("alpine-"):
            name, variant = name[len("alpine-"):], "alpine"
        e = entries.setdefault((typ, name), {"slug": name, "type": typ, "variants": {}})
        e["variants"][variant] = {"script": path, "resources": {}}

    def enrich(e):
        main = e["variants"].get("default") or next(iter(e["variants"].values()))
        try:
            txt = get_text(f"{REPO_RAW}/{main['script']}")
        except Exception:
            return e
        v = dict(VAR_RE.findall(txt))
        a = APP_RE.search(txt)
        src = SRC_RE.search(txt)
        if a:
            e["name"] = a.group(1)
        if src and src.group(1).startswith("http"):
            e["website"] = src.group(1)
        e["tags"] = [t for t in (v.get("tags") or "").split(";") if t and t != "community-script"]
        res = {k: int(v[k2]) for k, k2 in (("cpu", "cpu"), ("ram", "ram"), ("hdd", "disk")) if (v.get(k2) or "").isdigit()}
        if v.get("os"):
            res["os"] = v["os"]
        if v.get("version"):
            res["version"] = v["version"]
        main["resources"] = res
        e["privileged"] = v.get("unprivileged") == "0"
        return e

    lxc = [e for e in entries.values() if e["type"] == "lxc"]
    with ThreadPoolExecutor(max_workers=16) as pool:
        list(pool.map(enrich, lxc))
    labels = {"lxc": "Conteneur LXC", "vm": "Machine virtuelle", "pve": "Outil pour l'hôte Proxmox"}
    # catégories = tags utilisés par au moins 6 apps (sinon « Divers »), pour une barre latérale lisible
    count = {}
    for e in lxc:
        for t in (e.get("tags") or [])[:3]:
            count[t] = count.get(t, 0) + 1
    keep = {t for t, n in count.items() if n >= 6}
    nice = lambda t: t.replace("-", " ").capitalize()
    apps, cats = [], set()
    for e in entries.values():
        name = e.get("name") or e["slug"].replace("-", " ").title()
        if e["type"] == "vm":
            cat = ["Machines virtuelles"]
        elif e["type"] == "pve":
            cat = ["Outils Proxmox"]
        else:
            cat = [nice(t) for t in (e.get("tags") or []) if t in keep][:2] or ["Divers"]
        cats.update(cat)
        site = e.get("website", "")
        apps.append({
            "key": "cs:" + e["slug"], "source": "community", "slug": e["slug"], "name": name,
            "description": labels[e["type"]] + (f" : {name}." if e["type"] != "pve" else "."),
            "type": e["type"], "categories": cat,
            "logo": ICONS + e["slug"] + ".webp", "website": site, "documentation": "",
            "page": CS_SITE + e["slug"], "port": None, "privileged": e.get("privileged", False),
            "default_user": "", "default_passwd": "", "notes": [], "version": "", "updated": "",
            "variants": e["variants"], "quick": e["type"] == "lxc",
        })
    apps.sort(key=lambda a: a["name"].lower())
    categories = [{"name": c, "icon": "", "sort": i} for i, c in enumerate(sorted(cats - {"Divers"}) + ["Divers"])]
    log(f"  {len(apps)} apps depuis GitHub")
    return apps, categories


HEADER = re.compile(r"^#\s*appstore\.([a-z_]+)\s*:\s*(.*?)\s*$")


FIELD_VAR = re.compile(r"^[A-Z][A-Z0-9_]{1,40}$")
FIELD_TYPES = {"text", "number", "password", "checkbox", "select", "bridge", "bridges", "storage", "vmid", "lans"}


def parse_field(value, path):
    """« VAR | Libellé | type[:options] | défaut | aide » -> dict, ou None si invalide."""
    parts = [p.strip() for p in value.split("|")]
    parts += [""] * (5 - len(parts))
    var, label, typ, default, help_ = parts[:5]
    kind, _, opts = typ.partition(":")
    if not FIELD_VAR.match(var) or kind not in FIELD_TYPES:
        log(f"  ! {os.path.basename(path)} : champ ignoré « {value} »")
        return None
    field = {"var": var, "label": label or var, "type": kind, "default": default, "help": help_}
    if kind == "select":
        field["options"] = [
            {"value": o.partition("=")[0].strip(), "label": (o.partition("=")[2] or o.partition("=")[0]).strip()}
            for o in opts.split(",") if o.strip()
        ]
    elif kind == "storage":
        field["content"] = opts or "images"
    elif kind == "vmid":
        field["guest"] = opts or "qemu"
    return field


def parse_local(path):
    meta, fields = {}, []
    with open(path, encoding="utf-8", errors="replace") as f:
        for i, line in enumerate(f):
            if i > 80:
                break
            m = HEADER.match(line)
            if not m:
                continue
            if m.group(1) == "field":
                fld = parse_field(m.group(2), path)
                if fld and all(x["var"] != fld["var"] for x in fields):
                    fields.append(fld)
            else:
                meta[m.group(1)] = m.group(2)
    meta["_fields"] = fields
    return meta


def sync_repos():
    if not os.path.exists(REPOS_LIST):
        return []
    os.makedirs(REPOS_DIR, exist_ok=True)
    dirs = []
    for line in open(REPOS_LIST, encoding="utf-8"):
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        url = line.split()[0]
        branch = line.split()[1] if len(line.split()) > 1 else None
        name = SAFE.sub("-", url.rstrip("/").rsplit("/", 1)[-1].removesuffix(".git").lower()).strip("-")
        dest = os.path.join(REPOS_DIR, name)
        try:
            if os.path.isdir(os.path.join(dest, ".git")):
                log(f"» git pull {name}")
                subprocess.run(["git", "-C", dest, "pull", "--ff-only", "-q"], check=True, timeout=120)
            else:
                log(f"» git clone {url}")
                cmd = ["git", "clone", "-q", "--depth", "1"] + (["-b", branch] if branch else []) + [url, dest]
                subprocess.run(cmd, check=True, timeout=300)
            dirs.append((name, dest))
        except Exception as e:
            log(f"  ! dépôt {url} ignoré : {e}")
    return dirs


def local():
    sources = [("local", LOCAL_DIR)] + sync_repos()
    apps = []
    for origin, base in sources:
        if not os.path.isdir(base):
            continue
        for root, dnames, fnames in os.walk(base):
            dnames[:] = [d for d in dnames if not d.startswith(".")]
            for fn in sorted(fnames):
                if not fn.endswith(".sh"):
                    continue
                path = os.path.join(root, fn)
                meta = parse_local(path)
                if "name" not in meta:
                    continue  # seuls les scripts avec un en-tête appstore.name sont publiés
                rel = os.path.relpath(path, base)[:-3]
                slug = SAFE.sub("-", f"{origin}-{rel}".lower()).strip("-")
                typ = meta.get("type", "host")
                res = {k: int(meta[k]) for k in ("cpu", "ram", "disk") if meta.get(k, "").isdigit()}
                if "disk" in res:
                    res["hdd"] = res.pop("disk")
                apps.append({
                    "key": "local:" + slug,
                    "source": "local",
                    "origin": origin,
                    "slug": slug,
                    "name": meta["name"],
                    "description": meta.get("description", ""),
                    "type": "lxc" if typ == "lxc" else "local",
                    "categories": [c.strip() for c in meta.get("category", "Mes scripts").split(",") if c.strip()],
                    "logo": meta.get("logo", ""),
                    "website": meta.get("website", ""),
                    "documentation": meta.get("documentation", ""),
                    "page": "",
                    "port": int(meta["port"]) if meta.get("port", "").isdigit() else None,
                    "notes": [{"type": "info", "text": meta["note"]}] if meta.get("note") else [],
                    "variants": {"default": {"script": path, "resources": res}},
                    "quick": bool(meta["_fields"]) or meta.get("quick", "no").lower() in ("yes", "true", "1", "oui"),
                    "fields": meta["_fields"],
                })
    log(f"» scripts locaux : {len(apps)}")
    return apps


def write_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, separators=(",", ":"))
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def main():
    old = None
    if os.path.exists(os.path.join(VAR, "catalog.json")):
        try:
            old = json.load(open(os.path.join(VAR, "catalog.json"), encoding="utf-8"))
        except Exception:
            old = None
    cs_apps, categories = [], []
    try:
        cs_apps, categories = community()
    except Exception as e:
        log(f"  ! community-scripts.org injoignable : {e}")
    if not cs_apps:
        try:
            cs_apps, categories = github()
        except Exception as e:
            log(f"  ! secours GitHub impossible : {e}")
    if not cs_apps and old:
        prev = [a for a in old["apps"] if a["source"] == "community"]
        if prev:
            log("  → on garde le catalogue community précédent")
            cs_apps, categories = prev, old.get("categories", [])
    loc = local()
    catalog = {"generated": int(time.time()), "categories": categories, "apps": cs_apps + loc}
    write_json(os.path.join(VAR, "catalog.json"), catalog)
    # copie publique sans les chemins locaux
    pub = json.loads(json.dumps(catalog))
    for a in pub["apps"]:
        if a["source"] == "local":
            for v in a["variants"].values():
                v["script"] = os.path.basename(v["script"])
    write_json(PUBLIC, pub)
    log(f"✔ catalogue : {len(catalog['apps'])} apps")


if __name__ == "__main__":
    sys.exit(main())
