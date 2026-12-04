# Bac à sable "interpréteur de code" pour l'IA de trading (OVH AI Deploy, CPU).
FROM python:3.12-slim-bookworm

ENV DEBIAN_FRONTEND=noninteractive \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PYTHONUNBUFFERED=1 \
    LANG=C.UTF-8 LC_ALL=C.UTF-8

# Outils système (équivalent de l'interpréteur de Claude : médias, documents, OCR, LaTeX, Node...)
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential git curl wget ca-certificates jq unzip zip p7zip-full file less nano procps tree \
      sqlite3 graphviz ghostscript poppler-utils imagemagick \
      tesseract-ocr tesseract-ocr-eng tesseract-ocr-fra \
      ffmpeg pandoc \
      libreoffice-writer libreoffice-calc libreoffice-impress \
      texlive-latex-base texlive-latex-recommended texlive-fonts-recommended texlive-xetex lmodern \
      fonts-dejavu fonts-liberation fonts-noto-core \
      nodejs npm \
      libgl1 libglib2.0-0 libxml2-dev libxslt1-dev libffi-dev libssl-dev libpq-dev \
    && rm -rf /var/lib/apt/lists/*

RUN pip install --upgrade pip setuptools wheel

# 1) Bibliothèques indispensables (échec = construction arrêtée)
COPY requirements-core.txt /tmp/requirements-core.txt
RUN pip install -r /tmp/requirements-core.txt

# Verrou : les paquets supplémentaires ne peuvent pas changer ces versions de base
RUN pip freeze | grep -iE '^(numpy|pandas|scipy|matplotlib|numba|llvmlite|statsmodels|scikit-learn|pyarrow)==' > /tmp/constraints.txt \
 && cat /tmp/constraints.txt
ENV PIP_CONSTRAINT=/tmp/constraints.txt

# 2) PyTorch version CPU (au mieux)
RUN pip install torch --index-url https://download.pytorch.org/whl/cpu || echo "torch" >> /opt/failed_packages.txt

# 3) Bibliothèques supplémentaires, une par une : un paquet cassé ne bloque pas les autres
COPY requirements-extra.txt /tmp/requirements-extra.txt
RUN bash -c 'grep -vE "^\s*(#|$)" /tmp/requirements-extra.txt | while read -r p; do \
      pip install "$p" > /tmp/pip_one.log 2>&1 || { echo "$p" >> /opt/failed_packages.txt; tail -2 /tmp/pip_one.log; }; \
    done; touch /opt/failed_packages.txt; echo "=== paquets en échec ==="; cat /opt/failed_packages.txt'

# Réglages : cache matplotlib/numba, données NLTK légères, rapport des paquets installés
RUN python -c "import nltk; [nltk.download(x, quiet=True, download_dir='/usr/share/nltk_data') for x in ('punkt','stopwords','vader_lexicon')]" || true \
 && pip freeze > /opt/installed_packages.txt

COPY sandbox_server.py /opt/sandbox/server.py
COPY check_env.py /opt/sandbox/check_env.py
COPY test_sandbox.py /opt/sandbox/test_sandbox.py

# Utilisateur non-root (OVH AI Deploy lance de toute façon avec l'UID 42420)
RUN useradd -m -u 42420 ovh && mkdir -p /workspace /tmp/userbase && chmod 1777 /tmp && chown -R 42420 /workspace
USER 42420
WORKDIR /workspace
ENV PORT=8080
ENV PIP_CONSTRAINT=
EXPOSE 8080
CMD ["python", "/opt/sandbox/server.py"]
