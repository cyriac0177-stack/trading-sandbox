#!/bin/bash
# Demarrage du bac a sable sur une image Python standard (OVH AI Deploy, sans droits root).
# 1) installe les bibliotheques indispensables  2) demarre le serveur  3) installe le reste en arriere-plan.
set -u
SRC="${SRC_URL:-https://raw.githubusercontent.com/cyriac0177-stack/trading-sandbox/main}"
BASE="${SANDBOX_BASE:-/tmp}"
APP="$BASE/app"
SYS="$BASE/sys"
LOG="$BASE/bootstrap.log"
mkdir -p "$APP" "$SYS"
exec > >(tee -a "$LOG") 2>&1

export PYTHONUSERBASE="$SYS" PIP_USER=1 PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
export PIP_ONLY_BINARY=":all:" PYTHONUNBUFFERED=1 HOME="$BASE" LANG=C.UTF-8 LC_ALL=C.UTF-8
export PORT="${PORT:-8080}"
# Auth assuree par la passerelle OVH (acces prive avec jeton): aucun secret dans le conteneur
export SANDBOX_TRUST_GATEWAY=1
export PATH="$SYS/bin:$PATH"

echo "[boot] $(date -u +%FT%TZ) telechargement des fichiers"
for f in sandbox_server.py check_env.py test_sandbox.py requirements-core.txt requirements-extra.txt; do
  curl -fsSL --retry 5 --retry-delay 3 "$SRC/$f" -o "$APP/$f" || { echo "[boot] ECHEC telechargement $f"; exit 1; }
done

SITE="$(python -c 'import site; print(site.getusersitepackages())')"
echo "[boot] site-packages: $SITE"

python -m pip install --upgrade pip setuptools wheel || true

echo "[boot] installation des bibliotheques indispensables"
ok=0
for try in 1 2 3; do
  if python -m pip install -r "$APP/requirements-core.txt"; then ok=1; break; fi
  echo "[boot] echec essai $try, nouvel essai"; sleep 5
done
if [ "$ok" != 1 ]; then
  echo "[boot] installation groupee echouee: paquet par paquet"
  grep -vE '^\s*(#|$)' "$APP/requirements-core.txt" | while read -r p; do
    python -m pip install "$p" >"$BASE/pip_one.log" 2>&1 || { echo "$p" >> "$BASE/failed_packages.txt"; tail -2 "$BASE/pip_one.log"; }
  done
fi

# Verrou: les paquets supplementaires ne peuvent pas changer ces versions de base
python -m pip freeze --user 2>/dev/null | grep -iE '^(numpy|pandas|scipy|matplotlib|numba|llvmlite|statsmodels|scikit-learn|pyarrow)==' > "$BASE/constraints.txt"
cat "$BASE/constraints.txt"

echo "[boot] demarrage du serveur sur le port $PORT"
(
  export PYTHONPATH="$SITE"
  exec python "$APP/sandbox_server.py"
) &
SERVER_PID=$!

# Auto-test: un second serveur (cle aleatoire, port 8081, dossiers separes) passe les tests dans l'environnement reel.
(
  sleep 25
  export TMPDIR="$BASE/selftest"; mkdir -p "$TMPDIR"
  K="$(python -c 'import secrets; print(secrets.token_urlsafe(24))')"
  env SANDBOX_API_KEY="$K" SANDBOX_TRUST_GATEWAY=0 PORT=8081 PYTHONPATH="$SITE" python "$APP/sandbox_server.py" >"$BASE/selftest_server.log" 2>&1 &
  TPID=$!
  sleep 15
  SANDBOX_URL=http://127.0.0.1:8081 SANDBOX_API_KEY="$K" python "$APP/test_sandbox.py" >"$BASE/selftest.log" 2>&1
  echo "[selftest] ===== resultat ====="; cat "$BASE/selftest.log"
  kill "$TPID" 2>/dev/null
) &

(
  export PIP_CONSTRAINT="$BASE/constraints.txt"
  echo "[extra] debut $(date -u +%FT%TZ)"
  python -m pip install torch --index-url https://download.pytorch.org/whl/cpu >"$BASE/pip_one.log" 2>&1 \
    || { echo torch >> "$BASE/failed_packages.txt"; tail -2 "$BASE/pip_one.log"; }
  grep -vE '^\s*(#|$)' "$APP/requirements-extra.txt" | while read -r p; do
    python -m pip install "$p" >"$BASE/pip_one.log" 2>&1 \
      || { echo "$p" >> "$BASE/failed_packages.txt"; echo "[extra] ECHEC $p: $(tail -1 "$BASE/pip_one.log")"; }
  done
  python -m pip freeze --user > "$BASE/installed_packages.txt" 2>/dev/null
  touch "$BASE/failed_packages.txt" "$BASE/extras_done"
  echo "[extra] fini $(date -u +%FT%TZ)"
) &

wait "$SERVER_PID"
echo "[boot] le serveur s'est arrete"
exit 1
