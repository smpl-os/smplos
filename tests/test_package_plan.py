"""Use disposable package databases; never refresh, download or commit packages."""

import ctypes
import ctypes.util
import hashlib
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
loader = importlib.machinery.SourceFileLoader(
    "package_plan", str(ROOT / "src/shared/lib/smplos-package-plan.py"))
spec = importlib.util.spec_from_loader(loader.name, loader)
PLAN = importlib.util.module_from_spec(spec)
loader.exec_module(PLAN)


def package(name, version, **fields):
    return {"NAME": [name], "VERSION": [version], "ARCH": ["x86_64"],
            "FILENAME": [f"{name}-{version}-x86_64.pkg.tar.zst"], **fields}


def description(fields):
    return "".join(f"%{key}%\n" + "\n".join(values) + "\n\n"
                   for key, values in fields.items()).encode()


class PackagePlanTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        library = ctypes.util.find_library("alpm")
        if not library:
            raise unittest.SkipTest("Native solver tests require libalpm 16")
        api = ctypes.CDLL(library)
        api.alpm_version.restype = ctypes.c_char_p
        if not api.alpm_version().startswith(b"16."):
            raise unittest.SkipTest("Native solver tests require libalpm 16")

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.database = self.root / "db"
        (self.database / "local").mkdir(parents=True)
        (self.database / "local/ALPM_DB_VERSION").write_text("9\n")
        (self.database / "sync").mkdir()
        self.ignores = []
        self.groups = []
        self.local = [
            package("hyprland", "0.56.2-4", DEPENDS=["libhypr.so=1-64"]),
            package("libhypr", "1-1", PROVIDES=["libhypr.so=1-64"]),
            package("editor", "1-1"),
        ]
        self.remote = [
            package("hyprland", "0.57.0-1", DEPENDS=["libhypr.so=2-64"]),
            package("libhypr", "2-1", PROVIDES=["libhypr.so=2-64"]),
            package("editor", "2-1"),
        ]

    def config(self, *args):
        return {
            ("RootDir",): [str(self.root)],
            ("DBPath",): [str(self.database)],
            ("Architecture",): ["x86_64"],
            ("--repo-list",): ["test"],
            ("--repo", "test", "Usage"): ["All"],
            ("IgnorePkg",): self.ignores,
            ("IgnoreGroup",): self.groups,
            (): ["[options]", f"DBPath = {self.database}"],
        }[args]

    def solve(self):
        for pkg in self.local:
            directory = self.database / "local" / f"{pkg['NAME'][0]}-{pkg['VERSION'][0]}"
            directory.mkdir(exist_ok=True)
            (directory / "desc").write_bytes(description(pkg))
            (directory / "files").write_text("%FILES%\n\n")
        with tarfile.open(self.database / "sync/test.db", "w:gz") as archive:
            for pkg in self.remote:
                data = description(pkg)
                entry = tarfile.TarInfo(f"{pkg['NAME'][0]}-{pkg['VERSION'][0]}/desc")
                entry.size = len(data)
                archive.addfile(entry, io.BytesIO(data))
        with mock.patch.object(PLAN, "config", self.config):
            result = PLAN.plan("0.56", ["hyprland"])
        self.assertFalse((self.database / "db.lck").exists())
        self.assertFalse((self.root / "var/log/pacman.log").exists())
        return result

    def test_observed_series_transition_retains_soname_closure_but_updates_editor(self):
        result = self.solve()
        self.assertEqual(set(result["holds"]), {"hyprland", "libhypr"})
        self.assertEqual(result["holds"]["hyprland"]["version"], "0.56.2-4")
        self.assertEqual(result["targets"], {"editor": "2-1"})

    def test_abi_compatible_library_can_update_beneath_held_compositor(self):
        self.remote[1]["PROVIDES"] = ["libhypr.so=1-64"]
        result = self.solve()
        self.assertEqual(set(result["holds"]), {"hyprland"})
        self.assertEqual(result["targets"], {"libhypr": "2-1", "editor": "2-1"})

    def test_absent_new_compositor_build_does_not_prevent_retaining_installed_stack(self):
        self.remote = self.remote[1:]
        self.assertEqual(self.solve()["targets"], {"editor": "2-1"})

    def test_transitive_provider_dependencies_are_retained_together(self):
        self.local[1]["DEPENDS"] = ["libplatform.so=1-64"]
        self.remote[1]["DEPENDS"] = ["libplatform.so=2-64"]
        self.local += [package("platform", "1-1", PROVIDES=["libplatform.so=1-64"])]
        self.remote += [package("platform", "2-1", PROVIDES=["libplatform.so=2-64"])]
        result = self.solve()
        self.assertEqual(set(result["holds"]), {"hyprland", "libhypr", "platform"})
        self.assertEqual(result["targets"], {"editor": "2-1"})

    def test_database_change_during_planning_requires_retry(self):
        with mock.patch.object(PLAN, "source_fingerprint", side_effect=["before", "after"]):
            with self.assertRaisesRegex(PLAN.PlanError, "changed during planning"):
                self.solve()

    def test_user_glob_and_group_pins_are_retained(self):
        self.ignores = ["edit*"]
        self.groups = ["graphics"]
        self.local[1]["GROUPS"] = ["graphics"]
        result = self.solve()
        self.assertEqual(set(result["holds"]), {"hyprland", "libhypr", "editor"})
        self.assertEqual(result["targets"], {})
        self.assertEqual(result["holds"]["editor"]["reason"], "pacman IgnorePkg")
        self.assertEqual(result["holds"]["libhypr"]["reason"], "pacman IgnoreGroup")

    def test_new_candidate_group_membership_respects_user_group_pin(self):
        self.groups = ["office"]
        self.remote[2]["GROUPS"] = ["office"]
        self.assertIn("editor", self.solve()["holds"])

    def test_user_pin_for_new_dependency_is_not_overridden(self):
        self.ignores = ["new-library"]
        self.remote[2]["DEPENDS"] = ["new-library"]
        self.remote.append(package("new-library", "1-1"))
        result = self.solve()
        self.assertIn("editor", result["holds"])
        self.assertNotIn("new-library", result["targets"])

    def test_reverse_consumer_is_retained_when_its_upgrade_requires_held_soname(self):
        self.local.append(package("consumer", "1-1", DEPENDS=["libhypr.so=1-64"]))
        self.remote.append(package("consumer", "2-1", DEPENDS=["libhypr.so=2-64"]))
        result = self.solve()
        self.assertEqual(set(result["holds"]), {"hyprland", "libhypr", "consumer"})
        self.assertEqual(result["targets"], {"editor": "2-1"})

    def test_supported_patch_upgrade_is_not_held_without_user_pin(self):
        self.remote[0]["VERSION"] = ["0.56.3-1"]
        result = self.solve()
        self.assertEqual(result["holds"], {})
        self.assertEqual(result["targets"]["hyprland"], "0.56.3-1")

    def test_unrelated_kernel_and_dkms_driver_are_not_blanket_frozen(self):
        self.local += [package("linux", "1-1"), package("driver-dkms", "1-1")]
        self.remote += [package("linux", "2-1"), package("driver-dkms", "2-1")]
        result = self.solve()
        self.assertEqual(result["targets"]["linux"], "2-1")
        self.assertEqual(result["targets"]["driver-dkms"], "2-1")

    def test_version_coupled_kernel_driver_holds_kernel_until_matching_driver_exists(self):
        self.local += [package("linux", "1-1"),
                       package("vendor-driver", "1-1", DEPENDS=["linux=1-1"])]
        self.remote += [package("linux", "2-1")]
        result = self.solve()
        self.assertIn("linux", result["holds"])
        self.assertEqual(result["targets"], {"editor": "2-1"})

    def test_missing_unpinned_candidate_dependency_is_a_blocker_not_an_intentional_hold(self):
        self.remote[2]["DEPENDS"] = ["not-in-any-repository>=2"]
        with self.assertRaisesRegex(PLAN.PlanError, "No compatible pinned transaction"):
            self.solve()

    def test_broken_retained_dependency_without_compatible_build_is_explicit(self):
        self.local[2]["DEPENDS"] = ["not-in-any-repository>=2"]
        self.remote[2]["DEPENDS"] = ["not-in-any-repository>=2"]
        with self.assertRaisesRegex(PLAN.PlanError, "compatible|dependency|dependencies"):
            self.solve()

    def test_pinned_package_is_not_replaced_by_a_different_package_name(self):
        self.ignores = ["editor"]
        self.remote[2] = package("new-editor", "2-1", REPLACES=["editor"])
        result = self.solve()
        self.assertNotIn("editor", result["removals"])
        self.assertNotIn("new-editor", result["targets"])

    def test_existing_qemu_replacement_policy_is_applied_in_the_prepared_transaction(self):
        self.local += [package("qemu-common", "1-1"), package("qemu-block-gluster", "1-1")]
        self.remote += [package("qemu-common", "2-1", CONFLICTS=["qemu-block-gluster"])]
        result = self.solve()
        self.assertIn("qemu-block-gluster", result["removals"])
        self.assertEqual(result["targets"]["qemu-common"], "2-1")

    def test_pinned_qemu_addon_retains_conflicting_candidate_instead_of_aborting_other_updates(self):
        self.ignores = ["qemu-block-gluster"]
        self.local += [package("qemu-common", "1-1"), package("qemu-block-gluster", "1-1")]
        self.remote += [package("qemu-common", "2-1", CONFLICTS=["qemu-block-gluster"])]
        result = self.solve()
        self.assertIn("qemu-common", result["holds"])
        self.assertEqual(result["targets"], {"editor": "2-1"})


