from __future__ import annotations

import os
from typing import Optional
from django.conf import settings

from attendance_system import AttendanceSystem

_system: Optional[AttendanceSystem] = None


def get_system() -> AttendanceSystem:
    """
    Return a singleton AttendanceSystem instance shared across Django views.

    This keeps the face database loaded only once and reuses the same model.
    """
    global _system
    if _system is None:
        media_path = str(settings.BASE_DIR / "media") if hasattr(settings, "BASE_DIR") else "media"
        _system = AttendanceSystem(database_path=media_path)
    return _system

