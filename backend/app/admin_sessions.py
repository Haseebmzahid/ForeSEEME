"""Process-local administrator sessions. Only digests are kept on the server."""

import hashlib
import re
import secrets
from dataclasses import dataclass
from threading import RLock
import time

SESSION_HEADER = "X-ForeSeeMe-Admin-Session"
LIFETIME = 8 * 60 * 60


@dataclass
class Session:
    context: tuple
    expires: float
    verified: float = -1
    elevation_deadline: float = -1


class AdminSessions:
    def __init__(self):
        self._sessions = {}
        self._lock = RLock()

    def bind(self, context):
        with self._lock:
            now = time.monotonic()
            self._sessions = {key: session for key, session in self._sessions.items()
                              if session.expires > now}
            if len(self._sessions) >= 4096:
                return None
            while True:
                handle = secrets.token_urlsafe(32)
                key = self.digest(handle)
                if key not in self._sessions:
                    self._sessions[key] = Session(context, now + LIFETIME)
                    return handle

    @staticmethod
    def digest(handle):
        if re.fullmatch(r"[A-Za-z0-9_-]{43}", handle):
            return hashlib.sha256(handle.encode("ascii")).hexdigest()
        return None

    def inspect(self, key, context, *, verified=None):
        with self._lock:
            session = self._sessions.get(key)
            now = time.monotonic()
            if session is None or session.context != context or session.expires <= now:
                return None
            wall = time.time()
            if verified is not None and verified > session.verified:
                session.verified = verified
                session.elevation_deadline = now + max(0, min(300, verified + 300 - wall))
            expiry = min(wall + session.expires - now, session.verified + 300)
            if now >= session.elevation_deadline:
                expiry = min(expiry, wall)
            return session.verified, expiry

    def invalidate(self, uid, *, through=float('inf')):
        with self._lock:
            self._sessions = {key: session for key, session in self._sessions.items()
                              if session.context[0] != uid or session.context[1] > through}
