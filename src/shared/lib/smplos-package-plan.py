#!/usr/bin/env python3
"""Plan compatible updates and guard native pacman transactions."""

import argparse
import ctypes as C
import ctypes.util
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


class PlanError(RuntimeError):
    pass


class List(C.Structure):
    pass


List._fields_ = [("data", C.c_void_p), ("prev", C.POINTER(List)), ("next", C.POINTER(List))]


class Missing(C.Structure):
    _fields_ = [("target", C.c_char_p), ("depend", C.c_void_p), ("causingpkg", C.c_char_p)]


class Question(C.Structure):
    _fields_ = [("kind", C.c_int), ("answer", C.c_int), ("first", C.c_void_p),
                ("second", C.c_void_p), ("third", C.c_void_p)]


class Conflict(C.Structure):
    _fields_ = [("package1", C.c_void_p), ("package2", C.c_void_p), ("reason", C.c_void_p)]


def items(pointer):
    node = C.cast(pointer, C.POINTER(List))
    while node:
        yield node.contents.data
        node = node.contents.next


def config(*args):
    return subprocess.run(["pacman-conf", *args], check=True, text=True,
                          capture_output=True).stdout.splitlines()


def source_fingerprint():
    settings = {key: config(key) for key in
                ("RootDir", "DBPath", "Architecture", "IgnorePkg", "IgnoreGroup")}
    repositories = config("--repo-list")
    settings["repositories"] = [(name, config("--repo", name, "Usage")) for name in repositories]
    settings["configuration"] = config()
    database = Path(settings["DBPath"][0])
    digest = hashlib.sha256(json.dumps(settings, sort_keys=True).encode())
    paths = [database / "local/ALPM_DB_VERSION", *sorted((database / "local").glob("*/desc")),
             *(database / "sync" / f"{name}.db" for name in repositories)]
    for path in paths:
        digest.update(str(path).encode() + b"\0")
        digest.update(path.read_bytes())
    return digest.hexdigest()


def verify_holds(plan, targets):
    if not plan["holds"]:
        return
    result = subprocess.run(["pacman", "-Q"], check=True, capture_output=True, text=True)
    installed = dict(line.split() for line in result.stdout.splitlines())
    changed = [name for name, entry in plan["holds"].items()
               if installed.get(name) != entry["version"] or name in targets]
    if changed:
        raise PlanError("Transaction would change an intentional hold: " + ", ".join(sorted(changed)))


def transaction_hook(plan, targets, base=False):
    if not (Path(config("DBPath")[0]) / "db.lck").exists():
        raise PlanError("Package-plan hook requires an active pacman database lock")
    verify_holds(plan, targets)
    if base:
        if source_fingerprint() != plan["source_fingerprint"]:
            raise PlanError("Package databases or configuration changed after planning; retry Update OS")
        expected = set(plan["targets"]) | set(plan["removals"])
        if targets != expected:
            raise PlanError("Pacman transaction targets differ from the prepared package plan")


def run_guarded_pacman(plan, arguments, base=False):
    # Pacman runs PreTransaction hooks after locking/preparing/verifying the
    # transaction, but before writing installed packages. Keep its normal DB,
    # dependency/signature checks and download/commit implementation.
    with tempfile.TemporaryDirectory(prefix="smplos-pacman-", dir="/tmp") as temporary:
        directory = Path(temporary)
        snapshot = directory / "plan.json"
        snapshot.write_text(json.dumps(plan))
        planner = directory / "guard.py"
        shutil.copyfile(Path(__file__), planner)
        hooks = directory / "hooks"
        hooks.mkdir()
        (hooks / "zzzz-smplos-package-plan.hook").write_text(
            "[Trigger]\nOperation = Install\nOperation = Upgrade\nOperation = Remove\n"
            "Type = Package\nTarget = *\n\n[Action]\n"
            "Description = Checking the smplOS compatible package plan\n"
            "When = PreTransaction\nAbortOnFail\nNeedsTargets\n"
            f"Exec = /usr/bin/python3 {planner} --transaction-hook {snapshot}"
            f"{' --base' if base else ''}\n")
        configuration = directory / "pacman.conf"
        lines = plan["configuration"].splitlines()
        if not lines or lines[0] != "[options]":
            raise PlanError("Canonical pacman configuration is missing its options section")
        end = next((index for index, line in enumerate(lines[1:], 1) if line.startswith("[")), len(lines))
        lines.insert(end, f"HookDir = {hooks}")
        configuration.write_text("\n".join(lines) + "\n")
        command = ["/usr/bin/pacman", "--config", str(configuration)]
        command.extend(arguments[1:])
        return subprocess.call(command)


