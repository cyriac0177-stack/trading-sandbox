#!/usr/bin/env python3
"""Bac à sable d'exécution de code (Python avec mémoire + bash) - serveur HTTP.

Variables d'environnement:
  SANDBOX_API_KEY   clé obligatoire (en-tête  Authorization: Bearer <clé>), 16 caractères minimum
  SANDBOX_TRUST_GATEWAY=1  l'authentification est faite en amont par la passerelle de la plateforme
                    (ex. OVH AI Deploy en accès privé): le serveur n'a alors aucun secret à protéger.
  PORT              port HTTP (défaut 8080)
  MAX_TIMEOUT       durée max d'une exécution en secondes (défaut 120)
  MEM_MB            mémoire max par exécution/session en Mo (défaut 3072)
  MAX_SESSIONS      sessions simultanées max (défaut 8)
  SESSION_TTL       secondes d'inactivité avant fermeture d'une session (défaut 1800)
  SANDBOX_HOST      adresse d'écoute (défaut 0.0.0.0 ; 127.0.0.1 derrière un proxy HTTPS)
  SANDBOX_THREADS   threads BLAS/OpenMP/numba par noyau (défaut: nombre de CPU)
  SANDBOX_NPROC / SANDBOX_NOFILE   limites de processus / fichiers ouverts par noyau (256 / 512)
  SANDBOX_PIP_USER  1 (défaut): pip install --user dans /tmp/userbase ; 0: pip installe dans le venv
  SANDBOX_PASSTHRU  noms de variables d'environnement (séparés par des virgules) à transmettre aux noyaux
  SANDBOX_MAX_UPLOAD_MB  taille max d'un fichier envoyé par /upload (défaut 50)

API (toutes sauf /health exigent la clé):
  GET  /health                         -> {"ok", "sessions", "cpus", "threads", "version"}
  POST /run   {"code": "...", "language": "python"|"bash", "session_id": "abc",
               "timeout": 30, "stateful": true}
       -> {"stdout","stderr","returncode","timed_out","duration","files":[{name,size,base64?}],
           "kernel_restarted": bool}
     python + stateful (défaut): les variables restent en mémoire d'un appel à l'autre (comme Jupyter)
     et les graphiques matplotlib sont renvoyés comme fichiers PNG.
  POST /reset {"session_id": "abc"}   ferme la session et efface ses fichiers
  GET  /files/<session_id>/<nom>      télécharge un fichier de la session
  GET  /files/<session_id>            liste les fichiers de la session [{name,size}]
  POST /upload {"session_id","name","base64"}   dépose un fichier dans la session
       -> {"ok","name","size","sha256"}   (nom: lettres, chiffres, . _ - ; 128 caractères max)
"""
import base64
import hashlib
import hmac
import json
import os
import queue
import re
import resource
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

API_KEY = os.environ.get("SANDBOX_API_KEY", "")
TRUST_GATEWAY = os.environ.get("SANDBOX_TRUST_GATEWAY") == "1" and not API_KEY
PORT = int(os.environ.get("PORT", "8080"))
MAX_TIMEOUT = int(os.environ.get("MAX_TIMEOUT", "120"))
MEM_MB = int(os.environ.get("MEM_MB", "3072"))
MEM_BYTES = MEM_MB * 1024 * 1024
MAX_SESSIONS = int(os.environ.get("MAX_SESSIONS", "8"))
SESSION_TTL = int(os.environ.get("SESSION_TTL", "1800"))
HOST = os.environ.get("SANDBOX_HOST", "0.0.0.0")
NCPU = os.cpu_count() or 1
THREADS = max(1, int(os.environ.get("SANDBOX_THREADS", str(NCPU))))
NPROC = int(os.environ.get("SANDBOX_NPROC", "256"))
NOFILE = int(os.environ.get("SANDBOX_NOFILE", "512"))
CPU_LIMIT = (MAX_TIMEOUT + 5) * THREADS  # secondes de CPU (cumul de tous les threads)
PIP_USER = os.environ.get("SANDBOX_PIP_USER", "1") == "1"
PASSTHRU = [n.strip() for n in os.environ.get("SANDBOX_PASSTHRU", "").split(",") if n.strip()]
MAX_UPLOAD = int(os.environ.get("SANDBOX_MAX_UPLOAD_MB", "50")) * 1024 * 1024
VERSION = "3.0"
MAX_OUT = 30_000
MAX_FILE_INLINE = 400_000
MAX_CODE = 300_000
TMP = tempfile.gettempdir()
ROOT = os.path.join(TMP, "sandbox_sessions")
KDIR = os.path.join(TMP, "sandbox_kernel")
SESSION_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
slots = threading.BoundedSemaphore(int(os.environ.get("MAX_PARALLEL", "4")))

