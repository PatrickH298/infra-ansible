"""Filters for a host's stack list (roles/stacks/README.md).

stack_errors checks the list. Its errors name stacks and paths, never values:
a stack's secrets hold vault values, and a failed loop over the stacks
themselves would print them.

stack_checkout names the checkout a stack's repository is fetched into: one
per repository and ref, however many stacks use it.

stack_source is the directory on Pi a stack is staged from: in its
repository's checkout, or in infra-ansible's or infra-private's own.
"""

import hashlib
import re

NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,62}$")
REPO_RE = re.compile(r"^(https://|ssh://|file:///)\S+$")
REF_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$")
RELPATH_RE = re.compile(r"^[A-Za-z0-9._][A-Za-z0-9._/-]*$")
ABSPATH_RE = re.compile(r"^/\S+$")
DATASET_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.:-]*(/[A-Za-z0-9_.:-]+)+$")
MOUNTPOINT_RE = re.compile(r"^(/[A-Za-z0-9._-]+)+$")
STACK_KEYS = {
    "name", "repo", "ref", "path", "src", "private_src", "wait_timeout", "env", "files", "host_dirs", "secrets", "preserve",
    "mounts", "datasets", "shared_datasets",
}
FILE_SOURCES = ("src", "private_src", "link")
STACK_SOURCES = ("repo", "src", "private_src")


def _relpath_ok(path):
    return (
        isinstance(path, str)
        and RELPATH_RE.match(path) is not None
        and "/../" not in f"/{path}/"
        and "/./" not in f"/{path}/"
        and path not in (".git", ".env")
        and not path.startswith(".git/")
    )


def _abspath_ok(path):
    return isinstance(path, str) and ABSPATH_RE.match(path) is not None and "/../" not in f"{path}/"


def _mountpoint_ok(path):
    # Compared with findmnt's list of mountpoints as written: no trailing /,
    # no . or .. parts, nothing findmnt would escape.
    return (
        isinstance(path, str)
        and MOUNTPOINT_RE.match(path) is not None
        and not {".", ".."} & set(path.split("/"))
    )


