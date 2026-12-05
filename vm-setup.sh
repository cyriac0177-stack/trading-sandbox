#!/bin/bash
# vm-setup.sh - Installe le bac à sable complet sur Ubuntu 24.04 (VM OVH b3-16: 4 vCPU, 16 Go).
#   - outils système (LaTeX, ffmpeg, LibreOffice, OCR, compilateurs, R, Node...) et bibliothèques Python
#     (maths, trading, ML, documents), tout en parallèle sur les 4 cœurs
#   - serveur du bac à sable (service systemd, utilisateur sans droits) derrière Caddy en HTTPS
#   - clé API générée sur la VM (/etc/sandbox/api_key, lisible par root uniquement), jamais affichée
# Relançable sans risque:  curl -fsSL <SRC>/vm-setup.sh | sudo bash
# Le suivi public (sans secret) est dans https://<hote>/status/  (setup.log, step.txt, failed_*.txt ...)
set -u -o pipefail
export DEBIAN_FRONTEND=noninteractive
umask 022

SRC=${SRC_URL:-https://raw.githubusercontent.com/cyriac0177-stack/trading-sandbox/main}
APP=${SANDBOX_APP:-/opt/sandbox}
DATA=${SANDBOX_DATA:-/var/lib/sandbox}
ST=${SANDBOX_STATUS:-/var/www/status}
TEST_MODE=${SETUP_TEST_MODE:-0}          # 1 = pas d'apt lourd, pas de systemd/caddy (tests locaux)
PYBIN=${SANDBOX_PYTHON:-python3}
NCPU=$(nproc)
MEM_MB=${SANDBOX_MEM_MB:-12288}
APT="apt-get -o DPkg::Lock::Timeout=900 -y"

mkdir -p "$ST" && chmod 755 "$(dirname "$ST")" "$ST"
exec > >(tee -a "$ST/setup.log") 2>&1

step() { echo; echo "[$(date -u +%H:%M:%S)] ===== $1"; echo "$1" > "$ST/step.txt"; }
fail_note() { echo "$1" >> "$ST/$2"; echo "[$3] ECHEC $1"; }
: > "$ST/failed_apt.txt"; : > "$ST/failed_python.txt"
echo "RUNNING $(date -u +%FT%TZ)" > "$ST/state.txt"

apt_group() {  # apt_group <nom> <paquets...> : le groupe d'abord, puis paquet par paquet si échec
  local name=$1; shift
  if $APT install --no-install-recommends "$@" > "/tmp/apt_$name.log" 2>&1; then
    echo "[apt] OK $name"; return 0
  fi
  echo "[apt] groupe $name en échec, essai paquet par paquet"
  local p
  for p in "$@"; do
    if $APT install --no-install-recommends "$p" > /tmp/apt_one.log 2>&1; then echo "[apt] OK $p"
    else fail_note "$p" failed_apt.txt apt; fi
  done
}

step "1/12 réseau et système de base"
for i in $(seq 1 60); do curl -fsS -m 5 -o /dev/null https://pypi.org/simple/ && break; sleep 5; done
if [ "$TEST_MODE" != "1" ]; then
  $APT update > /tmp/apt_update.log 2>&1 || { sleep 20; $APT update > /tmp/apt_update.log 2>&1; }
  # swap de sécurité (8 Go) pour qu'un calcul gourmand ne tue pas la machine
  if ! swapon --show | grep -q .; then
    if fallocate -l 8G /swapfile 2>/dev/null && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile; then
      grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    fi
  fi
  sysctl -w vm.swappiness=10 >/dev/null; echo 'vm.swappiness=10' > /etc/sysctl.d/99-sandbox.conf
  update-locale LANG=C.UTF-8 2>/dev/null || true
fi

step "2/12 compilateurs et bibliothèques de développement"
if [ "$TEST_MODE" != "1" ]; then
  apt_group base ca-certificates curl wget git unzip zip p7zip-full xz-utils jq ripgrep tmux htop ncdu \
    openssl sqlite3 postgresql-client nano vim file less rsync lsof bc
  apt_group build build-essential gfortran cmake ninja-build pkg-config autoconf automake libtool \
    python3 python3-venv python3-dev python3-pip \
    libopenblas-dev liblapack-dev libblas-dev libgsl-dev libgmp-dev libmpfr-dev libmpc-dev libffi-dev \
    libssl-dev libxml2-dev libxslt1-dev libsqlite3-dev libpq-dev libfreetype-dev libpng-dev libjpeg-dev \
    libhdf5-dev libeigen3-dev libboost-dev libcurl4-openssl-dev libzstd-dev liblzma-dev libbz2-dev zlib1g-dev
  apt_group security ufw fail2ban iptables
fi

step "3/12 adresse publique et utilisateur du bac à sable"
PUBIP=""
for u in https://api.ipify.org https://ifconfig.me https://icanhazip.com; do
  PUBIP=$(curl -4 -fsS -m 8 "$u" 2>/dev/null | tr -d '[:space:]') && [[ "$PUBIP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && break
  PUBIP=""
done
HOSTNAME_PUB=""
[ -n "$PUBIP" ] && HOSTNAME_PUB="${PUBIP//./-}.sslip.io"
echo "${HOSTNAME_PUB:-inconnu}" > "$ST/host.txt"
echo "[net] hôte public: ${HOSTNAME_PUB:-inconnu}"
id sandbox >/dev/null 2>&1 || useradd --system --create-home --home-dir "$DATA" --shell /bin/bash sandbox
mkdir -p "$APP" "$DATA/tmp" /etc/sandbox
chown -R sandbox:sandbox "$DATA"; chmod 700 /etc/sandbox
if [ ! -s /etc/sandbox/api_key ]; then
  (umask 077; openssl rand -hex 24 > /etc/sandbox/api_key; echo "SANDBOX_API_KEY=$(cat /etc/sandbox/api_key)" > /etc/sandbox/caddy.env)
fi

step "4/12 Python: environnement et bibliothèques essentielles"
[ -x "$APP/tools/bin/uv" ] || { "$PYBIN" -m venv "$APP/tools" && "$APP/tools/bin/pip" install -q uv; }
[ -x "$APP/venv/bin/python" ] || "$PYBIN" -m venv "$APP/venv"
UV="$APP/tools/bin/uv"
PY="$APP/venv/bin/python"
export UV_NATIVE_TLS=1 UV_LINK_MODE=copy
mkdir -p "$APP/app"
for f in sandbox_server.py test_sandbox.py vm-requirements-core.txt vm-requirements-extra.txt; do
  curl -fsSL --retry 5 --retry-delay 3 "$SRC/$f" -o "$APP/app/$f" || echo "[src] ECHEC téléchargement $f"
done
if [ ! -s "$APP/app/sandbox_server.py" ] || [ ! -s "$APP/app/vm-requirements-core.txt" ]; then
  echo "[src] fichiers sources introuvables sur $SRC : arrêt"; echo "FAILED sources" > "$ST/state.txt"; exit 1
fi
grep -v '^#' "$APP/app/vm-requirements-core.txt" | grep -v '^$' > /tmp/req-core.txt
for t in 1 2 3; do
  "$UV" pip install --python "$PY" -r /tmp/req-core.txt && break
  echo "[py] essai $t en échec"; sleep 5
done
# contraintes: les versions des bibliothèques de base ne bougent plus (protège aussi les pip install futurs)
"$UV" pip freeze --python "$PY" | grep -iE '^(numpy|pandas|scipy|matplotlib|numba|llvmlite|statsmodels|scikit-learn|pyarrow)==' > "$APP/constraints.txt"
cat "$APP/constraints.txt"

step "5/12 serveur du bac à sable (service systemd) et HTTPS"
chmod 644 "$APP/app/"*; chown -R root:root "$APP/app"
chown -R sandbox:sandbox "$APP/venv"
KEY_ENV_NOTE="la clé est dans /etc/sandbox/api_key (root)"
if [ "$TEST_MODE" != "1" ]; then
  apt_group caddy caddy
  cat > /etc/systemd/system/sandbox.service <<EOF
[Unit]
Description=Bac a sable d'execution de code (Python/bash)
After=network-online.target
Wants=network-online.target

[Service]
User=sandbox
Group=sandbox
WorkingDirectory=$DATA
Environment=PATH=$APP/venv/bin:/usr/local/bin:/usr/bin:/bin
Environment=VIRTUAL_ENV=$APP/venv
Environment=TMPDIR=$DATA/tmp
Environment=PIP_CONSTRAINT=$APP/constraints.txt
Environment=PIP_NO_INPUT=1
Environment=SANDBOX_TRUST_GATEWAY=1
Environment=SANDBOX_HOST=127.0.0.1
Environment=PORT=8080
Environment=MEM_MB=$MEM_MB
Environment=MAX_TIMEOUT=300
Environment=MAX_SESSIONS=8
Environment=MAX_PARALLEL=4
Environment=SANDBOX_THREADS=$NCPU
Environment=SANDBOX_NPROC=4096
Environment=SANDBOX_NOFILE=4096
Environment=SANDBOX_PIP_USER=0
Environment=SANDBOX_PASSTHRU=VIRTUAL_ENV,PIP_CONSTRAINT,PIP_NO_INPUT
ExecStartPre=+/bin/sh -c 'for r in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16; do iptables -C OUTPUT -d \$\$r -m owner --uid-owner sandbox -p udp --dport 53 -j ACCEPT 2>/dev/null || iptables -I OUTPUT -d \$\$r -m owner --uid-owner sandbox -p udp --dport 53 -j ACCEPT; iptables -C OUTPUT -d \$\$r -m owner --uid-owner sandbox -j REJECT 2>/dev/null || iptables -A OUTPUT -d \$\$r -m owner --uid-owner sandbox -j REJECT; done'
ExecStart=$APP/venv/bin/python $APP/app/sandbox_server.py
Restart=always
RestartSec=3
LimitNOFILE=65536
MemoryMax=14G
TasksMax=8192
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=$DATA $APP/venv

[Install]
WantedBy=multi-user.target
EOF
  mkdir -p /etc/systemd/system/caddy.service.d
  printf '[Service]\nEnvironmentFile=/etc/sandbox/caddy.env\n' > /etc/systemd/system/caddy.service.d/override.conf
  SITE=":80"; [ -n "$HOSTNAME_PUB" ] && SITE="$HOSTNAME_PUB"
  cat > /etc/caddy/Caddyfile <<EOF
$SITE {
	encode zstd gzip
	handle /status/* {
		root * /var/www
		file_server browse
	}
	handle /health {
		reverse_proxy 127.0.0.1:8080
	}
	@authed header Authorization "Bearer {env.SANDBOX_API_KEY}"
	handle @authed {
		request_body {
			max_size 80MB
		}
		reverse_proxy 127.0.0.1:8080 {
			transport http {
				response_header_timeout 600s
			}
		}
	}
	handle {
		respond "cle API manquante ou invalide" 401
	}
}
EOF
  if [ -x /usr/sbin/ufw ]; then
    ufw allow 22/tcp >/dev/null; ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null
    ufw default deny incoming >/dev/null; ufw default allow outgoing >/dev/null; ufw --force enable >/dev/null
  fi
  printf 'PasswordAuthentication no\nPermitRootLogin no\n' > /etc/ssh/sshd_config.d/99-sandbox.conf
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
  systemctl enable --now fail2ban >/dev/null 2>&1 || true
  systemctl daemon-reload
  systemctl enable --now sandbox.service
  systemctl enable caddy >/dev/null 2>&1; systemctl restart caddy
  sleep 4
  curl -fsS -m 10 http://127.0.0.1:8080/health && echo
fi

step "6/12 bibliothèques Python: PyTorch (CPU)"
UVI="$UV pip install --python $PY -c $APP/constraints.txt"
$UVI torch --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple --index-strategy unsafe-best-match \
  || fail_note torch failed_python.txt py

step "7/12 bibliothèques Python: maths, trading, ML, documents (essai groupé puis un par un)"
grep -v '^#' "$APP/app/vm-requirements-extra.txt" | grep -v '^$' > /tmp/req-extra.txt
if $UVI -r /tmp/req-extra.txt > /tmp/extras_joint.log 2>&1; then
  echo "[extra] installation groupée réussie"
else
  echo "[extra] installation groupée en échec, passage paquet par paquet"; tail -5 /tmp/extras_joint.log
  while read -r pkg; do
    $UVI "$pkg" > /tmp/one.log 2>&1 && echo "[extra] OK $pkg" || { tail -2 /tmp/one.log; fail_note "$pkg" failed_python.txt extra; }
  done < /tmp/req-extra.txt
fi
# cas particuliers: pandas-ta exige d'anciennes versions de numba/numpy, on l'installe sans ses dépendances
$UVI --no-deps pandas-ta > /tmp/pta.log 2>&1 && echo "[extra] OK pandas-ta (sans dépendances)" || fail_note pandas-ta failed_python.txt extra
$UVI "six>=1.16" "kaleido==0.2.1" > /dev/null 2>&1 || true   # six récent (mplfinance), kaleido compatible plotly 5
chown -R sandbox:sandbox "$APP/venv"
mkdir -p /usr/local/share/nltk_data
"$PY" -m nltk.downloader -q -d /usr/local/share/nltk_data punkt punkt_tab stopwords vader_lexicon wordnet averaged_perceptron_tagger_eng > /dev/null 2>&1 \
  && echo "[nltk] données installées" || echo "[nltk] données non installées"
chmod -R a+rX /usr/local/share/nltk_data
"$UV" pip freeze --python "$PY" > "$ST/installed_python.txt" 2>/dev/null
"$UV" pip check --python "$PY" > "$ST/pip_check.txt" 2>&1 || true

step "8/12 outils système: documents (LaTeX, LibreOffice, pandoc, OCR)"
if [ "$TEST_MODE" != "1" ]; then
  apt_group docs pandoc poppler-utils ghostscript imagemagick graphviz gnuplot-nox \
    tesseract-ocr tesseract-ocr-eng tesseract-ocr-fra \
    fonts-liberation fonts-dejavu fonts-noto-core fonts-noto-color-emoji fonts-lmodern \
    libpango-1.0-0 libpangoft2-1.0-0 libcairo2 libgdk-pixbuf-2.0-0 default-jre-headless
  apt_group latex texlive-latex-recommended texlive-latex-extra texlive-fonts-recommended texlive-xetex \
    texlive-science texlive-lang-french texlive-pictures texlive-plain-generic latexmk lmodern
  apt_group office libreoffice-writer libreoffice-calc libreoffice-impress
fi

step "9/12 outils système: médias, langages, calcul scientifique"
if [ "$TEST_MODE" != "1" ]; then
  apt_group media ffmpeg sox libsndfile1 libmagic1t64 libimage-exiftool-perl
  apt_group langs nodejs npm golang-go r-base-core r-base-dev octave maxima
fi

step "10/12 vérification des outils"
cat > "$APP/app/toolcheck.sh" <<'TOOLEOF'
#!/bin/bash
# Vérifie les outils système et les imports Python (lancé par l'utilisateur sandbox)
PY=${1:-python3}
echo "== outils système =="
for c in "gcc --version" "gfortran --version" "cmake --version" "node --version" "npm --version" "Rscript --version" \
         "java -version" "pdflatex --version" "xelatex --version" "pandoc --version" "ffmpeg -version" \
         "soffice --version" "tesseract --version" "convert -version" "dot -V" "gs --version" "pdftotext -v" \
         "go version" "octave --version" "sqlite3 --version"; do
  bin=${c%% *}
  if command -v "$bin" >/dev/null 2>&1; then printf 'OK     %-10s %s\n' "$bin" "$($c 2>&1 | head -1)"; else printf 'ABSENT %s\n' "$bin"; fi
done
echo "== Python =="
"$PY" -W ignore - <<'PYEOF'
import importlib, sys
print(sys.version.split()[0])
mods = ["numpy","pandas","scipy","statsmodels","sklearn","matplotlib","seaborn","plotly","sympy","mpmath","gmpy2","networkx","numba",
 "pyarrow","duckdb","openpyxl","xlsxwriter","docx","pptx","reportlab","fpdf","pypdf","pdfplumber","fitz","PIL","cv2","skimage",
 "talib","pandas_ta","pandas_ta_classic","ta","tulipy","finta","stockstats","mplfinance","backtesting","backtrader","vectorbt","bt","ffn","quantstats",
 "empyrical","pyfolio","riskfolio","pypfopt","skfolio","cvxpy","cvxopt","arch","linearmodels","QuantLib","optuna","hyperopt","skopt","pulp","ortools",
 "pmdarima","hmmlearn","sktime","statsforecast","prophet","tsfresh","stumpy","ruptures","tslearn","filterpy","pykalman","pymc","arviz",
 "yfinance","ccxt","fredapi","binance","ib_insync","alpaca","xgboost","lightgbm","catboost","onnxruntime","shap","imblearn","polars","pingouin","lifelines",
 "torch","jax","stable_baselines3","gymnasium","transformers","dask","h5py","tables","zarr","xarray","geopandas","bokeh","altair","kaleido","holoviews",
 "markitdown","pytesseract","pdf2image","camelot","tabula","moviepy","weasyprint","pypandoc","nltk","textblob","vaderSentiment","trafilatura"]
ko = []
for m in mods:
    try: importlib.import_module(m)
    except Exception as e: ko.append(f"{m}: {type(e).__name__} {str(e)[:80]}")
print(f"imports OK: {len(mods)-len(ko)}/{len(mods)}")
for k in ko: print("IMPORT KO", k)
PYEOF
echo "== chaîne complète (LaTeX, LibreOffice, ffmpeg, OCR, R) =="
W=$(mktemp -d); cd "$W"; export HOME="$W"
cat > t.tex <<'TEX'
\documentclass{article}
\begin{document}
Bonjour $x^2$
\end{document}
TEX
pdflatex -interaction=nonstopmode t.tex >/dev/null 2>&1 && [ -s t.pdf ] && echo "OK     LaTeX -> PDF" || echo "KO     LaTeX"
"$PY" -c "import docx; d=docx.Document(); d.add_paragraph('test'); d.save('t.docx')" 2>/dev/null
soffice --headless --convert-to pdf t.docx >/dev/null 2>&1; [ -s t.pdf ] && echo "OK     LibreOffice docx -> pdf" || echo "KO     LibreOffice"
ffmpeg -loglevel error -f lavfi -i testsrc=duration=1:size=64x64:rate=5 t.mp4 2>/dev/null; [ -s t.mp4 ] && echo "OK     ffmpeg" || echo "KO     ffmpeg"
convert -size 260x70 xc:white -fill black -pointsize 36 -annotate +10+48 'Hello 123' o.png 2>/dev/null
tesseract o.png - 2>/dev/null | grep -q Hello && echo "OK     OCR tesseract" || echo "KO     OCR"
Rscript -e 'cat(sum(1:10), "\n")' 2>/dev/null | grep -q 55 && echo "OK     R" || echo "KO     R"
cd /; rm -rf "$W"
TOOLEOF
chmod 644 "$APP/app/toolcheck.sh"
runuser -u sandbox -- env PATH="$APP/venv/bin:/usr/local/bin:/usr/bin:/bin" MPLBACKEND=Agg bash "$APP/app/toolcheck.sh" "$PY" > "$ST/toolcheck.txt" 2>&1
head -90 "$ST/toolcheck.txt"

step "11/12 auto-test du serveur (clé temporaire, 4 CPU)"
TMPKEY=$(openssl rand -hex 16)
STMP="$DATA/selftest"; rm -rf "$STMP"; mkdir -p "$STMP"; chown sandbox:sandbox "$STMP"
runuser -u sandbox -- env PATH="$APP/venv/bin:/usr/local/bin:/usr/bin:/bin" VIRTUAL_ENV="$APP/venv" TMPDIR="$STMP" \
  PIP_CONSTRAINT="$APP/constraints.txt" SANDBOX_API_KEY="$TMPKEY" PORT=8081 SANDBOX_HOST=127.0.0.1 MEM_MB="$MEM_MB" \
  SANDBOX_THREADS="$NCPU" SANDBOX_NPROC=4096 SANDBOX_NOFILE=4096 SANDBOX_PIP_USER=0 \
  SANDBOX_PASSTHRU=VIRTUAL_ENV,PIP_CONSTRAINT,PIP_NO_INPUT MAX_TIMEOUT=300 \
  bash -c 'echo $$ > "$TMPDIR/server.pid"; exec "$0" "$1"' "$PY" "$APP/app/sandbox_server.py" > /tmp/selftest_server.log 2>&1 &
sleep 10
SANDBOX_URL=http://127.0.0.1:8081 SANDBOX_API_KEY="$TMPKEY" MEM_TEST_GB=$((MEM_MB / 1024 + 8)) \
  timeout 900 "$PY" "$APP/app/test_sandbox.py" > "$ST/selftest.txt" 2>&1
kill "$(cat "$STMP/server.pid" 2>/dev/null)" 2>/dev/null
sleep 1; pkill -u sandbox -f "$STMP" 2>/dev/null
rm -rf "$STMP"; unset TMPKEY
tail -14 "$ST/selftest.txt"

step "12/12 terminé"
FA=$(grep -c . "$ST/failed_apt.txt"); FP=$(grep -c . "$ST/failed_python.txt")
{
  echo "{\"host\": \"${HOSTNAME_PUB}\", \"cpus\": $NCPU, \"mem_mb_per_kernel\": $MEM_MB,"
  echo " \"apt_failures\": $FA, \"python_failures\": $FP,"
  echo " \"selftest\": \"$(grep 'RÉSULTAT' "$ST/selftest.txt" | tail -1 | sed 's/"//g')\","
  echo " \"finished\": \"$(date -u +%FT%TZ)\"}"
} > "$ST/summary.json"
chmod -R a+rX "$ST"
echo "READY $(date -u +%FT%TZ)" > "$ST/state.txt"
echo "Installation terminée. Clé API: $KEY_ENV_NOTE"
