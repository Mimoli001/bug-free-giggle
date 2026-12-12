"""Fake Telethon error classes (names must match the real ones the login page maps on)."""


class SessionPasswordNeededError(Exception):
    pass


class PhoneCodeInvalidError(Exception):
    pass


class PhoneCodeExpiredError(Exception):
    pass


class PasswordHashInvalidError(Exception):
    pass


class PhoneNumberInvalidError(Exception):
    pass


class FloodWaitError(Exception):
    def __init__(self, seconds=7):
        super().__init__(f"flood wait {seconds}")
        self.seconds = seconds