def verify_installed(plan):
    result = subprocess.run(["pacman", "-Q"], check=True, capture_output=True, text=True)
    installed = dict(line.split() for line in result.stdout.splitlines())
    expected = {**plan["targets"], **{name: entry["version"] for name, entry in plan["holds"].items()}}
    mismatches = [name for name, version in expected.items() if installed.get(name) != version]
    mismatches.extend(name for name in plan["removals"] if name in installed and name not in plan["targets"])
    if mismatches:
        raise PlanError("Package transaction did not deliver the prepared state: " + ", ".join(sorted(mismatches)))


class Alpm:
    def __init__(self, holds):
        library = ctypes.util.find_library("alpm")
        if not library:
            raise PlanError("libalpm is unavailable; cannot validate pinned package compatibility")
        self.api = C.CDLL(library)
        signatures = {
            "alpm_version": (C.c_char_p, []),
            "alpm_initialize": (C.c_void_p, [C.c_char_p, C.c_char_p, C.POINTER(C.c_int)]),
            "alpm_release": (C.c_int, [C.c_void_p]),
            "alpm_errno": (C.c_int, [C.c_void_p]),
            "alpm_strerror": (C.c_char_p, [C.c_int]),
            "alpm_get_localdb": (C.c_void_p, [C.c_void_p]),
            "alpm_register_syncdb": (C.c_void_p, [C.c_void_p, C.c_char_p, C.c_int]),
            "alpm_db_get_pkgcache": (C.c_void_p, [C.c_void_p]),
            "alpm_db_set_usage": (C.c_int, [C.c_void_p, C.c_int]),
            "alpm_pkg_get_name": (C.c_char_p, [C.c_void_p]),
            "alpm_pkg_get_version": (C.c_char_p, [C.c_void_p]),
            "alpm_pkg_get_groups": (C.c_void_p, [C.c_void_p]),
            "alpm_pkg_get_provides": (C.c_void_p, [C.c_void_p]),
            "alpm_option_add_architecture": (C.c_int, [C.c_void_p, C.c_char_p]),
            "alpm_option_add_ignorepkg": (C.c_int, [C.c_void_p, C.c_char_p]),
            "alpm_option_add_ignoregroup": (C.c_int, [C.c_void_p, C.c_char_p]),
            "alpm_option_set_questioncb": (C.c_int, [C.c_void_p, C.c_void_p, C.c_void_p]),
            "alpm_trans_init": (C.c_int, [C.c_void_p, C.c_int]),
            "alpm_trans_release": (C.c_int, [C.c_void_p]),
            "alpm_trans_prepare": (C.c_int, [C.c_void_p, C.POINTER(C.c_void_p)]),
            "alpm_trans_get_add": (C.c_void_p, [C.c_void_p]),
            "alpm_trans_get_remove": (C.c_void_p, [C.c_void_p]),
            "alpm_sync_sysupgrade": (C.c_int, [C.c_void_p, C.c_int]),
            "alpm_checkdeps": (C.c_void_p, [C.c_void_p, C.c_void_p, C.c_void_p, C.c_void_p, C.c_int]),
            "alpm_find_satisfier": (C.c_void_p, [C.c_void_p, C.c_char_p]),
            "alpm_dep_compute_string": (C.c_void_p, [C.c_void_p]),
            "alpm_depmissing_free": (None, [C.c_void_p]),
            "alpm_conflict_free": (None, [C.c_void_p]),
            "alpm_list_free": (None, [C.c_void_p]),
        }
        for name, (result, arguments) in signatures.items():
            function = getattr(self.api, name)
            function.restype, function.argtypes = result, arguments
        # These structures and question/error enum values match libalpm 14-16.
        if self.api.alpm_version().decode().split(".")[0] not in {"14", "15", "16"}:
            raise PlanError("Pinned planning requires libalpm 14, 15 or 16")
        self.libc = C.CDLL(None)
        self.libc.free.argtypes = [C.c_void_p]
        error = C.c_int()
        self.handle = self.api.alpm_initialize(config("RootDir")[0].encode(),
                                               config("DBPath")[0].encode(), C.byref(error))
        if not self.handle:
            raise PlanError(self.api.alpm_strerror(error.value).decode())
        self.active = False
        try:
            self.configure(holds)
        except Exception:
            self.close()
            raise

    def configure(self, holds):
        self.holds = holds
        self.callback_error = None
        self.conflict_holds = {}
        self.ignored_dependencies = set()
        self.callback = C.CFUNCTYPE(None, C.c_void_p, C.POINTER(Question))(self.question)
        self.require(self.api.alpm_option_set_questioncb(self.handle, self.callback, None))
        for architecture in config("Architecture"):
            self.require(self.api.alpm_option_add_architecture(self.handle, architecture.encode()))
        for directive, option in (("IgnorePkg", self.api.alpm_option_add_ignorepkg),
                                  ("IgnoreGroup", self.api.alpm_option_add_ignoregroup)):
            for line in config(directive):
                for pattern in line.split():
                    self.require(option(self.handle, pattern.encode()))
        ignore_patterns = [word for line in config("IgnorePkg") for word in line.split()]
        ignore_groups = [word for line in config("IgnoreGroup") for word in line.split()]
        usage_bits = {"Sync": 1, "Search": 2, "Install": 4, "Upgrade": 8, "All": 15}
        self.candidates = {}
        self.candidate_groups = {}
        for repository in config("--repo-list"):
            db = self.api.alpm_register_syncdb(self.handle, repository.encode(), 0)
            if not db:
                raise PlanError(self.error())
            usage = config("--repo", repository, "Usage")
            try:
                flags = 0 if usage else 15
                for line in usage:
                    for word in line.split():
                        flags |= usage_bits[word]
            except KeyError as error:
                raise PlanError(f"Unknown repository usage: {usage}") from error
            self.require(self.api.alpm_db_set_usage(db, flags))
            for package in items(self.api.alpm_db_get_pkgcache(db)):
                if (any(fnmatch.fnmatchcase(self.name(package), pattern) for pattern in ignore_patterns)
                        or any(fnmatch.fnmatchcase(group, pattern) for pattern in ignore_groups
                               for group in self.groups(package))):
                    self.record_ignored(package)
                if flags & 8:
                    self.candidates.setdefault(self.name(package), self.version(package))
                    self.candidate_groups.setdefault(self.name(package), self.groups(package))
        self.local = self.api.alpm_db_get_pkgcache(self.api.alpm_get_localdb(self.handle))
        self.installed = {self.name(pkg): pkg for pkg in items(self.local)}
        if not self.installed:
            raise PlanError("Installed package database is empty or unreadable")

    def close(self):
        if self.active:
            self.api.alpm_trans_release(self.handle)
        self.api.alpm_release(self.handle)

    def name(self, package):
        return self.api.alpm_pkg_get_name(package).decode()

    def version(self, package):
        return self.api.alpm_pkg_get_version(package).decode()

    def groups(self, package):
        return {C.string_at(group).decode() for group in items(self.api.alpm_pkg_get_groups(package))}

    def record_ignored(self, package):
        self.ignored_dependencies.add(self.name(package))
        for dependency in items(self.api.alpm_pkg_get_provides(package)):
            text = self.api.alpm_dep_compute_string(dependency)
            try:
                self.ignored_dependencies.add(re.split(r"[<>=]", C.string_at(text).decode(), maxsplit=1)[0])
            finally:
                self.libc.free(text)

    def error(self):
        return self.api.alpm_strerror(self.api.alpm_errno(self.handle)).decode()

    def require(self, result):
        if result != 0:
            raise PlanError(self.error())

    def question(self, context, pointer):
        question = pointer.contents
        question.answer = 0
        try:
            if question.kind == 1:  # Refuse installing an ignored dependency.
                self.record_ignored(question.first)
            elif question.kind == 2:  # ALPM_QUESTION_REPLACE_PKG
                question.answer = int(self.name(question.first) not in self.holds
                                      and self.name(question.second) not in self.holds)
            elif question.kind == 4:
                conflict = C.cast(question.first, C.POINTER(Conflict)).contents
                first, second = self.name(conflict.package1), self.name(conflict.package2)
                question.answer = int(first.startswith("qemu-") and second == "qemu-block-gluster"
                                      and second not in self.holds)
                if (not question.answer and second in self.holds
                        and first in self.installed and first not in self.holds):
                    self.conflict_holds[first] = f"candidate conflicts with retained {second}"
            elif question.kind not in (1, 4, 16, 32):
                self.callback_error = f"Unsupported package-solver question {question.kind}"
        except Exception as error:
            # Exceptions must never cross the C callback boundary.
            self.callback_error = str(error)

    def missing(self, remove=None, upgrade=None):
        pointer = self.api.alpm_checkdeps(self.handle, self.local, remove, upgrade, 1)
        result = []
        for entry in items(pointer):
            dependency = C.cast(entry, C.POINTER(Missing)).contents
            text = self.api.alpm_dep_compute_string(dependency.depend)
            try:
                result.append((dependency.target.decode(), C.string_at(text).decode()))
            finally:
                self.libc.free(text)
                self.api.alpm_depmissing_free(entry)
        self.api.alpm_list_free(pointer)
        return result

    def satisfier(self, dependency):
        package = self.api.alpm_find_satisfier(self.local, dependency.encode())
        return self.name(package) if package else None

    def prepare(self):
        for name in self.holds:
            self.require(self.api.alpm_option_add_ignorepkg(self.handle, name.encode()))
        self.require(self.api.alpm_trans_init(self.handle, 1 << 17))  # NOLOCK, never commit
        self.active = True
        self.require(self.api.alpm_sync_sysupgrade(self.handle, 0))
        data = C.c_void_p()
        result = self.api.alpm_trans_prepare(self.handle, C.byref(data))
        # Prepare returns owned strings (invalid architecture), dependency
        # failures or conflicts; free these separately from the transaction.
        if data.value:
            error = self.api.alpm_errno(self.handle)
            release = {42: self.libc.free, 45: self.api.alpm_depmissing_free,
                       46: self.api.alpm_conflict_free}.get(error)
            if release is None:
                raise PlanError(f"Unknown package preparation data type for error {error}")
            for entry in items(data.value):
                release(entry)
            self.api.alpm_list_free(data)
        if self.callback_error:
            raise PlanError(self.callback_error)
        added = self.api.alpm_trans_get_add(self.handle)
        removed = self.api.alpm_trans_get_remove(self.handle)
        self.changing = {self.name(pkg) for pkg in items(added)}
        if result:
            if self.conflict_holds:
                return None, []
            failures = self.missing(removed, added)
            if not failures:
                raise PlanError(f"Cannot prepare compatible package transaction: {self.error()}")
            return None, failures
        targets = {self.name(pkg): self.version(pkg) for pkg in items(added)}
        removals = {self.name(pkg): self.version(pkg) for pkg in items(removed)}
        if set(self.holds) & (targets.keys() | removals.keys()):
            raise PlanError("Package solver attempted to change an intentionally held package")
        return {"targets": targets, "removals": removals}, []


