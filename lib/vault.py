"""pve-appstore : carnet des installations (URL et identifiants).

Pour chaque VM / CT installé depuis l'App Store :
  - /var/lib/pve-appstore/vault/<vmid>.json  (root seulement, 0600) : copie de référence ;
  - un bloc « Accès · pve-appstore » à la fin des Notes de la VM / du CT
    (onglet Résumé de Proxmox), visible par qui a des droits sur cette VM / ce CT ;
  - le tag « appstore », qui sert à l'onglet « Mes installations ».
"""
import datetime
import json
import os
import re
import subprocess
import urllib.parse

VAULT = "/var/lib/pve-appstore/vault"
HEAD = "#### 🔐 Accès · pve-appstore"
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07|\r")
URL = re.compile(r"https?://[^\s'\"<>()\x1b]+")
NOT_APP_URL = re.compile(r"github|githubusercontent|community-scripts|helper-scripts|proxmox\.com|debian\.org|ubuntu\.com|"
                         r"alpinelinux|opnsense\.org|netgate|docker\.com|ko-fi|discord", re.I)
CREDS_FILES = "/root/*.creds /root/*-creds.txt /root/*_creds.txt /root/*credentials*.txt"
MAX_CREDS = 8192


def _run(cmd, **kw):
    # arguments et sorties en UTF-8, quelle que soit la locale de la session (souvent latin-1 en SSH)
    r = subprocess.run([c.encode("utf-8") if isinstance(c, str) else c for c in cmd],
                       capture_output=True, timeout=60, **kw)
    r.stdout = r.stdout.decode("utf-8", "replace")
    r.stderr = r.stderr.decode("utf-8", "replace")
    return r


def guests():
    """{vmid: {"type": "lxc"|"qemu", "node": …, "name": …, "tags": …, "status": …}}"""
    r = _run(["pvesh", "get", "/cluster/resources", "--type", "vm", "--output-format", "json"])
    out = {}
    for g in json.loads(r.stdout or "[]"):
        out[int(g["vmid"])] = g
    return out


def _cmd(kind):
    return "pct" if kind == "lxc" else "qm"


def read_creds(vmid, kind):
    """Fichiers d'identifiants laissés par les scripts dans /root du conteneur."""
    if kind != "lxc":
        return ""
    sh = (f"for f in {CREDS_FILES}; do [ -f \"$f\" ] || continue; "
          "echo \"# $f\"; head -c 4096 \"$f\"; echo; done")
    r = _run(["pct", "exec", str(vmid), "--", "sh", "-c", sh])
    return (r.stdout or "").strip()[:MAX_CREDS]


LOCAL_HOST = re.compile(r"^https?://(\d{1,3}(\.\d{1,3}){3}|\[[0-9a-fA-F:]+\]|localhost|[A-Za-z0-9-]+)(:\d+)?(/|$)")


def urls_from_log(text):
    """URL d'accès à l'app : adresse IP, localhost ou nom de machine (pas les liens de téléchargement)."""
    seen = []
    for u in URL.findall(ANSI.sub("", text)):
        u = u.rstrip(".,;:")
        if LOCAL_HOST.match(u) and not NOT_APP_URL.search(u) and u not in seen:
            seen.append(u)
    return seen[:10]


def _notes_block(entry):
    lines = ["", "---", HEAD, "",
             f"- **App** : {entry['app']} · installée le {entry['date']}"]
    for u in entry.get("urls", []):
        lines.append(f"- **URL** : {u}")
    for n in entry.get("notes", []):
        lines.append(f"- {n}")
    creds = entry.get("creds", "").strip()
    if creds:
        lines += ["", "**Identifiants**", "", "```", creds.replace("```", "'''"), "```"]
    return "\n".join(lines)


def _fix_mojibake(text):
    """Répare un texte UTF-8 relu octet par octet (« crÃ©Ã© » -> « créé »), laissé par la 1.3.0."""
    if "Ã" not in text and "Â" not in text:
        return text
    try:
        return text.encode("latin-1").decode("utf-8")
    except (UnicodeEncodeError, UnicodeDecodeError):
        return text


