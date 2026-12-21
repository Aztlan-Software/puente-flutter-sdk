#!/usr/bin/env python3
"""Check lockfiles against the public OSV advisory database.

One script, Python standard library only (3.11+ for tomllib), shared by
the Puente backend, the pesito app and the Dart SDK. The three copies are
identical; change all three together.

Reads Cargo.lock, package-lock.json (lockfileVersion 2 or 3) and
pubspec.lock, sends each registry package's name and version (nothing
else: no paths, no project or repository names) to
https://api.osv.dev/v1/querybatch, and fails when a package has an
advisory that is not listed in the ignore file.

    python3 osv_check.py [--ignore FILE] [--strict] [--include-dev] LOCKFILE...
    python3 osv_check.py --self-test

Skipped packages: workspace and path members, git dependencies, other
registries (they have no public registry version), and in package-lock
files the packages marked "dev": true unless --include-dev is given (the
same tree as `npm audit --omit=dev`).

Ignore file (TOML):

    [[ignore]]
    id = "GHSA-xxxx-xxxx-xxxx"      # advisory id as OSV reports it
    package = "block-buffer"        # package name
    version = "0.12.0"              # the exact locked version it was judged for
    reason = "why it is not reached here"
    review_by = 2027-03-31          # TOML date or "YYYY-MM-DD"

An entry covers one version of one package. A lockfile can hold several
versions of a package, and the reason written for one of them says nothing
about the others, so the same advisory on another version (a second copy
in the tree, or the package after an upgrade) is open until someone judges
it. An entry past its review_by date fails the run. An entry that no
longer matches any finding is reported (so it can be deleted) but does not
fail.

Exit status: 0 clean; 1 advisories not ignored, an expired or malformed
ignore entry; 2 usage or parse error, a lockfile in which no registry
package was found (nothing would have been checked), or (with --strict)
the OSV API could not be reached. Without --strict a network failure is a warning, so a
laptop offline does not block anyone; CI passes --strict.
"""

from __future__ import annotations

import argparse
import datetime as _dt
import json
import os
import sys
import urllib.error
import urllib.request

try:
    import tomllib
except ModuleNotFoundError:  # pragma: no cover - Python < 3.11
    tomllib = None

OSV_BATCH_URL = "https://api.osv.dev/v1/querybatch"
OSV_BATCH_MAX = 1000
# Follow-up pages asked for per batch. A package with more advisories than
# this many pages hold does not exist; a response that keeps handing out
# page tokens is a broken or hostile API, and must not spin until the job
# times out.
OSV_MAX_PAGES = 50
USER_AGENT = "osv-check/1"
TIMEOUT_S = 30

CRATES_IO_SOURCES = (
    "registry+https://github.com/rust-lang/crates.io-index",
    "sparse+https://index.crates.io/",
)
PUB_HOSTS = ("https://pub.dev", "https://pub.dartlang.org")


class LockfileError(Exception):
    pass


class NetworkError(Exception):
    pass


# --- Lockfile parsers --------------------------------------------------------
# Each returns a sorted, de-duplicated list of (ecosystem, name, version).


def parse_cargo_lock(text: str) -> list[tuple[str, str, str]]:
    if tomllib is None:
        raise LockfileError("Cargo.lock needs Python 3.11+ (tomllib)")
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError as e:
        raise LockfileError(f"Cargo.lock is not valid TOML: {e}") from None
    out = set()
    for pkg in data.get("package", []):
        source = pkg.get("source")
        # No source = a workspace or path member; git+ = a git dependency.
        if not source or source not in CRATES_IO_SOURCES:
            continue
        name, version = pkg.get("name"), pkg.get("version")
        if isinstance(name, str) and isinstance(version, str):
            out.add(("crates.io", name, version))
    return sorted(out)