def extend_holds(holds, failures, installed, satisfier, changing, ignored_dependencies):
    added = {}
    for target, dependency in failures:
        provider = satisfier(dependency)
        if target in installed and provider and provider not in holds:
            added[provider] = f"required by retained {target}: {dependency}"
            continue
        base = re.split(r"[<>=]", dependency, maxsplit=1)[0]
        pinned_provider = satisfier(base)
        if target in installed and target not in holds and pinned_provider in holds:
            added[target] = f"candidate requires {dependency}; {pinned_provider} is held"
            continue
        if target in installed and target in changing and target not in holds and base in ignored_dependencies:
            added[target] = f"candidate requires ignored dependency {dependency}"
            continue
        raise PlanError(f"No compatible pinned transaction: {target} requires {dependency}. "
                        "A compatible repository build or coordinated pin change is required.")
    if not added:
        raise PlanError("Dependency resolution cannot progress without changing an intentional pin")
    return added


def plan(series, os_holds, backend=Alpm):
    configuration = "\n".join(config()) + "\n"
    fingerprint = source_fingerprint()
    holds = {}
    patterns = [word for line in config("IgnorePkg") for word in line.split()]
    groups = {word for line in config("IgnoreGroup") for word in line.split()}
    with_backend = backend(holds)
    try:
        failures = with_backend.missing(upgrade=with_backend.local)
        if failures:
            target, dependency = failures[0]
            raise PlanError(f"Installed dependency metadata is inconsistent: {target} requires {dependency}")
        installed = {name: with_backend.version(pkg) for name, pkg in with_backend.installed.items()}
        for name, pkg in with_backend.installed.items():
            if any(fnmatch.fnmatchcase(name, pattern) for pattern in patterns):
                holds[name] = "pacman IgnorePkg"
            elif any(fnmatch.fnmatchcase(group, pattern) for pattern in groups for group in
                     with_backend.groups(pkg) | with_backend.candidate_groups.get(name, set())):
                holds[name] = "pacman IgnoreGroup"
        if "hyprland" in installed:
            if not series or not installed["hyprland"].split(":")[-1].startswith(series + "."):
                raise PlanError("Installed Hyprland is outside the supported series; compatibility must be validated")
            candidate = with_backend.candidates.get("hyprland")
            if not candidate or not candidate.split(":")[-1].startswith(series + "."):
                for name in os_holds:
                    if name in installed:
                        holds.setdefault(name, f"supported Hyprland {series} stack")
    finally:
        with_backend.close()
    while True:
        solver = backend(holds)
        try:
            transaction, failures = solver.prepare()
            if transaction is not None:
                if source_fingerprint() != fingerprint or "\n".join(config()) + "\n" != configuration:
                    raise PlanError("Package databases or pin configuration changed during planning; retry")
                transaction.update(schema=1, holds={
                    name: {"version": installed[name], "reason": reason}
                    for name, reason in sorted(holds.items())
                })
                transaction["source_fingerprint"] = fingerprint
                transaction["configuration"] = configuration
                return transaction
            if solver.conflict_holds:
                holds.update(solver.conflict_holds)
            else:
                holds.update(extend_holds(holds, failures, installed, solver.satisfier, solver.changing,
                                         solver.ignored_dependencies))
        finally:
            solver.close()


