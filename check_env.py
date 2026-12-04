#!/usr/bin/env python3
"""Affiche ce qui est réellement disponible dans l'image (modules Python et outils système)."""
import importlib
import shutil

MODULES = """numpy pandas scipy statsmodels sklearn matplotlib seaborn plotly sympy networkx numba pyarrow duckdb
sqlalchemy openpyxl xlsxwriter docx pptx reportlab pypdf pdfplumber fitz PIL cv2 skimage requests httpx bs4 lxml
talib pandas_ta pandas_ta_classic ta finta mplfinance backtesting backtrader vectorbt quantstats empyrical pyfolio
riskfolio pypfopt skfolio cvxpy arch QuantLib optuna hyperopt skopt pmdarima hmmlearn sktime statsforecast prophet
tsfresh stumpy ruptures tslearn yfinance ccxt oandapyV20 fredapi alpha_vantage binance ib_insync alpaca polygon
xgboost lightgbm catboost onnxruntime shap imblearn polars torch bokeh altair markitdown pytesseract pdf2image
camelot nltk textblob pytest""".split()
TOOLS = "git curl wget jq ffmpeg pandoc soffice tesseract pdftotext gs convert xelatex pdflatex node npm sqlite3 dot gcc make 7z unzip zip".split()

ok, ko = [], []
for m in MODULES:
    try:
        importlib.import_module(m)
        ok.append(m)
    except Exception as e:  # noqa: BLE001
        ko.append(f"{m} ({type(e).__name__})")
print(f"Python OK ({len(ok)}):", " ".join(ok))
print(f"Python ABSENT ({len(ko)}):", " ".join(ko) or "aucun")
print("Outils OK:", " ".join(t for t in TOOLS if shutil.which(t)))
print("Outils ABSENTS:", " ".join(t for t in TOOLS if not shutil.which(t)) or "aucun")
