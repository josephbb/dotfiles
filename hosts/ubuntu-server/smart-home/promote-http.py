"""Confirm the managed loopback proxy settings after Home Assistant's YAML migration."""
import json
import os
from pathlib import Path
import sys
import tempfile
import time

PATH = Path("/var/lib/homeassistant/.storage/http")
EXPECTED = {
    "server_host": ["127.0.0.1"],
    "use_x_forwarded_for": True,
    "trusted_proxies": ["127.0.0.1/32", "::1/128"],
}


def load_pending():
    if not PATH.is_file():
        return None
    document = json.loads(PATH.read_text())
    if document.get("key") != "http" or document.get("version") != 3:
        raise ValueError("Review the Home Assistant HTTP storage version before migration.")
    data = document["data"]
    stable = data.get("stable") or {}
    if all(stable.get(key) == value for key, value in EXPECTED.items()):
        return None
    pending = data.get("pending") or {}
    if not all(pending.get(key) == value for key, value in EXPECTED.items()):
        return None
    return document


def main():
    document = load_pending()
    if sys.argv[1:] == ["--needed"]:
        return 0 if document else 1
    if document is None:
        return 0
    # Caller stops Home Assistant before writing its storage file.
    backup = PATH.with_name("http.before-dotfiles-" + str(time.time_ns()))
    backup.write_bytes(PATH.read_bytes())
    backup.chmod(0o600)
    pending = document["data"]["pending"]
    pending["error"] = None
    pending["error_message"] = None
    document["data"]["stable"] = pending
    document["data"]["pending"] = None
    descriptor, temporary = tempfile.mkstemp(dir=PATH.parent, prefix=".http-")
    try:
        with os.fdopen(descriptor, "w") as output:
            json.dump(document, output, indent=2)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.chown(temporary, PATH.stat().st_uid, PATH.stat().st_gid)
        os.replace(temporary, PATH)
    finally:
        Path(temporary).unlink(missing_ok=True)
    print("Confirmed the managed Home Assistant loopback proxy configuration.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