def parse_package_lock(text: str, include_dev: bool = False) -> list[tuple[str, str, str]]:
    try:
        data = json.loads(text)
    except json.JSONDecodeError as e:
        raise LockfileError(f"package-lock.json is not valid JSON: {e}") from None
    version = data.get("lockfileVersion")
    packages = data.get("packages")
    if version not in (2, 3) or not isinstance(packages, dict):
        raise LockfileError(
            f"package-lock.json lockfileVersion {version!r} is not supported (need 2 or 3)"
        )
    out = set()
    for key, entry in packages.items():
        if not key or not isinstance(entry, dict):
            continue  # "" is the project itself
        marker = "node_modules/"
        if marker not in key:
            continue  # a workspace folder, not an installed package
        if entry.get("link"):
            continue  # workspace / symlinked local package
        if entry.get("dev") is True and not include_dev:
            continue
        ver = entry.get("version")
        resolved = str(entry.get("resolved") or "")
        if not isinstance(ver, str) or not ver or ":" in ver:
            continue  # file:, git:, github: and similar specs
        if resolved and not resolved.startswith("https://registry.npmjs.org/"):
            continue  # git, file or another registry
        name = entry.get("name")  # set when the install is an alias
        if not isinstance(name, str) or not name:
            name = key.rsplit(marker, 1)[1]
        out.add(("npm", name, ver))
    return sorted(out)


def _yaml_scalar(raw: str) -> str:
    raw = raw.strip()
    if len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in "\"'":
        return raw[1:-1]
    return raw


def parse_pubspec_lock(text: str) -> list[tuple[str, str, str]]:
    """pubspec.lock is machine-written YAML with a fixed shape; this reads
    just that shape (two-space indents, one package block per name)."""
    out = set()
    in_packages = False
    current = None  # dict for the package being read

    def flush():
        if not current:
            return
        if (
            current.get("source") == "hosted"
            and current.get("url", "https://pub.dev").rstrip("/") in PUB_HOSTS
            and current.get("version")
        ):
            out.add(("Pub", current.get("desc_name") or current["key"], current["version"]))

    saw_packages = False
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        stripped = line.strip()
        if indent == 0:
            flush()
            current = None
            in_packages = stripped == "packages:"
            saw_packages = saw_packages or in_packages
            continue
        if not in_packages:
            continue
        key, _, value = stripped.partition(":")
        if indent == 2:
            flush()
            current = {"key": _yaml_scalar(key)}
        elif current is not None and indent == 4:
            if key in ("source", "version"):
                current[key] = _yaml_scalar(value)
        elif current is not None and indent == 6:
            if key == "url":
                current["url"] = _yaml_scalar(value)
            elif key == "name":
                current["desc_name"] = _yaml_scalar(value)
    flush()
    if not saw_packages and text.strip():
        raise LockfileError("pubspec.lock has no top-level 'packages:' section")
    return sorted(out)


def parse_lockfile(path: str, include_dev: bool = False) -> list[tuple[str, str, str]]:
    base = os.path.basename(path)
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except OSError as e:
        raise LockfileError(f"cannot read {path}: {e.strerror}") from None
    if base == "Cargo.lock":
        return parse_cargo_lock(text)
    if base == "package-lock.json":
        return parse_package_lock(text, include_dev=include_dev)
    if base == "pubspec.lock":
        return parse_pubspec_lock(text)
    raise LockfileError(f"{path}: unknown lockfile type (want Cargo.lock, package-lock.json or pubspec.lock)")


# --- OSV ---------------------------------------------------------------------


def _post_json(url: str, payload: dict) -> dict:
    body = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=body,
        method="POST",
        headers={"Content-Type": "application/json", "User-Agent": USER_AGENT},
    )
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT_S) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, OSError, ValueError) as e:
        reason = getattr(e, "reason", None) or e
        raise NetworkError(f"OSV API request failed: {reason}") from None


