"""Fake raw channel requests: simple kwarg bags dispatched by the fake client by class name."""


class CreateChannelRequest:
    def __init__(self, title=None, about=None, broadcast=None, megagroup=None, **kw):
        self.title = title
        self.about = about
        self.broadcast = broadcast
        self.megagroup = megagroup


class GetFullChannelRequest:
    def __init__(self, channel):
        self.channel = channel


class GetParticipantRequest:
    def __init__(self, channel, participant):
        self.channel = channel
        self.participant = participant


class EditTitleRequest:
    def __init__(self, channel, title):
        self.channel = channel
        self.title = title
