#!/usr/bin/env python3
"""icesuite: publish IceSuite test builds to the shared test repository.

One GitHub repository (the test channel) serves five kinds of package for every IceSuite app:

  Flatpak   a signed OSTree repository        site: flatpak/repo/
  .deb      a signed APT repository           site: apt/
  .apk      a signed F-Droid repository       site: fdroid/repo/
  Windows   installers as GitHub Release assets, plus a JSON feed   site: windows/<app>.json
  Jellyfin  plugin zips as GitHub Release assets, plus a manifest per channel   site: jellyfin/<channel>/manifest.json

The site lives on the Pages branch (gh-pages) of the site repository named in config.json (icesuite-test), which
every push replaces with a single commit so the git history never grows. The icesuite-release repository holds this
tool, config.json, the app catalog (catalog/*.json), icons and the public signing key. Typical run, in the lab guest that holds the signing keys:

  tools/icesuite.py sync
  tools/icesuite.py publish-flatpak --app icefin-player --src-repo ~/fp-repo --version 0.1.0-alpha.3 --commit abc1234
  tools/icesuite.py publish-deb     --app icefin-player --commit abc1234 dist/icefin-player_0.1.0_amd64.deb
  tools/icesuite.py push

See docs/PUBLISHING.md.
"""
from __future__ import annotations

import argparse
import base64
import datetime as dt
import functools
import gzip
import hashlib
import html
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GITHUB_FILE_LIMIT = 100 * 1024 * 1024  # GitHub refuses larger files in a push
FORMATS = ("flatpak", "deb", "android", "windows", "jellyfin", "image")


# --------------------------------------------------------------------------------------------------------- helpers

EXIT_CONFLICT = 75  # someone else published first: the one failure that publishing again can fix (tools/publish-retry.sh)


def die(msg: str, code: int = 1) -> "None":
    print(f"icesuite: error: {msg}", file=sys.stderr)
    sys.exit(code)


def info(msg: str) -> None:
    print(f"icesuite: {msg}", file=sys.stderr)


def run(cmd, **kw) -> subprocess.CompletedProcess:
    cmd = [str(c) for c in cmd]
    info("$ " + " ".join(_redact(cmd)))
    return subprocess.run(cmd, check=True, **kw)


def out(cmd, **kw) -> str:
    cmd = [str(c) for c in cmd]
    return subprocess.run(cmd, check=True, capture_output=True, text=True, **kw).stdout


def _redact(cmd: list[str]) -> list[str]:
    return [re.sub(r"^(--?\w*pass\w*=).*", r"\1***", c) for c in cmd]


def need(*tools: str) -> None:
    missing = [t for t in tools if not shutil.which(t)]
    if missing:
        die("missing tools: " + ", ".join(missing) + " (see docs/PUBLISHING.md, 'Publisher setup')")


def now() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


@functools.lru_cache(maxsize=None)
def tool_stamp() -> str:
    """Which copy of this tool wrote a build: icesuite-release@<commit>, +dirty when the checkout differs from it.
    A copy outside a git checkout (or another repository's copy) says so instead of guessing."""
    def git_(*a):
        r = subprocess.run(["git", "-C", str(ROOT), *a], capture_output=True, text=True)
        return r.stdout.strip() if r.returncode == 0 else None
    head = git_("rev-parse", "HEAD")
    if not head:
        return "icesuite-release@unknown (not a git checkout)"
    remotes = git_("remote", "-v") or ""
    name = "icesuite-release" if "icesuite-release" in remotes or not remotes else "copy-of-icesuite-tool"
    # dirty: tracked files anywhere, and new files where the tool reads them (a catalog entry never committed). A status
    # that can't be read counts as dirty: the stamp must not claim more than is known
    changed = git_("status", "--porcelain", "--untracked-files=no")
    new = git_("status", "--porcelain", "--untracked-files=normal", "--", "config.json", "catalog", "icons", "keys",
               "schemas", "tools")
    return f"{name}@{head[:12]}" + ("+dirty" if changed is None or new is None or changed or new else "")


def read_json(path: Path, default):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return default


def write_json(path: Path, data) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")


def human(n: int) -> str:
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024
    return str(n)


def safe_tag(s: str) -> str:
    return re.sub(r"[^A-Za-z0-9._-]+", "-", s).strip("-")


# ---------------------------------------------------------------------------------------------- config and state

class Ctx:
    def __init__(self, args):
        self.config_path = Path(args.config or ROOT / "config.json").resolve()
        self.cfg = json.loads(self.config_path.read_text())
        self.base = self.config_path.parent
        self.cfg["base_url"] = self.cfg["base_url"].rstrip("/") + "/"
        self.catalog_dir = Path(args.catalog or self.base / "catalog").resolve()
        self.catalog = self._load_catalog()
        self.site = Path(args.site or os.environ.get("ICESUITE_SITE") or Path.home() / "icesuite-site").expanduser()
        self.gpg_key = os.environ.get("ICESUITE_GPG_KEY") or self.cfg["gpg"]["fingerprint"]
        self.gnupghome = os.environ.get("GNUPGHOME")

    def _load_catalog(self) -> dict:
        apps = {}
        for f in sorted(self.catalog_dir.glob("*.json")):
            app = json.loads(f.read_text())
            for key in ("slug", "name", "summary", "homepage"):
                if not app.get(key):
                    die(f"{f}: missing '{key}'")
            if app["slug"] != f.stem:
                die(f"{f}: slug '{app['slug']}' must match the file name")
            if app["slug"] == "index":
                die(f"{f}: the slug 'index' is taken: windows/index.json is the channel's index")
            if "repo" in app and not (isinstance(app["repo"], str)
                                      and re.fullmatch(r"[A-Za-z0-9-]+/[A-Za-z0-9._-]+", app["repo"])):
                die(f"{f}: 'repo' must look like owner/name")
            app.setdefault("formats", {})
            fpb = (app["formats"].get("flatpak") or {}).get("default_branch")
            if fpb is not None and not (isinstance(fpb, str) and re.fullmatch(r"[A-Za-z0-9._-]+", fpb)):
                die(f"{f}: formats.flatpak.default_branch must be a Flatpak branch name such as stable")
            unknown = set(app["formats"]) - set(FORMATS)
            if unknown:
                die(f"{f}: unknown formats {sorted(unknown)}; known: {', '.join(FORMATS)}")
            apps[app["slug"]] = app
        return apps

    def app(self, slug: str, fmt: str | None = None) -> dict:
        if slug not in self.catalog:
            die(f"no app '{slug}' in {self.catalog_dir} (have: {', '.join(self.catalog) or 'none'})")
        app = self.catalog[slug]
        if fmt and fmt not in app["formats"]:
            die(f"catalog/{slug}.json has no formats.{fmt} entry; add one before publishing that format")
        return app

    # paths ----------------------------------------------------------------------------------------------------
    @property
    def public_key(self) -> Path:
        p = os.environ.get("ICESUITE_PUBLIC_KEY") or self.cfg["gpg"]["public_key"]
        return (self.base / p).resolve()

    @property
    def key_name(self) -> str:
        return Path(self.cfg["gpg"]["public_key"]).name

    def url(self, path: str = "") -> str:
        return self.cfg["base_url"] + path

    # state on the site ----------------------------------------------------------------------------------------
    @property
    def builds_path(self) -> Path:
        return self.site / "meta" / "builds.json"

    def builds(self) -> dict:
        return read_json(self.builds_path, {})

    def record(self, slug: str, fmt: str, entry: dict) -> None:
        entry = {**entry, "tool": tool_stamp()}
        builds = self.builds()
        builds.setdefault(slug, {})[fmt] = entry
        write_json(self.builds_path, builds)
        hist_path = self.site / "meta" / "history.json"
        hist = read_json(hist_path, [])
        hist.insert(0, {"date": entry["date"], "app": slug, "format": fmt, "version": entry.get("version"),
                        "commit": entry.get("commit"), "tool": entry["tool"]})
        write_json(hist_path, hist[:300])

    def require_site(self) -> None:
        if not (self.site / ".git").exists():
            die(f"no site checkout at {self.site}; run 'icesuite.py sync' first (or set ICESUITE_SITE)")

    def require_fresh_site(self, rebases: bool = True) -> None:
        """Publish only onto the live site. Manifests and feeds are rebuilt from the local copy, so a copy older than
        the Pages branch would drop the builds published since, and retention would then delete their releases."""
        self.require_site()
        branch = self.cfg["pages_branch"]
        base = subprocess.run(["git", "-C", self.site, "rev-parse", "-q", "--verify", f"refs/remotes/origin/{branch}"],
                              capture_output=True, text=True).stdout.strip()
        r = subprocess.run(["git", "-C", self.site, "ls-remote", "origin", f"refs/heads/{branch}"],
                           capture_output=True, text=True)
        if r.returncode:
            die(f"cannot reach the site's origin to check it is current: {r.stderr.strip()}")
        live = r.stdout.split()[0] if r.stdout.strip() else ""
        if live and live != base:
            die("the site changed since your last sync (someone published). Run 'sync' (or 'sync --force' to drop "
                "your unpushed changes) and publish again", EXIT_CONFLICT)
        # push would refuse these too, but only after an upload had replaced release files the live site links to
        if rebases:
            check_rebases(self.site / "flatpak" / "repo")

    # signing --------------------------------------------------------------------------------------------------
    def gpg_args(self) -> list[str]:
        return ["--homedir", self.gnupghome] if self.gnupghome else []

    def check_signing_key(self) -> None:
        need("gpg")
        if not self.public_key.exists():
            die(f"public key {self.public_key} not found")
        pub = out(["gpg", "--batch", "--with-colons", "--show-keys", self.public_key])
        fprs = [l.split(":")[9] for l in pub.splitlines() if l.startswith("fpr:")]
        want = self.gpg_key.replace(" ", "").upper()
        if not any(f.upper().endswith(want) for f in fprs):
            die(f"signing key {self.gpg_key} does not match the published public key {self.public_key}")
        try:
            out(["gpg", "--batch", *self.gpg_args(), "--list-secret-keys", self.gpg_key])
        except subprocess.CalledProcessError:
            die(f"secret key {self.gpg_key} not in the keyring (GNUPGHOME={self.gnupghome or '~/.gnupg'})")


def common_entry(args, version: str | None) -> dict:
    e = {"version": version, "date": now()}
    if getattr(args, "commit", None):
        e["commit"] = args.commit
    if getattr(args, "notes", None):
        e["notes"] = args.notes
    if getattr(args, "checks_file", None):
        checks = read_json(Path(args.checks_file), None)
        keys = ("name", "conclusion", "url")
        if not isinstance(checks, list) or not checks or not all(
                isinstance(c, dict) and all(isinstance(c.get(k), str) for k in keys) for c in checks):
            die(f"{args.checks_file}: must be a non-empty JSON list of objects with string name, conclusion, url")
        red = [c["name"] for c in checks if c["conclusion"] != "success"]
        if red:
            die("refuse to publish a build whose checks aren't all green; not green: " + ", ".join(red))
        e["checks"] = [{k: c[k] for k in keys} for c in checks]
    expect = getattr(args, "expect_digest", None)
    if expect and not re.fullmatch(r"sha256:[0-9a-f]{64}", expect):
        die("--expect-digest must look like sha256:<64 hex digits>")
    if getattr(args, "artifact_zip", None):
        # The digest recorded is always one this tool computed from the file it was given, never one passed in
        zp = Path(args.artifact_zip)
        if not zp.is_file():
            die(f"--artifact-zip {zp}: no such file")
        got = "sha256:" + sha256(zp)
        if expect and got != expect:
            die(f"refuse to publish: {zp} has {got}, but GitHub reports {expect} for that artifact")
        e["artifact_digest"] = got
    elif expect:
        die("--expect-digest needs --artifact-zip (the file whose digest is checked)")
    return e


# --------------------------------------------------------------------------------------------------------- flatpak

def flatpak_refs(src: Path, app_id: str, arches, branch, with_debug: bool) -> list[str]:
    refs = []
    for ref in out(["ostree", "refs", f"--repo={src}"]).split():
        ref = ref.split(":", 1)[-1]
        parts = ref.split("/")
        if len(parts) != 4:
            continue
        kind, name, arch, br = parts
        if arches and arch not in arches:
            continue
        if branch and br != branch:
            continue
        if kind == "app" and name == app_id:
            refs.append(ref)
        elif kind == "runtime" and name.startswith(app_id + "."):
            suffix = name[len(app_id) + 1:]
            if suffix == "Sources" or (suffix == "Debug" and not with_debug):
                continue
            refs.append(ref)
    if not any(r.startswith("app/") for r in refs):
        die(f"no app/{app_id}/… ref in {src} matching arch={arches or 'any'} branch={branch or 'any'}")
    return sorted(refs)


def flatpak_update_repo(ctx: Ctx, repo: Path, prune: bool = True) -> None:
    fc = ctx.cfg["flatpak"]
    cmd = ["flatpak", "build-update-repo", f"--gpg-sign={ctx.gpg_key}",
           f"--title={ctx.cfg['name']}", f"--comment={ctx.cfg['description']}",
           f"--homepage={ctx.url()}", f"--default-branch={fc['default_branch']}"]
    if prune:
        cmd += ["--prune", f"--prune-depth={fc.get('prune_depth', 3)}"]
    if ctx.gnupghome:
        cmd.append(f"--gpg-homedir={ctx.gnupghome}")
    if ctx.cfg.get("icon"):
        cmd.append(f"--icon={ctx.url(ctx.cfg['icon'])}")
    if fc.get("static_deltas"):
        cmd.append("--generate-static-deltas")
    run(cmd + [repo])


def ensure_ostree_dirs(repo: Path) -> None:
    # git keeps no empty directories, and build-update-repo stops at opendir(refs/remotes) without them
    for d in ("refs/heads", "refs/remotes", "refs/mirrors", "tmp"):
        (repo / d).mkdir(parents=True, exist_ok=True)


def unpack_flatpak_artifact(zp: Path, dest: Path) -> Path:
    """flatpak.yml's artifact (flatpak-repo.tar + SHA256SUMS in a zip) -> the OSTree repository inside it."""
    import tarfile
    files = dest / "files"
    safe_extract(zp, files)
    tar = files / "flatpak-repo.tar"
    sums = files / "SHA256SUMS"
    if not tar.is_file() or not sums.is_file():
        die(f"{zp}: expected flatpak-repo.tar and SHA256SUMS (flatpak.yml's artifact)")
    listed = dict(reversed(l.split(None, 1)) for l in sums.read_text().splitlines() if l.strip())
    if listed.get("flatpak-repo.tar", "").lower() != sha256(tar):
        die(f"{zp}: flatpak-repo.tar does not match its SHA256SUMS")
    src = dest / "repo"
    with tarfile.open(tar) as t:
        t.extractall(src, filter="data")
    return src


