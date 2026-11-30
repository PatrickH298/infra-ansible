"""users_login_uid: whether a uid (as text) is a login account's, 1000 to 59999."""


def users_login_uid(uid):
    try:
        return 1000 <= int(uid) < 60000
    except (TypeError, ValueError):
        return False


class TestModule:
    def tests(self):
        return {"users_login_uid": users_login_uid}
