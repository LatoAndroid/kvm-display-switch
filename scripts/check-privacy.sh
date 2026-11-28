#!/usr/bin/env bash
set -euo pipefail

python3 - <<'PY'
import os
import re
import stat
import subprocess
import sys

home = re.compile(rb"(?:/(?:Users|home)/|[A-Z]:[\\/]+Users[\\/]+)([A-Z0-9._-]+)", re.I)
placeholder = {b"alice", b"yourname", b"runneradmin"}
hostname = re.compile(rb"(?<![A-Z0-9_.-])(?:[A-Z0-9](?:[A-Z0-9-]*[A-Z0-9])?\.)+local(?![A-Z0-9_-]|\.[A-Z0-9_-])", re.I)
secret = re.compile(rb"gh[po]_|github[_]pat_|BEGIN (?:[^\r\n]* )?" + b"PRIVATE" + b" KEY")


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args])


def findings(data):
    if any(match[1].lower() not in placeholder for match in home.finditer(data)):
        yield "OS home path"
    if hostname.search(data):
        yield ".local hostname"
    if secret.search(data):
        yield "secret or private key"


if git("rev-parse", "--is-shallow-repository").strip() != b"false":
    sys.exit("Privacy check needs a full Git history (fetch-depth: 0).")
os.chdir(git("rev-parse", "--show-toplevel").rstrip(b"\n"))

reported = set()
blob_findings = {}


def report(scope, path, reasons):
    path_findings = list(findings(path))
    name = "<redacted path>" if path_findings else repr(os.fsdecode(path))
    if b".duoship" in path.split(b"/"):
        path_findings.append("tracked .duoship path")
    for reason in dict.fromkeys([*path_findings, *reasons]):
        key = (scope.split()[0], path, reason)
        if key not in reported:
            reported.add(key)
            print(f"{scope} {name}: {reason}", file=sys.stderr)


with subprocess.Popen(["git", "--no-replace-objects", "cat-file", "--batch"],
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE) as batch:
    def inspect(oid, kind):
        if oid not in blob_findings:
            batch.stdin.write(oid + b"\n")
            batch.stdin.flush()
            header = batch.stdout.readline().split()
            if len(header) != 3 or header[1] != kind:
                sys.exit("Privacy check could not read a Git object.")
            size = int(header[2])
            data = batch.stdout.read(size)
            if len(data) != size or batch.stdout.read(1) != b"\n":
                sys.exit("Privacy check could not read a complete Git object.")
            blob_findings[oid] = tuple(findings(data))
        return blob_findings[oid]

    for entry in git("ls-files", "--stage", "-z").split(b"\0"):
        if not entry:
            continue
        fields, path = entry.split(b"\t", 1)
        mode, oid, _ = fields.split()
        report("index", path, inspect(oid, b"blob") if mode != b"160000" else ())
        try:
            file_type = os.lstat(path).st_mode
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(file_type):
            report("working tree", path, findings(os.readlink(path)))
        elif stat.S_ISREG(file_type):
            with open(path, "rb") as source:
                report("working tree", path, findings(source.read()))

    for commit in git("rev-list", "--all").splitlines():
        scope = f"history {os.fsdecode(commit[:12])}"
        report(scope, b"<commit metadata>", inspect(commit, b"commit"))
        for entry in git("ls-tree", "-rz", "--full-tree", commit).split(b"\0"):
            if not entry:
                continue
            fields, path = entry.split(b"\t", 1)
            _, kind, oid = fields.split()
            report(scope, path, inspect(oid, b"blob") if kind == b"blob" else ())

    batch.stdin.close()
    if batch.wait() != 0:
        sys.exit("Privacy check could not scan Git objects.")

if reported:
    sys.exit(1)
print("Privacy check passed for tracked files and all reachable commits.")
PY