def cmd_publish_flatpak(ctx: Ctx, args) -> None:
    if bool(args.src_repo) == bool(args.artifact_zip):
        die("give exactly one of --src-repo (a local build) or --artifact-zip (flatpak.yml's artifact, published "
            "from that zip so the recorded digest is the content's)")
    if args.artifact_zip:
        tmp = Path(tempfile.mkdtemp(prefix="icesuite-flatpak-"))
        try:
            args.src_repo = str(unpack_flatpak_artifact(Path(args.artifact_zip), tmp))
            _publish_flatpak(ctx, args)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    else:
        _publish_flatpak(ctx, args)


def _publish_flatpak(ctx: Ctx, args) -> None:
    need("flatpak", "ostree")
    ctx.require_fresh_site(rebases=False)
    ctx.check_signing_key()
    app = ctx.app(args.app, "flatpak")
    fp = app["formats"]["flatpak"]
    src = Path(args.src_repo).expanduser().resolve()
    if not (src / "config").exists():
        die(f"{src} is not an OSTree repository (flatpak-builder --repo=…)")
    repo = ctx.site / "flatpak" / "repo"
    if not (repo / "config").exists():
        repo.mkdir(parents=True, exist_ok=True)
        run(["ostree", "init", "--mode=archive-z2", f"--repo={repo}"])
    ensure_ostree_dirs(repo)
    refs = flatpak_refs(src, fp["app_id"], args.arch, args.branch, args.with_debug)
    if not args.unretire:
        for ref in refs:
            if ref.startswith("app/") and (flatpak_ref_metadata(repo, ref, "ostree.endoflife-rebase")
                                           or flatpak_ref_metadata(repo, ref, "ostree.endoflife")):
                die(f"refuse to publish: {ref} is end-of-life in the channel (its users were moved on); publishing "
                    "would bring it back. Publish on the app's current branch, or pass --unretire on purpose")
    # before anything is written, so that a refused build never stays behind in the site's copy
    check_rebases(repo, {ref: flatpak_ref_metadata(src, ref, "ostree.endoflife-rebase") for ref in refs})
    subject = args.subject or f"{app['name']} {args.version}" + (f" ({args.commit})" if args.commit else "")
    for ref in refs:
        cmd = ["flatpak", "build-commit-from", f"--src-repo={src}", f"--gpg-sign={ctx.gpg_key}",
               f"--subject={subject}", "--no-update-summary"]
        if ctx.gnupghome:
            cmd.append(f"--gpg-homedir={ctx.gnupghome}")
        if args.unretire:
            cmd.append("--force")  # same content as the end-of-life commit would otherwise be "no change"
        run(cmd + [repo, ref])
    flatpak_update_repo(ctx, repo)
    app_refs = [r for r in refs if r.startswith("app/")]
    entry = common_entry(args, args.version)
    entry.update({"app_id": fp["app_id"], "refs": refs,
                  "arches": sorted({r.split("/")[2] for r in app_refs}),
                  "branch": app_refs[0].split("/")[3]})
    # a branch other than the default (a release channel such as stable) is its own record and .flatpakref,
    # so publishing a test build on the default branch never replaces it
    ctx.record(app["slug"], flatpak_record_key(ctx, entry["branch"]), entry)
    build_site(ctx)
    info(f"published {len(refs)} ref(s) for {fp['app_id']}")
    if not args.push:  # push says it too
        site_room(ctx)
    maybe_push(ctx, args)


def flatpak_rebases(repo: Path) -> dict[str, "str | None"]:
    """Every ref of the repository with the ref its newest commit sends people to (ostree.endoflife-rebase), or None.
    Reads the commit files itself: the site is also pushed from machines without ostree."""
    heads, key, found = repo / "refs" / "heads", b"ostree.endoflife-rebase\0", {}
    for f in sorted(p for p in heads.rglob("*") if p.is_file()):
        ref, commit = f.relative_to(heads).as_posix(), f.read_text().strip()
        try:
            data = (repo / "objects" / commit[:2] / f"{commit[2:]}.commit").read_bytes()
        except OSError:
            die(f"{ref}: its commit {commit[:12]} is missing from the site's repository")
        # GVariant a{sv}: the key, zeros up to the next multiple of 8, the text, a zero, a zero and the type "s"
        m = re.search(re.escape(key) + rb"\0*([^\0]+)\0\0s", data)
        if key in data and not m:
            die(f"{ref}: can't read where its end-of-life rebase points")
        found[ref] = m.group(1).decode() if m else None
    return found


def rebase_problems(rebases: dict) -> list[str]:
    bad = []
    for ref, to in rebases.items():
        if to and to not in rebases:
            bad.append(f"{ref} sends people to {to}, which isn't in the repository")
        elif to and rebases[to]:
            bad.append(f"{ref} sends people to {to}, which sends them on to {rebases[to]}")
    return bad


def check_rebases(repo: Path, planned: dict | None = None) -> None:
    """Refuses a rebase to a ref that is missing or moved on itself. After two renames in a row Flatpak doesn't move the
    app's data folder, so people would start with an empty profile. planned: refs as a publish is about to leave them."""
    bad = rebase_problems({**flatpak_rebases(repo), **(planned or {})})
    if bad:
        die("refuse to publish: an end-of-life rebase must point straight at a live ref (move-flatpak corrects one): "
            + "; ".join(bad))


def cmd_move_flatpak(ctx: Ctx, args) -> None:
    """One new commit on a ref, with the newest build's content, that sends its people to another ref."""
    need("flatpak", "ostree")
    ctx.require_fresh_site(rebases=False)
    ctx.check_signing_key()
    app_id = ctx.app(args.app, "flatpak")["formats"]["flatpak"]["app_id"]
    repo = ctx.site / "flatpak" / "repo"
    ensure_ostree_dirs(repo)
    rebases = flatpak_rebases(repo)
    src, to = args.source, args.to
    for ref in (src, to):
        if ref not in rebases:
            die(f"{ref} isn't in the site's repository")
    if to.split("/")[:2] != ["app", app_id] or src.split("/")[0] != "app" or src.split("/")[2] != to.split("/")[2]:
        die(f"--to must be a ref of {app_id} for the same architecture as --from")
    if src == to or rebases[to]:
        die(f"{to} is {'the ref itself' if src == to else 'moved on itself, to ' + rebases[to]}")
    if rebases[src] == to:
        die(f"{src} already sends people to {to}")
    first = [ref for ref, target in rebases.items() if target == src]
    if first:
        die(f"{', '.join(first)} still sends people to {src}. Move that to {to} first, or they get two renames in a row")
    before = (repo / "refs" / "heads" / src).read_text().strip()
    site_room(ctx)
    cmd = ["ostree", "commit", f"--repo={repo}", f"--branch={src}", f"--parent={before}", f"--tree=ref={before}",
           f"--subject={app_id.split('.')[-1]}: people on {src} move to {to}",
           f"--add-metadata-string=ostree.endoflife-rebase={to}", f"--gpg-sign={ctx.gpg_key}"]
    # what Flatpak knows about the build (permissions, sizes) stays; ostree writes the ref binding itself
    keys = out(["ostree", "show", f"--repo={repo}", "--list-metadata-keys", before]).split()
    cmd += [f"--keep-metadata={k}" for k in keys if k.startswith("xa.")]
    reason = args.reason or flatpak_ref_metadata(repo, before, "ostree.endoflife")
    if reason:
        cmd.append(f"--add-metadata-string=ostree.endoflife={reason}")
    if ctx.gnupghome:
        cmd.append(f"--gpg-homedir={ctx.gnupghome}")
    run(cmd)
    flatpak_update_repo(ctx, repo, prune=False)  # only adds: older builds are left for the next publish to prune
    build_site(ctx)
    after = (repo / "refs" / "heads" / src).read_text().strip()
    info(f"{src}: {before[:12]} -> {after[:12]}, now moves to {to} (was: {rebases[src] or 'nowhere'})")
    for problem in rebase_problems(flatpak_rebases(repo)):
        info(f"still to correct before a push: {problem}")
    if args.push:
        cmd_push(ctx, argparse.Namespace(message=f"Move {src} to {to}"))
    else:
        site_room(ctx)
        info("site updated locally; run 'icesuite.py push -m …' to publish")


# ------------------------------------------------------------------------------------------------------------- apt

def deb_fields(path: Path) -> dict:
    text = out(["dpkg-deb", "-f", path, "Package", "Version", "Architecture"])
    fields = dict(l.split(": ", 1) for l in text.strip().splitlines() if ": " in l)
    for k in ("Package", "Version", "Architecture"):
        if k not in fields:
            die(f"{path}: no {k} field")
    return fields


def deb_compare(a: str, b: str) -> int:
    if a == b:
        return 0
    lt = subprocess.run(["dpkg", "--compare-versions", a, "lt", b]).returncode == 0
    return -1 if lt else 1


def apt_regenerate(ctx: Ctx) -> None:
    ac = ctx.cfg["apt"]
    apt = ctx.site / "apt"
    suite, comp = ac["suite"], ac["component"]
    dist = apt / "dists" / suite
    (apt / "pool" / comp).mkdir(parents=True, exist_ok=True)
    for arch in ac["architectures"]:
        d = dist / comp / f"binary-{arch}"
        d.mkdir(parents=True, exist_ok=True)
        # -a ARCH keeps *_ARCH.deb and *_all.deb; the publisher names every file that way
        packages = out(["apt-ftparchive", "-a", arch, "packages", f"pool/{comp}"], cwd=apt)
        (d / "Packages").write_text(packages)
        with open(d / "Packages.gz", "wb") as f, gzip.GzipFile(fileobj=f, mode="wb", mtime=0) as gz:
            gz.write(packages.encode())
    for name in ("Release", "InRelease", "Release.gpg"):
        (dist / name).unlink(missing_ok=True)
    o = "APT::FTPArchive::Release::"
    release = out(["apt-ftparchive",
                   "-o", f"{o}Origin={ctx.cfg['name']}", "-o", f"{o}Label={ctx.cfg['name']}",
                   "-o", f"{o}Suite={suite}", "-o", f"{o}Codename={suite}",
                   "-o", f"{o}Architectures={' '.join(ac['architectures'])}", "-o", f"{o}Components={comp}",
                   "-o", f"{o}Description={ctx.cfg['description']}",
                   "release", f"dists/{suite}"], cwd=apt)
    (dist / "Release").write_text(release)
    g = ["gpg", "--batch", "--yes", *ctx.gpg_args(), "--local-user", ctx.gpg_key]
    run(g + ["--clearsign", "-o", dist / "InRelease", dist / "Release"])
    run(g + ["--armor", "--detach-sign", "-o", dist / "Release.gpg", dist / "Release"])


def cmd_publish_deb(ctx: Ctx, args) -> None:
    need("dpkg-deb", "dpkg", "apt-ftparchive", "gpg")
    ctx.require_fresh_site()
    ctx.check_signing_key()
    app = ctx.app(args.app, "deb")
    comp = ctx.cfg["apt"]["component"]
    pool = ctx.site / "apt" / "pool" / comp / app["slug"]
    pool.mkdir(parents=True, exist_ok=True)
    published = []
    for f in map(Path, args.files):
        if f.suffix != ".deb" or not f.is_file():
            die(f"{f}: not a .deb file")
        if f.stat().st_size >= GITHUB_FILE_LIMIT:
            die(f"{f}: {human(f.stat().st_size)} is over GitHub's 100 MB file limit")
        fld = deb_fields(f)
        arch = fld["Architecture"]
        if arch != "all" and arch not in ctx.cfg["apt"]["architectures"]:
            die(f"{f}: architecture {arch} is not in config.json apt.architectures")
        name = f"{fld['Package']}_{fld['Version'].split(':', 1)[-1]}_{arch}.deb"
        shutil.copyfile(f, pool / name)
        published.append({"package": fld["Package"], "version": fld["Version"], "arch": arch,
                          "file": f"apt/pool/{comp}/{app['slug']}/{name}"})
    # keep the newest N versions of each package and architecture
    keep = ctx.cfg["apt"].get("keep_versions", 2)
    groups: dict[tuple, list] = {}
    for deb in pool.glob("*.deb"):
        fld = deb_fields(deb)
        groups.setdefault((fld["Package"], fld["Architecture"]), []).append((fld["Version"], deb))
    for items in groups.values():
        items.sort(key=functools.cmp_to_key(lambda a, b: deb_compare(a[0], b[0])), reverse=True)
        for _, old in items[keep:]:
            info(f"pruning {old.name}")
            old.unlink()
    apt_regenerate(ctx)
    wanted = app["formats"]["deb"].get("package")
    for p in published:
        if wanted and p["package"] != wanted:
            info(f"warning: {p['file']} is package '{p['package']}', catalog says '{wanted}'")
    entry = common_entry(args, args.version or published[0]["version"])
    entry["packages"] = published
    ctx.record(app["slug"], "deb", entry)
    build_site(ctx)
    maybe_push(ctx, args)


# --------------------------------------------------------------------------------------------------------- android

def fdroid_env() -> dict:
    ks = os.environ.get("ICESUITE_FDROID_KEYSTORE")
    pw = os.environ.get("ICESUITE_FDROID_KEYSTORE_PASS")
    if not ks or not pw:
        die("set ICESUITE_FDROID_KEYSTORE and ICESUITE_FDROID_KEYSTORE_PASS (see 'icesuite.py fdroid-keygen')")
    ks = Path(ks).expanduser().resolve()
    if not ks.exists():
        die(f"keystore {ks} not found")
    return {"keystore": str(ks), "keystorepass": pw, "keypass": os.environ.get("ICESUITE_FDROID_KEY_PASS", pw)}


def fdroid_fingerprint(ctx: Ctx, env: dict) -> str:
    cert = subprocess.run(["keytool", "-exportcert", "-alias", ctx.cfg["fdroid"]["key_alias"],
                           "-keystore", env["keystore"], "-storepass", env["keystorepass"]],
                          check=True, capture_output=True).stdout
    return hashlib.sha256(cert).hexdigest().upper()


def fdroid_metadata(ctx: Ctx, app: dict) -> str:
    lines = [f"Name: {json.dumps(app['name'])}", f"Summary: {json.dumps(app['summary'][:80])}",
             f"Description: {json.dumps(app.get('description') or app['summary'])}",
             f"WebSite: {app['homepage']}", f"SourceCode: {app['homepage']}"]
    if app.get("issues"):
        lines.append(f"IssueTracker: {app['issues']}")
    if app.get("changelog"):
        lines.append(f"Changelog: {app['changelog']}")
    if app.get("license"):
        lines.append(f"License: {app['license']}")
    lines.append("Categories:")
    lines += [f"  - {c}" for c in (app.get("categories") or ["System"])]
    return "\n".join(lines) + "\n"


