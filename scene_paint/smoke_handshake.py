"""Bounded, authenticated pre-spawn exchange for the smoke supervisor."""
import hmac
import select
import time

def native_clock():
    """Use the same CLOCK_MONOTONIC epoch as the Darwin supervisor."""
    return time.clock_gettime(time.CLOCK_MONOTONIC)


MAGIC = b'GEKKO-SMOKE\x01'
TOKEN_SIZE = 32


class HandshakeError(ValueError):
    pass


def accept_hello(conn, hello_token, ack_token, deadline, *, ready=None):
    """Read exactly one hello and send the acknowledgement before deadline.

    The caller owns the connection and must close it on any failure. The native
    peer must independently reject additional bytes or disconnect before spawn.
    """
    if len(hello_token) != TOKEN_SIZE or len(ack_token) != TOKEN_SIZE:
        raise ValueError('handshake tokens must be 32 bytes')
    expected = MAGIC + hello_token
    received = bytearray()
    conn.setblocking(False)
    if ready is None:
        def ready(writing, deadline):
            remaining = max(0, deadline - native_clock())
            readers, writers, _ = select.select(
                [] if writing else [conn], [conn] if writing else [], [], remaining)
            return bool(readers or writers)

    try:
        while len(received) < len(expected):
            remaining = deadline - native_clock()
            if remaining <= 0:
                raise HandshakeError('hello deadline exceeded')
            if not ready(False, deadline):
                raise HandshakeError('hello deadline exceeded')
            try:
                chunk = conn.recv(len(expected) - len(received))
            except BlockingIOError:
                continue
            if not chunk:
                raise HandshakeError('incomplete hello')
            received.extend(chunk)
        if native_clock() >= deadline or not hmac.compare_digest(received, expected):
            raise HandshakeError('invalid or late hello')
        ack = memoryview(MAGIC + ack_token)
        while ack:
            remaining = deadline - native_clock()
            if remaining <= 0:
                raise HandshakeError('ack deadline exceeded')
            if not ready(True, deadline):
                raise HandshakeError('ack deadline exceeded')
            try:
                sent = conn.send(ack)
            except BlockingIOError:
                continue
            if not sent:
                raise HandshakeError('ack connection closed')
            ack = ack[sent:]
        if native_clock() >= deadline:
            raise HandshakeError('ack deadline exceeded')
    except OSError as exc:
        raise HandshakeError('handshake transport failed') from exc
