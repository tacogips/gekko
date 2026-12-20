"""Bounded, separately labelled LaunchServices diagnostics.

The caller must continue draining both pipes after the limit is reached.
"""
LIMIT = 64 * 1024


class Diagnostics:
    def __init__(self, limit=LIMIT):
        if limit < 0:
            raise ValueError('negative diagnostics limit')
        self.limit = limit
        self.data = bytearray()
        self.truncated = False

    def append(self, stream, data):
        if stream not in ('stdout', 'stderr'):
            raise ValueError('unknown diagnostic stream')
        if not data:
            return
        record = stream.encode('ascii') + b': ' + bytes(data)
        remaining = self.limit - len(self.data)
        self.data.extend(record[:remaining])
        if len(record) > remaining:
            self.truncated = True
