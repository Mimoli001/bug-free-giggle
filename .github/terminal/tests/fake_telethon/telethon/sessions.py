"""Fake StringSession for tests."""


class StringSession:
    def __init__(self, value=None):
        self._value = value or "FAKE-SESSION-STRING"

    def save(self):
        return self._value
