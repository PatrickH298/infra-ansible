"""Filters for the VMs in pve_vms (roles/pve/defaults/main.yml).

pve_vm_errors checks the list. pve_qm_args turns settings into qm's
--key value arguments. pve_vm_changes lists the options whose value in a VM's
config differs from the inventory's. pve_shutdown_order and pve_vmids_on
serve the reboot cycle (playbooks/pve-cycle.yml).
"""

import re

NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
KEY_RE = re.compile(r"^[a-z][a-z0-9-]*$")
PATH_RE = re.compile(r"^(/[A-Za-z0-9._-]+)+$")
VM_KEYS = {"vmid", "name", "create", "options", "requires_mounts"}
# The role sets these itself: name from the entry, hookscript from
# requires_mounts.
ROLE_KEYS = {"vmid", "name", "hookscript"}
# Disks, NICs and drives: given once, at creation (create), and never
# changed by Ansible afterwards.
DEVICE_RE = re.compile(r"^(scsi|sata|ide|virtio|efidisk|tpmstate|unused|net)\d+$")


def _scalar_ok(value):
    return isinstance(value, (str, int, float)) and not (isinstance(value, str) and ("\n" in value or value == ""))


def pve_vm_errors(vms):
    """Every problem with pve_vms, as sentences naming VMs and keys."""
    if not isinstance(vms, list):
        return ["pve_vms must be a list."]
    errors = []
    ids, names = set(), set()
    for index, vm in enumerate(vms):
        label = f"pve_vms[{index}]"
        if not isinstance(vm, dict):
            errors.append(f"{label} must be a mapping.")
            continue
        name = vm.get("name")
        if isinstance(name, str) and NAME_RE.match(name):
            label = name
            if name in names:
                errors.append(f"{label}: another VM has the same name.")
            names.add(name)
        else:
            errors.append(f"{label}: name must be a lower-case host name.")
        unknown = sorted(str(k) for k in set(vm) - VM_KEYS)
        if unknown:
            errors.append(f"{label}: unknown keys {', '.join(unknown)}.")
        vmid = vm.get("vmid")
        if not (isinstance(vmid, int) and not isinstance(vmid, bool) and 100 <= vmid <= 999999999):
            errors.append(f"{label}: vmid must be a whole number from 100.")
        elif vmid in ids:
            errors.append(f"{label}: another VM has vmid {vmid}.")
        else:
            ids.add(vmid)
        parts = {}
        for part in ("create", "options"):
            settings = vm.get(part, {})
            if not isinstance(settings, dict):
                errors.append(f"{label}: {part} must be a mapping.")
                continue
            parts[part] = settings
            for key, value in settings.items():
                if not (isinstance(key, str) and KEY_RE.match(key)):
                    errors.append(f"{label}: {part} has a key that is not a qm option name.")
                    continue
                if key in ROLE_KEYS:
                    errors.append(f"{label}: {part} must not set {key}: the role sets it.")
                if not _scalar_ok(value):
                    errors.append(f"{label}: {part}.{key} must be a single value.")
        for key in parts.get("options", {}):
            if isinstance(key, str) and DEVICE_RE.match(key):
                errors.append(f"{label}: options.{key} is a disk, NIC or drive: put it in create, used once.")
        both = sorted(set(parts.get("create", {})) & set(parts.get("options", {})))
        if both:
            errors.append(f"{label}: {', '.join(both)} in both create and options.")
        mounts = vm.get("requires_mounts", [])
        if not (isinstance(mounts, list) and all(isinstance(m, str) and PATH_RE.match(m) for m in mounts)):
            errors.append(f"{label}: requires_mounts must be a list of absolute paths.")
    return errors


def _arg(value):
    if isinstance(value, bool):
        return "1" if value else "0"
    return str(value)


def pve_qm_args(settings):
    """{'cores': 4, 'onboot': 1} -> ['--cores', '4', '--onboot', '1']."""
    args = []
    for key, value in settings.items():
        args += [f"--{key}", _arg(value)]
    return args


def _parts(value):
    # A property string's parts in any order: Proxmox may write them back in
    # its own.
    return sorted(p.strip() for p in _arg(value).split(","))


def pve_vm_changes(want, have):
    """The settings in want whose value in have (a VM's config) differs."""
    return {k: v for k, v in want.items() if k not in have or _parts(have[k]) != _parts(v)}


ORDER_RE = re.compile(r"(?:^|,)order=(\d+)(?:,|$)")


def _start_order(vm):
    match = ORDER_RE.search(_arg(vm.get("options", {}).get("startup", "")))
    return int(match.group(1)) if match else None


def pve_shutdown_order(vms, running):
    """The running VMs' ids, in the order to shut them down: the reverse of
    Proxmox's start order (startup order=N, lowest first, then the VMs with
    none). VMs not in vms, made by hand, go first."""
    running = sorted({int(v) for v in running})
    known = {vm["vmid"]: vm for vm in vms}

    def start_key(vmid):
        order = _start_order(known[vmid])
        return (order is None, order or 0, vmid)

    starts = sorted((v for v in running if v in known), key=start_key)
    return [v for v in reversed(running) if v not in known] + starts[::-1]


def pve_vmids_on(vms, option):
    """The VMs whose option is on in the inventory: onboot: 1, or agent: 1
    (or enabled=1, with more after it)."""
    found = []
    for vm in vms:
        first = _arg(vm.get("options", {}).get(option, "0")).split(",")[0].strip()
        key, _, value = first.rpartition("=")
        if key in ("", "enabled") and value == "1":
            found.append(vm["vmid"])
    return found


class FilterModule:
    def filters(self):
        return {
            "pve_vm_errors": pve_vm_errors,
            "pve_qm_args": pve_qm_args,
            "pve_vm_changes": pve_vm_changes,
            "pve_shutdown_order": pve_shutdown_order,
            "pve_vmids_on": pve_vmids_on,
        }