class Executed(Exception):
    pass


@unittest.skipUnless(shutil.which("fakeroot") and Path("/usr/bin/pacman").exists(),
                     "isolated native transactions require existing fakeroot and pacman")
class NativeTransactionHookTests(unittest.TestCase):
    """Only private databases/cache/logs and payloads under our own temporary dir."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="smplos-pin-native-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.database = self.root / "db"
        (self.database / "local").mkdir(parents=True)
        (self.database / "local/ALPM_DB_VERSION").write_text("9\n")
        (self.database / "sync").mkdir()
        self.repository = self.root / "repository"
        self.repository.mkdir()
        (self.root / "cache").mkdir()
        (self.root / "gpg").mkdir()
        hooks = self.root / "existing-hooks"
        hooks.mkdir()
        # Disable all host hooks without changing them. Also try to mask the
        # guard's name: its private final HookDir must take precedence.
        for directory in (Path("/usr/share/libalpm/hooks"), Path("/usr/lib/libalpm/hooks"),
                          Path("/etc/pacman.d/hooks")):
            for path in directory.glob("*.hook"):
                destination = hooks / path.name
                if not destination.exists() and not destination.is_symlink():
                    destination.symlink_to("/dev/null")
        (hooks / "zzzz-smplos-package-plan.hook").symlink_to("/dev/null")
        include = self.root / "options.conf"
        include.write_text(f"CacheDir = {self.root}/cache\nLogFile = {self.root}/pacman.log\n"
                           f"GPGDir = {self.root}/gpg\nHookDir = {hooks}\n")
        self.include = include
        self.configuration = self.root / "pacman.conf"
        self.configuration.write_text(
            f"[options]\nRootDir = /\nDBPath = {self.database}\nArchitecture = x86_64\n"
            "SigLevel = Never\nLocalFileSigLevel = Never\nDisableSandbox\n"
            f"Include = {include}\n\n[test]\nServer = file://{self.repository}\n")
        for command in ("pacman", "pacman-conf"):
            path = self.bin / command
            path.write_text(f"#!/bin/sh\nexec /usr/bin/{command} --config "
                            f"{shlex.quote(str(self.configuration))} \"$@\"\n")
            path.chmod(0o755)
        self.env = {**os.environ, "PATH": f"{self.bin}:/usr/bin:/bin", "LC_ALL": "C"}
        self.plan_path = self.root / "plan.json"
        self.packages = []

    def package(self, name="smplos-pin-fixture", version="1-1", conflicts=()):
        filename = f"{name}-{version}-any.pkg.tar.gz"
        archive = self.repository / filename
        info = (f"pkgname = {name}\npkgbase = {name}\npkgver = {version}\n"
                "pkgdesc = isolated pin guard fixture\nbuilddate = 1\npackager = fixture\nsize = 1\narch = any\n"
                + "".join(f"conflict = {item}\n" for item in conflicts)).encode()
        payload = f"tmp/{self.root.name}/payload-{name}"
        with tarfile.open(archive, "w:gz") as output:
            for path, data in ((".PKGINFO", info), (payload, b"fixture\n")):
                entry = tarfile.TarInfo(path)
                entry.size = len(data)
                output.addfile(entry, io.BytesIO(data))
        fields = package(name, version, SHA256SUM=[hashlib.sha256(archive.read_bytes()).hexdigest()],
                         CSIZE=[str(archive.stat().st_size)], ISIZE=["1"])
        fields["ARCH"] = ["any"]
        fields["FILENAME"] = [filename]
        self.packages = [item for item in self.packages if item["NAME"] != [name]] + [fields]
        with tarfile.open(self.database / "sync/test.db", "w:gz") as output:
            for item in self.packages:
                data = description(item)
                entry = tarfile.TarInfo(f"{item['NAME'][0]}-{item['VERSION'][0]}/desc")
                entry.size = len(data)
                output.addfile(entry, io.BytesIO(data))
        return archive

    def config(self, *args):
        return subprocess.check_output(["/usr/bin/pacman-conf", "--config", str(self.configuration), *args],
                                       text=True).splitlines()

    def write_plan(self, targets=None, holds=None, removals=None):
        with mock.patch.object(PLAN, "config", self.config):
            fingerprint = PLAN.source_fingerprint()
        self.plan_path.write_text(json.dumps({
            "schema": 1, "targets": targets or {}, "holds": holds or {}, "removals": removals or {},
            "source_fingerprint": fingerprint, "configuration": "\n".join(self.config()) + "\n",
        }))

    def execute(self, *arguments):
        return subprocess.run(["fakeroot", "/usr/bin/python3", str(ROOT / "src/shared/lib/smplos-package-plan.py"),
                               "--guard-pacman", str(self.plan_path), *arguments],
                              env=self.env, capture_output=True, text=True, timeout=30)

    def install(self):
        archive = self.package()
        self.write_plan()
        result = self.execute("-U", "--noconfirm", str(archive))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.root / "payload-smplos-pin-fixture").is_file())

    def test_native_install_upgrade_and_removal_use_private_database_and_payload(self):
        self.install()
        archive = self.package(version="2-1")
        self.write_plan()
        result = self.execute("-U", "--noconfirm", str(archive))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.database / "local/smplos-pin-fixture-2-1").is_dir())
        self.write_plan()
        result = self.execute("-R", "--noconfirm", "--", "smplos-pin-fixture")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((self.root / "payload-smplos-pin-fixture").exists())

    def test_base_upgrade_hook_accepts_exact_prepared_target_with_nondefault_include(self):
        self.install()
        self.package(version="2-1")
        self.write_plan(targets={"smplos-pin-fixture": "2-1"})
        result = self.execute("-Su", "--noconfirm")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.database / "local/smplos-pin-fixture-2-1").is_dir())

    def test_native_replacement_cannot_remove_a_held_package_even_if_conflict_is_accepted(self):
        self.install()
        archive = self.package(name="smplos-pin-replacement", conflicts=["smplos-pin-fixture"])
        self.write_plan(holds={"smplos-pin-fixture": {"version": "1-1", "reason": "pacman IgnorePkg"}})
        result = self.execute("-U", "--noconfirm", "--ask", "4", str(archive))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Transaction would change an intentional hold", result.stdout + result.stderr)
        self.assertTrue((self.database / "local/smplos-pin-fixture-1-1").is_dir())
        self.assertFalse((self.root / "payload-smplos-pin-replacement").exists())

    def test_native_base_hook_rejects_unexpected_package_targets_before_installation(self):
        self.install()
        self.package(version="2-1")
        self.write_plan(targets={"different-package": "2-1"})
        result = self.execute("-Su", "--noconfirm")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("targets differ", result.stdout + result.stderr)
        self.assertTrue((self.database / "local/smplos-pin-fixture-1-1").is_dir())

    def test_native_hook_rejects_database_or_include_change_after_frontend_precheck(self):
        self.install()
        self.package(version="2-1")
        self.write_plan(targets={"smplos-pin-fixture": "2-1"})
        # An earlier configured PreTransaction hook simulates drift after the
        # frontend checked inputs, while pacman holds the real database lock.
        script = self.root / "drift.sh"
        script.write_text(f"#!/bin/sh\nprintf '\\nIgnorePkg = another-package\\n' >> {shlex.quote(str(self.include))}\n")
        script.chmod(0o755)
        (self.root / "existing-hooks/aa-drift.hook").write_text(
            "[Trigger]\nOperation = Upgrade\nType = Package\nTarget = smplos-pin-fixture\n"
            f"[Action]\nWhen = PreTransaction\nExec = {script}\n")
        result = self.execute("-Su", "--noconfirm")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("changed after planning", result.stdout + result.stderr)
        self.assertTrue((self.database / "local/smplos-pin-fixture-1-1").is_dir())

    def test_native_hook_rejects_same_name_version_drift_while_pacman_holds_lock(self):
        self.install()
        self.package(version="2-1")
        database = self.database / "sync/test.db"
        original = database.read_bytes()
        self.package(version="3-1")
        replacement = self.root / "replacement.db"
        replacement.write_bytes(database.read_bytes())
        database.write_bytes(original)
        self.write_plan(targets={"smplos-pin-fixture": "2-1"})
        script = self.root / "drift.sh"
        script.write_text(f"#!/bin/sh\ncp {shlex.quote(str(replacement))} {shlex.quote(str(database))}\n")
        script.chmod(0o755)
        (self.root / "existing-hooks/aa-drift.hook").write_text(
            "[Trigger]\nOperation = Upgrade\nType = Package\nTarget = smplos-pin-fixture\n"
            f"[Action]\nWhen = PreTransaction\nExec = {script}\n")
        result = self.execute("-Su", "--noconfirm")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("changed after planning", result.stdout + result.stderr)
        self.assertTrue((self.database / "local/smplos-pin-fixture-1-1").is_dir())


class PackageGuardTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.path = Path(self.temporary.name) / "plan.json"
        self.path.write_text(json.dumps({"holds": {
            "hyprland": {"version": "0.56.2-4", "reason": "supported stack"}
        }, "source_fingerprint": "fingerprint", "targets": {"editor": "2-1"}, "removals": {"old": "1-1"},
            "configuration": "[options]\n"}))
        self.fingerprint = mock.patch.object(PLAN, "source_fingerprint", return_value="fingerprint")
        self.fingerprint.start()
        self.addCleanup(self.fingerprint.stop)

    def command(self, *arguments):
        with mock.patch.object(PLAN, "run_guarded_pacman", side_effect=Executed) as execute:
            with self.assertRaises(Executed):
                PLAN.guard_pacman(self.path, list(arguments))
        return execute.call_args.args[1]

    def test_base_upgrade_cannot_override_a_held_dependency(self):
        args = self.command("-Su", "--noconfirm", "--ignore", "hyprland")
        self.assertEqual(args[:5], ["pacman", "--ignore", "hyprland", "--ask", "1"])

    def test_explicit_migration_install_or_removal_of_pin_defers_without_exec(self):
        for operation in ("-S", "-R", "--sync", "--remove"):
            with self.subTest(operation=operation), mock.patch.object(PLAN.os, "execv") as execute:
                self.assertEqual(PLAN.guard_pacman(self.path, [operation, "hyprland"]), 75)
                execute.assert_not_called()

    def test_dependency_bypass_cannot_undermine_the_compatible_plan(self):
        for arguments in (["-Sdd", "editor"], ["-S", "--nodeps", "editor"],
                          ["-U", "--assume-installed=glibc", "editor.pkg.tar.zst"],
                          ["-Su", "--dbonly"], ["-S", "--config=alternate", "editor"],
                          ["-S", "-r/alternate", "editor"], ["-S", "--dbpath", "/alternate", "editor"],
                          ["-Su", "editor=0.1-1"], ["-Su", "--arch=other"]):
            with self.subTest(arguments=arguments), self.assertRaises(PLAN.PlanError):
                PLAN.guard_pacman(self.path, arguments)

    def test_qemu_conflict_answer_keeps_ignore_dependency_refusal(self):
        self.assertIn("5", self.command("-S", "--ask", "4", "qemu-common"))

    def test_read_only_queries_are_not_modified(self):
        with mock.patch.object(PLAN.os, "execv", side_effect=Executed) as execute:
            with self.assertRaises(Executed):
                PLAN.guard_pacman(self.path, ["-Q", "hyprland"])
        self.assertEqual(execute.call_args.args[1], ["pacman", "-Q", "hyprland"])

    def test_base_upgrade_refuses_changed_database_or_pin_context(self):
        with mock.patch.object(PLAN, "source_fingerprint", return_value="changed"), \
                mock.patch.object(PLAN.os, "execv") as execute:
            with self.assertRaisesRegex(PLAN.PlanError, "changed after planning"):
                PLAN.guard_pacman(self.path, ["-Su", "--noconfirm"])
            execute.assert_not_called()

    def test_post_transaction_verification_checks_targets_holds_and_removals(self):
        with mock.patch.object(PLAN.subprocess, "run") as query:
            query.return_value.stdout = "hyprland 0.56.2-4\neditor 2-1\n"
            PLAN.verify_installed(json.loads(self.path.read_text()))
            for inventory in ("hyprland 0.57.0-1\neditor 2-1\n",
                              "hyprland 0.56.2-4\neditor 1-1\n",
                              "hyprland 0.56.2-4\neditor 2-1\nold 1-1\n"):
                with self.subTest(inventory=inventory), self.assertRaises(PLAN.PlanError):
                    query.return_value.stdout = inventory
                    PLAN.verify_installed(json.loads(self.path.read_text()))

    def test_native_archive_pin_is_checked_before_installation(self):
        archive = self.path.with_name("package.pkg.tar.zst")
        archive.touch()
        with mock.patch.object(PLAN.subprocess, "run") as query, mock.patch.object(PLAN.os, "execv") as execute:
            query.return_value.stdout = "hyprland 0.57.0-1\n"
            self.assertEqual(PLAN.guard_pacman(self.path, ["-U", str(archive)]), 75)
            execute.assert_not_called()

    def test_external_yay_authentication_forwards_pin_context_without_reauthentication(self):
        directory = self.path.parent / "bin"
        directory.mkdir()
        calls = self.path.parent / "calls"
        sudo = directory / "sudo"
        sudo.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$CALLS"\n')
        sudo.chmod(0o755)
        helper = ROOT / "src/shared/bin/smplos-update-pacman-auth"
        environment = {**os.environ, "PATH": f"{directory}:/usr/bin:/bin", "CALLS": str(calls),
                       "SMPLOS_PACKAGE_PLAN": str(self.path), "SMPLOS_PATH": str(ROOT)}
        result = subprocess.run([str(helper), "-n", "pacman", "-S", "editor"],
                                env=environment, capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls.read_text().splitlines(), [
            "-n", "python3", str(ROOT / "repo/src/shared/lib/smplos-package-plan.py"),
            "--guard-pacman", str(self.path), "-S", "editor",
        ])
        result = subprocess.run([str(helper), "/usr/bin/pacman", "-S", "editor"],
                                env=environment, capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--guard-pacman", calls.read_text())

    def test_makepkg_keeps_user_configuration_and_guards_dependency_authentication(self):
        directory = self.path.parent / "bin"
        directory.mkdir()
        calls = self.path.parent / "calls"
        config = self.path.parent / "makepkg.conf"
        config.write_text('CFLAGS="-user-config"\nPACMAN_AUTH=(unprotected)\n')
        makepkg = directory / "makepkg"
        makepkg.write_text("""#!/bin/bash
[[ "$1" == --config ]] || exit 99
source_makepkg_config() { source "$1"; }
source "$2"
printf "%s\\n" "$CFLAGS" "${PACMAN_AUTH[@]}" "${@:3}" > "$CALLS"
""")
        makepkg.chmod(0o755)
        (directory / "repo/src/shared/bin").mkdir(parents=True)
        auth = directory / "repo/src/shared/bin/smplos-update-pacman-auth"
        auth.touch(mode=0o755)
        environment = {**os.environ, "PATH": f"{directory}:/usr/bin:/bin", "CALLS": str(calls),
                       "SMPLOS_PACKAGE_PLAN": str(self.path), "SMPLOS_PATH": str(directory),
                       "MAKEPKG_CONF": str(config)}
        result = subprocess.run(["bash", "-c", 'source "$1"; smplos_makepkg -s --noconfirm',
                                 "fixture", str(ROOT / "src/shared/lib/smplos-pkgbuild.sh")],
                                env=environment, capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls.read_text().splitlines(), ["-user-config", str(auth), "-s", "--noconfirm"])


if __name__ == "__main__":
    unittest.main()