def query_osv(packages, post=_post_json) -> dict:
    """Return {(ecosystem, name, version): [advisory ids]} for packages with
    at least one advisory. Only ecosystem, name and version leave the
    machine."""
    found: dict = {}
    for start in range(0, len(packages), OSV_BATCH_MAX):
        chunk = packages[start:start + OSV_BATCH_MAX]
        queries = [
            {"package": {"ecosystem": eco, "name": name}, "version": ver}
            for eco, name, ver in chunk
        ]
        pending = list(range(len(chunk)))
        tokens: dict = {}
        rounds = 0
        while pending:
            rounds += 1
            if rounds > OSV_MAX_PAGES:
                raise NetworkError(f"OSV API kept paging past {OSV_MAX_PAGES} pages")
            batch = []
            for i in pending:
                q = dict(queries[i])
                if i in tokens:
                    q["page_token"] = tokens[i]
                batch.append(q)
            resp = post(OSV_BATCH_URL, {"queries": batch})
            results = resp.get("results")
            if not isinstance(results, list) or len(results) != len(batch):
                raise NetworkError("OSV API returned an unexpected response shape")
            next_pending = []
            for i, result in zip(pending, results):
                for vuln in (result or {}).get("vulns") or []:
                    vid = vuln.get("id")
                    if isinstance(vid, str):
                        found.setdefault(chunk[i], set()).add(vid)
                token = (result or {}).get("next_page_token")
                if token:
                    tokens[i] = token
                    next_pending.append(i)
            pending = next_pending
    return {k: sorted(v) for k, v in found.items()}


# --- Ignore file -------------------------------------------------------------


def load_ignores(path: str | None, today: _dt.date) -> tuple[list[dict], list[str]]:
    """Return (entries, errors). Expired or malformed entries are errors."""
    if not path:
        return [], []
    if tomllib is None:
        return [], ["the ignore file needs Python 3.11+ (tomllib)"]
    try:
        with open(path, "rb") as f:
            data = tomllib.load(f)
    except FileNotFoundError:
        return [], [f"ignore file {path} not found"]
    except tomllib.TOMLDecodeError as e:
        return [], [f"ignore file {path} is not valid TOML: {e}"]
    entries, errors = [], []
    for n, raw in enumerate(data.get("ignore", []), 1):
        where = f"{path} entry {n}"
        if not isinstance(raw, dict):
            errors.append(f"{where}: not a table")
            continue
        missing = [k for k in ("id", "package", "version", "reason", "review_by") if not raw.get(k)]
        if missing:
            errors.append(f"{where}: missing {', '.join(missing)}")
            continue
        review_by = raw["review_by"]
        if isinstance(review_by, str):
            try:
                review_by = _dt.date.fromisoformat(review_by)
            except ValueError:
                errors.append(f"{where}: review_by {raw['review_by']!r} is not YYYY-MM-DD")
                continue
        if isinstance(review_by, _dt.datetime):
            review_by = review_by.date()
        if not isinstance(review_by, _dt.date):
            errors.append(f"{where}: review_by must be a date")
            continue
        entry = {
            "id": str(raw["id"]),
            "package": str(raw["package"]),
            "version": str(raw["version"]),
            "reason": str(raw["reason"]),
            "review_by": review_by,
        }
        if review_by < today:
            errors.append(
                f"{where}: {entry['id']} ({entry['package']} {entry['version']}) was due for review on "
                f"{review_by.isoformat()}; re-check it and move the date, or remove it"
            )
        entries.append(entry)
    return entries, errors


def classify(findings: dict, ignores: list[dict]):
    """Split findings into (open, ignored) lists of (pkg, id, reason) and
    return the ignore entries that matched nothing."""
    open_, ignored, used = [], [], set()
    for pkg, ids in sorted(findings.items()):
        for vid in ids:
            match = next(
                (
                    n for n, e in enumerate(ignores)
                    if e["id"] == vid and e["package"] == pkg[1] and e["version"] == pkg[2]
                ),
                None,
            )
            if match is None:
                open_.append((pkg, vid, None))
            else:
                used.add(match)
                ignored.append((pkg, vid, ignores[match]["reason"]))
    stale = [e for n, e in enumerate(ignores) if n not in used]
    return open_, ignored, stale