if not TRUST_GATEWAY and (not API_KEY or len(API_KEY) < 16):
    sys.exit("SANDBOX_API_KEY manquante ou trop courte (16 caractères minimum).")
os.makedirs(ROOT, exist_ok=True)

# ---------- noyau Jupyter avec limites ----------
LAUNCHER = os.path.join(KDIR, "launcher.py")
LAUNCHER_SRC = f"""
import resource, sys
M = {MEM_BYTES}
resource.setrlimit(resource.RLIMIT_AS, (M, M))
resource.setrlimit(resource.RLIMIT_FSIZE, (200*1024*1024,)*2)
resource.setrlimit(resource.RLIMIT_NOFILE, ({NOFILE}, {NOFILE}))
resource.setrlimit(resource.RLIMIT_NPROC, ({NPROC}, {NPROC}))
from ipykernel import kernelapp
kernelapp.launch_new_instance()
"""


def setup_kernelspec():
    spec_dir = os.path.join(KDIR, "kernels", "sandbox")
    os.makedirs(spec_dir, exist_ok=True)
    with open(LAUNCHER, "w") as fh:
        fh.write(LAUNCHER_SRC)
    with open(os.path.join(spec_dir, "kernel.json"), "w") as fh:
        json.dump({"argv": [sys.executable, LAUNCHER, "-f", "{connection_file}"],
                   "display_name": "sandbox", "language": "python"}, fh)
    os.environ["JUPYTER_PATH"] = KDIR


setup_kernelspec()
from jupyter_client import KernelManager  # noqa: E402  (après JUPYTER_PATH)


def base_env(workdir):
    env = {  # environnement minimal: aucun secret
        "PATH": ("/tmp/userbase/bin:" if PIP_USER else "") + os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
        "HOME": workdir,
        "TMPDIR": workdir,
        "MPLBACKEND": "Agg",
        "MPLCONFIGDIR": os.path.join(KDIR, "mpl"),
        "PYTHONDONTWRITEBYTECODE": "1",
        "PYTHONUNBUFFERED": "1",
        "PIP_DISABLE_PIP_VERSION_CHECK": "1",
        "OMP_NUM_THREADS": str(THREADS),
        "OPENBLAS_NUM_THREADS": str(THREADS),
        "MKL_NUM_THREADS": str(THREADS),
        "NUMEXPR_NUM_THREADS": str(THREADS),
        "NUMBA_NUM_THREADS": str(THREADS),
        "VECLIB_MAXIMUM_THREADS": str(THREADS),
        "POLARS_MAX_THREADS": str(THREADS),
        "LOKY_MAX_CPU_COUNT": str(THREADS),
        "LANG": "C.UTF-8",
        "LC_ALL": "C.UTF-8",
        "NUMBA_CACHE_DIR": os.path.join(KDIR, "numba"),
        "XDG_CACHE_HOME": os.path.join(KDIR, "cache"),
        "IPYTHONDIR": os.path.join(KDIR, "ipython"),
        "JUPYTER_RUNTIME_DIR": os.path.join(KDIR, "runtime"),
        "JUPYTER_DATA_DIR": os.path.join(KDIR, "data"),
        "JUPYTER_PATH": KDIR,
    }
    if PIP_USER:
        env["PYTHONUSERBASE"] = "/tmp/userbase"  # pip install --user persiste dans le conteneur
        env["PIP_USER"] = "1"
    if os.environ.get("PYTHONPATH"):
        env["PYTHONPATH"] = os.environ["PYTHONPATH"]
    for name in PASSTHRU:
        if name in os.environ:
            env[name] = os.environ[name]
    return env


