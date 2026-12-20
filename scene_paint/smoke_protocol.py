"""Strict decoder for the scene smoke supervisor's authenticated result stream."""
import struct

MAX_CHUNK = 65536
MAX_OUTPUT = 8 * 1024 * 1024
# token, reason, wait kind, wait value, stdout count, stderr count, completeness bits
RESULT = struct.Struct('!32sBBiQQB')


class ProtocolError(ValueError):
    pass


class Decoder:
    def __init__(self, token):
        if len(token) != 32:
            raise ValueError('token must be 32 bytes')
        self.token = token
        self.buffer = bytearray()
        self.stdout = bytearray()
        self.stderr = bytearray()
        self.result = None

    def feed(self, data):
        if self.result is not None and data:
            raise ProtocolError('bytes after terminal frame')
        self.buffer.extend(data)
        while len(self.buffer) >= 5:
            kind = self.buffer[0]
            length = int.from_bytes(self.buffer[1:5], 'big')
            if kind in (1, 2):
                if not 0 < length <= MAX_CHUNK:
                    raise ProtocolError('invalid output frame length')
            elif kind == 3:
                if length != RESULT.size:
                    raise ProtocolError('invalid terminal frame length')
            else:
                raise ProtocolError('unknown frame')
            if len(self.buffer) < 5 + length:
                return
            payload = bytes(self.buffer[5:5 + length])
            del self.buffer[:5 + length]
            if kind in (1, 2):
                if len(self.stdout) + len(self.stderr) + length > MAX_OUTPUT:
                    raise ProtocolError('output limit exceeded')
                (self.stdout if kind == 1 else self.stderr).extend(payload)
                continue
            token, reason, wait_kind, value, out_count, err_count, complete = RESULT.unpack(payload)
            if token != self.token or reason not in (0, 1, 2) or wait_kind not in (0, 1, 2):
                raise ProtocolError('invalid terminal result')
            # Darwin defines signals 1 through 31 (NSIG is 32).
            if (wait_kind == 0 and value != 0) or (wait_kind == 1 and not 0 <= value <= 255) or (wait_kind == 2 and not 1 <= value < 32):
                raise ProtocolError('invalid wait status')
            if complete & ~3 or out_count != len(self.stdout) or err_count != len(self.stderr):
                raise ProtocolError('invalid stream accounting')
            if reason == 0 and (wait_kind == 0 or complete != 3):
                raise ProtocolError('incomplete completed result')
            if reason == 1 and wait_kind == 0:
                raise ProtocolError('timeout without reaped status')
            self.result = (reason, wait_kind, value, complete)
            if self.buffer:
                raise ProtocolError('bytes after terminal frame')
            return

    def finish(self):
        if self.buffer or self.result is None:
            raise ProtocolError('missing or truncated terminal frame')
        return self.result
