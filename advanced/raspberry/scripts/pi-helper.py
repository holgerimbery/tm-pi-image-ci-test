#!/usr/bin/env python3
"""Root helper for the TasmotaMatter Raspberry Pi appliance image.

The bridge container is unprivileged; every host operation it offers on its
Pi management page goes through this daemon over a unix socket. The command
set is a fixed whitelist (see handle()), no command line is ever executed
verbatim, and credentials are write-only: passwords are accepted but never
returned to callers.

Protocol: one JSON object per line in, one JSON object per line out.
Success:  {"ok": true, ...}   Failure: {"ok": false, "error": "..."}
"""
import json
import os
import pwd
import re
import shutil
import socket
import subprocess
import sys

STACK = "/opt/tasmotamatter"
ENV_FILE = os.path.join(STACK, ".env")
MOSQUITTO_DIR = os.path.join(STACK, "mosquitto")
SOCKET_PATH = os.environ.get("PI_HELPER_SOCKET", "/run/tasmotamatter/helper.sock")
UPDATE_LOG = "/var/log/tasmotamatter-update.log"
APT_LOG = "/var/log/tasmotamatter-apt.log"
UPDATE_SCRIPT = "/usr/local/lib/tasmotamatter/update.sh"
DEFAULT_IMAGE = "holgerimbery/tasmotamatter:latest"
ENV_KEYS = {"MQTT_BROKER_URL", "MQTT_USERNAME", "MQTT_PASSWORD", "TASMOTAMATTER_IMAGE"}
BROKER_URL_RE = re.compile(r"^mqtts?://[A-Za-z0-9._~%-]+(:\d{1,5})?(/\S*)?$")
IMAGE_RE = re.compile(r"^[a-z0-9]+(?:[._/-][a-z0-9]+)*(:[A-Za-z0-9][A-Za-z0-9._-]*)?$", re.IGNORECASE)
SERVICE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")
LOG_TAIL_LINES = 200
LOG_MAX_BYTES = 65536


def run(*args, **kwargs):
    return subprocess.run(list(args), check=True, capture_output=True, text=True, **kwargs)


def compose(*args):
    return run("docker", "compose", "--project-directory", STACK,
               "-f", os.path.join(STACK, "docker-compose.yml"),
               "--env-file", ENV_FILE, *args)


def quiet(*args):
    return subprocess.run(list(args), capture_output=True, text=True).returncode == 0


def active_service(name):
    return quiet("systemctl", "is-active", "--quiet", name)


def enabled_service(name):
    return quiet("systemctl", "is-enabled", "--quiet", name)


def container_running(name):
    result = subprocess.run(["docker", "inspect", "--format", "{{.State.Running}}", name],
                            capture_output=True, text=True)
    return result.returncode == 0 and result.stdout.strip() == "true"


def ssh_user():
    for entry in pwd.getpwall():
        if 1000 <= entry.pw_uid < 65534 and entry.pw_shell not in ("/usr/sbin/nologin", "/bin/false"):
            return entry.pw_name
    return None


def helper_group_id():
    user = ssh_user()
    if user is not None:
        return pwd.getpwnam(user).pw_gid
    return 1000


