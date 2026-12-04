"""users_renumbering: the existing login accounts whose ids are not the ones
users_logins gives them, and what changing them takes.

Ansible creates each account with the uid in users_logins and a group of the
same name and id as its primary group. An account that existed before (made
by hand, or by an installer) gets the same ids: the users role changes them.
"""


def users_renumbering(logins, passwd, group, skip=()):
    """For each account in logins (users_logins) that exists in passwd
    (getent's passwd facts) and differs, a dict of:

    name, uid, home        the account, the uid and gid it gets, its home
    old_uid                its uid now
    old_gid                its own group's gid now, None when no group has its name
    old_primary            its primary group's name now, None when no group has that gid
    uid_changes            whether its uid changes
    group_changes          whether its own group exists and gets a new gid
    primary_changes        whether its own group becomes its primary group
    taken                  why the new ids cannot be used: another account
                           has the uid, or another group the gid

    group is getent's group facts. Names in skip are left out: the account
    Ansible logs in as, whose ids cannot change while it is logged in.
    """
    found = []
    for login in logins:
        name, uid = login["name"], int(login["uid"])
        if name in skip or name not in passwd:
            continue
        entry = passwd[name]
        old_uid, primary_gid, home = int(entry[1]), int(entry[2]), entry[4]
        old_gid = int(group[name][1]) if name in group else None
        if old_uid == uid and old_gid == uid and primary_gid == uid:
            continue
        old_primary = next((g for g, v in sorted(group.items()) if int(v[1]) == primary_gid), None)
        taken = [f"uid {uid} is {other}'s" for other, v in sorted(passwd.items()) if other != name and int(v[1]) == uid]
        taken += [
            f"gid {uid} is group {other}'s" for other, v in sorted(group.items()) if other != name and int(v[1]) == uid
        ]
        found.append(
            {
                "name": name,
                "uid": uid,
                "home": home,
                "old_uid": old_uid,
                "old_gid": old_gid,
                "old_primary": old_primary,
                "uid_changes": old_uid != uid,
                "group_changes": old_gid is not None and old_gid != uid,
                "primary_changes": old_primary != name,
                "taken": taken,
            }
        )
    return found


class FilterModule:
    def filters(self):
        return {"users_renumbering": users_renumbering}
