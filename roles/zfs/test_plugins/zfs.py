"""zfs_nested: whether the second dataset of a pair is inside the first."""


def zfs_nested(pair):
    outer, inner = pair
    return outer != inner and inner.startswith(outer + "/")


class TestModule:
    def tests(self):
        return {"zfs_nested": zfs_nested}