def fdroid_update(ctx: Ctx, work: Path, env: dict) -> None:
    cfg = {
        "repo_url": ctx.url("fdroid/repo"),
        "repo_name": ctx.cfg["name"],
        "repo_description": ctx.cfg["description"],
        "archive_older": 0,
        "repo_keyalias": ctx.cfg["fdroid"]["key_alias"],
        "keydname": f"CN={ctx.cfg['name']}",
        **env,
    }
    conf = work / "config.yml"
    conf.write_text("".join(f"{k}: {json.dumps(v)}\n" for k, v in cfg.items()))
    conf.chmod(0o600)
    run(["fdroid", "update", "--rename-apks", "--delete-unknown"], cwd=work)


def cmd_publish_apk(ctx: Ctx, args) -> None:
    need("fdroid", "keytool")
    ctx.require_fresh_site()
    env = fdroid_env()
    app = ctx.app(args.app, "android")
    package = app["formats"]["android"].get("package")
    if not package:
        die(f"catalog/{app['slug']}.json: formats.android.package (the application ID) is required")
    site_fd = ctx.site / "fdroid"
    keep = ctx.cfg["fdroid"].get("keep_versions", 3)
    with tempfile.TemporaryDirectory(prefix="icesuite-fdroid-") as tmp:
        work = Path(tmp)
        for sub in ("repo", "metadata"):
            if (site_fd / sub).exists():
                shutil.copytree(site_fd / sub, work / sub)
            (work / sub).mkdir(exist_ok=True)
        for f in map(Path, args.files):
            if f.suffix != ".apk" or not f.is_file():
                die(f"{f}: not an .apk file")
            if f.stat().st_size >= GITHUB_FILE_LIMIT:
                die(f"{f}: {human(f.stat().st_size)} is over GitHub's 100 MB file limit")
            shutil.copyfile(f, work / "repo" / f.name)
        (work / "metadata" / f"{package}.yml").write_text(fdroid_metadata(ctx, app))
        fdroid_update(ctx, work, env)
        index = read_json(work / "repo" / "index-v1.json", {})
        versions = sorted(index.get("packages", {}).get(package, []), key=lambda p: p["versionCode"], reverse=True)
        if not versions:
            die(f"F-Droid found no APK for {package}; check the APK's application ID against the catalog")
        if len(versions) > keep:
            for old in versions[keep:]:
                info(f"pruning {old['apkName']}")
                (work / "repo" / old["apkName"]).unlink(missing_ok=True)
            fdroid_update(ctx, work, env)
        for sub in ("repo", "metadata"):
            shutil.rmtree(site_fd / sub, ignore_errors=True)
            shutil.copytree(work / sub, site_fd / sub)
    newest = versions[0]
    write_json(ctx.site / "meta" / "fdroid.json", {"fingerprint": fdroid_fingerprint(ctx, env)})
    entry = common_entry(args, args.version or newest.get("versionName"))
    entry.update({"package": package, "version_code": newest["versionCode"],
                  "file": f"fdroid/repo/{newest['apkName']}", "size": newest.get("size"),
                  "sha256": newest.get("hash")})
    ctx.record(app["slug"], "android", entry)
    build_site(ctx)
    maybe_push(ctx, args)


def cmd_fdroid_keygen(ctx: Ctx, args) -> None:
    need("keytool")
    d = Path(args.dir).expanduser().resolve()
    d.mkdir(parents=True, exist_ok=True, mode=0o700)
    ks = d / "keystore.p12"
    if ks.exists():
        die(f"{ks} exists; refusing to replace a signing key")
    pw = base64.urlsafe_b64encode(os.urandom(24)).decode()
    run(["keytool", "-genkeypair", "-keystore", ks, "-storetype", "PKCS12", "-alias", ctx.cfg["fdroid"]["key_alias"],
         "-keyalg", "RSA", "-keysize", "4096", "-validity", "10000", "-dname", f"CN={ctx.cfg['name']}",
         f"-storepass:file", _secret_file(d, pw)])
    (d / "env").write_text(f"export ICESUITE_FDROID_KEYSTORE={ks}\nexport ICESUITE_FDROID_KEYSTORE_PASS={pw}\n")
    (d / "env").chmod(0o600)
    (d / ".pass").unlink()
    info(f"created {ks}; load it with: . {d / 'env'}   (back up the whole folder: losing it means a new repo key)")


def _secret_file(d: Path, pw: str) -> Path:
    p = d / ".pass"
    p.write_text(pw)
    p.chmod(0o600)
    return p


# --------------------------------------------------------------------------------------------------------- windows

def gh_json(cmd: list[str]):
    return json.loads(out(["gh", *cmd]) or "[]")


WINDOWS_INDEX_SCHEMA = ROOT / "schemas" / "windows-index-v1.schema.json"
WINDOWS_FEED_SCHEMA = ROOT / "schemas" / "windows-feed-v1.schema.json"


def windows_arch(name: str, given: str | None) -> str:
    if given:
        return given
    n = name.lower()
    return "arm64" if ("arm64" in n or "aarch64" in n) else "x64"


INSTALLER_META_KEYS = ("silentArgs", "scopes", "identity")


def uninstall_key(slug: str) -> str:
    """The one uninstall key an app's .exe installer may have: installer.iss's AppId is IceSuite.<slug>, and Inno Setup
    adds _is1. The manager builds the same key from the app's id and accepts no other."""
    return f"IceSuite.{slug}_is1"


def read_installer_metas(paths, files: list, app: dict, version: str) -> dict:
    """installer.json files (tools/windows/prove-installer.ps1): how the manager runs, scopes and finds an installer,
    proven by installing it. Keyed by the proven installer's sha256: the fields are used for exactly that file, so an
    installer nobody proved never lists a scope. Returns {sha256: fields}."""
    slug, given, metas = app["slug"], {sha256(f): f for f in files}, {}
    for path in paths or []:
        meta = read_json(Path(path), None)
        if not isinstance(meta, dict) or set(meta) != {"installer", *INSTALLER_META_KEYS} and \
                set(meta) != {"installer", "scopes", "identity"} or not isinstance(meta["installer"], dict):
            die(f"{path}: expected a JSON object with installer, {', '.join(INSTALLER_META_KEYS)} (prove-installer.ps1)")
        digest = meta["installer"].get("sha256")
        if digest not in given:
            die(f"refuse to publish: {path} was proven on {meta['installer'].get('name')!r} ({digest}), which is none "
                "of the installers given")
        if meta["installer"].get("version") != version:
            die(f"refuse to publish: {path} was proven on version {meta['installer'].get('version')!r}, not {version!r}")
        if meta["installer"].get("product") != app["name"]:
            die(f"refuse to publish: the installer calls itself {meta['installer'].get('product')!r}, but the catalog's "
                f"name for {slug} is {app['name']!r}; the manager compares the two")
        key = meta["identity"].get("uninstallKey") if isinstance(meta["identity"], dict) else None
        if key is not None and key != uninstall_key(slug):
            die(f"refuse to publish: {path} has uninstallKey {key!r}; {slug}'s is {uninstall_key(slug)!r}")
        if key is not None and "silentArgs" not in meta:
            die(f"{path}: an .exe installer needs silentArgs")
        metas[digest] = {k: meta[k] for k in INSTALLER_META_KEYS if k in meta}
    return metas


def installer_entry(f: Path, args, base: str, metas: dict) -> dict:
    digest = sha256(f)
    return {"arch": windows_arch(f.name, args.arch), "type": f.suffix.lower().lstrip("."), "name": f.name,
            "url": base + f.name, "sha256": digest, "size": f.stat().st_size, **metas.get(digest, {})}


def windows_feed(ctx: Ctx, app: dict, args, entry: dict, base: str, release_url: str, files: list) -> dict:
    """windows/<app>.json, feed version 1 (schemas/windows-feed-v1.schema.json): newest release first, the newest
    windows.keep_releases kept. Every refusal happens here, so callers build it before they upload anything."""
    metas = read_installer_metas(args.installer_meta, files, app, args.version)
    if bool(args.publisher_subject) != bool(args.signed):
        die("--signed and --publisher-subject go together: a signed release names its certificate's subject")
    win = app["formats"].get("windows") or {}
    path = ctx.site / "windows" / f"{app['slug']}.json"
    old = read_json(path, {})
    releases = [r for r in old.get("releases", []) if r.get("version") != args.version] \
        if old.get("feedVersion") == 1 else []  # a feed from before v1 is replaced
    release = {"version": args.version, "published": entry["date"],
               "notesUrl": args.notes_url or win.get("notes_url") or release_url, "releaseUrl": release_url,
               "minManagerVersion": args.min_manager or win.get("min_manager_version") or "1.0.0",
               "signed": bool(args.signed),
               "installers": [installer_entry(f, args, base, metas) for f in files]}
    if entry.get("commit"):
        release["commit"] = entry["commit"]
    # one publisher per feed: it stays while a signed release is listed; after a change of certificate, releases the
    # old one signed go, because the manager would refuse them under the new subject
    publisher = {"subject": args.publisher_subject} if args.signed else old.get("publisher")
    if args.signed and old.get("publisher") not in (None, publisher):
        gone = [r["version"] for r in releases if r.get("signed")]
        releases = [r for r in releases if not r.get("signed")]
        if gone:
            info(f"new signing certificate: dropped from the feed, signed by the old one: {', '.join(gone)}")
    keep = ctx.cfg["windows"].get("keep_releases", 3)
    feed = {"feedVersion": 1, "app": app["slug"], "name": app["name"], "channel": ctx.cfg.get("channel", "test"),
            "homepage": app["homepage"], "updated": entry["date"], "releases": ([release] + releases)[:keep]}
    if publisher and any(r.get("signed") for r in feed["releases"]):
        feed["publisher"] = publisher
    errors = validate_schema(feed, read_json(WINDOWS_FEED_SCHEMA, None) or die(f"missing {WINDOWS_FEED_SCHEMA}"))
    if errors:
        die("the Windows feed would not match its v1 schema:\n  " + "\n  ".join(errors))
    return feed


def json_schema_regex(pattern: str) -> str:
    """A schema pattern for Python: a final $ means the end of the string, as in ECMAScript (Python's $ would also
    match before a trailing newline)."""
    return pattern[:-1] + r"\Z" if pattern.endswith("$") and not pattern.endswith("\\$") else pattern


def validate_schema(value, schema: dict, root: dict | None = None, where: str = "$") -> list[str]:
    """A small JSON Schema validator, enough for the schemas in schemas/ (type, const, enum, required, properties,
    additionalProperties: false, items, min/maxItems, uniqueItems, min/maxLength, min/maxProperties, minimum, pattern, allOf, not,
    if/then/else, $ref to #/$defs). No dependencies."""
    root = root or schema
    if "$ref" in schema:
        ref = schema["$ref"]
        if not ref.startswith("#/$defs/"):
            return [f"{where}: unsupported $ref {ref}"]
        return validate_schema(value, root["$defs"][ref.split("/")[-1]], root, where)
    errs = []
    types = {"object": dict, "array": list, "string": str, "boolean": bool, "null": type(None)}
    t = schema.get("type")
    if t == "integer":
        if not isinstance(value, int) or isinstance(value, bool):
            return [f"{where}: expected an integer"]
    elif t == "number":
        if not isinstance(value, (int, float)) or isinstance(value, bool):
            return [f"{where}: expected a number"]
    elif t and not isinstance(value, types[t]):
        return [f"{where}: expected {t}"]
    if "const" in schema and value != schema["const"]:
        errs.append(f"{where}: must be {schema['const']!r}")
    if "enum" in schema and value not in schema["enum"]:
        errs.append(f"{where}: must be one of {schema['enum']}")
    if isinstance(value, str):
        if len(value) < schema.get("minLength", 0):
            errs.append(f"{where}: too short")
        if "pattern" in schema and not re.search(json_schema_regex(schema["pattern"]), value):
            errs.append(f"{where}: {value!r} does not match {schema['pattern']}")
    if isinstance(value, (int, float)) and not isinstance(value, bool) and value < schema.get("minimum", value):
        errs.append(f"{where}: below {schema['minimum']}")
    if isinstance(value, dict):
        props = schema.get("properties", {})
        for k in schema.get("required", []):
            if k not in value:
                errs.append(f"{where}: missing {k!r}")
        for k, v in value.items():
            if k in props:
                errs += validate_schema(v, props[k], root, f"{where}.{k}")
            elif schema.get("additionalProperties") is False:
                errs.append(f"{where}: unexpected {k!r}")
    if isinstance(value, str) and len(value) > schema.get("maxLength", len(value)):
        errs.append(f"{where}: longer than {schema['maxLength']}")
    if isinstance(value, dict):
        if len(value) < schema.get("minProperties", 0):
            errs.append(f"{where}: needs at least {schema['minProperties']} key(s)")
        if len(value) > schema.get("maxProperties", len(value)):
            errs.append(f"{where}: at most {schema['maxProperties']} key(s)")
    for sub in schema.get("allOf", []):
        errs += validate_schema(value, sub, root, where)
    if "not" in schema and not validate_schema(value, schema["not"], root, where):
        errs.append(f"{where}: must not match {json.dumps(schema['not'])}")
    if "if" in schema:
        branch = schema.get("then") if not validate_schema(value, schema["if"], root, where) else schema.get("else")
        if branch:
            errs += validate_schema(value, branch, root, where)
    if isinstance(value, list):
        if len(value) < schema.get("minItems", 0):
            errs.append(f"{where}: needs at least {schema['minItems']} item(s)")
        if len(value) > schema.get("maxItems", len(value)):
            errs.append(f"{where}: at most {schema['maxItems']} item(s)")
        if schema.get("uniqueItems") and len({json.dumps(v, sort_keys=True) for v in value}) != len(value):
            errs.append(f"{where}: repeats an item")
        if "items" in schema:
            for i, v in enumerate(value):
                errs += validate_schema(v, schema["items"], root, f"{where}[{i}]")
    return errs


RELEASE_SCHEMA = ROOT / "schemas" / "release.schema.json"