def guard_pacman(path, arguments):
    plan = json.loads(path.read_text())
    holds = plan["holds"]
    short_options = "".join(arg[1:] for arg in arguments if arg.startswith("-") and not arg.startswith("--"))
    base = "--sysupgrade" in arguments or "S" in short_options and "u" in short_options
    if base:
        if source_fingerprint() != plan["source_fingerprint"]:
            raise PlanError("Package databases or pin configuration changed after planning; retry Update OS")
    changing = any(arg in {"--sync", "--upgrade", "--remove"} or
                   (arg.startswith("-") and not arg.startswith("--")
                    and any(operation in arg[1:] for operation in "SUR")) for arg in arguments)
    if not changing:
        os.execv("/usr/bin/pacman", ["pacman", *arguments])
    mask, cleaned, index = 1, [], 0
    while index < len(arguments):
        argument = arguments[index]
        if argument.split("=", 1)[0] in {"--config", "--root", "--dbpath", "--sysroot",
                                        "--dbonly", "--hookdir", "--arch", "--gpgdir"} or (
                argument.startswith("-") and not argument.startswith("--") and
                any(flag in argument[1:] for flag in "rb")):
            raise PlanError("Alternate database/configuration or hook bypass is incompatible with a pinned transaction")
        if argument.startswith(("--nodeps", "--assume-installed")) or (
                argument.startswith("-") and not argument.startswith("--") and "d" in argument[1:]):
            raise PlanError("Dependency-check bypass is incompatible with a pinned transaction")
        if argument == "--ask":
            index += 1
            mask |= int(arguments[index])
        elif argument.startswith("--ask="):
            mask |= int(argument.split("=", 1)[1])
        else:
            cleaned.append(argument)
        index += 1
    value_options = {"--ignore", "--ignoregroup", "--overwrite", "--config", "--root", "--dbpath",
                     "--cachedir", "--hookdir", "--logfile", "--gpgdir", "--arch", "-r", "-b"}
    skip = False
    for argument in cleaned:
        if skip:
            skip = False
            continue
        if argument in value_options:
            skip = True
            continue
        if argument.startswith("-"):
            continue
        if base:
            raise PlanError("Compatible base upgrades cannot override the prepared package targets")
        name = argument.rsplit("/", 1)[-1].split("=", 1)[0]
        if any(arg == "--upgrade" or (arg.startswith("-") and not arg.startswith("--")
                                     and "U" in arg[1:]) for arg in cleaned):
            if not Path(argument).is_file():
                raise PlanError("Pinned package installation requires a locally inspectable archive")
            metadata = subprocess.run(["/usr/bin/pacman", "-Qp", "--", argument], check=True,
                                      capture_output=True, text=True).stdout.split()
            name, _version = metadata
        if name in holds:
            print(f"Held {name} {holds[name]['version']}: package operation deferred; pin was preserved",
                  file=sys.stderr)
            return 75
    names = ",".join(holds)
    if not all(re.fullmatch(r"[A-Za-z0-9@._+:-]+", name) for name in holds):
        raise PlanError("Invalid held package name")
    pin_arguments = ["--ignore", names] if names else []
    return run_guarded_pacman(plan, ["pacman", *pin_arguments, "--ask", str(mask), *cleaned], base)