def proc_limits():
    os.setsid()
    resource.setrlimit(resource.RLIMIT_AS, (MEM_BYTES, MEM_BYTES))
    resource.setrlimit(resource.RLIMIT_CPU, (CPU_LIMIT, CPU_LIMIT))
    resource.setrlimit(resource.RLIMIT_FSIZE, (200 * 1024 * 1024,) * 2)
    resource.setrlimit(resource.RLIMIT_NOFILE, (NOFILE, NOFILE))
    resource.setrlimit(resource.RLIMIT_NPROC, (NPROC, NPROC))


def clip(text):
    text = ANSI_RE.sub("", text)
    if len(text) <= MAX_OUT:
        return text
    return text[: MAX_OUT // 2] + "\n...[tronqué]...\n" + text[-MAX_OUT // 2 :]


def snapshot(workdir):
    return {f: os.path.getmtime(os.path.join(workdir, f)) for f in os.listdir(workdir)}


def new_files(workdir, before, hidden=("_run.py", "_cmd.sh")):
    files = []
    for name in sorted(os.listdir(workdir)):
        path = os.path.join(workdir, name)
        if name in hidden or not os.path.isfile(path):
            continue
        if name in before and os.path.getmtime(path) == before[name]:
            continue
        size = os.path.getsize(path)
        entry = {"name": name, "size": size}
        if size <= MAX_FILE_INLINE:
            with open(path, "rb") as fh:
                entry["base64"] = base64.b64encode(fh.read()).decode()
        files.append(entry)
    return files


# ---------- exécution sans mémoire (python isolé ou bash) ----------
def run_process(language, code, workdir, timeout):
    before = snapshot(workdir)
    if language == "bash":
        script = os.path.join(workdir, "_cmd.sh")
        argv = ["bash", "_cmd.sh"]
    else:
        script = os.path.join(workdir, "_run.py")
        argv = [sys.executable, "_run.py"]
    with open(script, "w", encoding="utf-8") as fh:
        fh.write(code)
    t0 = time.time()
    proc = subprocess.Popen(argv, cwd=workdir, env=base_env(workdir), preexec_fn=proc_limits,
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    timed_out = False
    try:
        out, err = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        out, err = proc.communicate()
    return {
        "stdout": clip(out.decode("utf-8", "replace")),
        "stderr": clip(err.decode("utf-8", "replace")),
        "returncode": -9 if timed_out else proc.returncode,
        "timed_out": timed_out,
        "duration": round(time.time() - t0, 3),
        "files": new_files(workdir, before),
        "kernel_restarted": False,
    }


# ---------- sessions Python avec mémoire ----------
class Session:
    def __init__(self, sid):
        self.sid = sid
        self.workdir = os.path.join(ROOT, sid)
        os.makedirs(self.workdir, exist_ok=True)
        self.lock = threading.Lock()
        self.last_used = time.time()
        self.fig_n = 0
        self.km = None
        self.kc = None
        self.start_kernel()

    def start_kernel(self):
        self.km = KernelManager(kernel_name="sandbox")
        self.km.start_kernel(env=base_env(self.workdir), cwd=self.workdir)
        self.kc = self.km.client()
        self.kc.start_channels()
        self.kc.wait_for_ready(timeout=60)
        self.kc.execute("%matplotlib inline\nimport warnings; warnings.filterwarnings('ignore')", silent=True)
        self._drain(15)

    def _drain(self, timeout):
        end = time.time() + timeout
        while time.time() < end:
            try:
                m = self.kc.get_iopub_msg(timeout=0.5)
            except queue.Empty:
                continue
            if m["msg_type"] == "status" and m["content"]["execution_state"] == "idle":
                return

    def stop_kernel(self):
        try:
            self.kc.stop_channels()
        except Exception:
            pass
        try:
            self.km.shutdown_kernel(now=True)
        except Exception:
            pass

    def execute(self, code, timeout):
        before = snapshot(self.workdir)
        t0 = time.time()
        msg_id = self.kc.execute(code, store_history=True, allow_stdin=False)
        out, err, timed_out, restarted = [], [], False, False
        deadline = t0 + timeout
        done = False
        while not done:
            remaining = deadline - time.time()
            if remaining <= 0:
                timed_out = True
                self.km.interrupt_kernel()
                end = time.time() + 5
                while time.time() < end and not done:
                    try:
                        m = self.kc.get_iopub_msg(timeout=0.5)
                    except queue.Empty:
                        continue
                    done = self._handle(m, msg_id, out, err)
                if not done:  # noyau bloqué: on le redémarre (la mémoire est perdue)
                    self.stop_kernel()
                    self.start_kernel()
                    restarted = True
                break
            try:
                m = self.kc.get_iopub_msg(timeout=min(remaining, 1.0))
            except queue.Empty:
                if not self.km.is_alive():  # mort (ex: mémoire dépassée)
                    err.append("Le noyau s'est arrêté (mémoire dépassée ou plantage). "
                               "La mémoire de la session a été réinitialisée.\n")
                    self.stop_kernel()
                    self.start_kernel()
                    restarted = True
                    break
                continue
            done = self._handle(m, msg_id, out, err)
        files = new_files(self.workdir, before)
        return {
            "stdout": clip("".join(out)),
            "stderr": clip("".join(err)),
            "returncode": 0 if not err and not timed_out else (-9 if timed_out else 1),
            "timed_out": timed_out,
            "duration": round(time.time() - t0, 3),
            "files": files,
            "kernel_restarted": restarted,
        }

    def _handle(self, m, msg_id, out, err):
        if m["parent_header"].get("msg_id") != msg_id:
            return False
        t, c = m["msg_type"], m["content"]
        if t == "stream":
            (out if c["name"] == "stdout" else err).append(c["text"])
        elif t in ("display_data", "execute_result"):
            data = c.get("data", {})
            if "image/png" in data:
                self.fig_n += 1
                name = f"figure_{self.fig_n}.png"
                with open(os.path.join(self.workdir, name), "wb") as fh:
                    fh.write(base64.b64decode(data["image/png"]))
            if "text/plain" in data and t == "execute_result":
                out.append(data["text/plain"] + "\n")
        elif t == "error":
            err.append("\n".join(c.get("traceback", [])) + "\n")
        elif t == "status" and c["execution_state"] == "idle":
            return True
        return False


sessions = {}
sessions_lock = threading.Lock()


def get_session(sid):
    with sessions_lock:
        s = sessions.get(sid)
        if s is None:
            if len(sessions) >= MAX_SESSIONS:
                oldest = min(sessions.values(), key=lambda x: x.last_used)
                sessions.pop(oldest.sid)
                oldest.stop_kernel()
            s = sessions[sid] = Session(sid)
        s.last_used = time.time()
        return s


def drop_session(sid):
    with sessions_lock:
        s = sessions.pop(sid, None)
    if s:
        s.stop_kernel()
    shutil.rmtree(os.path.join(ROOT, sid), ignore_errors=True)


def reaper():
    while True:
        time.sleep(60)
        now = time.time()
        with sessions_lock:
            old = [s.sid for s in sessions.values() if now - s.last_used > SESSION_TTL]
        for sid in old:
            drop_session(sid)


def run_request(language, code, sid, timeout, stateful):
    os.makedirs(os.path.join(ROOT, sid), exist_ok=True)
    if language == "python" and stateful:
        s = get_session(sid)
        with s.lock:
            return s.execute(code, timeout)
    return run_process(language, code, os.path.join(ROOT, sid), timeout)


# ---------- HTTP ----------
class Handler(BaseHTTPRequestHandler):
    server_version = "sandbox/2.0"

    def log_message(self, fmt, *args):  # logs sans le contenu des requêtes
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    def send_json(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorized(self):
        if TRUST_GATEWAY:
            return True
        got = self.headers.get("Authorization", "")
        return hmac.compare_digest(got.encode(), f"Bearer {API_KEY}".encode())

    def read_json(self, limit=None):
        n = int(self.headers.get("Content-Length", "0"))
        if n <= 0 or n > (limit or MAX_CODE + 10_000):
            raise ValueError("corps vide ou trop grand")
        return json.loads(self.rfile.read(n))

    def do_GET(self):
        if self.path == "/health":
            return self.send_json(200, {"ok": True, "sessions": len(sessions), "cpus": NCPU,
                                        "threads": THREADS, "version": VERSION})
        if not self.authorized():
            return self.send_json(401, {"error": "clé API invalide"})
        m = re.match(r"^/files/([A-Za-z0-9_-]{1,64})/?$", self.path)
        if m:
            wd = os.path.join(ROOT, m.group(1))
            names = sorted(os.listdir(wd)) if os.path.isdir(wd) else []
            return self.send_json(200, {"files": [
                {"name": f, "size": os.path.getsize(os.path.join(wd, f))}
                for f in names if f not in ("_run.py", "_cmd.sh") and os.path.isfile(os.path.join(wd, f))]})
        m = re.match(r"^/files/([A-Za-z0-9_-]{1,64})/([^/]+)$", self.path)
        if m and m.group(2) not in ("_run.py", "_cmd.sh") and ".." not in m.group(2):
            path = os.path.join(ROOT, m.group(1), m.group(2))
            if os.path.isfile(path):
                with open(path, "rb") as fh:
                    data = fh.read()
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                return self.wfile.write(data)
        self.send_json(404, {"error": "introuvable"})

    def do_POST(self):
        if not self.authorized():
            return self.send_json(401, {"error": "clé API invalide"})
        try:
            body = self.read_json(MAX_UPLOAD * 4 // 3 + 10_000 if self.path == "/upload" else None)
            sid = str(body.get("session_id", "default"))
            if not SESSION_RE.match(sid):
                return self.send_json(400, {"error": "session_id invalide"})
            if self.path == "/reset":
                drop_session(sid)
                return self.send_json(200, {"ok": True})
            if self.path == "/upload":
                name = str(body.get("name", ""))
                if (not re.match(r"^[A-Za-z0-9._-]{1,128}$", name) or name.startswith(".")
                        or name in ("_run.py", "_cmd.sh")):
                    return self.send_json(400, {"error": "nom de fichier invalide"})
                try:
                    data = base64.b64decode(str(body.get("base64", "")), validate=True)
                except Exception:
                    return self.send_json(400, {"error": "base64 invalide"})
                if len(data) > MAX_UPLOAD:
                    return self.send_json(413, {"error": "fichier trop gros"})
                wd = os.path.join(ROOT, sid)
                os.makedirs(wd, exist_ok=True)
                tmp = os.path.join(wd, f".{name}.part")
                with open(tmp, "wb") as fh:
                    fh.write(data)
                os.replace(tmp, os.path.join(wd, name))
                return self.send_json(200, {"ok": True, "name": name, "size": len(data),
                                            "sha256": hashlib.sha256(data).hexdigest()})
            if self.path == "/run":
                code = body.get("code")
                language = body.get("language", "python")
                if language not in ("python", "bash"):
                    return self.send_json(400, {"error": "language doit être python ou bash"})
                if not isinstance(code, str) or not code.strip() or len(code) > MAX_CODE:
                    return self.send_json(400, {"error": "code manquant ou trop long"})
                timeout = max(1, min(float(body.get("timeout", 30)), MAX_TIMEOUT))
                if not slots.acquire(timeout=5):
                    return self.send_json(429, {"error": "trop d'exécutions en parallèle"})
                try:
                    res = run_request(language, code, sid, timeout, bool(body.get("stateful", True)))
                    return self.send_json(200, res)
                finally:
                    slots.release()
        except (ValueError, json.JSONDecodeError) as e:
            return self.send_json(400, {"error": str(e)})
        self.send_json(404, {"error": "introuvable"})


if __name__ == "__main__":
    threading.Thread(target=reaper, daemon=True).start()
    print(f"Bac à sable v{VERSION} prêt sur {HOST}:{PORT} ({NCPU} CPU, {THREADS} threads, {MEM_MB} Mo/noyau)", flush=True)
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