def manifest_errors(ctx: Ctx, doc) -> list[str]:
    """Problems in the release section of an app's .icesuite.json, checked against its schema and the catalog."""
    if not isinstance(doc, dict) or not isinstance(doc.get("release"), dict):
        return ["no 'release' section"]
    rel = doc["release"]
    errors = validate_schema(rel, read_json(RELEASE_SCHEMA, None) or die(f"missing {RELEASE_SCHEMA}"), None, "release")
    checks, formats, artifacts = rel.get("checks"), rel.get("formats"), rel.get("artifacts")
    if isinstance(checks, list) and isinstance(rel.get("smokeWalk"), str) and rel["smokeWalk"] not in checks:
        errors.append(f"release.smokeWalk {rel['smokeWalk']!r} is not in release.checks")
    if isinstance(artifacts, dict) and isinstance(formats, dict):
        for k in artifacts:
            if k not in formats:
                errors.append(f"release.artifacts.{k}: no release.formats.{k}")
    slug = rel.get("app")
    cat = ctx.catalog.get(slug) if isinstance(slug, str) else None
    if isinstance(slug, str) and cat is None:
        errors.append(f"release.app {slug!r} is not in the catalog (have: {', '.join(ctx.catalog) or 'none'})")
    if cat is not None and isinstance(formats, dict):
        for fmt, spec in formats.items():
            cf = cat["formats"].get(fmt)
            if fmt == "image":
                if cf is None:
                    errors.append(f"release.formats.image: catalog/{slug}.json has no formats.image")
                elif isinstance(spec, dict):
                    for im in spec.get("images") or []:
                        if isinstance(im, dict) and im.get("name") not in (cf.get("images") or []):
                            errors.append(f"release.formats.image: {im.get('name')!r} is not in the catalog's images")
                continue
            if cf is None:
                errors.append(f"release.formats.{fmt}: catalog/{slug}.json has no formats.{fmt}")
            elif not isinstance(spec, dict):
                continue
            elif fmt == "flatpak" and spec.get("id") != cf.get("app_id"):
                errors.append(f"release.formats.flatpak.id {spec.get('id')!r} differs from the catalog's {cf.get('app_id')!r}")
            elif fmt == "jellyfin" and str(spec.get("guid", "")).lower() != str(cf.get("guid", "")).lower():
                errors.append(f"release.formats.jellyfin.guid {spec.get('guid')!r} differs from the catalog's {cf.get('guid')!r}")
    if cat is not None and isinstance(rel.get("channels"), list) and "stable" in rel["channels"] and not cat.get("stable"):
        info(f"warning: {slug} lists the stable channel but catalog/{slug}.json is not \"stable\": true")
    return errors


def cmd_check_manifest(ctx: Ctx, args) -> None:
    """Validate the release section of an app's .icesuite.json against its schema and the catalog (no site needed)."""
    doc = read_json(Path(args.path), None)
    errors = manifest_errors(ctx, doc)
    if errors:
        print("\n".join(errors), file=sys.stderr)
        die(f"{args.path}: {len(errors)} problem(s) in the release manifest")
    rel = doc["release"]
    print(f"ok: {rel['app']} release manifest ({', '.join(rel['formats'])})")


# ------------------------------------------------------------------------------------ central publisher (P2c)
# verify-run decides whether a workflow run of an app may be published, from GitHub's own records and never from the
# caller: docs/P2-DESIGN.md, decision 2, checks 1-5. Only the app slug, the run ID and the commit come from outside.

GITHUB_API = "https://api.github.com"
ARTIFACT_MAX_BYTES = 2 * 1024 ** 3
DIGEST_RE = re.compile(r"sha256:[0-9a-f]{64}")


def gh_api_base() -> str:
    return (os.environ.get("ICESUITE_GITHUB_API") or GITHUB_API).rstrip("/")