# --- CLI ---------------------------------------------------------------------


def run(argv=None, post=_post_json, today=None, out=sys.stdout) -> int:
    ap = argparse.ArgumentParser(description="Check lockfiles against OSV advisories.")
    ap.add_argument("lockfiles", nargs="*")
    ap.add_argument("--ignore", help="TOML ignore file")
    ap.add_argument("--strict", action="store_true", help="fail when OSV cannot be reached (use in CI)")
    ap.add_argument("--include-dev", action="store_true", help="also check dev-only npm packages")
    ap.add_argument("--self-test", action="store_true", help="run the built-in unit tests")
    args = ap.parse_args(argv)
    if args.self_test:
        return _self_test()
    if not args.lockfiles:
        ap.error("give at least one lockfile")
    today = today or _dt.date.today()

    def say(msg=""):
        print(msg, file=out)

    status = 0
    ignores, ignore_errors = load_ignores(args.ignore, today)
    for err in ignore_errors:
        say(f"ERROR: {err}")
        status = 1

    packages = []
    for path in args.lockfiles:
        try:
            pkgs = parse_lockfile(path, include_dev=args.include_dev)
        except LockfileError as e:
            say(f"ERROR: {e}")
            return 2
        say(f"{path}: {len(pkgs)} registry packages")
        if not pkgs:
            # An empty or oddly formatted lockfile would otherwise "pass"
            # with nothing checked. None of the three repositories has a
            # lockfile without registry packages.
            say(f"ERROR: {path}: no registry package found; nothing would be checked")
            return 2
        packages.extend(pkgs)
    packages = sorted(set(packages))

    try:
        findings = query_osv(packages, post=post)
    except NetworkError as e:
        if args.strict:
            say(f"ERROR: {e}. The advisory check did not run (--strict).")
            return 2
        say(f"WARNING: {e}. The advisory check did not run; CI runs it with --strict.")
        return status

    open_, ignored, stale = classify(findings, ignores)
    for (eco, name, ver), vid, _ in open_:
        say(f"VULNERABLE: {eco} {name} {ver}: {vid} https://osv.dev/vulnerability/{vid}")
    for (eco, name, ver), vid, reason in ignored:
        say(f"ignored:    {eco} {name} {ver}: {vid} ({reason})")
    for e in stale:
        say(f"NOTE: ignore entry {e['id']} ({e['package']} {e['version']}) matches nothing any more; delete it")
    if open_:
        status = 1
    say(
        f"{len(packages)} packages checked; {len(open_)} open advisories, "
        f"{len(ignored)} ignored, {len(stale)} stale ignore entries"
    )
    return status


# --- Self-test ---------------------------------------------------------------


