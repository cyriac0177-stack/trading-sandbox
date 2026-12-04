#!/usr/bin/env python3
"""Tests du bac à sable. Usage: SANDBOX_URL=http://127.0.0.1:8080 SANDBOX_API_KEY=... python3 test_sandbox.py"""
import base64
import json
import os
import sys
import urllib.error
import urllib.request

URL = os.environ.get("SANDBOX_URL", "http://127.0.0.1:8080").rstrip("/")
KEY = os.environ["SANDBOX_API_KEY"]
fails = 0


def call(path, body=None, key=KEY, method=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(URL + path, data, method=method or ("POST" if body is not None else "GET"))
    req.add_header("Content-Type", "application/json")
    if key:
        req.add_header("Authorization", f"Bearer {key}")
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


def check(name, cond, detail=""):
    global fails
    print(("OK   " if cond else "ECHEC"), name, "" if cond else detail)
    fails += 0 if cond else 1


s, r = call("/health", key=None)
check("health sans clé", s == 200 and r.get("ok"))

s, r = call("/run", {"code": "print(1)"}, key="mauvaise-cle-xxxxxxxxxxxx")
check("mauvaise clé refusée (401)", s == 401)

s, r = call("/run", {"code": "print(2+2)"})
check("calcul simple", s == 200 and r["stdout"].strip() == "4" and r["returncode"] == 0, r)

code = "import numpy as np\nprint(round(float(np.mean([1,2,3,4])),2))"
s, r = call("/run", {"code": code, "session_id": "t1"})
check("numpy disponible", s == 200 and r["stdout"].strip() == "2.5", r)

s, r = call("/run", {"code": "1/0"})
check("erreur renvoyée dans stderr", "ZeroDivisionError" in r.get("stderr", "") and r["returncode"] != 0, r)

s, r = call("/run", {"code": "while True: pass", "timeout": 3})
check("timeout tué", r.get("timed_out") is True and r["duration"] < 10, r)

s, r = call("/run", {"code": "x = bytearray(8*1024**3); print('PAS DE LIMITE')"})
check("limite mémoire", "PAS DE LIMITE" not in r.get("stdout", "") and r["returncode"] != 0, r)

s, r = call("/run", {"code": "import os; print(sorted(k for k in os.environ if 'KEY' in k or 'SECRET' in k))"})
check("aucun secret dans l'environnement", r["stdout"].strip() == "[]", r)

s, r = call("/run", {"code": "open('res.csv','w').write('a,b\\n1,2\\n')", "session_id": "t2"})
names = [f["name"] for f in r.get("files", [])]
check("fichier créé renvoyé", names == ["res.csv"] and base64.b64decode(r["files"][0]["base64"]) == b"a,b\n1,2\n", r)

s, r = call("/run", {"code": "print(open('res.csv').read().count('\\n'))", "session_id": "t2"})
check("fichier persistant dans la session", r["stdout"].strip() == "2", r)

s, r = call("/run", {"code": "print(len(__import__('os').listdir('.')))", "session_id": "t3"})
check("sessions isolées", r["stdout"].strip() == "0", r)

s, r = call("/run", {"code": "print('x')", "session_id": "../etc"})
check("session_id dangereux refusé", s == 400, (s, r))

s, r = call("/run", {"code": "print('a'*100000)"})
check("sortie tronquée", len(r["stdout"]) < 31000 and "tronqué" in r["stdout"], len(r.get("stdout", "")))

s, r = call("/reset", {"session_id": "t2"})
s, r = call("/run", {"code": "import os; print(os.path.exists('res.csv'))", "session_id": "t2"})
check("reset efface la session", r["stdout"].strip() == "False", r)

# ---- Python avec mémoire, graphiques, bash ----
call("/reset", {"session_id": "m1"})
call("/run", {"code": "x = 21\nimport pandas as pd\ndf = pd.DataFrame({'a':[1,2,3]})", "session_id": "m1"})
s, r = call("/run", {"code": "print(x*2, int(df.a.sum()))", "session_id": "m1"})
check("variables conservées entre appels", r["stdout"].strip() == "42 6", r)

s, r = call("/run", {"code": "x + 1", "session_id": "m1"})
check("dernière expression affichée", r["stdout"].strip() == "22", r)

code = "import matplotlib.pyplot as plt\nplt.plot([1,2,3],[1,4,9])\nplt.title('t')\nplt.show()"
s, r = call("/run", {"code": code, "session_id": "m1"})
png = [f for f in r.get("files", []) if f["name"].endswith(".png")]
check("graphique PNG renvoyé", png and base64.b64decode(png[0]["base64"])[:4] == b"\x89PNG", r)

s, r = call("/run", {"code": "while True: pass", "timeout": 3, "session_id": "m1"})
check("boucle infinie interrompue", r.get("timed_out") is True and r["duration"] < 15, r)
s, r = call("/run", {"code": "print(x)", "session_id": "m1"})
check("mémoire conservée après interruption", r["stdout"].strip() == "21", r)

s, r = call("/run", {"code": "y = bytearray(8*1024**3)", "session_id": "m1"})
check("limite mémoire du noyau", "MemoryError" in r.get("stderr", "") or r.get("kernel_restarted"), r)
s, r = call("/run", {"code": "print('vivant')", "session_id": "m1"})
check("noyau utilisable après dépassement", r["stdout"].strip() == "vivant", r)

s, r = call("/run", {"code": "echo bonjour && python3 -c 'print(6*7)'", "language": "bash", "session_id": "b1"})
check("bash", r["stdout"].split() == ["bonjour", "42"] and r["returncode"] == 0, r)

s, r = call("/run", {"code": "echo $SANDBOX_API_KEY | wc -c", "language": "bash"})
check("bash ne voit pas la clé API", r["stdout"].strip() == "1", r)

s, r = call("/run", {"code": "import os; print(sorted(k for k in os.environ if 'KEY' in k))", "session_id": "m1"})
check("noyau ne voit pas la clé API", r["stdout"].strip() == "[]", r)

s, r = call("/run", {"code": "print(len(__import__('os').listdir('.')))", "session_id": "m_vide"})
check("dossier de session propre (noyau)", r["stdout"].strip() == "0", r)

print("\nRÉSULTAT:", "TOUT PASSE" if fails == 0 else f"{fails} ÉCHEC(S)")
sys.exit(1 if fails else 0)