def gh_open(path: str, accept: str = "application/vnd.github+json"):
    """GET a path of the GitHub API. The token goes only to the API host: on a redirect (artifact downloads go to
    blob storage) urllib drops unredirected headers, so the token is never sent on."""
    if not path.startswith("/"):
        die(f"internal: GitHub API path must start with '/': {path}")
    req = urllib.request.Request(gh_api_base() + path, headers={
        "Accept": accept, "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "icesuite-release"})
    token = os.environ.get("ICESUITE_GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        req.add_unredirected_header("Authorization", f"Bearer {token}")
    try:
        return urllib.request.urlopen(req, timeout=120)
    except urllib.error.HTTPError as exc:
        die(f"GitHub API {path}: HTTP {exc.code} {exc.reason}")
    except urllib.error.URLError as exc:
        die(f"GitHub API {path}: {exc.reason}")


def gh_get(path: str):
    with gh_open(path) as r:
        return json.load(r)


def check_runs_of(repo: str, sha: str) -> list[dict]:
    runs, page = [], 1
    while True:
        data = gh_get(f"/repos/{repo}/commits/{sha}/check-runs?filter=all&per_page=100&page={page}")
        batch = data.get("check_runs") or []
        runs += batch
        if len(batch) < 100 or page >= 20:
            return runs
        page += 1


def safe_extract(zp: Path, dest: Path) -> list[str]:
    """Extract a zip refusing absolute paths, '..' and symlinks. Returns the member names."""
    names = []
    with zipfile.ZipFile(zp) as z:
        for m in z.infolist():
            name = m.filename
            parts = Path(name).parts
            if name.startswith(("/", "\\")) or ".." in parts or re.match(r"^[A-Za-z]:", name):
                die(f"refuse to publish: the artifact holds an unsafe path {name!r}")
            if (m.external_attr >> 16) & 0o170000 == 0o120000:
                die(f"refuse to publish: the artifact holds a symlink {name!r}")
            names.append(name)
        z.extractall(dest)
    return names


def cmd_verify_run(ctx: Ctx, args) -> None:
    slug, run_id, commit, fmt = args.app, args.run_id, args.commit.lower(), args.format
    if not re.fullmatch(r"[0-9]{1,20}", run_id):
        die("--run-id must be a number")
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        die("--commit must be the full 40-character commit SHA")
    app = ctx.app(slug, fmt)
    repo = app.get("repo")
    if not repo:
        die(f"catalog/{slug}.json has no 'repo'; the publisher takes the repository only from the catalog")

    # 1. the run belongs to the app's repository and is this commit
    run = gh_get(f"/repos/{repo}/actions/runs/{run_id}")
    if str(run.get("id")) != run_id or (run.get("repository") or {}).get("full_name") != repo:
        die(f"refuse to publish: run {run_id} is not a run of {repo}")
    if run.get("head_sha") != commit:
        die(f"refuse to publish: run {run_id} built {run.get('head_sha')}, not {commit}")
    if run.get("status") == "completed" and run.get("conclusion") != "success":
        die(f"refuse to publish: run {run_id} finished {run.get('conclusion')}")

    # 2. the run comes from the app's default branch, not a pull request or a fork, and the commit is on that branch
    branch = gh_get(f"/repos/{repo}").get("default_branch")
    if not branch:
        die(f"GitHub reports no default branch for {repo}")
    if run.get("event") not in ("push", "workflow_dispatch"):
        die(f"refuse to publish: run {run_id} was started by {run.get('event')!r}, not a push or a dispatch")
    if run.get("head_branch") != branch:
        die(f"refuse to publish: run {run_id} is on {run.get('head_branch')!r}, not the default branch {branch!r}")
    if (run.get("head_repository") or {}).get("full_name") != repo:
        die(f"refuse to publish: run {run_id} built a commit from another repository (a fork)")
    cmp = gh_get(f"/repos/{repo}/compare/{commit}...{urllib.request.quote(branch, safe='')}")
    if cmp.get("status") not in ("ahead", "identical") or cmp.get("behind_by") != 0:
        die(f"refuse to publish: {commit[:12]} is not on {repo}'s {branch} (compare: {cmp.get('status')})")

    # 3. the run is the workflow the app's manifest names, read from the default branch
    with gh_open(f"/repos/{repo}/contents/.icesuite.json?ref={urllib.request.quote(branch, safe='')}",
                 accept="application/vnd.github.raw+json") as r:
        raw = r.read(1 << 20)
    try:
        doc = json.loads(raw)
    except ValueError:
        die(f"{repo}'s .icesuite.json on {branch} is not JSON")
    errors = manifest_errors(ctx, doc)
    if errors:
        die(f"refuse to publish: {repo}'s release manifest on {branch} has problems: " + "; ".join(errors))
    rel = doc["release"]
    if rel["app"] != slug:
        die(f"refuse to publish: {repo}'s release manifest is for {rel['app']!r}, not {slug!r}")
    if "test" not in rel["channels"]:
        die(f"refuse to publish: {slug}'s release manifest does not list the test channel")
    if run.get("path") != rel["workflow"]:
        die(f"refuse to publish: run {run_id} is {run.get('path')!r}, not the release workflow {rel['workflow']!r}")
    name = (rel.get("artifacts") or {}).get(fmt)
    if not name:
        die(f"refuse to publish: {slug}'s release manifest names no release.artifacts.{fmt}")

    # 4. every named check is green on the commit, as a GitHub Actions check run. A check this run made counts from
    # this run only (its newest attempt), so another run of the same commit can't stand in for a failed job here;
    # a check from another workflow (a separate smoke walk) counts by its newest run on the commit.
    suite = run.get("check_suite_id")
    by_name: dict[str, list] = {}
    for cr in check_runs_of(repo, commit):
        by_name.setdefault(cr.get("name"), []).append(cr)
    checks, red = [], []
    for want in rel["checks"]:
        found = by_name.get(want, [])
        own = [c for c in found if suite is not None and (c.get("check_suite") or {}).get("id") == suite]
        pool = own or found
        found = [max(pool, key=lambda c: (str(c.get("started_at") or ""), int(c.get("id") or 0)))] if pool else []
        ok = bool(found) and all(c.get("status") == "completed" and c.get("conclusion") == "success"
                                 and (c.get("app") or {}).get("slug") == "github-actions" for c in found)
        if not ok:
            red.append(f"{want} ({', '.join(str(c.get('conclusion') or c.get('status')) for c in found) or 'missing'})")
        for c in found:
            checks.append({"name": want, "conclusion": str(c.get("conclusion")), "url": str(c.get("html_url") or "")})
    if red:
        die("refuse to publish: these checks are not green on the commit: " + ", ".join(red))

    # 5. the artifact, by name, from this run only; its digest is computed here and must equal GitHub's
    arts = gh_get(f"/repos/{repo}/actions/runs/{run_id}/artifacts?name={urllib.request.quote(name, safe='')}&per_page=100")
    arts = [a for a in arts.get("artifacts") or [] if a.get("name") == name
            and str((a.get("workflow_run") or {}).get("id")) == run_id]
    if len(arts) != 1:
        die(f"refuse to publish: run {run_id} has {len(arts)} artifacts named {name!r}, not exactly one")
    art = arts[0]
    if art.get("expired"):
        die(f"refuse to publish: artifact {name!r} of run {run_id} has expired")
    reported = art.get("digest")
    if not isinstance(reported, str) or not DIGEST_RE.fullmatch(reported):
        die(f"refuse to publish: GitHub reports no sha256 digest for artifact {name!r} ({reported!r})")
    if not isinstance(art.get("size_in_bytes"), int) or art["size_in_bytes"] > ARTIFACT_MAX_BYTES:
        die(f"refuse to publish: artifact {name!r} is {art.get('size_in_bytes')} bytes")
    outdir = Path(args.out)
    if outdir.exists() and any(outdir.iterdir()):
        die(f"--out {outdir} must be empty")
    outdir.mkdir(parents=True, exist_ok=True)
    zp = outdir / "artifact.zip"
    h, size = hashlib.sha256(), 0
    with gh_open(f"/repos/{repo}/actions/artifacts/{int(art['id'])}/zip", accept="*/*") as r, open(zp, "wb") as f:
        for chunk in iter(lambda: r.read(1 << 20), b""):
            size += len(chunk)
            if size > ARTIFACT_MAX_BYTES:
                die(f"refuse to publish: artifact {name!r} is larger than {human(ARTIFACT_MAX_BYTES)}")
            h.update(chunk)
            f.write(chunk)
    computed = "sha256:" + h.hexdigest()
    if computed != reported:
        zp.unlink()
        die(f"refuse to publish: the downloaded artifact {name!r} has {computed}, but GitHub reports {reported} "
            f"for run {run_id}")
    files = safe_extract(zp, outdir / "files")
    write_json(outdir / "checks.json", checks)
    verified = {"app": slug, "repo": repo, "format": fmt, "run_id": int(run_id), "run_url": run.get("html_url"),
                "commit": commit, "branch": branch, "workflow": rel["workflow"], "artifact": name,
                "artifact_id": art["id"], "github_digest": reported, "sha256": computed, "files": files,
                "version": f"git-{commit[:7]}"}
    write_json(outdir / "verified.json", verified)
    info(f"verified run {run_id} of {repo} at {commit[:12]}: {len(rel['checks'])} checks green, "
         f"artifact {name!r} {computed}")


# ------------------------------------------------------------------------------------------------------- image (P2d)
# image.yml uploads one OCI archive per platform (with its SBOM and provenance attestations) plus image.json and
# SHA256SUMS. publish-image assembles the multi-platform index from those archives itself, pushes it by digest with
# skopeo (--preserve-digests, so the registry holds exactly these bytes) and tags it. Images are never rebuilt.

OCI_INDEX = "application/vnd.oci.image.index.v1+json"
DOCKER_LIST = "application/vnd.docker.distribution.manifest.list.v2+json"
LOCAL_REGISTRIES = re.compile(r"(localhost|127\.0\.0\.1)(:[0-9]+)?")


def oci_blob(layout: Path, digest: str) -> Path:
    algo, _, hexd = digest.partition(":")
    if algo != "sha256" or not re.fullmatch(r"[0-9a-f]{64}", hexd):
        die(f"refuse to publish: unexpected digest {digest!r} in the image")
    return layout / "blobs" / "sha256" / hexd


def assemble_oci_index(files: Path, meta: dict, work: Path) -> tuple[Path, str, list[str]]:
    """One OCI layout holding every platform's archive and a new index over all their manifests.
    Returns (layout, the index's digest, the image platforms)."""
    import tarfile
    layout = work / "layout"
    (layout / "blobs" / "sha256").mkdir(parents=True)
    manifests, seen = [], set()
    for i, name in enumerate(meta.get("files") or []):
        tar = files / name
        if not re.fullmatch(r"[A-Za-z0-9._-]+\.tar", name) or not tar.is_file():
            die(f"refuse to publish: image.json names {name!r}, which is not an archive in the artifact")
        part = work / f"part{i}"
        with tarfile.open(tar) as t:
            t.extractall(part, filter="data")
        for blob in (part / "blobs" / "sha256").iterdir():
            if sha256(blob) != blob.name:
                die(f"refuse to publish: {name} holds a blob whose content isn't its digest ({blob.name[:12]})")
            dest = layout / "blobs" / "sha256" / blob.name
            if not dest.exists():
                shutil.copyfile(blob, dest)
        for d in read_json(part / "index.json", {}).get("manifests") or []:
            if d.get("mediaType") in (OCI_INDEX, DOCKER_LIST):
                inner = json.loads(oci_blob(part, d["digest"]).read_text())
                todo = inner.get("manifests") or []
            else:
                todo = [d]
            for m in todo:
                m = {k: v for k, v in m.items() if k in ("mediaType", "digest", "size", "platform", "annotations")}
                if m["digest"] not in seen:
                    seen.add(m["digest"])
                    manifests.append(m)
    for m in manifests:
        if not oci_blob(layout, m["digest"]).exists():
            die(f"refuse to publish: the archives lack manifest {m['digest'][:19]}")
    is_att = lambda m: (m.get("annotations") or {}).get("vnd.docker.reference.type") == "attestation-manifest"
    platforms = []
    for m in manifests:
        if not is_att(m):
            p = m.get("platform") or {}
            platforms.append("/".join(x for x in (p.get("os"), p.get("architecture"), p.get("variant")) if x))
    if sorted(platforms) != sorted(set(platforms)) or sorted(platforms) != sorted(meta.get("platforms") or []):
        die(f"refuse to publish: the archives hold platforms {platforms}, image.json says {meta.get('platforms')}")
    data = json.dumps({"schemaVersion": 2, "mediaType": OCI_INDEX, "manifests": manifests},
                      separators=(",", ":")).encode()
    digest = "sha256:" + hashlib.sha256(data).hexdigest()
    oci_blob(layout, digest).write_bytes(data)
    (layout / "oci-layout").write_text('{"imageLayoutVersion":"1.0.0"}')
    write_json(layout / "index.json", {"schemaVersion": 2, "manifests": [{
        "mediaType": OCI_INDEX, "digest": digest, "size": len(data),
        "annotations": {"org.opencontainers.image.ref.name": "publish"}}]})
    return layout, digest, sorted(platforms)


def image_record_key(name: str) -> str:
    return f"image@{name}"


def cmd_publish_image(ctx: Ctx, args) -> None:
    need("skopeo")
    if not args.artifact_zip:
        die("publish-image publishes image.yml's artifact: give --artifact-zip")
    if args.registry_override and args.push:
        die("--registry-override is for tests: it can't be combined with --push")
    ctx.require_fresh_site()
    app = ctx.app(args.app, "image")
    tag = "test"  # the only tag before P3's promote; never latest or stable
    tmp = Path(tempfile.mkdtemp(prefix="icesuite-image-"))
    try:
        files = tmp / "files"
        safe_extract(Path(args.artifact_zip), files)
        sums = files / "SHA256SUMS"
        if not sums.is_file() or not (files / "image.json").is_file():
            die(f"{args.artifact_zip}: expected image.json, SHA256SUMS and the OCI archives (image.yml's artifact)")
        listed = dict(reversed(l.split(None, 1)) for l in sums.read_text().splitlines() if l.strip())
        for f in sorted(p.name for p in files.iterdir() if p.name != "SHA256SUMS"):
            if listed.get(f, "").lower() != sha256(files / f):
                die(f"{args.artifact_zip}: {f} does not match its SHA256SUMS")
        meta = read_json(files / "image.json", {})
        name = meta.get("image", "")
        if name not in (app["formats"]["image"].get("images") or []):
            die(f"refuse to publish: image {name!r} is not one of catalog/{app['slug']}.json's formats.image.images")
        scan = meta.get("scan") or {}
        if scan.get("result") != "passed" or "CRITICAL" not in str(scan.get("severity", "")).split(","):
            die(f"refuse to publish: image.json records no passed vulnerability scan covering CRITICAL ({scan or 'none'})")
        target = name
        if args.registry_override:
            if not LOCAL_REGISTRIES.fullmatch(args.registry_override):
                die("--registry-override is for tests: localhost or 127.0.0.1 only")
            target = args.registry_override + "/" + name.split("/", 1)[1]
        local = bool(LOCAL_REGISTRIES.fullmatch(target.split("/", 1)[0]))
        dest_tls, src_tls = (["--dest-tls-verify=false"], ["--src-tls-verify=false"]) if local else ([], [])
        layout, digest, platforms = assemble_oci_index(files, meta, tmp)

        def resolves(ref: str) -> str:
            raw = subprocess.run(["skopeo", "inspect", "--raw", *(["--tls-verify=false"] if local else []),
                                  f"docker://{ref}"], capture_output=True, check=True).stdout
            return "sha256:" + hashlib.sha256(raw).hexdigest()

        # 1. push by digest: no tag moves yet, so a failure below leaves the tag and the site as they were
        run(["skopeo", "copy", "--all", "--preserve-digests", "--quiet", *dest_tls,
             f"oci:{layout}:publish", f"docker://{target}@{digest}"])
        if resolves(f"{target}@{digest}") != digest:
            die(f"the registry does not hold {target}@{digest} as pushed; nothing tagged or recorded")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    # 2. record it and push the site; 3. only then move the tag (a registry-side copy of the pushed index)
    entry = common_entry(args, args.version)
    entry.update({"image": name, "tag": tag, "digest": digest, "platforms": platforms,
                  "scan": {k: scan[k] for k in ("tool", "severity", "result") if k in scan}})
    if target != name:
        entry["registry"] = target.split("/", 1)[0]
    ctx.record(app["slug"], image_record_key(name), entry)
    build_site(ctx)
    maybe_push(ctx, args)
    run(["skopeo", "copy", "--all", "--preserve-digests", "--quiet", *src_tls, *dest_tls,
         f"docker://{target}@{digest}", f"docker://{target}:{tag}"])
    if resolves(f"{target}:{tag}") != digest:
        die(f"{target}:{tag} does not resolve to {digest} after the move; the site records {digest}: publish again")
    info(f"published {target}:{tag} = {digest} ({', '.join(platforms)})")


def cmd_publish_windows(ctx: Ctx, args) -> None:
    ctx.require_fresh_site()
    app = ctx.app(args.app, "windows")
    repo = ctx.cfg["github_repo"]
    files = [Path(f) for f in args.files]
    for f in files:
        if not f.is_file():
            die(f"{f}: no such file")
        if f.suffix.lower() not in (".exe", ".msi", ".msix", ".zip"):
            die(f"{f}: expected .exe, .msi, .msix or .zip")
        if f.stat().st_size >= 2 * 1024 ** 3:
            die(f"{f}: GitHub release assets must be under 2 GB")
    tag = f"{app['slug']}-v{safe_tag(args.version)}"
    # build and check the whole feed before the upload below: re-publishing a version replaces files the live feed
    # links to, so a refusal after it would come too late
    base = f"https://github.com/{repo}/releases/download/{tag}/"
    release_url = f"https://github.com/{repo}/releases/tag/{tag}"
    entry = common_entry(args, args.version)
    entry.update({"tag": tag, "release_url": release_url,
                  "files": [{"name": f.name, "url": base + f.name, "size": f.stat().st_size, "sha256": sha256(f)}
                            for f in files]})
    feed = windows_feed(ctx, app, args, entry, base, release_url, files)
    title = f"{app['name']} {args.version}" + (f" ({args.commit})" if args.commit else "")
    notes = args.notes or f"Test build of {app['name']}. Not a release; see {ctx.url()}"
    if args.dry_run:
        info(f"dry run: would create pre-release {tag} on {repo} with {', '.join(f.name for f in files)}")
    else:
        need("gh")
        exists = subprocess.run(["gh", "release", "view", tag, "--repo", repo], capture_output=True).returncode == 0
        if exists:
            run(["gh", "release", "upload", tag, *files, "--repo", repo, "--clobber"])
        else:
            run(["gh", "release", "create", tag, *files, "--repo", repo, "--prerelease", "--title", title,
                 "--notes", notes, "--target", ctx.cfg.get("source_branch", "main")])
        keep = ctx.cfg["windows"].get("keep_releases", 3)
        rels = [r for r in gh_json(["release", "list", "--repo", repo, "--limit", "500",
                                    "--json", "tagName,createdAt"]) if r["tagName"].startswith(app["slug"] + "-v")]
        rels.sort(key=lambda r: r["createdAt"], reverse=True)
        queue_release_deletes(ctx, repo, {r["tagName"] for r in rels[keep:]}, keep_tag=tag)
    write_json(ctx.site / "windows" / f"{app['slug']}.json", feed)
    ctx.record(app["slug"], "windows", entry)
    build_site(ctx)
    maybe_push(ctx, args)


# -------------------------------------------------------------------------------------------------------- jellyfin

JELLYFIN_VERSION_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)-(alpha|beta)\.(\d{1,2})$")


def jellyfin_plugin_version(version: str, channel: str) -> str:
    """0.1.0-alpha.N -> 0.1.0.N; 0.1.0-beta.N -> 0.1.0.(100+N). N is 1-99."""
    m = JELLYFIN_VERSION_RE.match(version)
    if not m:
        die(f"--version '{version}' must look like 0.1.0-alpha.1 or 0.1.0-beta.1 (N from 1 to 99)")
    major, minor, patch, tag, n = m.groups()
    if tag != channel:
        die(f"version {version} is a {tag} build but --channel is {channel}")
    n = int(n)
    if not 1 <= n <= 99:
        die(f"--version '{version}': the pre-release number must be 1 to 99")
    return f"{major}.{minor}.{patch}.{n if tag == 'alpha' else 100 + n}"


def version_key(v: str) -> tuple:
    return tuple(int(x) for x in v.split("."))


def md5(path: Path) -> str:
    h = hashlib.md5()  # Jellyfin manifests specify MD5 checksums
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def tag_of_url(url: str) -> str:
    return url.split("/download/", 1)[1].split("/", 1)[0] if "/download/" in url else ""


def cmd_publish_jellyfin(ctx: Ctx, args) -> None:
    ctx.require_fresh_site()
    app = ctx.app(args.app, "jellyfin")
    jf = app["formats"]["jellyfin"]
    for key in ("guid", "category", "image"):
        if not jf.get(key):
            die(f"catalog/{app['slug']}.json: formats.jellyfin.{key} is required")
    channel = args.channel
    plugin_version = jellyfin_plugin_version(args.version, channel)
    target_abi = args.target_abi or jf.get("target_abi")
    if not target_abi:
        die("no target ABI: pass --target-abi or set formats.jellyfin.target_abi in the catalog")
    repo = ctx.cfg["github_repo"]
    files = [Path(f) for f in args.files]
    for f in files:
        if not f.is_file():
            die(f"{f}: no such file")
        if not (f.suffix.lower() == ".zip" or f.name.endswith(".tar.gz") or f.name == "SHA256SUMS"):
            die(f"{f}: expected the plugin .zip, helper or source .tar.gz bundles, or SHA256SUMS")
        if f.stat().st_size >= 2 * 1024 ** 3:
            die(f"{f}: GitHub release assets must be under 2 GB")
    zips = [f for f in files if f.suffix.lower() == ".zip"]
    if len(zips) != 1:
        die(f"expected exactly one plugin .zip, got {len(zips)}")
    plugin_zip = zips[0]
    changelog = args.notes
    if args.changelog_file:
        changelog = Path(args.changelog_file).read_text().strip()
    changelog = changelog or f"{app['name']} {args.version}"
    keep = ctx.cfg["jellyfin"].get("keep_versions", 3)
    tag = f"{app['slug']}-v{safe_tag(args.version)}"
    title = f"{app['name']} {args.version}" + (f" ({args.commit})" if args.commit else "")
    notes = args.notes or f"Test build of the {app['name']} Jellyfin plugin ({channel}). Not a release; see {ctx.url()}"
    base = f"https://github.com/{repo}/releases/download/{tag}/"

    # the manifest: existing versions of this app plus the new one, newest first, newest `keep` only
    mpath = ctx.site / "jellyfin" / channel / "manifest.json"
    manifest = read_json(mpath, [])
    old = next((p for p in manifest if p.get("guid") == jf["guid"]), {})
    image_name = f"{app['slug']}.png"
    versions = [v for v in old.get("versions", []) if v["version"] != plugin_version]
    versions.append({"version": plugin_version, "changelog": changelog, "targetAbi": target_abi,
                     "sourceUrl": base + plugin_zip.name, "checksum": md5(plugin_zip), "timestamp": now()})
    versions.sort(key=lambda v: version_key(v["version"]), reverse=True)
    kept, dropped = versions[:keep], versions[keep:]
    plugin = {"guid": jf["guid"], "name": app["name"], "description": app["summary"],
              "overview": app.get("description") or app["summary"], "owner": jf.get("owner", "Stealthx3"),
              "category": jf["category"], "imageUrl": ctx.url(f"jellyfin/images/{image_name}"), "versions": kept}
    if old:
        manifest = [plugin if p.get("guid") == jf["guid"] else p for p in manifest]
    else:
        manifest.append(plugin)

    if args.dry_run:
        info(f"dry run: would create pre-release {tag} on {repo} with {', '.join(f.name for f in files)}")
    else:
        need("gh")
        exists = subprocess.run(["gh", "release", "view", tag, "--repo", repo], capture_output=True).returncode == 0
        if exists:
            run(["gh", "release", "upload", tag, *files, "--repo", repo, "--clobber"])
        else:
            run(["gh", "release", "create", tag, *files, "--repo", repo, "--prerelease", "--title", title,
                 "--notes", notes, "--target", ctx.cfg.get("source_branch", "main")])
        # retention: releases of this app and channel that are no longer in the manifest go, with their tags
        keep_tags = {tag_of_url(v["sourceUrl"]) for v in kept}
        marker = f"-{channel}."
        rels = [r["tagName"] for r in gh_json(["release", "list", "--repo", repo, "--limit", "500",
                                               "--json", "tagName"])
                if r["tagName"].startswith(app["slug"] + "-v") and marker in r["tagName"]]
        queue_release_deletes(ctx, repo, set(rels) - keep_tags, keep_tag=tag)
    if dropped:
        info(f"manifest keeps the newest {keep}; dropped {', '.join(v['version'] for v in dropped)}")

    write_json(mpath, manifest)
    img = ctx.site / "jellyfin" / "images" / image_name
    img.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ctx.base / jf["image"], img)

    entry = common_entry(args, args.version)
    entry.update({"plugin_version": plugin_version, "channel": channel, "tag": tag,
                  "release_url": f"https://github.com/{repo}/releases/tag/{tag}",
                  "files": [{"name": f.name, "url": base + f.name, "size": f.stat().st_size, "sha256": sha256(f)}
                            for f in files]})
    ctx.record(app["slug"], f"jellyfin-{channel}", entry)
    build_site(ctx)
    maybe_push(ctx, args)


# ------------------------------------------------------------------------------------------------------------- git

def git(ctx: Ctx, *a, **kw):
    return run(["git", "-C", ctx.site, *a], **kw)


def git_out(ctx: Ctx, *a) -> str:
    return out(["git", "-C", ctx.site, *a]).strip()


def remote_url(ctx: Ctx) -> str:
    return os.environ.get("ICESUITE_REMOTE") or f"https://github.com/{ctx.cfg['github_repo']}.git"


# Releases that retention drops are deleted only after the site that stops linking to them is live: a publish
# queues them in the site checkout's .git (never pushed), a successful push deletes them, and sync forgets them.

def pending_deletes_path(ctx: Ctx) -> Path:
    return ctx.site / ".git" / "icesuite-pending-deletes.json"


def queue_release_deletes(ctx: Ctx, repo: str, tags, keep_tag: str | None = None) -> None:
    path = pending_deletes_path(ctx)
    queue = [d for d in read_json(path, []) if d["tag"] != keep_tag]
    for t in sorted(tags):
        if t != keep_tag and {"repo": repo, "tag": t} not in queue:
            queue.append({"repo": repo, "tag": t})
    write_json(path, queue)
    if queue:
        info(f"after the next successful push: delete release(s) {', '.join(d['tag'] for d in queue)}")


def apply_release_deletes(ctx: Ctx) -> None:
    path = pending_deletes_path(ctx)
    queue = read_json(path, [])
    if not queue:
        return
    need("gh")
    left = []
    for d in queue:
        r = subprocess.run(["gh", "release", "delete", d["tag"], "--repo", d["repo"], "--cleanup-tag", "--yes"])
        if r.returncode:
            left.append(d)
    if left:
        write_json(path, left)
        info(f"warning: could not delete {', '.join(d['tag'] for d in left)}; the next push tries again")
    else:
        path.unlink()


def cmd_sync(ctx: Ctx, args) -> None:
    branch = ctx.cfg["pages_branch"]
    if not (ctx.site / ".git").exists():
        ctx.site.parent.mkdir(parents=True, exist_ok=True)
        run(["git", "clone", "--depth", "1", "--single-branch", "--branch", branch, remote_url(ctx), ctx.site])
        return
    dirty = git_out(ctx, "status", "--porcelain")
    if dirty and not args.force:
        die(f"{ctx.site} has unpushed changes; run 'icesuite.py push' first, or 'sync --force' to discard them")
    git(ctx, "fetch", "--depth", "1", "origin", f"+refs/heads/{branch}:refs/remotes/origin/{branch}")
    git(ctx, "checkout", "-q", "-B", branch, f"refs/remotes/origin/{branch}")
    git(ctx, "reset", "-q", "--hard", f"refs/remotes/origin/{branch}")
    git(ctx, "clean", "-q", "-fdx")
    if pending_deletes_path(ctx).exists():
        info("dropped the queued release deletions of the discarded publish")
        pending_deletes_path(ctx).unlink()


def site_room(ctx: Ctx) -> tuple[int, list[str]]:
    """Says how big the site is and how much room is left, warning from site_warn_mb on. Refuses nothing itself:
    returns the bytes left (negative over site_limit_mb) and the files too large for GitHub."""
    total, big = 0, []
    for p in ctx.site.rglob("*"):
        if ".git" in p.relative_to(ctx.site).parts[:1] or not p.is_file() or p.is_symlink():
            continue
        if "/tmp/" in f"/{p.relative_to(ctx.site).as_posix()}" and "flatpak/repo" in p.as_posix():
            continue
        size = p.stat().st_size
        total += size
        if size >= GITHUB_FILE_LIMIT:
            big.append(f"{p.relative_to(ctx.site)} ({human(size)})")
    mb = 1024 * 1024
    limit, warn = ctx.cfg.get("site_limit_mb", 950) * mb, ctx.cfg.get("site_warn_mb", 800) * mb
    left = limit - total
    info(f"site size {human(total)} of {human(limit)}: " + (f"{human(left)} left" if left >= 0 else f"{human(-left)} too much"))
    if total >= warn:
        info(f"warning: the site has reached {human(warn)}; push refuses above {human(limit)} "
             "(GitHub Pages sites are limited to 1 GB)")
    return left, big


def check_limits(ctx: Ctx) -> None:
    left, big = site_room(ctx)
    if big:
        die("files over GitHub's 100 MB limit: " + ", ".join(big))
    if left < 0:
        die("the site is over the size budget; lower flatpak.prune_depth, apt.keep_versions or fdroid.keep_versions")


def push_message(ctx: Ctx) -> str:
    lines = [f"{ctx.cfg['name']}: published builds"]
    hist = read_json(ctx.site / "meta" / "history.json", [])
    if hist:
        h = hist[0]
        lines[0] = f"Publish {h['app']} {h['format']} {h.get('version') or ''}".rstrip()
    lines.append("")
    for slug, fmts in sorted(ctx.builds().items()):
        for fmt, e in sorted(fmts.items()):
            lines.append(f"- {slug} {fmt}: {e.get('version')}" + (f" ({e['commit']})" if e.get("commit") else ""))
    return "\n".join(lines) + "\n"


def live_head(ctx: Ctx, branch: str) -> "str | None":
    """The commit the branch is at on the remote: "" if there is no such branch, None if the remote can't be read."""
    r = subprocess.run(["git", "-C", ctx.site, "ls-remote", "origin", f"refs/heads/{branch}"], capture_output=True, text=True)
    return None if r.returncode else r.stdout.split("\t")[0].strip()


def cmd_push(ctx: Ctx, args) -> None:
    ctx.require_site()
    branch = ctx.cfg["pages_branch"]
    check_limits(ctx)
    check_rebases(ctx.site / "flatpak" / "repo")
    git(ctx, "add", "-A")
    has_head = subprocess.run(["git", "-C", ctx.site, "rev-parse", "-q", "--verify", "HEAD"],
                              capture_output=True).returncode == 0
    if has_head and subprocess.run(["git", "-C", ctx.site, "diff", "--cached", "--quiet", "HEAD"]).returncode == 0:
        info("nothing to publish")
        apply_release_deletes(ctx)
        return
    tree = git_out(ctx, "write-tree")
    msg = (args.message or push_message(ctx)).rstrip("\n") + f"\n\nTool: {tool_stamp()}\n"
    # a parentless commit: the Pages branch holds only the current site, so its history never grows
    commit = out(["git", "-C", ctx.site, "commit-tree", tree], input=msg).strip()
    base = subprocess.run(["git", "-C", ctx.site, "rev-parse", "-q", "--verify", f"refs/remotes/origin/{branch}"],
                          capture_output=True, text=True).stdout.strip()
    lease = f"--force-with-lease=refs/heads/{branch}:{base}"
    try:
        git(ctx, "-c", "push.negotiate=true", "push", lease, "origin", f"{commit}:refs/heads/{branch}")
    except subprocess.CalledProcessError:
        # git fails the same way for a lost race, a refused login and a lost connection, so ask where the branch is now
        live = live_head(ctx, branch)
        if live == base:  # the winner of a race may still be writing the branch
            time.sleep(3)
            live = live_head(ctx, branch)
        if live is None:
            die(f"push failed, and {branch} can't be read to tell whether it moved: see git's message above. "
                "Run 'sync' and look before publishing again")
        if live == base:
            die(f"push failed, and not because someone else published: see git's message above. {branch} is unchanged")
        if live != commit:
            die("push refused: someone published since your last sync. Run 'sync --force', publish again, then push",
                EXIT_CONFLICT)
        info("git reported a failed push, but it is live: only the answer was lost")
    git(ctx, "update-ref", f"refs/remotes/origin/{branch}", commit)
    git(ctx, "checkout", "-q", "-B", branch, commit)
    info(f"pushed {commit[:12]} to {branch}; Pages redeploys in about a minute: {ctx.url()}")
    apply_release_deletes(ctx)


def maybe_push(ctx: Ctx, args) -> None:
    if getattr(args, "push", False):
        cmd_push(ctx, argparse.Namespace(message=None))
    else:
        info("site updated locally; run 'icesuite.py push' to publish")


def cmd_check(ctx: Ctx, args) -> None:
    ctx.require_site()
    check_limits(ctx)
    check_rebases(ctx.site / "flatpak" / "repo")
    schema = read_json(WINDOWS_FEED_SCHEMA, None)
    bad = 0
    for f in sorted((ctx.site / "windows").glob("*.json")):
        if f.name == "index.json":
            for err in validate_schema(read_json(f, {}), read_json(WINDOWS_INDEX_SCHEMA, None)):
                print(f"windows/index.json: {err}", file=sys.stderr); bad += 1
            if read_json(f, {}) != windows_index(ctx):
                print("windows/index.json: differs from the feeds (run build-site)", file=sys.stderr); bad += 1
            continue
        feed = read_json(f, {})
        if feed.get("feedVersion") != 1:
            info(f"{f.name}: a Windows feed from before v1; the next publish-windows rewrites it")
            continue
        for err in validate_schema(feed, schema):
            print(f"windows/{f.name}: {err}", file=sys.stderr); bad += 1
    if windows_index(ctx) and not (ctx.site / "windows" / "index.json").exists():
        print("windows/index.json: missing, so the manager's catalog can't load (run build-site)", file=sys.stderr); bad += 1
    if bad:
        die(f"{bad} Windows feed error(s)")
    builds = refresh_endoflife(ctx)
    for slug, fmts in sorted(builds.items()):
        for fmt, e in sorted(fmts.items()):
            note = ""
            if e.get("endoflife"):
                to = e["endoflife"].get("rebase", "").split("/")[-1]
                note = f"  retired (end of life{', moved to ' + to if to else ''})"
            print(f"{slug:24} {fmt:8} {e.get('version') or '':32} {e.get('commit') or '':10} {e['date']}{note}")
        if slug in ctx.catalog and any(k == "flatpak" or k.startswith("flatpak@") for k in fmts):
            print(f"{slug:24} default .flatpakref installs branch {app_default_branch(ctx, ctx.catalog[slug], fmts)}")
    # which copy of the tool wrote each build; none means a copy from before the stamp, such as icesuite-test's old one
    by_tool: dict[str, list] = {}
    for slug, fmts in sorted(ctx.builds().items()):
        for fmt, e in sorted(fmts.items()):
            by_tool.setdefault(e.get("tool") or "no stamp (before 31 Dec 2026, or an old copy)", []).append(f"{slug} {fmt}")
    for tool, what in sorted(by_tool.items()):
        print(f"written by {tool}: {', '.join(what)}")


# ------------------------------------------------------------------------------------------------------------ site

def flatpakrepo_text(ctx: Ctx) -> str:
    fc = ctx.cfg["flatpak"]
    lines = ["[Flatpak Repo]", f"Title={ctx.cfg['name']}", f"Url={ctx.url('flatpak/repo/')}",
             f"Homepage={ctx.url()}", f"Comment={ctx.cfg['description']}", f"Description={ctx.cfg['description']}"]
    if ctx.cfg.get("icon"):
        lines.append(f"Icon={ctx.url(ctx.cfg['icon'])}")
    lines += [f"GPGKey={base64.b64encode(ctx.public_key.read_bytes()).decode()}",
              f"DefaultBranch={fc['default_branch']}", f"RuntimeRepo={fc['runtime_repo']}"]
    return "\n".join(lines) + "\n"


def channels(b: dict) -> list[tuple[str, dict]]:
    """An app's Flatpak release channels: (branch, build) for each record published on a non-default branch."""
    return sorted((k.split("@", 1)[1], v) for k, v in b.items() if k.startswith("flatpak@"))


def flatpak_record_key(ctx: Ctx, branch: str) -> str:
    return "flatpak" if branch == ctx.cfg["flatpak"]["default_branch"] else f"flatpak@{branch}"


def flatpak_ref_metadata(repo: Path, ref: str, key: str) -> str | None:
    """A string key of a ref's commit metadata (e.g. ostree.endoflife-rebase), or None."""
    r = subprocess.run(["ostree", "show", f"--repo={repo}", f"--print-metadata-key={key}", ref],
                       capture_output=True, text=True)
    return r.stdout.strip().strip("'\"") if r.returncode == 0 and r.stdout.strip() else None


def flatpak_endoflife(repo: Path, build: dict) -> dict | None:
    """{reason, rebase} when the record's app ref is marked end-of-life in the site's repository."""
    arches = build.get("arches") or []
    if not arches or not build.get("branch"):
        return None
    ref = f"app/{build['app_id']}/{arches[0]}/{build['branch']}"
    eol = {k: v for k, v in (("reason", flatpak_ref_metadata(repo, ref, "ostree.endoflife")),
                             ("rebase", flatpak_ref_metadata(repo, ref, "ostree.endoflife-rebase"))) if v}
    return eol or None


def refresh_endoflife(ctx: Ctx) -> dict:
    """Store each Flatpak record's end-of-life state from the site's repository in meta/builds.json, so a publish on
    a machine without ostree (or of another format) keeps it. Returns the builds."""
    builds = ctx.builds()
    repo = ctx.site / "flatpak" / "repo"
    if not shutil.which("ostree") or not (repo / "config").exists():
        return builds
    changed = False
    for b in builds.values():
        for k, rec in b.items():
            if not (k == "flatpak" or k.startswith("flatpak@")) or not isinstance(rec, dict):
                continue
            eol = flatpak_endoflife(repo, rec)
            if eol != rec.get("endoflife"):
                changed = True
                if eol:
                    rec["endoflife"] = eol
                else:
                    rec.pop("endoflife", None)
    if changed:
        write_json(ctx.builds_path, builds)
    return builds


def app_default_branch(ctx: Ctx, app: dict, b: dict) -> str:
    """The branch an app's default <app-id>.flatpakref installs: the catalog's formats.flatpak.default_branch, else
    the branch the default-branch record is end-of-life-rebased to, else the channel's default branch."""
    fc = ctx.cfg["flatpak"]
    explicit = (app["formats"].get("flatpak") or {}).get("default_branch")
    if explicit:
        return explicit
    rebase = ((b.get("flatpak") or {}).get("endoflife") or {}).get("rebase", "")
    parts = rebase.split("/")
    if len(parts) == 4 and parts[1] == (b.get("flatpak") or {}).get("app_id") and f"flatpak@{parts[3]}" in b:
        return parts[3]
    return fc["default_branch"]


def flatpakref_name(build: dict, channel: str | None = None) -> str:
    return f"{build['app_id']}-{channel}.flatpakref" if channel else f"{build['app_id']}.flatpakref"


def flatpakref_text(ctx: Ctx, app: dict, build: dict, channel: str | None = None) -> str:
    fc = ctx.cfg["flatpak"]
    branch = build.get("branch") or fc["default_branch"]
    label = channel or ("test" if branch == fc["default_branch"] else branch)
    lines = ["[Flatpak Ref]", f"Name={build['app_id']}", f"Branch={branch}",
             f"Title={app['name']} ({label})", f"Url={ctx.url('flatpak/repo/')}", f"Homepage={app['homepage']}",
             f"Comment={app['summary']}"]
    if app.get("icon"):
        lines.append(f"Icon={ctx.url('icons/' + Path(app['icon']).name)}")
    lines += ["IsRuntime=false", f"GPGKey={base64.b64encode(ctx.public_key.read_bytes()).decode()}",
              f"RuntimeRepo={fc['runtime_repo']}", f"SuggestRemoteName={fc['remote_name']}"]
    return "\n".join(lines) + "\n"


def windows_index(ctx: Ctx) -> dict | None:
    """windows/index.json from every windows/<app>.json on the site (FEED-PROPOSAL), so it can't disagree with them.
    Feeds from before v1 are left out until their next publish rewrites them."""
    wdir = ctx.site / "windows"
    apps = []
    for f in sorted(wdir.glob("*.json")) if wdir.is_dir() else []:
        if f.name == "index.json":
            continue
        feed = read_json(f, {})
        if feed.get("feedVersion") != 1 or not feed.get("releases"):
            continue
        newest, cat = feed["releases"][0], ctx.catalog.get(feed.get("app"), {})
        a = {"app": feed["app"], "name": feed["name"], "feed": f.name, "version": newest["version"],
             "minManagerVersion": newest["minManagerVersion"]}
        if cat.get("summary"):
            a["summary"] = cat["summary"]
        if cat.get("icon"):
            a["icon"] = "../icons/" + Path(cat["icon"]).name
        apps.append(a)
    if not apps:
        return None
    updated = max(read_json(wdir / a["feed"], {})["updated"] for a in apps)
    return {"indexVersion": 1, "channel": ctx.cfg.get("channel", "test"), "updated": updated, "apps": apps}


def build_site(ctx: Ctx) -> None:
    s = ctx.site
    s.mkdir(parents=True, exist_ok=True)
    (s / ".nojekyll").write_text("")
    (s / ".gitignore").write_text("flatpak/repo/.lock\nflatpak/repo/tmp/\n")
    (s / "keys").mkdir(exist_ok=True)
    shutil.copyfile(ctx.public_key, s / "keys" / ctx.key_name)
    (s / "icons").mkdir(exist_ok=True)
    for app in ctx.catalog.values():
        if app.get("icon"):
            shutil.copyfile(ctx.base / app["icon"], s / "icons" / Path(app["icon"]).name)
    if ctx.cfg.get("icon"):
        shutil.copyfile(ctx.base / ctx.cfg["icon"], s / ctx.cfg["icon"])
    builds = refresh_endoflife(ctx)
    fp_dir = s / "flatpak"
    if (fp_dir / "repo" / "config").exists():
        (fp_dir / f"{ctx.cfg['flatpak']['remote_name']}.flatpakrepo").write_text(flatpakrepo_text(ctx))
        for slug, b in builds.items():
            if slug not in ctx.catalog:
                continue
            # the default <app-id>.flatpakref follows the app's default branch (stable once master is retired)
            default = b.get(flatpak_record_key(ctx, app_default_branch(ctx, ctx.catalog[slug], b))) or b.get("flatpak")
            if default:
                (fp_dir / flatpakref_name(default)).write_text(flatpakref_text(ctx, ctx.catalog[slug], default))
            for ch, cb in channels(b):
                if slug in ctx.catalog:
                    (fp_dir / flatpakref_name(cb, ch)).write_text(flatpakref_text(ctx, ctx.catalog[slug], cb, ch))
    (s / "README.md").write_text(
        f"# {ctx.cfg['name']}\n\nThis branch is generated by `tools/icesuite.py` on the "
        f"`{ctx.cfg.get('source_branch', 'main')}` branch and is replaced on every publish. "
        f"Install instructions: <{ctx.url()}>\n")
    index = windows_index(ctx)
    if index:
        errors = validate_schema(index, read_json(WINDOWS_INDEX_SCHEMA, None) or die(f"missing {WINDOWS_INDEX_SCHEMA}"))
        if errors:
            die("windows/index.json would not match its v1 schema:\n  " + "\n  ".join(errors))
        write_json(s / "windows" / "index.json", index)
    else:
        (s / "windows" / "index.json").unlink(missing_ok=True)
    (s / "index.html").write_text(render_index(ctx, builds))


# ------------------------------------------------------------------------------------------------------------ page

CSS = """
:root{--bg:#f6f8fa;--fg:#1f2328;--muted:#59636e;--card:#fff;--line:#d1d9e0;--code:#eef1f4;--accent:#1b6fd6;--tag:#e7f0fb}
@media (prefers-color-scheme:dark){:root{--bg:#0d1117;--fg:#e6edf3;--muted:#9198a1;--card:#151b23;--line:#30363d;--code:#1f2630;--accent:#4c9bf0;--tag:#16263a}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);font:16px/1.55 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
main{max-width:860px;margin:0 auto;padding:32px 16px 64px}
h1{font-size:1.7rem;margin:0 0 4px}
h2{font-size:1.25rem;margin:40px 0 8px;padding-bottom:6px;border-bottom:1px solid var(--line)}
h3{font-size:1.05rem;margin:20px 0 6px}
.muted{color:var(--muted)}
.note{background:var(--card);border:1px solid var(--line);border-left:4px solid var(--accent);border-radius:8px;padding:12px 16px;margin:16px 0}
.app{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:16px 20px;margin:16px 0}
.app header{display:flex;gap:14px;align-items:center}
.app header img{width:56px;height:56px}
.app header h3{margin:0;font-size:1.2rem}
.tags{display:flex;flex-wrap:wrap;gap:6px;margin:10px 0 4px}
.tag{background:var(--tag);border-radius:999px;padding:2px 10px;font-size:.85rem}
details{border-top:1px solid var(--line);padding:8px 0}
details:last-of-type{border-bottom:1px solid var(--line)}
summary{cursor:pointer;font-weight:600}
summary .muted{font-weight:400}
pre{background:var(--code);border:1px solid var(--line);border-radius:8px;padding:12px 14px;overflow-x:auto;margin:8px 0 12px}
code{font:14px/1.5 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
p code,li code,td code{background:var(--code);padding:1px 5px;border-radius:4px}
a{color:var(--accent)}
nav a{margin-right:14px}
table{border-collapse:collapse;width:100%;font-size:.95rem}
td,th{text-align:left;padding:4px 8px;border-bottom:1px solid var(--line)}
.btn{display:inline-block;background:var(--accent);color:#fff;text-decoration:none;border-radius:8px;padding:6px 14px;margin:4px 8px 4px 0}
""".strip()


def e(s) -> str:
    return html.escape(str(s or ""), quote=True)


def pre(text: str) -> str:
    return f"<pre><code>{e(text)}</code></pre>"


def short_date(iso: str) -> str:
    return (iso or "")[:10]


def label(b: dict) -> str:
    v = e(b.get("version"))
    if b.get("commit"):
        v += f" <span class=\"muted\">· {e(b['commit'])}</span>"
    return v + f" <span class=\"muted\">· {short_date(b.get('date'))}</span>"


def public_key_fingerprint(ctx: Ctx) -> str | None:
    if not shutil.which("gpg"):
        return None
    try:
        pub = out(["gpg", "--batch", "--with-colons", "--show-keys", ctx.public_key])
    except subprocess.CalledProcessError:
        return None
    return next((l.split(":")[9] for l in pub.splitlines() if l.startswith("fpr:")), None)


def render_index(ctx: Ctx, builds: dict) -> str:
    cfg, fc, ac = ctx.cfg, ctx.cfg["flatpak"], ctx.cfg["apt"]
    remote = fc["remote_name"]
    key_url = ctx.url(f"keys/{ctx.key_name}")
    fdroid_meta = read_json(ctx.site / "meta" / "fdroid.json", {})
    have = {fmt.split("@", 1)[0] for b in builds.values() for fmt in b}
    jf_apps = [a for a in ctx.catalog.values() if "jellyfin" in a["formats"]]
    apps = [a for a in ctx.catalog.values() if builds.get(a["slug"])]
    apps += [a for a in ctx.catalog.values() if not builds.get(a["slug"])]

    parts = [f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{e(cfg['name'])}</title>
{f'<link rel="icon" href="{e(cfg["icon"])}">' if cfg.get('icon') else ''}
<style>
{CSS}
</style>
</head>
<body>
<main>
<h1>{e(cfg['name'])}</h1>
<div class="muted">{e(cfg['description'])}</div>
<div class="note">These are test builds, checked in a virtual lab before they reach testers' hardware. Expect rough
edges, and report problems in each app's issue tracker. Every build on an app's <code>main</code> branch can land here.</div>
<nav>{''.join(f'<a href="#{e(a["slug"])}">{e(a["name"])}</a>' for a in apps)}<a href="#setup">Set up</a><a href="#keys">Signing keys</a></nav>
<h2 id="apps">Apps</h2>
"""]

    for app in apps:
        slug, b = app["slug"], builds.get(app["slug"], {})
        icon = f'<img src="icons/{e(Path(app["icon"]).name)}" alt="">' if app.get("icon") else ""
        links = [f'<a href="{e(app["homepage"])}">Source</a>']
        for k, t in (("issues", "Issues"), ("changelog", "Changes"), ("docs", "Docs")):
            if app.get(k):
                links.append(f'<a href="{e(app[k])}">{t}</a>')
        retired = bool((b.get("flatpak") or {}).get("endoflife"))
        tags = "".join(f'<span class="tag">{t}</span>' for f, t in
                       (("flatpak", "Flatpak test (retired)" if retired else "Flatpak"), ("deb", "Debian / Ubuntu"), ("android", "Android"),
                        ("windows", "Windows")) if f in b)
        tags += '<span class="tag">Container image</span>' if any(k.startswith("image@") for k in b) else ""
        tags += "".join(f'<span class="tag">Flatpak {e(ch)}</span>' for ch, _ in channels(b))
        tags += "".join(f'<span class="tag">Jellyfin plugin ({c})</span>' for c in ("alpha", "beta")
                        if f"jellyfin-{c}" in b)
        parts.append(f"""<section class="app" id="{e(slug)}">
<header>{icon}<div><h3>{e(app['name'])}</h3><div class="muted">{e(app['summary'])}</div>
<div>{' · '.join(links)}</div></div></header>
<div class="tags">{tags or '<span class="muted">No builds published yet.</span>'}</div>
""")
        if retired:
            fb = b["flatpak"]
            to = fb["endoflife"].get("rebase", "").split("/")[-1]
            moved = (f" <code>flatpak update</code> moves existing installs to the <b>{e(to)}</b> channel below."
                     if to else "")
            parts.append(f"""<details><summary>Flatpak test builds (<code>{e(fb.get('branch'))}</code>) <span class="muted">retired · last {label(fb)}</span></summary>
<p>This channel is end-of-life and gets no more builds.{moved}</p>
</details>
""")
        elif "flatpak" in b:
            fb = b["flatpak"]
            app_id = fb["app_id"]
            flathub = "" if not app["formats"].get("flatpak", {}).get("needs_flathub", True) else \
                " Needs the Flathub remote for its runtime (<a href=\"#setup-flatpak\">set up</a>)."
            parts.append(f"""<details open><summary>Flatpak (Linux) <span class="muted">{label(fb)} · {e(', '.join(fb.get('arches', [])))}</span></summary>
<p>With the <code>{e(remote)}</code> remote added (<a href="#setup-flatpak">once</a>):{flathub}</p>
{pre(f'flatpak install --user {remote} {app_id}')}
<p class="muted">Or in one step: <code>flatpak install --user {e(ctx.url(f'flatpak/{app_id}.flatpakref'))}</code>.
GNOME Software and KDE Discover also open the <a href="flatpak/{e(app_id)}.flatpakref">.flatpakref</a>.
Run with <code>flatpak run {e(app_id)}</code>; update with <code>flatpak update</code>.</p>
</details>
""")
        for ch, cb in channels(b):
            app_id = cb["app_id"]
            rebased_here = retired and (b["flatpak"]["endoflife"].get("rebase", "").split("/")[-1] == ch)
            move = ("Installs of the retired test builds move here with <code>flatpak update</code>." if rebased_here else
                    f"To move an install of the test builds over: <code>flatpak uninstall --user {e(app_id)}</code>, "
                    "then the install above (settings are kept).")
            parts.append(f"""<details open><summary>Flatpak, {e(ch)} channel <span class="muted">{label(cb)} · {e(', '.join(cb.get('arches', [])))}</span></summary>
<p>Released builds only. With the <code>{e(remote)}</code> remote added (<a href="#setup-flatpak">once</a>):</p>
{pre(f'flatpak install --user {remote} {app_id}//{ch}')}
<p class="muted">Or in one step: <code>flatpak install --user {e(ctx.url('flatpak/' + flatpakref_name(cb, ch)))}</code>.
Updates stay on the {e(ch)} channel. {move}</p>
</details>
""")
        if "deb" in b:
            db = b["deb"]
            pkgs = sorted({p["package"] for p in db.get("packages", [])}) or [app["formats"]["deb"].get("package")]
            files = "".join(f'<li><a href="{e(p["file"])}">{e(Path(p["file"]).name)}</a></li>'
                            for p in db.get("packages", []))
            parts.append(f"""<details><summary>Debian / Ubuntu (.deb) <span class="muted">{label(db)}</span></summary>
<p>With the APT repository added (<a href="#setup-apt">once</a>):</p>
{pre('sudo apt update && sudo apt install ' + ' '.join(pkgs))}
<p class="muted">Updates arrive with <code>sudo apt upgrade</code>. Direct downloads:</p><ul>{files}</ul>
</details>
""")
        if "android" in b:
            ab = b["android"]
            parts.append(f"""<details><summary>Android (.apk) <span class="muted">{label(ab)}</span></summary>
<p>Add the F-Droid repository (<a href="#setup-android">once</a>) in F-Droid, Droid-ify or Neo Store, then search for
<b>{e(app['name'])}</b>. Updates arrive through the store app.</p>
<p><a class="btn" href="{e(ab['file'])}">Download APK</a> <span class="muted">{e(Path(ab['file']).name)}
{('· ' + human(ab['size'])) if ab.get('size') else ''}</span></p>
<p class="muted">SHA-256 <code>{e(ab.get('sha256'))}</code></p>
</details>
""")
        if "windows" in b:
            wb = b["windows"]
            btns = "".join(f'<a class="btn" href="{e(f["url"])}">{e(f["name"])}</a>' for f in wb.get("files", []))
            sums = "".join(f'<tr><td><code>{e(f["name"])}</code></td><td>{human(f["size"])}</td>'
                           f'<td><code>{e(f["sha256"])}</code></td></tr>' for f in wb.get("files", []))
            parts.append(f"""<details><summary>Windows <span class="muted">{label(wb)}</span></summary>
<p>{btns}</p>
<p class="muted">Test installers are not code-signed: Windows SmartScreen shows “Windows protected your PC”. Choose
<i>More info → Run anyway</i>. Check the download first:</p>
<table><tr><th>File</th><th>Size</th><th>SHA-256</th></tr>{sums}</table>
<p class="muted"><a href="{e(wb['release_url'])}">Release page</a> · machine-readable feed:
<a href="windows/{e(slug)}.json">windows/{e(slug)}.json</a></p>
</details>
""")
        for _, ib in sorted((k, v) for k, v in b.items() if k.startswith("image@")):
            parts.append(f"""<details><summary>Container image <span class="muted">{label(ib)} · {e(', '.join(ib.get('platforms', [])))}</span></summary>
{pre(f"docker pull {ib['image']}:{ib['tag']}")}
<p class="muted"><code>{e(ib['image'])}</code>: the <code>{e(ib['tag'])}</code> tag moves with each test build. To keep this exact build, pull it by digest:
<code>{e(ib['image'])}@{e(ib['digest'])}</code>. It carries an SBOM and provenance attestation.</p>
</details>
""")
        if app.get("notes") and b:
            # notes come from the catalog, which the maintainer writes: simple HTML is allowed
            parts.append("<ul>" + "".join(f"<li>{n}</li>" for n in app["notes"]) + "</ul>\n")
        parts.append("</section>\n")

    parts.append('<h2 id="setup">Set up</h2>\n<p>Each platform needs its repository added once. After that, every '
                 'IceSuite app installs and updates from it.</p>\n')
    if "flatpak" in have:
        parts.append(f"""<h3 id="setup-flatpak">Flatpak</h3>
{pre(f'''flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
flatpak remote-add --user --if-not-exists {remote} {ctx.url(f'flatpak/{remote}.flatpakrepo')}''')}
<p class="muted">Flathub supplies the runtimes (KDE, GNOME, freedesktop) the apps use. Remove later with
<code>flatpak remote-delete --user {e(remote)}</code> (uninstall its apps first).</p>
<p><b>Had the old <code>icefin-test</code> remote?</b> Point it here, or replace it:</p>
{pre(f'''flatpak remote-modify --user --url={ctx.url('flatpak/repo/')} icefin-test
# or: flatpak remote-delete --force --user icefin-test && flatpak remote-add --user {remote} {ctx.url(f'flatpak/{remote}.flatpakrepo')}''')}
""")
    if "deb" in have:
        kr = f"/etc/apt/keyrings/{ctx.key_name}"
        parts.append(f"""<h3 id="setup-apt">Debian / Ubuntu (APT)</h3>
<p>Debian 12 or newer, Ubuntu 22.04 or newer; {e(', '.join(ac['architectures']))}.</p>
{pre(f'''sudo install -d -m 0755 /etc/apt/keyrings
sudo curl -fsSLo {kr} {key_url}
echo "deb [signed-by={kr}] {ctx.url('apt')} {ac['suite']} {ac['component']}" | sudo tee /etc/apt/sources.list.d/{remote}.list
sudo apt update''')}
""")
    if "android" in have:
        fpr = fdroid_meta.get("fingerprint", "")
        add = ctx.url("fdroid/repo") + (f"?fingerprint={fpr}" if fpr else "")
        parts.append(f"""<h3 id="setup-android">Android (F-Droid repository)</h3>
<p>Open this link on the phone, or in F-Droid go to <i>Settings → Repositories → +</i> and paste it:</p>
{pre(add)}
<p class="muted">Android asks once to allow installs from the store app. Repository fingerprint (SHA-256):
<code>{e(fpr)}</code></p>
""")
    if "windows" in have:
        parts.append("""<h3 id="setup-windows">Windows</h3>
<p>No repository to add: download the installer from the app above. Installers are pre-releases on this
repository's <a href="https://github.com/%s/releases">Releases page</a>.</p>
""" % e(cfg["github_repo"]))

    if any(f"jellyfin-{c}" in b for b in builds.values() for c in ("alpha", "beta")):
        rows = ""
        for a in jf_apps:
            b = builds.get(a["slug"], {})
            cells = "".join(f"<td>{e(b[f'jellyfin-{c}']['plugin_version'])} "
                            f"<span class=\"muted\">({e(b[f'jellyfin-{c}']['version'])})</span></td>"
                            if f"jellyfin-{c}" in b else '<td class="muted">none yet</td>' for c in ("alpha", "beta"))
            rows += f"<tr><td>{e(a['name'])}</td>{cells}</tr>"
        alpha_url, beta_url = ctx.url("jellyfin/alpha/manifest.json"), ctx.url("jellyfin/beta/manifest.json")
        parts.append(f"""<h3 id="setup-jellyfin">Jellyfin plugins</h3>
<p>Jellyfin → Dashboard → Plugins → Repositories → add one of these URLs, then install the plugin from the Catalog:</p>
{pre(f"Alpha: {alpha_url}" + chr(10) + f"Beta:  {beta_url}")}
<p class="muted">Alpha builds change often; beta builds are steadier, and a beta always outranks the alphas before
it. Add both and Jellyfin offers whichever is newest.</p>
<table><tr><th>Plugin</th><th>Latest alpha</th><th>Latest beta</th></tr>{rows}</table>
""")

    fpr_gpg = public_key_fingerprint(ctx) or cfg["gpg"]["fingerprint"]
    fpr_fmt = " ".join(fpr_gpg[i:i + 4] for i in range(0, len(fpr_gpg), 4))
    parts.append(f"""<h2 id="keys">Signing keys</h2>
<p>Flatpak commits and the APT repository are signed with one OpenPGP key, embedded in the <code>.flatpakrepo</code>
and published as <a href="keys/{e(ctx.key_name)}">{e(ctx.key_name)}</a>:</p>
{pre(fpr_fmt)}
{'<p>The F-Droid index is signed with its own key; fingerprint above under Android.</p>' if 'android' in have else ''}
<p class="muted">Generated {e(now())} · <a href="https://github.com/{e(cfg['github_repo'])}">source</a></p>
</main>
</body>
</html>
""")
    return "".join(parts)


def cmd_build_site(ctx: Ctx, args) -> None:
    ctx.require_site()
    build_site(ctx)
    info(f"wrote {ctx.site / 'index.html'}")


# ------------------------------------------------------------------------------------------------------------- cli

def main(argv=None) -> None:
    p = argparse.ArgumentParser(prog="icesuite.py", description=__doc__.split("\n\n")[0],
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--config", help="config file (default: config.json next to tools/)")
    p.add_argument("--catalog", help="catalog directory (default: catalog/ next to the config)")
    p.add_argument("--site", help="Pages branch checkout (default: $ICESUITE_SITE or ~/icesuite-site)")
    sub = p.add_subparsers(dest="cmd", required=True)

    def publish(name, fn, help_):
        sp = sub.add_parser(name, help=help_)
        sp.add_argument("--app", required=True, help="catalog slug, e.g. icefin-player")
        sp.add_argument("--commit", help="source commit, shown on the page")
        sp.add_argument("--notes", help="one-line note for this build")
        sp.add_argument("--push", action="store_true", help="push the site afterwards")
        sp.add_argument("--checks-file", help="JSON list of {name, conclusion, url}; every conclusion must be success")
        sp.add_argument("--artifact-zip", help="the artifact as downloaded (zip); its sha256, computed here, is recorded")
        sp.add_argument("--expect-digest", help="sha256:<hex> GitHub reports for that artifact; refuse if it differs")
        sp.set_defaults(fn=fn)
        return sp

    s = sub.add_parser("sync", help="clone or refresh the Pages branch checkout")
    s.add_argument("--force", action="store_true", help="discard unpushed local changes")
    s.set_defaults(fn=cmd_sync)

    s = publish("publish-flatpak", cmd_publish_flatpak, "add an app from a flatpak-builder repo")
    s.add_argument("--src-repo", help="OSTree repo from flatpak-builder --repo= (or --artifact-zip: flatpak.yml's artifact)")
    s.add_argument("--version", required=True)
    s.add_argument("--arch", action="append", help="only this arch (repeatable; default: all in the source repo)")
    s.add_argument("--branch", help="only this branch (default: all in the source repo)")
    s.add_argument("--with-debug", action="store_true", help="also publish the .Debug extension")
    s.add_argument("--unretire", action="store_true", help="publish onto a branch marked end-of-life (brings it back)")
    s.add_argument("--subject", help="commit subject (default: '<name> <version> (<commit>)')")

    s = sub.add_parser("move-flatpak", help="send the people on one Flatpak ref (a retired branch or old app ID) to another")
    s.add_argument("--app", required=True, help="catalog slug of the app they move to")
    s.add_argument("--from", dest="source", required=True, metavar="REF", help="app/<id>/<arch>/<branch>")
    s.add_argument("--to", required=True, metavar="REF", help="a live ref of the app, not moved on itself")
    s.add_argument("--reason", help="shown by Flatpak (default: the ref's present one, if any)")
    s.add_argument("--push", action="store_true", help="push the site afterwards")
    s.set_defaults(fn=cmd_move_flatpak)

    s = publish("publish-image", cmd_publish_image, "push image.yml's per-platform archives as one index and tag it")
    s.add_argument("--version", required=True)
    s.add_argument("--registry-override", help="tests only: push to this localhost registry instead")

    s = publish("publish-deb", cmd_publish_deb, "add .deb packages to the APT repository")
    s.add_argument("--version", help="label for the page (default: the first package's version)")
    s.add_argument("files", nargs="+")

    s = publish("publish-apk", cmd_publish_apk, "add .apk packages to the F-Droid repository")
    s.add_argument("--version", help="label for the page (default: versionName)")
    s.add_argument("files", nargs="+")

    s = publish("publish-windows", cmd_publish_windows, "upload Windows installers as a GitHub pre-release")
    s.add_argument("--version", required=True)
    s.add_argument("--arch", choices=("x64", "arm64", "neutral"),
                   help="installer architecture (default: arm64 if the file name says so, else x64)")
    s.add_argument("--min-manager", help="lowest IceSuite manager version that can install it "
                                         "(default: formats.windows.min_manager_version, else 1.0.0)")
    s.add_argument("--notes-url", help="release notes URL (default: formats.windows.notes_url, else the release)")
    s.add_argument("--signed", action="store_true", help="the installers are Authenticode-signed")
    s.add_argument("--installer-meta", action="append",
                   help="installer.json from prove-installer.ps1 (silentArgs, scopes, identity); one per proven installer")
    s.add_argument("--publisher-subject", help="the signing certificate's subject (CN=...); required with --signed")
    s.add_argument("--dry-run", action="store_true", help="skip GitHub; only update the site")
    s.add_argument("files", nargs="+")

    s = publish("publish-jellyfin", cmd_publish_jellyfin,
                "upload a Jellyfin plugin zip (and helper bundles) as a pre-release and update the channel manifest")
    s.add_argument("--channel", required=True, choices=("alpha", "beta"))
    s.add_argument("--version", required=True, help="SemVer pre-release, e.g. 0.1.0-alpha.1 or 0.1.0-beta.2")
    s.add_argument("--changelog-file", help="file with the changelog for this version (overrides --notes there)")
    s.add_argument("--target-abi", help="Jellyfin ABI (default: formats.jellyfin.target_abi in the catalog)")
    s.add_argument("--dry-run", action="store_true", help="skip GitHub; only update the site")
    s.add_argument("files", nargs="+", help="the plugin .zip, optional helper/source .tar.gz bundles, SHA256SUMS")

    s = sub.add_parser("fdroid-keygen", help="create the F-Droid repository signing keystore (once)")
    s.add_argument("--dir", default="~/icesuite-fdroid-key")
    s.set_defaults(fn=cmd_fdroid_keygen)

    sub.add_parser("build-site", help="regenerate index.html and the repo files").set_defaults(fn=cmd_build_site)

    s = sub.add_parser("push", help="commit the site as one parentless commit and force-push it")
    s.add_argument("-m", "--message")
    s.set_defaults(fn=cmd_push)

    sub.add_parser("check", help="size budget and what is published").set_defaults(fn=cmd_check)

    s = sub.add_parser("verify-run", help="check an app's workflow run may be published and download its artifact")
    s.add_argument("--app", required=True, help="catalog slug; the repository comes from the catalog")
    s.add_argument("--run-id", required=True)
    s.add_argument("--commit", required=True, help="the full commit SHA the run must have built")
    s.add_argument("--format", required=True, choices=FORMATS)
    s.add_argument("--out", required=True, help="empty folder: artifact.zip, files/, checks.json, verified.json")
    s.set_defaults(fn=cmd_verify_run)

    s = sub.add_parser("check-manifest", help="validate an app's .icesuite.json release section against the catalog")
    s.add_argument("path", help="the app's .icesuite.json")
    s.set_defaults(fn=cmd_check_manifest)

    args = p.parse_args(argv)
    ctx = Ctx(args)
    if any(getattr(args, a, None) for a in ("checks_file", "artifact_zip", "expect_digest")):
        common_entry(args, None)  # every publish-* refuses red checks or a bad digest before it changes anything
    if getattr(args, "artifact_zip", None) and getattr(args, "files", None):
        # the digest recorded is the zip's, so every file published must be one of the zip's files, byte for byte
        with zipfile.ZipFile(args.artifact_zip) as z:
            inside = {hashlib.sha256(z.read(m)).hexdigest() for m in z.infolist() if not m.is_dir()}
        stray = [f for f in args.files if not Path(f).is_file() or sha256(Path(f)) not in inside]
        if stray:
            die("refuse to publish: not in --artifact-zip: " + ", ".join(stray))
    try:
        args.fn(ctx, args)
    except subprocess.CalledProcessError as exc:
        err = exc.stderr.decode() if isinstance(exc.stderr, bytes) else (exc.stderr or "")
        die(f"command failed ({exc.returncode}): {' '.join(_redact([str(c) for c in exc.cmd]))}\n{err}")


if __name__ == "__main__":
    main()