def stack_errors(stacks):
    errors = []
    if not isinstance(stacks, list):
        return ["the stack list must be a list"]
    names = [s.get("name") for s in stacks if isinstance(s, dict)]
    for index, stack in enumerate(stacks):
        if not isinstance(stack, dict):
            errors.append(f"stack #{index + 1} is not a mapping")
            continue
        name = stack.get("name")
        label = f"stack {name}" if isinstance(name, str) else f"stack #{index + 1}"
        if not isinstance(name, str) or not NAME_RE.match(name):
            errors.append(f"{label}: needs a name of lowercase letters, digits, - and _")
        elif names.count(name) > 1:
            errors.append(f"{label}: listed more than once")
        unknown = sorted(set(stack) - STACK_KEYS)
        if unknown:
            errors.append(f"{label}: unknown keys {', '.join(unknown)}")
        sources = [k for k in STACK_SOURCES if k in stack]
        if len(sources) != 1:
            errors.append(f"{label}: needs exactly one of repo, src or private_src")
        elif sources == ["repo"]:
            if not isinstance(stack["repo"], str) or not REPO_RE.match(stack["repo"]):
                errors.append(f"{label}: repo must be an https://, ssh:// or file:/// URL")
            ref = stack.get("ref", "main")
            if not isinstance(ref, str) or not REF_RE.match(ref) or ".." in ref:
                errors.append(f"{label}: invalid ref")
        else:
            # Deployed from the commit of infra-ansible (or infra-private) the
            # run uses: no ref of its own, and src names the directory.
            if not _relpath_ok(stack[sources[0]]):
                errors.append(f"{label}: {sources[0]} must be a directory inside the repository, relative to its root")
            for key in ("ref", "path"):
                if key in stack:
                    errors.append(f"{label}: {key} goes with repo only, not {sources[0]}")
        try:
            if int(stack.get("wait_timeout", 600)) < 30:
                raise ValueError
        except (TypeError, ValueError):
            errors.append(f"{label}: wait_timeout must be at least 30 seconds")
        if "env" in stack and not isinstance(stack["env"], str):
            errors.append(f"{label}: env must be text")
        if "path" in stack and not _relpath_ok(stack["path"]):
            errors.append(f"{label}: path must be a directory inside the repository, relative to its root")

        for entry in stack.get("files") or []:
            path = entry.get("path") if isinstance(entry, dict) else None
            where = f"{label}, file {path}"
            if not _relpath_ok(path):
                errors.append(f"{where}: needs a relative path inside the stack (not .git or .env)")
                continue
            sources = [k for k in FILE_SOURCES if k in entry]
            if "stack" in entry:
                if sources != ["src"]:
                    errors.append(f"{where}: stack needs src, and nothing else")
                elif entry["stack"] not in names:
                    errors.append(f"{where}: names an unknown stack {entry['stack']}")
                elif not _relpath_ok(entry["src"]):
                    errors.append(f"{where}: src must be a relative path")
            elif len(sources) != 1:
                errors.append(f"{where}: needs exactly one of src, private_src, stack + src or link")
            elif sources[0] == "link":
                if not _abspath_ok(entry["link"]):
                    errors.append(f"{where}: link must be an absolute path on the host")
            elif not _relpath_ok(entry[sources[0]]):
                errors.append(f"{where}: {sources[0]} must be a relative path")

        for key in ("host_dirs", "secrets"):
            for entry in stack.get(key) or []:
                path = entry.get("path") if isinstance(entry, dict) else None
                if not _abspath_ok(path):
                    errors.append(f"{label}: every entry of {key} needs an absolute path")
                if key == "secrets" and isinstance(entry, dict) and "content" not in entry:
                    errors.append(f"{label}, secret {path}: needs content")

        for path in stack.get("preserve") or []:
            if not _relpath_ok(path):
                errors.append(f"{label}: preserve entries must be relative paths inside the stack")

        mounts = stack.get("mounts") or []
        if not isinstance(mounts, list):
            errors.append(f"{label}: mounts must be a list of mountpoints")
        elif not all(_mountpoint_ok(path) for path in mounts):
            errors.append(f"{label}: every entry of mounts must be a mountpoint: an absolute path other than /, "
                          "without a trailing /")

        for key in ("datasets", "shared_datasets"):
            for entry in stack.get(key) or []:
                ds = entry.get("name") if isinstance(entry, dict) else None
                if not isinstance(ds, str) or not DATASET_RE.match(ds):
                    errors.append(f"{label}: every entry of {key} needs the name of a dataset inside a pool")
                    continue
                if key == "shared_datasets" and "properties" in entry:
                    errors.append(f"{label}, {ds}: a shared dataset is created by hand, so it takes no properties")
                if not isinstance(entry.get("properties", {}), dict):
                    errors.append(f"{label}, {ds}: properties must be a mapping")
                for d in entry.get("dirs") or []:
                    path = d.get("path") if isinstance(d, dict) else d
                    if not _relpath_ok(path):
                        errors.append(f"{label}, {ds}: dirs must be relative paths inside the dataset")

    # A dataset that belongs to one stack is created by Ansible; one that
    # several stacks use is shared, and created by hand.
    owners = {}
    for stack in stacks:
        if not isinstance(stack, dict):
            continue
        for entry in stack.get("datasets") or []:
            if isinstance(entry, dict) and isinstance(entry.get("name"), str):
                owners.setdefault(entry["name"], []).append(stack.get("name"))
    for ds, names in owners.items():
        if len(names) > 1:
            errors.append(f"dataset {ds}: listed under datasets by {', '.join(map(str, names))}; "
                          "a dataset several stacks use goes under shared_datasets, created by hand")
    for stack in stacks:
        if not isinstance(stack, dict):
            continue
        for entry in stack.get("shared_datasets") or []:
            if isinstance(entry, dict) and entry.get("name") in owners:
                errors.append(f"dataset {entry['name']}: both a stack's own (datasets) and shared (shared_datasets)")
    return errors


def stack_source(stack, repos_dir, infra_dir, private_dir):
    """The directory on Pi that holds a stack's compose file: src in
    infra-ansible's checkout, private_src in infra-private's, or path (default
    the root) in the checkout of its repository."""
    if "src" in stack:
        return f"{infra_dir}/{stack['src']}"
    if "private_src" in stack:
        return f"{private_dir}/{stack['private_src']}"
    checkout = f"{repos_dir}/{stack_checkout(stack)}"
    return f"{checkout}/{stack['path']}" if "path" in stack else checkout


def stack_checkout(stack):
    """The directory name of a stack's checkout: readable, and unique per
    repository and ref (the hash tells apart URLs that read the same)."""
    repo = str(stack["repo"])
    ref = str(stack.get("ref", "main"))
    readable = re.sub(r"[^A-Za-z0-9._-]+", "-", re.sub(r"^[a-z]+://", "", repo)).strip("-")
    digest = hashlib.sha256(f"{repo}\n{ref}".encode()).hexdigest()[:8]
    return f"{readable}@{re.sub(r'[^A-Za-z0-9._-]+', '-', ref)}-{digest}"


class FilterModule:
    def filters(self):
        return {"stack_errors": stack_errors, "stack_checkout": stack_checkout, "stack_source": stack_source}