def main():
    if sys.argv[1:2] == ["--transaction-hook"]:
        try:
            transaction_hook(json.loads(Path(sys.argv[2]).read_text()), set(sys.stdin.read().splitlines()),
                             "--base" in sys.argv[3:])
            return 0
        except (PlanError, OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError) as error:
            print(f"ERROR: Package transaction blocked before installation: {error}", file=sys.stderr)
            return 1
    if sys.argv[1:2] == ["--verify-installed"]:
        try:
            verify_installed(json.loads(Path(sys.argv[2]).read_text()))
            return 0
        except (PlanError, OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError) as error:
            print(f"ERROR: Cannot verify prepared package transaction: {error}", file=sys.stderr)
            return 1
    if sys.argv[1:2] == ["--guard-pacman"]:
        try:
            return guard_pacman(Path(sys.argv[2]), sys.argv[3:])
        except (PlanError, OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError) as error:
            print(f"ERROR: Cannot preserve package pins: {error}", file=sys.stderr)
            return 1
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--series", required=True)
    parser.add_argument("--hold", action="append", default=[])
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    try:
        result = plan(args.series, args.hold)
        args.output.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
        for name, hold in result["holds"].items():
            print(f"  Held {name} {hold['version']}: {hold['reason']}")
        print(f"  Compatible package transaction: {len(result['targets'])} upgrades/installations; "
              f"{len(result['holds'])} intentional holds")
    except (PlanError, OSError, subprocess.SubprocessError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