def _set_notes(vmid, kind, entry):
    r = _run([_cmd(kind), "config", str(vmid)])
    desc = ""
    for line in r.stdout.splitlines():
        if line.startswith("description: "):
            desc = line[len("description: "):]
            break
    # le fichier de config stocke la description encodée en %XX sur des octets UTF-8 (%0A, %C3%A9…)
    desc = urllib.parse.unquote(desc, encoding="utf-8", errors="replace")
    i = desc.find("\n---\n" + HEAD)
    if i < 0:
        i = desc.find(HEAD)
    if i >= 0:
        desc = desc[:i].rstrip()
    desc = _fix_mojibake(desc)  # seulement la partie hors de notre bloc
    desc = (desc + "\n" + _notes_block(entry)).strip("\n")
    _run([_cmd(kind), "set", str(vmid), "--description", desc])


def _add_tag(vmid, kind, tags):
    tl = [t for t in re.split(r"[;, ]+", tags or "") if t]
    if "appstore" not in tl:
        tl.append("appstore")
        _run([_cmd(kind), "set", str(vmid), "--tags", ";".join(tl)])


def record(vmid, app, urls=(), creds="", notes=(), key="", log="", info=None):
    """Enregistre (ou met à jour) l'accès d'une VM / d'un CT."""
    g = (info or guests()).get(int(vmid))
    if not g:
        return None
    os.makedirs(VAULT, mode=0o700, exist_ok=True)
    os.chmod(VAULT, 0o700)
    path = os.path.join(VAULT, f"{int(vmid)}.json")
    old = {}
    if os.path.isfile(path):
        try:
            old = json.load(open(path, encoding="utf-8"))
        except Exception:
            old = {}
    entry = {
        "vmid": int(vmid), "type": g["type"], "node": g.get("node"), "name": g.get("name"),
        "app": app or old.get("app") or g.get("name"), "key": key or old.get("key", ""),
        "date": old.get("date") or datetime.datetime.now().strftime("%d/%m/%Y %H:%M"),
        "urls": list(urls) or old.get("urls", []),
        "creds": creds or old.get("creds", ""),
        "notes": list(notes) or old.get("notes", []),
        "log": log or old.get("log", ""),
    }
    fd = os.open(path + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(entry, f, ensure_ascii=False, indent=2)
    os.replace(path + ".tmp", path)
    _set_notes(vmid, g["type"], entry)
    _add_tag(vmid, g["type"], g.get("tags"))
    return entry


def parse_result(path):
    """Fichier résultat écrit par un script maison : lignes vmid= / url= / cred= / note=."""
    res = {"vmid": [], "url": [], "cred": [], "note": []}
    if not path or not os.path.isfile(path):
        return res
    for line in open(path, encoding="utf-8", errors="replace"):
        k, _, v = line.rstrip("\n").partition("=")
        if k in res and v:
            res[k].append(v)
    return res


def auto(before, app, key, logfile, result_file=None):
    """Après une installation : retrouve les VM / CT créés et enregistre leurs accès."""
    try:
        after = guests()
    except Exception:
        return []
    text = ""
    try:
        text = open(logfile, encoding="utf-8", errors="replace").read()
    except Exception:
        pass
    res = parse_result(result_file)
    new = [v for v in after if v not in before]
    new += [int(v) for v in res["vmid"] if v.isdigit() and int(v) in after and int(v) not in new]
    done = []
    for vmid in sorted(set(new)):
        g = after[vmid]
        urls = res["url"] or urls_from_log(text)
        creds = "\n".join(res["cred"]) or read_creds(vmid, g["type"])
        e = record(vmid, app, urls, creds, res["note"], key, logfile, info=after)
        if e:
            done.append(e)
    return done


def listing():
    rows = []
    if os.path.isdir(VAULT):
        for f in sorted(os.listdir(VAULT)):
            if f.endswith(".json"):
                try:
                    rows.append(json.load(open(os.path.join(VAULT, f), encoding="utf-8")))
                except Exception:
                    pass
    return rows
