import json
import os
import socket
import sys
import threading
from django.apps import AppConfig

_DISCOVERY_STARTED = False
_DISCOVERY_LOCK = threading.Lock()


def _udp_discovery_worker(port: int = 8001, http_port: int = 8000) -> None:
    """Reply to mobile client LAN UDP discovery broadcasts on port 8001."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        sock.bind(("0.0.0.0", port))
    except OSError:
        sock.close()
        return

    payload = json.dumps({"service": "attendance_pro", "port": http_port}).encode("utf-8")
    while True:
        try:
            data, addr = sock.recvfrom(1024)
            msg = data.decode("utf-8", errors="ignore").strip()
            if "ATTENDANCE_DISCOVER" in msg:
                sock.sendto(payload, addr)
        except OSError:
            break
        except Exception:
            continue


def start_udp_discovery_server() -> None:
    """Start the background UDP responder once when running the web server."""
    global _DISCOVERY_STARTED
    is_runserver = any("runserver" in arg for arg in sys.argv)
    is_worker_proc = os.environ.get("RUN_MAIN") == "true" or "--noreload" in sys.argv
    if not (is_runserver and is_worker_proc):
        return

    with _DISCOVERY_LOCK:
        if _DISCOVERY_STARTED:
            return
        _DISCOVERY_STARTED = True
        thread = threading.Thread(
            target=_udp_discovery_worker,
            name="attendance-udp-discovery",
            daemon=True,
        )
        thread.start()


class AttendanceConfig(AppConfig):
    default_auto_field = "django.db.models.BigAutoField"
    name = "attendance"

    def ready(self) -> None:
        start_udp_discovery_server()
