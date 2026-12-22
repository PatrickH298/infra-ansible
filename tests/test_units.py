"""Unit tests for bin/: Pushover's encryption, infra-run's ordering, the
stack-list check.
Run with: python3 -m unittest discover -s tests -p 'test_*.py'
"""

import base64
import gzip
import importlib.machinery
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "bin"))
sys.path.insert(0, str(REPO / "roles/stacks/filter_plugins"))
sys.path.insert(0, str(REPO / "roles/zfs/test_plugins"))
sys.path.insert(0, str(REPO / "roles/users/test_plugins"))
sys.path.insert(0, str(REPO / "roles/users/filter_plugins"))
sys.path.insert(0, str(REPO / "roles/pve/filter_plugins"))

import pushover_e2ee  # noqa: E402
import pve  # noqa: E402
import renumber  # noqa: E402
import stacks  # noqa: E402
import users  # noqa: E402
import zfs  # noqa: E402


def load_infra_run():
    loader = importlib.machinery.SourceFileLoader("infra_run", str(REPO / "bin/infra-run"))
    spec = importlib.util.spec_from_loader("infra_run", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


KEY_HEX = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"


class PushoverEncryption(unittest.TestCase):
    def setUp(self):
        self.key = pushover_e2ee.parse_key(KEY_HEX)

    def test_round_trip(self):
        for text in ("", "short", "Nexus needs a reboot ✓", "x" * 5000):
            self.assertEqual(pushover_e2ee.decrypt_field(self.key, pushover_e2ee.encrypt_field(self.key, text)), text)

    def test_layout_is_iv_ciphertext_hmac(self):
        raw = base64.b64decode(pushover_e2ee.encrypt_field(self.key, "hello"))
        # 16-byte IV, whole AES blocks, 32-byte HMAC.
        self.assertEqual((len(raw) - 16 - 32) % 16, 0)
        self.assertGreaterEqual(len(raw), 16 + 16 + 32)

    def test_random_iv(self):
        self.assertNotEqual(pushover_e2ee.encrypt_field(self.key, "same"), pushover_e2ee.encrypt_field(self.key, "same"))

    def test_tampering_is_detected(self):
        raw = bytearray(base64.b64decode(pushover_e2ee.encrypt_field(self.key, "hello")))
        raw[20] ^= 1
        with self.assertRaises(Exception):
            pushover_e2ee.decrypt_field(self.key, base64.b64encode(bytes(raw)).decode())

    @unittest.skipUnless(shutil.which("openssl"), "needs openssl")
    def test_openssl_reads_it(self):
        # Pushover's own example uses openssl; decrypt what we send with it.
        raw = base64.b64decode(pushover_e2ee.encrypt_field(self.key, "from python"))
        iv, ciphertext = raw[:16], raw[16:-32]
        out = subprocess.run(
            ["openssl", "enc", "-d", "-aes-256-cbc", "-K", KEY_HEX, "-iv", iv.hex()],
            input=ciphertext, capture_output=True, check=True,
        ).stdout
        self.assertEqual(gzip.decompress(out).decode(), "from python")

    def test_request_encrypts_only_the_text_fields(self):
        form = pushover_e2ee.build_request(
            {"token": "t", "user": "u", "e2ee_key": KEY_HEX}, "message", title="title", priority=1
        )
        self.assertEqual(form["encrypted"], "1")
        self.assertEqual((form["token"], form["user"], form["priority"]), ("t", "u", "1"))
        self.assertEqual(pushover_e2ee.decrypt_field(self.key, form["title"]), "title")
        self.assertNotIn("url", form)

    def test_bad_key(self):
        with self.assertRaises(ValueError):
            pushover_e2ee.parse_key("abcd")


class InfraRunOrder(unittest.TestCase):
    def setUp(self):
        self.infra_run = load_infra_run()

    def test_dependents_are_transitive(self):
        order = [("a", []), ("b", ["a"]), ("c", ["b"]), ("d", []), ("e", ["d"])]
        self.assertEqual(self.infra_run.dependents(order, "a"), ["b", "c"])
        self.assertEqual(self.infra_run.dependents(order, "d"), ["e"])
        self.assertEqual(self.infra_run.dependents(order, "c"), [])

    def test_real_inventory_order(self):
        order = self.infra_run.maintenance_order()
        names = [h for h, _ in order]
        self.assertEqual(names, ["authentik", "bytebandit", "panda", "docker-gpu", "nexus", "pi"])
        self.assertEqual(self.infra_run.dependents(order, "panda"), ["docker-gpu", "nexus", "pi"])
        self.assertEqual(self.infra_run.dependents(order, "authentik"), ["bytebandit"])
        self.assertEqual(self.infra_run.dependents(order, "nexus"), [])

    def test_only_pi_reboots_itself(self):
        self.assertEqual(self.infra_run.host_vars_in_hosts_file("pi").get("ansible_connection"), "local")
        self.assertIsNone(self.infra_run.host_vars_in_hosts_file("nexus").get("ansible_connection"))

    def test_encrypted_roots_are_never_rebooted(self):
        # Nexus's data and Pi wait for their unlock passphrase at boot: a
        # reboot by Ansible, even Pi's own at the end of the run, would leave
        # them down.
        import yaml

        for host in ("nexus", "pi"):
            hv = yaml.safe_load((REPO / f"inventory/host_vars/{host}.yml").read_text())
            self.assertIs(hv.get("maintenance_reboot"), False, host)
            self.assertFalse(hv.get("maintenance_reboot_last", False), host)
            self.assertIs(hv.get("maintenance_unlock_over_ssh"), True, host)

    def test_reboot_notice_says_to_unlock(self):
        sent = []
        self.infra_run.pushover = lambda title, text, **kw: sent.append((title, text))
        order = self.infra_run.maintenance_order()
        base = {"status": "ok", "needs_reboot": True, "reboot_last": False}
        self.infra_run.daily_notifications(order, dict(base, host="pi", unlock_over_ssh=True))
        self.infra_run.daily_notifications(order, dict(base, host="panda"))
        self.assertEqual([t for t, _ in sent], ["pi needs a reboot", "panda needs a reboot"])
        self.assertIn("unlock over SSH", sent[0][1])
        self.assertNotIn("unlock", sent[1][1])

    def test_a_vm_and_its_host_reboot_in_the_cycle(self):
        # docker-gpu never reboots alone, and Nexus reboots with its VMs: both
        # notices name the reboot cycle, which waits for Nexus's unlock.
        sent = []
        self.infra_run.pushover = lambda title, text, **kw: sent.append((title, text))
        order = self.infra_run.maintenance_order()
        base = {"status": "ok", "needs_reboot": True, "reboot_last": False}
        self.infra_run.daily_notifications(order, dict(base, host="docker-gpu"))
        self.infra_run.daily_notifications(order, dict(base, host="nexus", unlock_over_ssh=True))
        self.assertEqual([t for t, _ in sent], ["docker-gpu needs a reboot", "nexus needs a reboot"])
        for _, text in sent:
            self.assertIn("infra-run pve-cycle nexus", text)
            self.assertIn("unlock it over SSH", text)
            self.assertNotIn("stacks-down", text)

    def test_vm_guests(self):
        self.assertEqual(self.infra_run.vm_guests("nexus"), ["docker-gpu"])
        self.assertEqual(self.infra_run.vm_guests("panda"), [])
        self.assertTrue(self.infra_run.host_setting("nexus", "pve_enabled"))
        self.assertIsNone(self.infra_run.host_setting("no-such-host", "pve_enabled"))

    def cycle(self, guests, fail=None):
        """Runs pve_cycle with run_host faked: fail maps (playbook, host) to
        the failed result's step. Returns the playbooks run, in order."""
        import contextlib
        import io

        calls = []

        def run_host(name, host, run_dir, extra=(), result_file=None):
            calls.append(f"{name} {host}")
            step = (fail or {}).get((name, host))
            return {"host": host, "status": "failed" if step else "ok", "step": step or ""}

        self.infra_run.run_host = run_host
        with contextlib.redirect_stderr(io.StringIO()) as err:
            rc = self.infra_run.pve_cycle("h", guests, Path("/nonexistent"))
        return rc, calls, err.getvalue()

    def test_cycle_stops_the_stacks_last_first_and_starts_them_first_first(self):
        rc, calls, _ = self.cycle(["a", "b"])
        self.assertEqual(rc, 0)
        self.assertEqual(calls, ["stacks-down b", "stacks-down a", "pve-cycle h", "stacks-up a", "stacks-up b"])

    def test_cycle_never_reboots_after_a_failed_stop(self):
        rc, calls, _ = self.cycle(["a", "b"], fail={("stacks-down", "a"): "stop"})
        self.assertEqual(rc, 1)
        self.assertEqual(calls, ["stacks-down b", "stacks-down a", "stacks-up a", "stacks-up b"])

    def test_cycle_failed_before_the_reboot_starts_the_stacks_again(self):
        for step in ("shutdown", "connect"):
            rc, calls, _ = self.cycle(["a"], fail={("pve-cycle", "h"): step})
            self.assertEqual(rc, 1)
            self.assertEqual(calls, ["stacks-down a", "pve-cycle h", "stacks-up a"])

    def test_cycle_failed_before_the_unlock_says_what_to_run(self):
        for step in ("reboot", "unlock"):
            rc, calls, err = self.cycle(["a"], fail={("pve-cycle", "h"): step})
            self.assertEqual(rc, 1)
            self.assertEqual(calls, ["stacks-down a", "pve-cycle h"])
            self.assertIn("infra-run stacks-up a", err)

    def test_cycle_failed_after_the_unlock_still_starts_the_stacks(self):
        # A VM that did not come back fails the cycle's last step: the
        # others' stacks still start.
        rc, calls, _ = self.cycle(["a", "b"], fail={("pve-cycle", "h"): "start"})
        self.assertEqual(rc, 1)
        self.assertEqual(calls[-2:], ["stacks-up a", "stacks-up b"])

    def test_cycle_reports_a_stack_that_did_not_come_back(self):
        rc, calls, _ = self.cycle(["a", "b"], fail={("stacks-up", "a"): "health"})
        self.assertEqual(rc, 1)
        self.assertEqual(calls[-2:], ["stacks-up a", "stacks-up b"])

    def test_unreachable_notice_says_whether_the_stacks_run(self):
        # A host lost during the daily run may have its stacks stopped:
        # infra-run starts them again (recover_stacks), and the Pushover says
        # how that went.
        sent = []
        self.infra_run.pushover = lambda title, text, **kw: sent.append((title, text))
        order = self.infra_run.maintenance_order()
        base = {"host": "panda", "status": "unreachable"}
        failed = {"status": "unreachable", "step": "connect", "task": "", "message": "no answer"}
        self.infra_run.daily_notifications(order, dict(base, recovery={"status": "ok"}))
        self.infra_run.daily_notifications(order, dict(base, recovery=failed))
        self.infra_run.daily_notifications(order, base)
        self.assertEqual({t for t, _ in sent}, {"panda unreachable"})
        self.assertIn("started again, as they were, and are healthy", sent[0][1])
        self.assertIn("failed too (unreachable: no answer)", sent[1][1])
        self.assertIn("infra-run stacks-up panda", sent[1][1])
        self.assertNotIn("stacks", sent[2][1])
        for _, text in sent:
            self.assertIn("Skipped: docker-gpu, nexus, pi.", text)

    def test_ssh_connections_are_retried(self):
        # A stalled connection or sudo makes Ansible give up on the host,
        # which skips daily.yml's rescue: retry first (ansible.cfg).
        import configparser

        config = configparser.ConfigParser()
        config.read(REPO / "ansible.cfg")
        self.assertGreaterEqual(config.getint("ssh_connection", "retries"), 1)


class StackList(unittest.TestCase):
    def good(self, **extra):
        stack = {"name": "web", "repo": "https://github.com/example/web", "ref": "main"}
        stack.update(extra)
        return stack

    def test_valid(self):
        self.assertEqual(stacks.stack_errors([self.good(files=[{"path": "a/b", "src": "files/x"}])]), [])

    def test_duplicates_and_names(self):
        errors = stacks.stack_errors([self.good(), self.good(), self.good(name="Bad Name")])
        self.assertTrue(any("more than once" in e for e in errors))
        self.assertTrue(any("needs a name" in e for e in errors))

    def test_files_need_one_source(self):
        errors = stacks.stack_errors([self.good(files=[{"path": "x", "src": "a", "link": "/srv/b"}])])
        self.assertTrue(errors)
        errors = stacks.stack_errors([self.good(files=[{"path": "../x", "src": "a"}])])
        self.assertTrue(errors)
        errors = stacks.stack_errors([self.good(files=[{"path": "x", "stack": "nope", "src": "a"}])])
        self.assertTrue(any("unknown stack" in e for e in errors))
        errors = stacks.stack_errors([self.good(files=[{"path": ".env", "src": "a"}])])
        self.assertTrue(errors)

    def test_datasets(self):
        own = {"name": "nvmepool/encrypted-parent/docker-volumes/immich", "dirs": ["db", {"path": "cache", "mode": "0750"}]}
        shared = {"name": "hddpool/encrypted-parent/group-replicated", "dirs": ["immich"]}
        self.assertEqual(stacks.stack_errors([self.good(datasets=[own], shared_datasets=[shared])]), [])
        # Two stacks with the same own dataset: it is a shared one.
        errors = stacks.stack_errors([self.good(datasets=[own]), self.good(name="other", datasets=[own])])
        self.assertTrue(any("shared_datasets" in e for e in errors))
        # Shared datasets are made by hand: no properties.
        errors = stacks.stack_errors([self.good(shared_datasets=[dict(shared, properties={"recordsize": "1M"})])])
        self.assertTrue(errors)
        # A path, or a pool alone, is not a dataset inside a pool.
        self.assertTrue(stacks.stack_errors([self.good(datasets=[{"name": "/mnt/nvmepool/x"}])]))
        self.assertTrue(stacks.stack_errors([self.good(datasets=[{"name": "nvmepool"}])]))
        self.assertTrue(stacks.stack_errors([self.good(datasets=[dict(own, dirs=["../escape"])])]))

    def test_mounts(self):
        self.assertEqual(stacks.stack_errors([self.good(mounts=["/mnt/scratch", "/mnt/a-b/c_d.e"])]), [])
        for bad in ("mnt/scratch", "/", "/mnt/scratch/", "/mnt//scratch", "/mnt/../etc", "/mnt/./x",
                    "/mnt/scr atch", 7):
            self.assertTrue(stacks.stack_errors([self.good(mounts=[bad])]), bad)
        self.assertTrue(stacks.stack_errors([self.good(mounts="/mnt/scratch")]))

    def test_path(self):
        self.assertEqual(stacks.stack_errors([self.good(path="immich")]), [])
        self.assertTrue(stacks.stack_errors([self.good(path="../immich")]))
        self.assertTrue(stacks.stack_errors([self.good(path="/abs")]))

    def test_stack_in_this_repository(self):
        # src (infra-ansible) or private_src (infra-private): no repo, ref or path.
        self.assertEqual(stacks.stack_errors([{"name": "web", "src": "stacks/web"}]), [])
        self.assertEqual(stacks.stack_errors([{"name": "web", "private_src": "stacks/web"}]), [])
        for bad in ({"src": "stacks/web", "repo": "https://github.com/example/web"},
                    {"src": "stacks/web", "private_src": "stacks/web"},
                    {"src": "stacks/web", "ref": "main"},
                    {"private_src": "stacks/web", "path": "web"},
                    {"src": "../web"},
                    {"src": "/abs"},
                    {}):
            self.assertTrue(stacks.stack_errors([dict(bad, name="web")]), bad)
        # Another stack's files can come from one of these.
        errors = stacks.stack_errors([{"name": "own", "src": "stacks/own"},
                                      self.good(files=[{"path": "x", "stack": "own", "src": "y"}])])
        self.assertEqual(errors, [])

    def test_sources(self):
        dirs = ("/c/repos", "/c/infra-ansible", "/c/infra-private")
        self.assertEqual(stacks.stack_source({"src": "stacks/web"}, *dirs), "/c/infra-ansible/stacks/web")
        self.assertEqual(stacks.stack_source({"private_src": "stacks/web"}, *dirs), "/c/infra-private/stacks/web")
        repo = {"repo": "https://github.com/o/r"}
        checkout = "/c/repos/" + stacks.stack_checkout(repo)
        self.assertEqual(stacks.stack_source(repo, *dirs), checkout)
        self.assertEqual(stacks.stack_source(dict(repo, path="immich"), *dirs), checkout + "/immich")

    def test_checkout_names(self):
        a = stacks.stack_checkout({"repo": "https://github.com/o/r", "ref": "main"})
        self.assertTrue(a.startswith("github.com-o-r@main-"))
        # Same repository and ref: one checkout, whatever the stacks are called.
        self.assertEqual(a, stacks.stack_checkout({"name": "x", "repo": "https://github.com/o/r"}))
        # Another ref, or a URL that reads the same once cleaned: another one.
        self.assertNotEqual(a, stacks.stack_checkout({"repo": "https://github.com/o/r", "ref": "v1"}))
        self.assertNotEqual(a, stacks.stack_checkout({"repo": "https://github.com/o-r", "ref": "main"}))

    def test_secret_values_never_appear_in_errors(self):
        errors = stacks.stack_errors([self.good(secrets=[{"path": "relative", "content": "TOPSECRET"}])])
        self.assertTrue(errors)
        self.assertFalse(any("TOPSECRET" in e for e in errors))


class HostKeys(unittest.TestCase):
    def test_synchronize_checks_the_host_key(self):
        # synchronize opens its own SSH connection, which by default accepts
        # any host key: daily runs and syncs never do (README.md, "Host keys").
        import yaml

        def tasks(node):
            if isinstance(node, list):
                for item in node:
                    yield from tasks(item)
            elif isinstance(node, dict):
                yield node
                for value in node.values():
                    yield from tasks(value)

        found = []
        for path in sorted([*REPO.glob("roles/**/*.yml"), *REPO.glob("playbooks/**/*.yml")]):
            for task in tasks(yaml.safe_load(path.read_text())):
                for module in ("ansible.posix.synchronize", "synchronize"):
                    if module in task:
                        found.append(path)
                        args = task[module] or {}
                        self.assertIs(args.get("verify_host"), True, f"{path.relative_to(REPO)}: {task.get('name')}")
        self.assertTrue(found, "no synchronize task found: the test reads the wrong files")


class ServiceUids(unittest.TestCase):
    # AGENTS.md, "Service uids": these Nexus stacks run as uids of their own
    # (stacks/nexus's compose files), so their dirs and secrets belong to them.
    NEXUS = {"syncthing": 24183, "step-ca": 24184, "suwayomi": 24185}

    def nexus_stacks(self):
        import yaml

        return yaml.safe_load((REPO / "inventory/host_vars/docker-gpu.yml").read_text())["stacks"]

    def test_own_uids_own_their_dirs_and_secrets(self):
        stacks = {s["name"]: s for s in self.nexus_stacks()}
        for name, uid in self.NEXUS.items():
            stack = stacks[name]
            owned = [d for ds in stack.get("datasets", []) for d in ds.get("dirs") or [] if isinstance(d, dict)]
            owned += stack.get("secrets", [])
            self.assertTrue(owned, f"{name}: nothing it owns")
            for entry in owned:
                self.assertEqual((str(entry.get("owner")), str(entry.get("group"))), (str(uid), str(uid)),
                                 f"{name}: {entry['path']}")

    def test_nothing_on_nexus_belongs_to_1000(self):
        # Many images' default user: a stack that needs its own files gets a
        # uid of its own instead (Uptime Kuma's embedded MariaDB chowns its own).
        def owners(node):
            if isinstance(node, list):
                for item in node:
                    yield from owners(item)
            elif isinstance(node, dict):
                if "owner" in node:
                    yield node.get("path"), str(node["owner"])
                for value in node.values():
                    yield from owners(value)

        for stack in self.nexus_stacks():
            for path, owner in owners(stack):
                self.assertNotEqual(owner, "1000", f"{stack['name']}: {path}")


class ZfsNested(unittest.TestCase):
    def test_nested(self):
        self.assertTrue(zfs.zfs_nested(("pool/a", "pool/a/b")))
        self.assertFalse(zfs.zfs_nested(("pool/a", "pool/ab")))
        self.assertFalse(zfs.zfs_nested(("pool/a", "pool/a")))


class DailyBorgSwitch(unittest.TestCase):
    """With borg_daily false, playbooks/daily.yml makes no Borg backup: with
    the apps stopped, or (Nexus) from the snapshot."""

    def test_both_backups_depend_on_borg_daily(self):
        import yaml

        def walk(node, conditions):
            if isinstance(node, list):
                for item in node:
                    yield from walk(item, conditions)
            elif isinstance(node, dict):
                when = node.get("when", [])
                here = conditions + (when if isinstance(when, list) else [when])
                include = node.get("ansible.builtin.include_role")
                if include and include.get("tasks_from") == "backup":
                    yield include["name"], here
                for key in ("tasks", "block", "rescue", "always"):
                    yield from walk(node.get(key, []), here)

        found = dict(walk(yaml.safe_load((REPO / "playbooks/daily.yml").read_text()), []))
        self.assertEqual(set(found), {"borg", "zfs"})
        for role, conditions in found.items():
            self.assertTrue(any("borg_daily" in str(c) for c in conditions), f"{role}'s backup ignores borg_daily")


class StorageHost(unittest.TestCase):
    """On a VM whose datasets are its host's (storage_host), every zfs and
    Borg step runs on that host: a snapshot or a zfs create in the VM would
    fail, or touch the wrong machine."""

    def includes(self, node):
        if isinstance(node, list):
            for item in node:
                yield from self.includes(item)
        elif isinstance(node, dict):
            include = node.get("ansible.builtin.include_role")
            if include and include.get("name") in ("borg", "zfs"):
                yield node["name"], include
            for key in ("tasks", "block", "rescue", "always"):
                yield from self.includes(node.get(key, []))

    def test_borg_and_zfs_run_on_the_storage_host(self):
        import yaml

        found = []
        for playbook in ("playbooks/daily.yml", "playbooks/sync.yml", "playbooks/tasks/configure.yml"):
            for name, include in self.includes(yaml.safe_load((REPO / playbook).read_text())):
                found.append(name)
                if playbook == "playbooks/daily.yml" and include.get("tasks_from") == "backup" and include["name"] == "borg":
                    # Borg with the apps stopped reads borg_paths on the host
                    # itself; check.yml refuses a storage_host there.
                    continue
                delegate = include.get("apply", {}).get("delegate_to", "")
                self.assertIn("storage_host", delegate, f"{playbook}: {name}")
        self.assertEqual(len(found), 6, found)

    def test_every_zfs_command_of_the_dataset_step_runs_there(self):
        import yaml

        tasks = yaml.safe_load((REPO / "roles/stacks/tasks/datasets.yml").read_text())
        block = [t for t in tasks if "block" in t][0]["block"]
        zfs = [t for t in block if "zfs" in str(t.get("ansible.builtin.command", "")) or "ansible.builtin.script" in t]
        self.assertEqual(len(zfs), 4)
        for task in zfs:
            self.assertEqual(task.get("delegate_to"), "{{ stacks_storage_host }}", task["name"])

    def test_docker_gpu(self):
        import yaml

        hv = yaml.safe_load((REPO / "inventory/host_vars/docker-gpu.yml").read_text())
        nexus = yaml.safe_load((REPO / "inventory/host_vars/nexus.yml").read_text())
        self.assertEqual(hv["storage_host"], "nexus")
        self.assertEqual(hv["backup_method"], "zfs")
        self.assertEqual(nexus["backup_method"], "none")
        self.assertIs(hv["maintenance_reboot"], False)
        # Nexus's guard keeps the VM off until these are mounted there, and
        # the VM's runs check its shares of them.
        vm = [v for v in nexus["pve_vms"] if v["name"] == "docker-gpu"][0]
        for path in vm["requires_mounts"]:
            self.assertTrue(any(path.startswith(m) for m in hv["stacks_host_mounts"]), path)
        self.assertTrue(set(hv["stacks_host_mounts"]) <= set(hv["docker_requires_mounts"]))


class LoginUids(unittest.TestCase):
    def test_range(self):
        self.assertTrue(users.users_login_uid("1000"))
        self.assertTrue(users.users_login_uid("59999"))
        self.assertFalse(users.users_login_uid("999"))
        self.assertFalse(users.users_login_uid("65534"))
        self.assertFalse(users.users_login_uid("x"))


class Renumbering(unittest.TestCase):
    """users_renumbering, from getent's facts: name -> [x, uid, gid, gecos, home, shell]
    and name -> [x, gid, members]."""

    LOGINS = [{"name": "admin", "uid": 1500}, {"name": "ansible", "uid": 1501}]
    GROUPS = {"root": ["x", "0", ""], "users": ["x", "100", ""], "sudo": ["x", "27", "admin"]}

    def renumber(self, passwd, groups, skip=()):
        return renumber.users_renumbering(self.LOGINS, passwd, {**self.GROUPS, **groups}, skip)

    def test_accounts_with_their_ids_or_missing_change_nothing(self):
        passwd = {"admin": ["x", "1500", "1500", "", "/home/admin", "/bin/bash"]}
        self.assertEqual(self.renumber(passwd, {"admin": ["x", "1500", ""]}), [])

    def test_own_group_with_another_id(self):
        # As on a host whose installer made admin: uid and group 1001.
        passwd = {"admin": ["x", "1001", "1001", "", "/home/admin", "/bin/bash"]}
        [found] = self.renumber(passwd, {"admin": ["x", "1001", ""]})
        self.assertEqual(found["old_uid"], 1001)
        self.assertEqual(found["old_gid"], 1001)
        self.assertEqual(found["old_primary"], "admin")
        self.assertTrue(found["uid_changes"])
        self.assertTrue(found["group_changes"])
        self.assertFalse(found["primary_changes"])
        self.assertEqual(found["home"], "/home/admin")
        self.assertEqual(found["taken"], [])

    def test_shared_primary_group_and_no_own_group(self):
        passwd = {"admin": ["x", "1234", "100", "", "/home/admin", "/bin/sh"]}
        [found] = self.renumber(passwd, {})
        self.assertIsNone(found["old_gid"])
        self.assertEqual(found["old_primary"], "users")
        self.assertFalse(found["group_changes"])
        self.assertTrue(found["primary_changes"])

    def test_only_the_group_differs(self):
        passwd = {"admin": ["x", "1500", "100", "", "/home/admin", "/bin/bash"]}
        [found] = self.renumber(passwd, {"admin": ["x", "1500", ""]})
        self.assertFalse(found["uid_changes"])
        self.assertFalse(found["group_changes"])
        self.assertTrue(found["primary_changes"])

    def test_ids_another_account_or_group_has(self):
        passwd = {
            "admin": ["x", "1001", "1001", "", "/home/admin", "/bin/bash"],
            "alice": ["x", "1500", "1500", "", "/home/alice", "/bin/bash"],
        }
        [found] = self.renumber(passwd, {"admin": ["x", "1001", ""], "alice": ["x", "1500", ""]})
        self.assertEqual(found["taken"], ["uid 1500 is alice's", "gid 1500 is group alice's"])

    def test_skipped_account(self):
        passwd = {"ansible": ["x", "1001", "1001", "", "/home/ansible", "/bin/bash"]}
        self.assertEqual(self.renumber(passwd, {"ansible": ["x", "1001", ""]}, skip=["ansible"]), [])
        self.assertEqual(len(self.renumber(passwd, {"ansible": ["x", "1001", ""]})), 1)


@unittest.skipUnless(Path("/proc/self/status").exists(), "needs Linux's /proc")
class UidBusy(unittest.TestCase):
    """roles/users/files/uid-busy, on this machine's processes. That it leaves
    out a process under another root is in the end-to-end test (it needs root)."""

    script = REPO / "roles/users/files/uid-busy"

    def busy(self, uid):
        return subprocess.run([str(self.script), str(uid)], capture_output=True, text=True)

    def test_lists_processes_of_the_uid(self):
        with subprocess.Popen(["sleep", "30"]) as sleeper:
            try:
                result = self.busy(os.getuid())
            finally:
                sleeper.kill()
        self.assertEqual(result.returncode, 0, result.stderr)
        pids = {line.split()[0] for line in result.stdout.splitlines()}
        self.assertIn(str(os.getpid()), pids)
        self.assertIn(f"{sleeper.pid} sleep", result.stdout.splitlines())

    def test_nothing_for_an_unused_uid(self):
        result = self.busy(3999999)
        self.assertEqual((result.returncode, result.stdout), (0, ""))

    def test_refuses_what_is_not_a_uid(self):
        self.assertEqual(self.busy("").returncode, 2)
        self.assertEqual(self.busy("10x").returncode, 2)


class CollectKeys(unittest.TestCase):
    script = REPO / "roles/users/files/collect-keys"

    def run_on(self, files):
        with tempfile.TemporaryDirectory() as d:
            for name, text in files.items():
                Path(d, name).write_text(text)
            return subprocess.run([str(self.script), d], capture_output=True, text=True)

    @unittest.skipUnless(shutil.which("ssh-keygen"), "needs ssh-keygen")
    def test_keys(self):
        with tempfile.TemporaryDirectory() as d:
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", os.path.join(d, "k")], check=True)
            key = Path(d, "k.pub").read_text()
        ok = self.run_on({"a.pub": "# comment\n" + key + "\n"})
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertEqual(ok.stdout.strip(), key.strip())
        self.assertNotEqual(self.run_on({}).returncode, 0)
        self.assertNotEqual(self.run_on({"a.pub": "# only a comment\n"}).returncode, 0)
        bad = self.run_on({"a.pub": key, "b.pub": "ssh-ed25519 not-a-key\n"})
        self.assertNotEqual(bad.returncode, 0)
        self.assertEqual(bad.stdout, "")


class NexusUnlock(unittest.TestCase):
    """roles/pve's nexus-unlock, with zfs, clevis and pvesh faked."""

    FAKE_ZFS = r"""#!/bin/bash
state=$FAKE_STATE
case $1 in
get)
  if grep -qxF -- "${!#}" "$state/loaded" 2>/dev/null; then echo available; else echo unavailable; fi ;;
load-key)
  root=${!#}; pass=$(cat); echo "load-key $root $2" >>"$state/calls"
  [ "$pass" = "$FAKE_PASS" ] || { echo "Incorrect key provided" >&2; exit 255; }
  [ "$2" = -n ] || echo "$root" >>"$state/loaded" ;;
*) echo "zfs $*" >>"$state/calls" ;;
esac
"""

    def run_unlock(self, *args, tang=None, jwe=True, loaded=()):
        d = Path(self.enterContext(tempfile.TemporaryDirectory()))
        bin_dir, etc, state = d / "bin", d / "etc", d / "state"
        for p in (bin_dir, etc, state):
            p.mkdir()
        fakes = {
            "zfs": self.FAKE_ZFS,
            "clevis": "#!/bin/bash\ncat >/dev/null\n[ -n \"${FAKE_TANG:-}\" ] || exit 1\nprintf %s \"$FAKE_TANG\"\n",
            "pvesh": "#!/bin/bash\necho \"pvesh $*\" >>\"$FAKE_STATE/calls\"\n",
            "id": "#!/bin/bash\necho 0\n",
        }
        for name, text in fakes.items():
            (bin_dir / name).write_text(text)
            (bin_dir / name).chmod(0o755)
        (etc / "roots").write_text("# comment\nnvmepool\n\nhddpool/encrypted-parent\n")
        if jwe:
            (etc / "passphrase.jwe").write_text("jwe")
        (state / "loaded").write_text("".join(f"{r}\n" for r in loaded))
        env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FAKE_STATE=str(state),
                   FAKE_PASS="right", FAKE_TANG=tang or "", NEXUS_UNLOCK_ETC=str(etc),
                   NEXUS_UNLOCK_LOCK=str(d / "lock"))
        # A session of its own: no terminal to ask on.
        result = subprocess.run(["bash", str(REPO / "roles/pve/files/nexus-unlock"), *args], env=env,
                                capture_output=True, text=True, start_new_session=True, timeout=60)
        calls = (state / "calls").read_text().splitlines() if (state / "calls").exists() else []
        return result, calls

    def test_tang_unlocks_every_root_in_order_and_starts_the_vms(self):
        result, calls = self.run_unlock(tang="right")
        self.assertEqual(result.returncode, 0, result.stderr)
        node = os.uname().nodename.split(".")[0]
        self.assertEqual(calls, ["load-key nvmepool -L", "load-key hddpool/encrypted-parent -L",
                                 "zfs mount -a", f"pvesh create /nodes/{node}/startall"])

    def test_a_loaded_root_is_left_alone(self):
        result, calls = self.run_unlock("--tang", tang="right", loaded=["nvmepool"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls[0], "load-key hddpool/encrypted-parent -L")

    def test_wrong_passphrase_from_tang_asks_and_never_starts_the_vms(self):
        result, calls = self.run_unlock(tang="wrong")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no terminal", result.stderr)
        self.assertFalse([c for c in calls if c.startswith("pvesh")])

    def test_the_service_waits_quietly_without_a_clevis_file(self):
        result, calls = self.run_unlock("--tang", jwe=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("unlock by hand", result.stderr)
        self.assertEqual(calls, [])

    def test_check_loads_nothing(self):
        result, calls = self.run_unlock("--check")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no terminal", result.stderr)
        self.assertEqual(calls, [])

    def test_unknown_option(self):
        result, _ = self.run_unlock("--now")
        self.assertEqual(result.returncode, 2)


class PveVms(unittest.TestCase):
    """roles/pve's VM list: its check, qm's arguments, and the options it puts back."""

    def nexus_vms(self):
        import yaml

        return yaml.safe_load((REPO / "inventory/host_vars/nexus.yml").read_text())["pve_vms"]

    def test_nexus_list_is_valid(self):
        self.assertEqual(pve.pve_vm_errors(self.nexus_vms()), [])

    def test_docker_gpu(self):
        vm = {v["name"]: v for v in self.nexus_vms()}["docker-gpu"]
        # Pinned by the passthrough: the balloon device only reports, at the
        # VM's own size, and never shrinks it.
        self.assertEqual(vm["options"]["memory"], 16384)
        self.assertEqual(vm["options"]["balloon"], vm["options"]["memory"])
        self.assertEqual({vm["options"]["hostpci0"], vm["options"]["hostpci1"]},
                         {"0000:03:00.0,pcie=1", "0000:04:00.0,pcie=1"})

    def test_errors(self):
        good = {"vmid": 100, "name": "a", "create": {"scsi0": "guests:8"}, "options": {"cores": 2},
                "requires_mounts": ["/mnt/x"]}
        self.assertEqual(pve.pve_vm_errors([good]), [])
        cases = [
            ({**good, "vmid": 99}, "vmid"),
            ({**good, "vmid": True}, "vmid"),
            ({**good, "name": "A b"}, "name"),
            ({**good, "options": {"scsi0": "guests:8"}}, "disk, NIC or drive"),
            ({**good, "options": {"net0": "virtio"}}, "disk, NIC or drive"),
            ({**good, "options": {"hookscript": "local:snippets/x"}}, "the role sets it"),
            ({**good, "create": {"name": "x"}}, "the role sets it"),
            ({**good, "options": {"cores": {"a": 1}}}, "single value"),
            ({**good, "create": {"cores": 2}}, "both create and options"),
            ({**good, "requires_mounts": ["relative"]}, "absolute paths"),
            ({**good, "disks": []}, "unknown keys"),
        ]
        for vm, words in cases:
            errors = pve.pve_vm_errors([vm])
            self.assertTrue(any(words in e for e in errors), (vm, errors))
        self.assertTrue(pve.pve_vm_errors([good, {**good, "name": "b"}]))
        self.assertTrue(pve.pve_vm_errors([good, {**good, "vmid": 101}]))

    def test_qm_args(self):
        self.assertEqual(pve.pve_qm_args({"cores": 4, "onboot": True, "boot": "order=scsi0;ide2"}),
                         ["--cores", "4", "--onboot", "1", "--boot", "order=scsi0;ide2"])

    def test_changes(self):
        want = {"name": "a", "cores": 12, "memory": 65536, "agent": "enabled=1", "hostpci0": "0000:03:00.0,pcie=1"}
        have = {"name": "a", "cores": 12, "memory": "65536", "agent": "enabled=1",
                "hostpci0": "pcie=1,0000:03:00.0", "scsi0": "guests:vm-100-disk-1,size=128G", "digest": "x"}
        self.assertEqual(pve.pve_vm_changes(want, have), {})
        self.assertEqual(pve.pve_vm_changes({**want, "memory": 32768}, have), {"memory": 32768})
        self.assertEqual(pve.pve_vm_changes({**want, "onboot": 1}, have), {"onboot": 1})


    def test_shutdown_order(self):
        # The reverse of Proxmox's start order: order=1 (dns, say) starts
        # first and stops last; a VM with no order starts after those with
        # one; one made by hand stops first.
        vms = [
            {"vmid": 100, "name": "docker-gpu", "options": {"startup": "order=2"}},
            {"vmid": 101, "name": "dns", "options": {"startup": "order=1,up=30"}},
            {"vmid": 102, "name": "spare", "options": {}},
        ]
        self.assertEqual(pve.pve_shutdown_order(vms, [100, 101, 102, 150]), [150, 102, 100, 101])
        self.assertEqual(pve.pve_shutdown_order(vms, ["101"]), [101])
        self.assertEqual(pve.pve_shutdown_order(vms, []), [])

    def test_vmids_on(self):
        vms = [
            {"vmid": 100, "name": "a", "options": {"agent": "enabled=1", "onboot": 1}},
            {"vmid": 101, "name": "b", "options": {"agent": 1, "onboot": True}},
            {"vmid": 102, "name": "c", "options": {"agent": "1,type=virtio", "onboot": "0"}},
            {"vmid": 103, "name": "d", "options": {"agent": "enabled=0"}},
            {"vmid": 104, "name": "e", "options": {"agent": "type=virtio"}},
        ]
        self.assertEqual(pve.pve_vmids_on(vms, "agent"), [100, 101, 102])
        self.assertEqual(pve.pve_vmids_on(vms, "onboot"), [100, 101])
        self.assertEqual(pve.pve_vmids_on(self.nexus_vms(), "agent"), [100])
        self.assertEqual(pve.pve_vmids_on(self.nexus_vms(), "onboot"), [100])


class PveGuard(unittest.TestCase):
    """roles/pve's guard hookscript, with mountpoint faked."""

    def run_guard(self, vmid, phase, mounts=None, mounted=()):
        d = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (d / "bin").mkdir()
        fake = "#!/bin/bash\ncase \" $FAKE_MOUNTED \" in *\" ${!#} \"*) exit 0 ;; esac\nexit 1\n"
        (d / "bin/mountpoint").write_text(fake)
        (d / "bin/mountpoint").chmod(0o755)
        if mounts is not None:
            (d / f"{vmid}.mounts").write_text("# comment\n" + "".join(f"{m}\n" for m in mounts))
        env = dict(os.environ, PATH=f"{d / 'bin'}:{os.environ['PATH']}", PVE_GUARD_DIR=str(d),
                   FAKE_MOUNTED=" ".join(mounted))
        return subprocess.run(["bash", str(REPO / "roles/pve/files/pve-guard"), str(vmid), phase], env=env,
                              capture_output=True, text=True, timeout=30)

    def test_refuses_a_start_while_a_mount_is_missing(self):
        result = self.run_guard(100, "pre-start", ["/mnt/a", "/mnt/b"], mounted=["/mnt/a"])
        self.assertEqual(result.returncode, 1)
        self.assertIn("/mnt/b", result.stderr)
        self.assertNotIn("/mnt/a", result.stderr)

    def test_allows_a_start_when_everything_is_mounted(self):
        self.assertEqual(self.run_guard(100, "pre-start", ["/mnt/a", "/mnt/b"], mounted=["/mnt/a", "/mnt/b"]).returncode, 0)

    def test_other_phases_and_vms_without_a_list_pass(self):
        self.assertEqual(self.run_guard(100, "post-start", ["/mnt/a"]).returncode, 0)
        self.assertEqual(self.run_guard(101, "pre-start").returncode, 0)


class Nut(unittest.TestCase):
    def test_upsmon_password_never_reaches_the_log(self):
        # upsmon's password is made on the host and never leaves it: every
        # task that reads or writes it hides its values and its diff.
        import yaml

        def tasks(items):
            for task in items:
                yield from tasks(task["block"]) if "block" in task else [task]

        found = []
        for task in tasks(yaml.safe_load((REPO / "roles/nut/tasks/main.yml").read_text())):
            if "password" not in yaml.safe_dump({k: v for k, v in task.items() if k != "name"}):
                continue
            found.append(task["name"])
            self.assertIs(task.get("no_log"), True, task["name"])
            if "ansible.builtin.copy" in task or "ansible.builtin.template" in task:
                self.assertIs(task.get("diff"), False, task["name"])
        self.assertEqual(len(found), 3, found)

    def test_nexus_options_are_strings(self):
        # An unquoted 0764 would be an octal number: the role refuses it.
        import yaml

        nexus = yaml.safe_load((REPO / "inventory/host_vars/nexus.yml").read_text())
        self.assertTrue(nexus["nut_enabled"])
        options = nexus["nut_ups_options"]
        self.assertEqual((options["vendorid"], options["productid"]), ("0764", "0601"))
        self.assertTrue(all(isinstance(v, (str, bool)) for v in options.values()), options)


class CiChanges(unittest.TestCase):
    """ci/changes.sh: which CI jobs a pull request's paths need."""

    def run_on(self, *paths, args=()):
        out = subprocess.run([str(REPO / "ci/changes.sh"), *args], input="\n".join(paths) + "\n",
                             capture_output=True, text=True, check=True).stdout
        return {k for k, v in (line.split("=") for line in out.split()) if v == "true"}

    def test_a_stack_runs_its_group_only(self):
        self.assertEqual(self.run_on("stacks/nexus/immich/compose.yaml"), {"nexus"})
        self.assertEqual(self.run_on(".github/workflows/stacks-panda.yml"), {"panda"})

    def test_groups_whose_tests_use_another_stack(self):
        self.assertEqual(self.run_on("stacks/traefik-crowdsec/compose.yaml"),
                         {"traefik-crowdsec", "authentik", "ip-valet"})
        self.assertEqual(self.run_on("stacks/authentik/compose.yml"), {"authentik", "ip-valet"})

    def test_ansible_and_docs(self):
        self.assertEqual(self.run_on("roles/stacks/tasks/up.yml"), {"ansible"})
        self.assertEqual(self.run_on("README.md", "roles/stacks/README.md", "inventory/host_vars/nexus.yml",
                                     "docs/firewall.md", "stacks/README.md"), set())

    def test_ci_itself_and_all(self):
        everything = self.run_on(args=["--all"])
        self.assertIn("ansible", everything)
        self.assertEqual(self.run_on(".github/workflows/ci.yml"), everything)
        self.assertEqual(self.run_on("ci/changes.sh"), everything)

    def test_every_group_has_its_workflow(self):
        groups = {p.name for p in (REPO / "stacks").iterdir() if p.is_dir()}
        self.assertEqual(groups, self.run_on(args=["--all"]) - {"ansible"})
        for g in groups:
            self.assertTrue((REPO / f".github/workflows/stacks-{g}.yml").is_file(), g)


if __name__ == "__main__":
    unittest.main()