def _self_test() -> int:
    import io
    import tempfile
    import unittest

    cargo = """version = 4

[[package]]
name = "serde"
version = "1.0.200"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "00"

[[package]]
name = "serde"
version = "1.0.200"
source = "registry+https://github.com/rust-lang/crates.io-index"

[[package]]
name = "puente-api"
version = "0.1.0"
dependencies = ["serde"]

[[package]]
name = "forked"
version = "0.3.0"
source = "git+https://example.invalid/forked?rev=abc#abc"

[[package]]
name = "sparse-one"
version = "2.0.0"
source = "sparse+https://index.crates.io/"

[[package]]
name = "private"
version = "1.0.0"
source = "registry+https://my.registry.invalid/index"
"""
    npm = json.dumps({
        "name": "app",
        "lockfileVersion": 3,
        "packages": {
            "": {"name": "app", "version": "1.0.0"},
            "node_modules/express": {"version": "4.22.3", "resolved": "https://registry.npmjs.org/express/-/express-4.22.3.tgz"},
            "node_modules/@scope/pkg": {"version": "1.2.3"},
            "node_modules/a/node_modules/qs": {"version": "6.16.3"},
            "node_modules/jest": {"version": "30.5.2", "dev": True},
            "node_modules/opt": {"version": "1.0.0", "devOptional": True},
            "node_modules/local": {"resolved": "packages/local", "link": True},
            "packages/local": {"name": "local", "version": "0.0.1"},
            "node_modules/gitdep": {"version": "1.0.0", "resolved": "git+ssh://git@example.invalid/x.git#abc"},
            "node_modules/filedep": {"version": "file:../x"},
            "node_modules/alias": {"name": "real-name", "version": "2.0.0"},
        },
    })
    pub = """# Generated by pub
packages:
  async:
    dependency: transitive
    description:
      name: async
      sha256: "abc"
      url: "https://pub.dev"
    source: hosted
    version: "2.13.0"
  flutter:
    dependency: "direct main"
    description: flutter
    source: sdk
    version: "0.0.0"
  puente_railway:
    dependency: "direct main"
    description:
      path: "../sdk"
      relative: true
    source: path
    version: "0.9.0"
  gitpkg:
    dependency: "direct main"
    description:
      path: "."
      ref: main
      resolved-ref: "abc"
      url: "https://example.invalid/x.git"
    source: git
    version: "1.0.0"
  other_host:
    dependency: transitive
    description:
      name: other_host
      sha256: "abc"
      url: "https://pub.example.invalid"
    source: hosted
    version: "1.0.0"
  http:
    dependency: "direct main"
    description:
      name: http
      sha256: "abc"
      url: "https://pub.dev"
    source: hosted
    version: "1.6.0"
sdks:
  dart: ">=3.5.0 <4.0.0"
"""

    class Parsers(unittest.TestCase):
        def test_cargo(self):
            self.assertEqual(parse_cargo_lock(cargo), [
                ("crates.io", "serde", "1.0.200"),
                ("crates.io", "sparse-one", "2.0.0"),
            ])

        def test_cargo_bad(self):
            with self.assertRaises(LockfileError):
                parse_cargo_lock("[[package]\nname=")

        def test_npm_prod_only(self):
            self.assertEqual(parse_package_lock(npm), [
                ("npm", "@scope/pkg", "1.2.3"),
                ("npm", "express", "4.22.3"),
                ("npm", "opt", "1.0.0"),
                ("npm", "qs", "6.16.3"),
                ("npm", "real-name", "2.0.0"),
            ])

        def test_npm_include_dev(self):
            self.assertIn(("npm", "jest", "30.5.2"), parse_package_lock(npm, include_dev=True))

        def test_npm_v1_refused(self):
            with self.assertRaises(LockfileError):
                parse_package_lock(json.dumps({"lockfileVersion": 1, "dependencies": {}}))

        def test_pub(self):
            self.assertEqual(parse_pubspec_lock(pub), [
                ("Pub", "async", "2.13.0"),
                ("Pub", "http", "1.6.0"),
            ])

        def test_pub_bad(self):
            with self.assertRaises(LockfileError):
                parse_pubspec_lock("sdks:\n  dart: x\n")

        def test_unknown_lockfile(self):
            with tempfile.TemporaryDirectory() as d:
                p = os.path.join(d, "yarn.lock")
                open(p, "w").close()
                with self.assertRaises(LockfileError):
                    parse_lockfile(p)

    def fake_post(hits, pages=None):
        calls = []

        def post(url, payload):
            calls.append(payload)
            results = []
            for q in payload["queries"]:
                key = (q["package"]["name"], q["version"])
                if pages and key in pages and "page_token" not in q:
                    results.append({"vulns": [{"id": pages[key][0]}], "next_page_token": "t2"})
                elif pages and key in pages:
                    results.append({"vulns": [{"id": pages[key][1]}]})
                else:
                    results.append({"vulns": [{"id": v} for v in hits.get(key, [])]} if key in hits else {})
            return {"results": results}

        post.calls = calls
        return post

    class Osv(unittest.TestCase):
        def test_only_name_version_ecosystem_are_sent(self):
            post = fake_post({})
            query_osv([("npm", "express", "4.22.3")], post=post)
            self.assertEqual(post.calls, [{"queries": [
                {"package": {"ecosystem": "npm", "name": "express"}, "version": "4.22.3"}]}])

        def test_batches_and_pages(self):
            pkgs = [("npm", f"p{i}", "1.0.0") for i in range(OSV_BATCH_MAX + 5)]
            post = fake_post({("p3", "1.0.0"): ["GHSA-a"]}, pages={("p1001", "1.0.0"): ("GHSA-b", "GHSA-c")})
            found = query_osv(pkgs, post=post)
            self.assertEqual(found[("npm", "p3", "1.0.0")], ["GHSA-a"])
            self.assertEqual(found[("npm", "p1001", "1.0.0")], ["GHSA-b", "GHSA-c"])
            self.assertEqual(len(post.calls), 3)

        def test_bad_shape(self):
            with self.assertRaises(NetworkError):
                query_osv([("npm", "x", "1")], post=lambda u, p: {"results": []})

        def test_endless_paging_is_cut(self):
            calls = []

            def post(url, payload):
                calls.append(1)
                return {"results": [{"vulns": [], "next_page_token": "again"} for _ in payload["queries"]]}

            with self.assertRaises(NetworkError):
                query_osv([("npm", "x", "1")], post=post)
            self.assertEqual(len(calls), OSV_MAX_PAGES)

    class Cli(unittest.TestCase):
        today = _dt.date(2026, 12, 10)

        def _run(self, files, ignore_text=None, post=None, extra=()):
            with tempfile.TemporaryDirectory() as d:
                paths = []
                for name, text in files.items():
                    sub = os.path.join(d, str(len(paths)))
                    os.mkdir(sub)
                    p = os.path.join(sub, name)
                    with open(p, "w", encoding="utf-8") as f:
                        f.write(text)
                    paths.append(p)
                argv = list(paths) + list(extra)
                if ignore_text is not None:
                    ip = os.path.join(d, "osv-ignore.toml")
                    with open(ip, "w", encoding="utf-8") as f:
                        f.write(ignore_text)
                    argv += ["--ignore", ip]
                buf = io.StringIO()
                code = run(argv, post=post or fake_post({}), today=self.today, out=buf)
                return code, buf.getvalue()

        def test_clean(self):
            code, out = self._run({"pubspec.lock": pub})
            self.assertEqual(code, 0, out)

        def test_open_advisory_fails(self):
            code, out = self._run({"pubspec.lock": pub}, post=fake_post({("http", "1.6.0"): ["GHSA-x"]}))
            self.assertEqual(code, 1)
            self.assertIn("VULNERABLE: Pub http 1.6.0: GHSA-x", out)

        def test_ignored_advisory_passes(self):
            ign = '[[ignore]]\nid = "GHSA-x"\npackage = "http"\nversion = "1.6.0"\nreason = "not reached"\nreview_by = 2027-01-01\n'
            code, out = self._run({"pubspec.lock": pub}, ign, fake_post({("http", "1.6.0"): ["GHSA-x"]}))
            self.assertEqual(code, 0, out)
            self.assertIn("ignored:", out)

        def test_ignore_for_another_package_does_not_match(self):
            ign = '[[ignore]]\nid = "GHSA-x"\npackage = "async"\nversion = "1.6.0"\nreason = "r"\nreview_by = 2027-01-01\n'
            code, out = self._run({"pubspec.lock": pub}, ign, fake_post({("http", "1.6.0"): ["GHSA-x"]}))
            self.assertEqual(code, 1)
            self.assertIn("matches nothing", out)

        def test_expired_ignore_fails(self):
            ign = '[[ignore]]\nid = "GHSA-x"\npackage = "http"\nversion = "1.6.0"\nreason = "r"\nreview_by = "2026-12-09"\n'
            code, out = self._run({"pubspec.lock": pub}, ign, fake_post({("http", "1.6.0"): ["GHSA-x"]}))
            self.assertEqual(code, 1)
            self.assertIn("was due for review", out)

        def test_review_date_today_is_not_expired(self):
            ign = '[[ignore]]\nid = "GHSA-x"\npackage = "http"\nversion = "1.6.0"\nreason = "r"\nreview_by = 2026-12-10\n'
            code, _ = self._run({"pubspec.lock": pub}, ign, fake_post({("http", "1.6.0"): ["GHSA-x"]}))
            self.assertEqual(code, 0)

        def test_malformed_ignore_fails(self):
            code, out = self._run({"pubspec.lock": pub}, '[[ignore]]\nid = "GHSA-x"\n')
            self.assertEqual(code, 1)
            self.assertIn("missing package, version, reason, review_by", out)

        def test_ignore_without_a_version_fails(self):
            ign = '[[ignore]]\nid = "GHSA-x"\npackage = "http"\nreason = "r"\nreview_by = 2027-01-01\n'
            code, out = self._run({"pubspec.lock": pub}, ign, fake_post({("http", "1.6.0"): ["GHSA-x"]}))
            self.assertEqual(code, 1)
            self.assertIn("missing version", out)
            self.assertIn("VULNERABLE: Pub http 1.6.0: GHSA-x", out)

        def test_ignore_for_another_version_does_not_match(self):
            # The same advisory on a version nobody judged stays open.
            ign = '[[ignore]]\nid = "GHSA-x"\npackage = "http"\nversion = "1.5.0"\nreason = "r"\nreview_by = 2027-01-01\n'
            code, out = self._run({"pubspec.lock": pub}, ign, fake_post({("http", "1.6.0"): ["GHSA-x"]}))
            self.assertEqual(code, 1)
            self.assertIn("VULNERABLE: Pub http 1.6.0: GHSA-x", out)
            self.assertIn("NOTE: ignore entry GHSA-x (http 1.5.0) matches nothing", out)

        def test_lockfile_with_no_registry_package_is_an_error(self):
            # A Cargo.lock that parses to nothing must not pass, strict or not.
            for extra in ((), ("--strict",)):
                code, out = self._run({"Cargo.lock": "version = 4\n"}, extra=extra)
                self.assertEqual(code, 2, out)
                self.assertIn("no registry package found", out)
            # pubspec.lock indented with four spaces: the parser reads nothing.
            wide = pub.replace("\n  ", "\n    ")
            code, out = self._run({"pubspec.lock": wide})
            self.assertEqual(code, 2, out)

        def test_stale_ignore_is_reported_not_failed(self):
            ign = '[[ignore]]\nid = "GHSA-old"\npackage = "http"\nversion = "1.6.0"\nreason = "r"\nreview_by = 2027-01-01\n'
            code, out = self._run({"pubspec.lock": pub}, ign)
            self.assertEqual(code, 0)
            self.assertIn("NOTE: ignore entry GHSA-old (http 1.6.0) matches nothing", out)

        def test_network_failure_warns_locally_fails_strict(self):
            def down(url, payload):
                raise NetworkError("OSV API request failed: offline")
            code, out = self._run({"pubspec.lock": pub}, post=down)
            self.assertEqual(code, 0)
            self.assertIn("WARNING", out)
            code, out = self._run({"pubspec.lock": pub}, post=down, extra=["--strict"])
            self.assertEqual(code, 2)
            self.assertIn("ERROR", out)

        def test_bad_lockfile_is_usage_error(self):
            code, _ = self._run({"package-lock.json": "{"})
            self.assertEqual(code, 2)

        def test_several_lockfiles(self):
            code, out = self._run({"Cargo.lock": cargo, "package-lock.json": npm, "pubspec.lock": pub},
                                  post=fake_post({("serde", "1.0.200"): ["RUSTSEC-1"]}))
            self.assertEqual(code, 1)
            self.assertIn("crates.io serde 1.0.200: RUSTSEC-1", out)

    suite = unittest.TestSuite()
    for case in (Parsers, Osv, Cli):
        suite.addTests(unittest.defaultTestLoader.loadTestsFromTestCase(case))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(run())