def read_env():
    values = {}
    if os.path.exists(ENV_FILE):
        with open(ENV_FILE, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    key, _, value = line.partition("=")
                    values[key] = value
    return values


def write_env(key, value):
    if key not in ENV_KEYS:
        raise ValueError("This setting cannot be changed here.")
    if key == "MQTT_BROKER_URL" and not BROKER_URL_RE.match(value):
        raise ValueError("The broker URL must be mqtt://host[:port].")
    if key == "TASMOTAMATTER_IMAGE" and not IMAGE_RE.match(value):
        raise ValueError("The image reference is invalid.")
    if any(character in value for character in "\n\r\x00") or len(value) > 256:
        raise ValueError("The value is invalid.")
    lines = []
    replaced = False
    if os.path.exists(ENV_FILE):
        with open(ENV_FILE, encoding="utf-8") as handle:
            for line in handle:
                if line.startswith(key + "="):
                    lines.append(f"{key}={value}\n")
                    replaced = True
                else:
                    lines.append(line)
    if not replaced:
        lines.append(f"{key}={value}\n")
    temporary = ENV_FILE + ".tmp"
    with open(temporary, "w", encoding="utf-8") as handle:
        handle.writelines(lines)
    os.replace(temporary, ENV_FILE)
    os.chmod(ENV_FILE, 0o600)


def broker_auth_enabled():
    path = os.path.join(MOSQUITTO_DIR, "mosquitto.conf")
    try:
        with open(path, encoding="utf-8") as handle:
            return any(line.strip() == "allow_anonymous false" for line in handle)
    except OSError:
        return False


def set_broker_auth(enabled):
    path = os.path.join(MOSQUITTO_DIR, "mosquitto.conf")
    with open(path, encoding="utf-8") as handle:
        lines = handle.readlines()
    updated = [("allow_anonymous false\n" if enabled else "allow_anonymous true\n")
               if line.strip().startswith("allow_anonymous") else line for line in lines]
    with open(path, "w", encoding="utf-8") as handle:
        handle.writelines(updated)
    if enabled:
        credentials = read_env()
        user = credentials.get("MQTT_USERNAME") or "admin"
        password = credentials.get("MQTT_PASSWORD") or ""
        if not password:
            raise ValueError("No broker password is configured; generate one first.")
        compose("exec", "-T", "mosquitto", "mosquitto_passwd", "-b",
                "/mosquitto/config/passwd", user, password)
    compose("restart", "mosquitto")
    return {"ok": True, "auth": enabled}


def image_reference():
    return read_env().get("TASMOTAMATTER_IMAGE") or DEFAULT_IMAGE


def compose_services():
    result = compose("config", "--services")
    return [line.strip() for line in result.stdout.splitlines() if line.strip()]


def host_health():
    memory = {}
    with open("/proc/meminfo", encoding="utf-8") as handle:
        for line in handle:
            key, _, rest = line.partition(":")
            if key in ("MemTotal", "MemAvailable"):
                memory[key] = int(rest.split()[0])  # kB
    load = os.getloadavg()
    disk = shutil.disk_usage("/")
    uptime = None
    try:
        with open("/proc/uptime", encoding="utf-8") as handle:
            uptime = round(float(handle.read().split()[0]))
    except (OSError, ValueError):
        pass
    total = memory.get("MemTotal", 0)
    available = memory.get("MemAvailable", 0)
    return {
        "ok": True,
        "health": {
            "load": [round(value, 2) for value in load],
            "memTotalKb": total,
            "memAvailableKb": available,
            "memUsedPercent": round(100 * (total - available) / total, 1) if total else None,
            "diskTotalBytes": disk.total,
            "diskUsedBytes": disk.used,
            "diskUsedPercent": round(100 * disk.used / disk.total, 1) if disk.total else None,
            "uptimeSeconds": uptime,
        },
    }


def apt_check():
    run("apt-get", "update", "-qq")
    result = subprocess.run(["apt", "list", "--upgradable"], capture_output=True, text=True)
    packages = [line for line in result.stdout.splitlines()
                if line and not line.startswith("Listing") and "[upgradable" in line]
    return {"ok": True, "upgradable": len(packages), "packages": [line.split("/")[0] for line in packages[:50]]}


def apt_update():
    # Runs in the background like the image update: apt can take a while.
    subprocess.Popen(["/bin/sh", "-c", f"sleep 1; DEBIAN_FRONTEND=noninteractive "
                         f"apt-get upgrade -y >>{APT_LOG} 2>&1"],
                     start_new_session=True)
    return {"ok": True, "message": "The OS update is running in the background."}


def container_list():
    result = subprocess.run(["docker", "compose", "--project-directory", STACK,
                             "-f", os.path.join(STACK, "docker-compose.yml"),
                             "--env-file", ENV_FILE, "ps", "--all", "--format", "json"],
                            capture_output=True, text=True)
    try:
        entries = json.loads(result.stdout or "[]")
    except json.JSONDecodeError:
        entries = []
    usage = {}
    stats = subprocess.run(["docker", "stats", "--no-stream", "--format", "{{json .}}"],
                           capture_output=True, text=True)
    for line in stats.stdout.splitlines():
        try:
            row = json.loads(line)
        except json.JSONDecodeError:
            continue
        usage[row.get("Name")] = {"cpus": row.get("CPUPerc"), "memUsage": row.get("MemUsage"),
                                  "memPercent": row.get("MemPerc")}
    services = set(compose_services())
    containers = []
    for entry in entries:
        name = entry.get("Name") or ""
        service = entry.get("Service") or ""
        if service not in services and name in services:
            service = name
        containers.append({
            "service": service or None,
            "name": name,
            "state": entry.get("State"),
            "status": entry.get("Status"),
            "usage": usage.get(name),
        })
    return {"ok": True, "containers": containers}


def container_action(operation, service):
    if operation not in ("start", "stop", "restart"):
        raise ValueError("Unknown container action.")
    if not SERVICE_RE.match(service) or service not in compose_services():
        raise ValueError("Unknown container.")
    compose(operation, service)
    return {"ok": True}


def stack_logs(service):
    if not SERVICE_RE.match(service):
        raise ValueError("Unknown service.")
    services = compose_services()
    if service not in services:
        raise ValueError("Unknown service.")
    result = compose("logs", "--no-color", "--tail", str(LOG_TAIL_LINES), service)
    # docker compose writes log output to stdout and stderr; keep both, bounded.
    text = "\n".join(line for line in (result.stdout + result.stderr).splitlines())[-LOG_MAX_BYTES:]
    return {"ok": True, "service": service, "lines": text.splitlines()}


def status():
    user = ssh_user()
    return {
        "ok": True,
        "ssh": {"active": active_service("ssh"), "enabled": enabled_service("ssh"), "user": user},
        "broker": {"running": container_running("tasmotamatter-mosquitto"), "auth": broker_auth_enabled()},
        "app": {"running": container_running("tasmotamatter"), "image": image_reference()},
        "autoupdate": {"enabled": enabled_service("tasmotamatter-autoupdate.timer")},
    }


def handle(command):
    if not isinstance(command, dict):
        raise ValueError("Invalid request.")
    action = command.get("cmd")
    if action == "status":
        return status()
    if action == "ssh":
        operation = command.get("action")
        if operation in ("enable", "disable"):
            run("systemctl", operation, "--now", "ssh")
            return {"ok": True}
        if operation == "set-password":
            user = ssh_user()
            password = command.get("password")
            if user is None:
                raise ValueError("No local user account was found.")
            if not isinstance(password, str) or not 8 <= len(password) <= 256:
                raise ValueError("The password must be 8-256 characters.")
            if any(character in password for character in "\n\r\x00"):
                raise ValueError("The password is invalid.")
            run("chpasswd", input=f"{user}:{password}")
            return {"ok": True}
        raise ValueError("Unknown SSH action.")
    if action == "broker":
        operation = command.get("action")
        if operation == "auth-on":
            return set_broker_auth(True)
        if operation == "auth-off":
            return set_broker_auth(False)
        if operation == "status":
            return {"ok": True, "auth": broker_auth_enabled()}
        raise ValueError("Unknown broker action.")
    if action == "env":
        write_env(str(command.get("key", "")), str(command.get("value", "")))
        return {"ok": True}
    if action == "compose":
        if command.get("action") != "up":
            raise ValueError("Unknown compose action.")
        # Detached: the HTTP caller answers before the container restarts.
        subprocess.Popen(["/bin/sh", "-c", f"sleep 1; docker compose --project-directory {STACK} "
                         f"-f {STACK}/docker-compose.yml --env-file {ENV_FILE} up -d >>{UPDATE_LOG} 2>&1"],
                         start_new_session=True)
        return {"ok": True, "message": "The stack is being updated in the background."}
    if action == "check-update":
        image = image_reference()
        before = run("docker", "image", "inspect", "--format", "{{.Id}}", image).stdout.strip()
        compose("pull", "tasmotamatter")
        after = run("docker", "image", "inspect", "--format", "{{.Id}}", image).stdout.strip()
        return {"ok": True, "changed": before != after, "image": image, "before": before, "after": after}
    if action == "update":
        subprocess.Popen(["/bin/sh", "-c", f"sleep 1; {UPDATE_SCRIPT} >>{UPDATE_LOG} 2>&1"],
                         start_new_session=True)
        return {"ok": True, "message": "The update is running in the background."}
    if action == "restart":
        service = command.get("service")
        if service == "ssh":
            run("systemctl", "restart", "ssh")
        elif service == "mosquitto":
            compose("restart", "mosquitto")
        elif service == "app":
            compose("restart", "tasmotamatter")
        else:
            raise ValueError("Unknown service.")
        return {"ok": True}
    if action == "autoupdate":
        operation = command.get("action")
        if operation == "enable":
            run("systemctl", "enable", "--now", "tasmotamatter-autoupdate.timer")
        elif operation == "disable":
            run("systemctl", "disable", "--now", "tasmotamatter-autoupdate.timer")
        else:
            raise ValueError("Unknown automatic update action.")
        return {"ok": True}
    if action == "health":
        return host_health()
    if action == "apt":
        operation = command.get("action")
        if operation == "check":
            return apt_check()
        if operation == "update":
            return apt_update()
        raise ValueError("Unknown apt action.")
    if action == "container":
        operation = command.get("action")
        if operation == "list":
            return container_list()
        return container_action(operation, str(command.get("service", "")))
    if action == "logs":
        return stack_logs(str(command.get("service", "")))
    raise ValueError("Unknown request.")


def main():
    os.makedirs(os.path.dirname(SOCKET_PATH), exist_ok=True)
    if os.path.exists(SOCKET_PATH):
        os.unlink(SOCKET_PATH)
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(SOCKET_PATH)
    # The bridge container runs as uid/gid 1000 (node); allow that group only.
    os.chmod(SOCKET_PATH, 0o660)
    os.chown(SOCKET_PATH, 0, helper_group_id())
    listener.listen(8)
    while True:
        connection, _ = listener.accept()
        try:
            connection.settimeout(30)
            data = b""
            while not data.endswith(b"\n"):
                chunk = connection.recv(65536)
                if not chunk:
                    break
                data += chunk
            response = handle(json.loads(data.decode("utf-8") or "{}"))
        except subprocess.CalledProcessError as error:
            response = {"ok": False, "error": f"The host command failed: {error.stderr.strip() or error}"}
        except (ValueError, OSError) as error:
            response = {"ok": False, "error": str(error) or "The request was rejected."}
        except Exception as error:  # noqa: BLE001 - never leak a traceback to the client
            response = {"ok": False, "error": f"Unexpected helper error: {error}"}
        try:
            connection.sendall((json.dumps(response) + "\n").encode("utf-8"))
        finally:
            connection.close()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)