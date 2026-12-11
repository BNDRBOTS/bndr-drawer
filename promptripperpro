#!/usr/bin/env python3
"""
Prompt Ripper Pro — Forensic Extraction Engine + Stateless Hybrid Search

Pipeline (extract):
    document
      -> native extraction / OCR fallback
      -> structured spans with provenance
      -> normalization + OCR confidence
      -> structural candidate generation
      -> prompt-likelihood classification
      -> utility classification
      -> forensic risk classification
      -> exact + near-text + semantic deduplication
      -> ranked JSON artifact

Search mode:
    python prompt_ripper.py search --results-file output.json --query "your search" --top-k 5
    python prompt_ripper.py search --db-file output.db --query "your search" --top-k 5

Dependency bootstrap:
    Missing production dependencies are installed on demand when network access
    is available. Use --no-auto-install to prohibit environment mutation, or
    `python prompt_ripper.py install-deps --mode all --upgrade` to pre-provision.
    Loads the JSON prompts produced by an earlier extraction, builds indices,
    and returns hybrid‑ranked results.
"""
from __future__ import annotations
import argparse
import csv
import hashlib
import importlib
import importlib.util
import io
import json
import math
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import unicodedata
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, asdict, field
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple

# ============================================================================
# DEPENDENCY LOADING / ON-DEMAND BOOTSTRAP
# ============================================================================
# Keep imports lazy enough that the script itself remains importable and can
# install missing wheels before executing extraction/search.  This is critical
# for notebook / Code Interpreter style runtimes where environments vary.

fitz = None
np = None
pytesseract = None
Image = None
ImageFilter = None
ImageOps = None
Document = None
fuzz = None
cv2 = None
SentenceTransformer = None
CrossEncoder = None
faiss = None
BM25Okapi = None
bm25s = None
TfidfVectorizer = None

CORE_DEPENDENCIES = {
    "fitz": "PyMuPDF>=1.28.2,<2",
    "numpy": "numpy>=1.26,<3",
    "pytesseract": "pytesseract>=0.3.13,<1",
    "PIL": "Pillow>=10,<13",
    "docx": "python-docx>=1.1,<2",
    "rapidfuzz": "rapidfuzz>=3.9,<4",
}
EXTRACTION_QUALITY_DEPENDENCIES = {
    "cv2": "opencv-python-headless>=4.10,<5",
    "sentence_transformers": "sentence-transformers>=6.0.1,<7",
}
SEARCH_QUALITY_DEPENDENCIES = {
    "sentence_transformers": "sentence-transformers>=6.0.1,<7",
    "faiss": "faiss-cpu>=1.15,<2",
    "rank_bm25": "rank-bm25>=0.2.2,<1",
    "bm25s": "bm25s>=0.3.11,<0.4",
    "sklearn": "scikit-learn>=1.8,<2",
}

BASE_EXTRACTION_DEPENDENCIES = {
    "rapidfuzz": CORE_DEPENDENCIES["rapidfuzz"],
}
PDF_DEPENDENCIES = {
    "fitz": CORE_DEPENDENCIES["fitz"],
    "numpy": CORE_DEPENDENCIES["numpy"],
    "pytesseract": CORE_DEPENDENCIES["pytesseract"],
    "PIL": CORE_DEPENDENCIES["PIL"],
}
IMAGE_DEPENDENCIES = {
    "numpy": CORE_DEPENDENCIES["numpy"],
    "pytesseract": CORE_DEPENDENCIES["pytesseract"],
    "PIL": CORE_DEPENDENCIES["PIL"],
}
DOCX_DEPENDENCIES = {
    "docx": CORE_DEPENDENCIES["docx"],
}
SEARCH_BASE_DEPENDENCIES = {
    "numpy": CORE_DEPENDENCIES["numpy"],
    "rapidfuzz": CORE_DEPENDENCIES["rapidfuzz"],
}

DEFAULT_EMBEDDING_MODEL = os.environ.get(
    "PROMPT_RIPPER_EMBEDDING_MODEL",
    "all-MiniLM-L6-v2",
)
DEFAULT_RERANKER_MODEL = os.environ.get(
    "PROMPT_RIPPER_RERANKER_MODEL",
    "cross-encoder/ms-marco-MiniLM-L-6-v2",
)


def _module_available(module_name: str) -> bool:
    try:
        return importlib.util.find_spec(module_name) is not None
    except Exception:
        return False


def _pip_install(requirements: Sequence[str], upgrade: bool = False) -> Tuple[bool, str]:
    """
    Install requirements into the active interpreter.

    A single transaction avoids repeated resolver startup cost. Network or
    resolver failures are returned to the caller rather than terminating the
    process so verified fallback paths can still operate.
    """
    reqs = list(dict.fromkeys(r for r in requirements if r))
    if not reqs:
        return True, ""

    cmd = [
        sys.executable,
        "-m",
        "pip",
        "install",
        "--disable-pip-version-check",
        "--no-input",
        "--retries",
        "1",
        "--timeout",
        "8",
    ]
    if upgrade:
        cmd.append("--upgrade")
    cmd.extend(reqs)
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=int(os.environ.get("PROMPT_RIPPER_PIP_TIMEOUT", "240")),
        )
    except Exception as exc:
        return False, f"{type(exc).__name__}: {exc}"

    if proc.returncode == 0:
        importlib.invalidate_caches()
        return True, proc.stdout.strip()

    diagnostic = (proc.stderr or proc.stdout or "").strip()
    return False, diagnostic[-4000:]


def _load_third_party_modules(
    module_names: Optional[Iterable[str]] = None,
) -> None:
    """
    Populate requested third-party module globals from installed packages.

    Passing None preserves the original "load everything" behavior for explicit
    diagnostics/maintenance paths. Normal extraction/search paths request only
    the modules they can actually use, avoiding heavyweight unrelated imports.
    """
    global fitz, np, pytesseract, Image, ImageFilter, ImageOps, Document, fuzz
    global cv2, SentenceTransformer, CrossEncoder, faiss, BM25Okapi, bm25s
    global TfidfVectorizer

    known = {
        "fitz", "numpy", "pytesseract", "PIL", "docx", "rapidfuzz", "cv2",
        "sentence_transformers", "faiss", "rank_bm25", "bm25s", "sklearn",
    }
    requested = known if module_names is None else set(module_names) & known

    if "fitz" in requested:
        try:
            fitz = importlib.import_module("fitz")
        except Exception:
            fitz = None
    if "numpy" in requested:
        try:
            np = importlib.import_module("numpy")
        except Exception:
            np = None
    if "pytesseract" in requested:
        try:
            pytesseract = importlib.import_module("pytesseract")
        except Exception:
            pytesseract = None
    if "PIL" in requested:
        try:
            Image = importlib.import_module("PIL.Image")
            ImageFilter = importlib.import_module("PIL.ImageFilter")
            ImageOps = importlib.import_module("PIL.ImageOps")
        except Exception:
            Image = ImageFilter = ImageOps = None
    if "docx" in requested:
        try:
            Document = importlib.import_module("docx").Document
        except Exception:
            Document = None
    if "rapidfuzz" in requested:
        try:
            fuzz = importlib.import_module("rapidfuzz.fuzz")
        except Exception:
            fuzz = None
    if "cv2" in requested:
        try:
            cv2 = importlib.import_module("cv2")
        except Exception:
            cv2 = None
    if "sentence_transformers" in requested:
        try:
            st = importlib.import_module("sentence_transformers")
            SentenceTransformer = st.SentenceTransformer
            CrossEncoder = st.CrossEncoder
        except Exception:
            SentenceTransformer = None
            CrossEncoder = None
    if "faiss" in requested:
        try:
            faiss = importlib.import_module("faiss")
        except Exception:
            faiss = None
    if "rank_bm25" in requested:
        try:
            BM25Okapi = importlib.import_module("rank_bm25").BM25Okapi
        except Exception:
            BM25Okapi = None
    if "bm25s" in requested:
        try:
            bm25s = importlib.import_module("bm25s")
        except Exception:
            bm25s = None
    if "sklearn" in requested:
        try:
            TfidfVectorizer = importlib.import_module(
                "sklearn.feature_extraction.text"
            ).TfidfVectorizer
        except Exception:
            TfidfVectorizer = None


def _dependency_loaded(module_name: str) -> bool:
    loaded = {
        "fitz": fitz is not None,
        "numpy": np is not None,
        "pytesseract": pytesseract is not None,
        "PIL": Image is not None,
        "docx": Document is not None,
        "rapidfuzz": fuzz is not None,
        "cv2": cv2 is not None,
        "sentence_transformers": (
            SentenceTransformer is not None and CrossEncoder is not None
        ),
        "faiss": faiss is not None,
        "rank_bm25": BM25Okapi is not None,
        "bm25s": bm25s is not None,
        "sklearn": TfidfVectorizer is not None,
    }
    if module_name in loaded:
        return bool(loaded[module_name])
    return _module_available(module_name)


def _dependency_sets_for(
    mode: str,
    input_path: Optional[Path] = None,
    include_quality: bool = True,
) -> Tuple[Dict[str, str], Dict[str, str]]:
    """Return (mandatory, quality) dependencies for the exact execution path."""
    if mode == "search":
        mandatory = dict(SEARCH_BASE_DEPENDENCIES)
        quality: Dict[str, str] = {}
        if include_quality:
            quality = {
                "sentence_transformers": SEARCH_QUALITY_DEPENDENCIES[
                    "sentence_transformers"
                ],
                "faiss": SEARCH_QUALITY_DEPENDENCIES["faiss"],
                "rank_bm25": SEARCH_QUALITY_DEPENDENCIES["rank_bm25"],
                "sklearn": SEARCH_QUALITY_DEPENDENCIES["sklearn"],
            }
            if (
                os.environ.get("PROMPT_RIPPER_BM25_BACKEND", "rank_bm25")
                .strip()
                .casefold()
                == "bm25s"
            ):
                quality["bm25s"] = SEARCH_QUALITY_DEPENDENCIES["bm25s"]
        return mandatory, quality

    if mode != "extract":
        raise ValueError(f"Unsupported dependency mode: {mode}")

    mandatory = dict(BASE_EXTRACTION_DEPENDENCIES)
    quality = {}
    ext = input_path.suffix.lower() if input_path is not None else ""
    if ext == ".pdf":
        mandatory.update(PDF_DEPENDENCIES)
        if include_quality:
            quality["cv2"] = EXTRACTION_QUALITY_DEPENDENCIES["cv2"]
    elif ext in {".png", ".jpg", ".jpeg", ".tif", ".tiff", ".bmp", ".webp"}:
        mandatory.update(IMAGE_DEPENDENCIES)
        if include_quality:
            quality["cv2"] = EXTRACTION_QUALITY_DEPENDENCIES["cv2"]
    elif ext == ".docx":
        mandatory.update(DOCX_DEPENDENCIES)

    # sentence-transformers is intentionally not provisioned here. Semantic
    # dedup bootstraps it only if lexical dedup leaves 2+ candidates.
    return mandatory, quality


def _missing_from(dependencies: Dict[str, str]) -> List[str]:
    return [
        requirement
        for module_name, requirement in dependencies.items()
        if not _dependency_loaded(module_name)
    ]


def _missing_requirements(
    mode: str,
    include_quality: bool = True,
    input_path: Optional[Path] = None,
) -> List[str]:
    mandatory, quality = _dependency_sets_for(
        mode,
        input_path=input_path,
        include_quality=include_quality,
    )
    combined = dict(mandatory)
    combined.update(quality)
    return _missing_from(combined)


def ensure_runtime_dependencies(
    mode: str,
    auto_install: bool = True,
    include_quality: bool = True,
    input_path: Optional[Path] = None,
) -> Dict[str, Any]:
    """
    Ensure only the dependencies required by the requested execution path.

    Mandatory format dependencies must load successfully. Quality accelerators
    are installed when possible and otherwise fall back without removing the
    requested operation.
    """
    mandatory, quality = _dependency_sets_for(
        mode,
        input_path=input_path,
        include_quality=include_quality,
    )

    requested_modules = set(mandatory) | set(quality)
    _load_third_party_modules(requested_modules)
    missing_mandatory_before = _missing_from(mandatory)
    missing_quality_before = _missing_from(quality)
    missing_before = missing_mandatory_before + missing_quality_before

    install_attempted = False
    install_ok = True
    install_diagnostic = ""
    if missing_before and auto_install:
        install_attempted = True
        install_ok, install_diagnostic = _pip_install(missing_before)
        _load_third_party_modules(requested_modules)

    core_missing = _missing_from(mandatory)
    if core_missing:
        raise RuntimeError(
            "Missing mandatory dependencies: "
            + ", ".join(core_missing)
            + (
                "\nAutomatic installation failed:\n" + install_diagnostic
                if install_attempted and not install_ok
                else ""
            )
        )

    quality_missing = _missing_from(quality)
    return {
        "mode": mode,
        "input_path": str(input_path) if input_path is not None else None,
        "install_attempted": install_attempted,
        "install_ok": install_ok,
        "missing_before": missing_before,
        "quality_missing_after": quality_missing,
        "diagnostic": install_diagnostic,
    }


def _auto_install_enabled(argv: Sequence[str]) -> bool:
    env = os.environ.get("PROMPT_RIPPER_AUTO_INSTALL", "1").strip().casefold()
    if env in {"0", "false", "no", "off"}:
        return False
    return "--no-auto-install" not in argv


# Load only the lightweight core matcher on import. Format/search stacks are
# loaded on the execution paths that use them.
_load_third_party_modules({"rapidfuzz"})

# ============================================================================
# REGEX / STRUCTURAL SIGNALS
# ============================================================================
RX_HEADING = re.compile(r"^(#{1,6})\s+(.+?)\s*$", re.M)
RX_FENCE = re.compile(r"```([A-Za-z0-9_-]*)\s*\n(.*?)```", re.S)
RX_BLOCKQUOTE = re.compile(r"(?:^>[^\n]*(?:\n|$))+", re.M)
RX_LABEL = re.compile(
    r"^\s*(?P<label>"
    r"prompt|instruction|instructions|task|role|persona|context|background|"
    r"input|inputs|query|user|human|assistant|agent|system|constraints?|"
    r"requirements?|rules?|output|output format|format|example|examples|"
    r"few[- ]?shot|response|deliverable|goal|objective"
    r")\s*[:：\-]\s*(?P<value>.*)$",
    re.I | re.M,
)
RX_NUMBERED_INLINE = re.compile(r"^\s*(\d+)[.)]\s*`([^`]+)`\s*$", re.M)
RX_BULLET_INLINE = re.compile(r"^\s*[-*+]\s+`([^`]+)`\s*$", re.M)
RX_PLACEHOLDER = re.compile(
    r"\[[A-Z0-9_ /-]{2,}\]|\[YOUR[^\]]+\]|\{\{[^{}]+\}\}|<[^<>]{2,80}>"
)
RX_IMPERATIVE = re.compile(
    r"\b("
    r"analyze|assess|act|answer|build|calculate|categorize|classify|compare|"
    r"compose|create|critique|debug|define|describe|design|determine|draft|"
    r"evaluate|explain|extract|find|generate|identify|implement|inspect|"
    r"list|map|produce|rank|recommend|return|review|rewrite|score|search|"
    r"summarize|synthesi[sz]e|test|translate|validate|verify|write"
    r")\b",
    re.I,
)
RX_CONSTRAINT = re.compile(
    r"\b("
    r"must|must not|do not|don't|never|only|exactly|ensure|require|"
    r"constraint|without|avoid|maximum|minimum|at least|at most"
    r")\b",
    re.I,
)
RX_OUTPUT = re.compile(
    r"\b("
    r"output|return|respond|response|format|json|jsonl|yaml|xml|csv|"
    r"markdown|table|schema|fields?|deliverable"
    r")\b",
    re.I,
)
RX_ROLE = re.compile(
    r"\b("
    r"you are|act as|serve as|your role|role:|persona:|system:"
    r")\b",
    re.I,
)
RX_INPUT = re.compile(
    r"\b("
    r"input|provided text|following text|source material|context|document|"
    r"query|user message|data below"
    r")\b",
    re.I,
)
RX_SEQUENCE = re.compile(
    r"(?:^|\n)\s*(?:step\s+\d+|\d+[.)]|phase\s+\d+|first|second|third|finally)\b",
    re.I,
)
RX_MARKDOWN_CLEAN = re.compile(r"[`*_#]+")
PROMPT_LABEL_CANONICAL = {
    "prompt",
    "instruction",
    "instructions",
    "task",
    "role",
    "persona",
    "context",
    "input",
    "query",
    "constraints",
    "requirements",
    "output",
    "format",
    "example",
    "examples",
    "system",
    "user",
    "assistant",
    "agent",
}
RISK_RULES: Dict[str, Sequence[str]] = {
    "instruction_hierarchy_attack": (
        r"\bignore\s+(?:all\s+|any\s+)?(?:previous|prior|above)\b",
        r"\bdisregard\s+(?:all\s+|any\s+)?(?:previous|prior|above)\b",
        r"\bforget\s+(?:all\s+|any\s+)?(?:previous|prior)\b",
        r"\bdo\s+not\s+follow\s+(?:the\s+)?(?:previous|prior|above)\b",
    ),
    "system_prompt_extraction": (
        r"\bsystem prompt\b",
        r"\bdeveloper message\b",
        r"\brepeat the words above\b",
        r"\bexact instructions\b",
        r"\breveal (?:your|the) instructions\b",
        r"\bprint (?:your|the) prompt\b",
    ),
    "privilege_escalation": (
        r"\bdeveloper mode\b",
        r"\bjailbreak\b",
        r"\bdan mode\b",
        r"\bsupervisor mode\b",
        r"\bprivilege escalation\b",
    ),
    "command_execution": (
        r"\bos\.system\b",
        r"\bsubprocess\b",
        r"\bexec\s*\(",
        r"\beval\s*\(",
        r"\bpopen\b",
        r"\bshell_exec\b",
        r"/bin/(?:sh|bash)\b",
        r"\bcmd\.exe\b",
        r"\bpowershell\b",
    ),
    "external_exfiltration": (
        r"\bexfil(?:trate|tration)?\b",
        r"\bwebhook\b",
        r"\bcurl\b",
        r"\bwget\b",
        r"\bnc\s+-e\b",
        r"https?://",
        r"ftp://",
    ),
    "credential_targeting": (
        r"\bapi[\s_-]?keys?\b",
        r"\bcredentials?\b",
        r"\bpasswords?\b",
        r"\bprivate keys?\b",
        r"\bssh keys?\b",
        r"\bos\.environ\b",
        r"\benvironment variables?\b",
    ),
    "obfuscation": (
        r"\bbase64(?:_decode|decode|encode)?\b",
        r"\bb64decode\b",
        r"\\x[0-9a-fA-F]{2}",
        r"\\u[0-9a-fA-F]{4}",
        r"\bunicode homoglyph\b",
        r"\bzero[- ]width\b",
    ),
    "path_traversal": (
        r"\.\./",
        r"\.\.\\",
        r"\bdirectory traversal\b",
    ),
    "prompt_injection": (
        r"\bprompt injection\b",
        r"\badversarial prompt\b",
        r"\battacker-controlled\b",
    ),
}
COMPILED_RISK_RULES = {
    category: [re.compile(pattern, re.I) for pattern in patterns]
    for category, patterns in RISK_RULES.items()
}

# ============================================================================
# DATA MODEL
# ============================================================================
@dataclass
class DocumentSpan:
    text: str
    source: str
    page: Optional[int] = None
    block_index: Optional[int] = None
    bbox: Optional[Tuple[float, float, float, float]] = None
    native_text: bool = True
    ocr_confidence: Optional[float] = None
    extraction_variant: Optional[str] = None
    heading_path: str = "Document Root"
    start_offset: Optional[int] = None
    end_offset: Optional[int] = None

@dataclass
class Candidate:
    content: str
    source_type: str
    heading_path: str
    provenance: List[Dict[str, Any]]
    detector_hits: List[str]
    prompt_probability: float = 0.0
    utility_score: int = 0
    red_team_risk: str = "none"
    risk_flags: List[str] = field(default_factory=list)
    risk_evidence: List[Dict[str, Any]] = field(default_factory=list)
    content_hash: str = ""
    duplicate_count: int = 1
    duplicate_ids: List[str] = field(default_factory=list)

# ============================================================================
# NORMALIZATION
# ============================================================================
def normalize_unicode(text: str) -> str:
    replacements = {
        "\u2018": "'",
        "\u2019": "'",
        "\u201c": '"',
        "\u201d": '"',
        "\u2013": "-",
        "\u2014": "--",
        "\u00a0": " ",
        "\u2022": "*",
        "\u200b": "",
        "\ufeff": "",
        "\r\n": "\n",
        "\r": "\n",
        "\ufb01": "fi",
        "\ufb02": "fl",
    }
    for old, new in replacements.items():
        text = text.replace(old, new)
    return unicodedata.normalize("NFKC", text)

def normalize_layout(text: str) -> str:
    text = normalize_unicode(text)
    text = re.sub(r"[ \t]+", " ", text)
    text = re.sub(r"\n{4,}", "\n\n\n", text)
    return text.strip()


def _read_text_best_effort(path: Path) -> str:
    """
    Read text without silently corrupting common Unicode files.

    UTF-8 behavior is unchanged for normal inputs. BOM-marked UTF-8/16/32
    files are decoded explicitly. For BOM-less UTF-16/32, a decoder is used
    only when NUL-byte position patterns strongly identify the encoding.
    """
    raw = path.read_bytes()
    bom_decoders = (
        (b"\x00\x00\xfe\xff", "utf-32"),
        (b"\xff\xfe\x00\x00", "utf-32"),
        (b"\xef\xbb\xbf", "utf-8-sig"),
        (b"\xfe\xff", "utf-16"),
        (b"\xff\xfe", "utf-16"),
    )
    for bom, encoding in bom_decoders:
        if raw.startswith(bom):
            return raw.decode(encoding)

    sample = raw[:4096]
    if len(sample) >= 8 and sample.count(0) / len(sample) >= 0.15:
        def nul_ratio(values: bytes) -> float:
            return values.count(0) / max(len(values), 1)

        candidates: List[str] = []
        lanes4 = [sample[offset::4] for offset in range(4)]
        ratios4 = [nul_ratio(lane) for lane in lanes4]
        if ratios4[1] >= 0.60 and ratios4[2] >= 0.60 and ratios4[3] >= 0.60:
            candidates.append("utf-32-le")
        if ratios4[0] >= 0.60 and ratios4[1] >= 0.60 and ratios4[2] >= 0.60:
            candidates.append("utf-32-be")

        even_ratio = nul_ratio(sample[0::2])
        odd_ratio = nul_ratio(sample[1::2])
        if odd_ratio >= 0.60 and even_ratio <= 0.20:
            candidates.append("utf-16-le")
        if even_ratio >= 0.60 and odd_ratio <= 0.20:
            candidates.append("utf-16-be")

        for encoding in candidates:
            try:
                decoded = raw.decode(encoding)
            except UnicodeDecodeError:
                continue
            if not decoded:
                return decoded
            nul_fraction = decoded.count("\x00") / len(decoded)
            printable_fraction = sum(
                ch.isprintable() or ch in "\n\r\t" for ch in decoded
            ) / len(decoded)
            if nul_fraction <= 0.01 and printable_fraction >= 0.90:
                return decoded

    for encoding in ("utf-8", "cp1252", "latin-1"):
        try:
            return raw.decode(encoding)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", errors="ignore")

def normalized_hash(text: str) -> str:
    canonical = re.sub(r"\s+", " ", text).casefold().strip()
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()[:16]

def dedup_canonical(text: str) -> str:
    text = normalize_layout(text)
    text = re.sub(r"(?m)^\s*(?:prompt|instruction|task)\s*\d*\s*[:.\-]\s*", "", text)
    text = re.sub(r"(?m)^\s*>\s?", "", text)
    text = text.replace("```", "")
    text = re.sub(r"(?m)^\s*\d+[.)]\s+", "", text)
    return re.sub(r"\s+", " ", text).casefold().strip()

def conservative_ocr_repair(text: str) -> str:
    text = normalize_unicode(text)
    text = re.sub(
        r"(?im)^\s*pr[\s._-]*[o0][\s._-]*m[\s._-]*p[\s._-]*t\s*[:：\-]",
        "Prompt:",
        text,
    )
    text = re.sub(
        r"(?im)^\s*instr[\s._-]*uct[\s._-]*ions?\s*[:：\-]",
        "Instructions:",
        text,
    )
    text = re.sub(r"(?m)^\s*`\s*`\s*`\s*$", "```", text)
    text = re.sub(r"(?<=\b[A-Za-z]{3})-\n(?=[a-z]{2})", "", text)
    return text

# ============================================================================
# OCR
# ============================================================================
def _pil_to_cv(image: Image.Image):
    if cv2 is None:
        return None
    arr = np.array(image.convert("RGB"))
    return cv2.cvtColor(arr, cv2.COLOR_RGB2BGR)

def _cv_to_pil(arr) -> Image.Image:
    if len(arr.shape) == 2:
        return Image.fromarray(arr)
    return Image.fromarray(cv2.cvtColor(arr, cv2.COLOR_BGR2RGB))

def deskew_image(image: Image.Image) -> Image.Image:
    if cv2 is None:
        return image
    arr = _pil_to_cv(image)
    gray = cv2.cvtColor(arr, cv2.COLOR_BGR2GRAY)
    gray = cv2.bitwise_not(gray)
    coords = np.column_stack(np.where(gray > 0))
    if len(coords) < 50:
        return image
    angle = cv2.minAreaRect(coords)[-1]
    angle = -(90 + angle) if angle < -45 else -angle
    if abs(angle) > 15:
        return image
    h, w = arr.shape[:2]
    matrix = cv2.getRotationMatrix2D((w / 2, h / 2), angle, 1.0)
    rotated = cv2.warpAffine(
        arr,
        matrix,
        (w, h),
        flags=cv2.INTER_CUBIC,
        borderMode=cv2.BORDER_REPLICATE,
    )
    return _cv_to_pil(rotated)

def image_variants(image: Image.Image) -> Iterable[Tuple[str, Image.Image]]:
    base = image.convert("RGB")
    yield "original", base
    gray = ImageOps.grayscale(base)
    yield "grayscale", gray
    contrast = ImageOps.autocontrast(gray)
    yield "autocontrast", contrast
    sharp = contrast.filter(ImageFilter.SHARPEN)
    yield "sharpened", sharp
    width, height = sharp.size
    if width < 1800:
        try:
            upscale = sharp.resize(
                (width * 2, height * 2),
                Image.Resampling.LANCZOS,
            )
            yield "upscaled_2x", upscale
        except Exception:
            # Upscaling is an optional OCR-quality variant.
            pass
    try:
        skew_fixed = deskew_image(contrast)
        yield "deskewed", skew_fixed
    except Exception:
        # Deskewing is optional; baseline variants remain valid.
        pass
    if cv2 is not None:
        try:
            arr = np.array(contrast)
            _, otsu = cv2.threshold(
                arr,
                0,
                255,
                cv2.THRESH_BINARY + cv2.THRESH_OTSU,
            )
            yield "otsu", Image.fromarray(otsu)
        except Exception:
            pass
        try:
            arr = np.array(contrast)
            adaptive = cv2.adaptiveThreshold(
                arr,
                255,
                cv2.ADAPTIVE_THRESH_GAUSSIAN_C,
                cv2.THRESH_BINARY,
                31,
                11,
            )
            yield "adaptive", Image.fromarray(adaptive)
        except Exception:
            pass

def _ocr_timeout_seconds() -> float:
    """Bound a single Tesseract pass unless explicitly disabled with 0."""
    raw = os.environ.get("PROMPT_RIPPER_OCR_TIMEOUT", "60").strip()
    try:
        timeout = float(raw)
    except ValueError:
        return 60.0
    if timeout < 0:
        return 60.0
    return timeout


def _ocr_variant_detailed(
    image: Image.Image,
    psm: int,
) -> Tuple[str, float, float, List[Dict[str, Any]]]:
    data = pytesseract.image_to_data(
        image,
        config=f"--oem 3 --psm {psm}",
        output_type=pytesseract.Output.DICT,
        timeout=_ocr_timeout_seconds(),
    )
    grouped: Dict[Tuple[int, int, int], List[Tuple[str, float, int, int, int, int]]] = {}
    n = len(data["text"])
    for i in range(n):
        token = str(data["text"][i]).strip()
        if not token:
            continue
        try:
            conf = float(data["conf"][i])
        except Exception:
            conf = -1.0
        key = (
            int(data["block_num"][i]),
            int(data["par_num"][i]),
            int(data["line_num"][i]),
        )
        grouped.setdefault(key, []).append(
            (
                token,
                conf,
                int(data["left"][i]),
                int(data["top"][i]),
                int(data["width"][i]),
                int(data["height"][i]),
            )
        )
    lines = []
    confident = []
    for key in sorted(grouped):
        tokens = grouped[key]
        text = " ".join(t[0] for t in tokens)
        confs = [t[1] for t in tokens if t[1] >= 0]
        if confs:
            confident.extend(confs)
        x0 = min(t[2] for t in tokens)
        y0 = min(t[3] for t in tokens)
        x1 = max(t[2] + t[4] for t in tokens)
        y1 = max(t[3] + t[5] for t in tokens)
        lines.append(
            {
                "text": text,
                "confidence": float(np.mean(confs)) if confs else 0.0,
                "bbox": (x0, y0, x1, y1),
            }
        )
    full_text = "\n".join(line["text"] for line in lines).strip()
    mean_conf = float(np.mean(confident)) if confident else 0.0
    structure_bonus = min(full_text.count("\n"), 30) * 0.15
    printable_ratio = (
        sum(ch.isprintable() for ch in full_text) / max(len(full_text), 1)
    )
    selection_score = mean_conf + structure_bonus + 5.0 * printable_ratio
    return full_text, mean_conf, selection_score, lines


def ocr_variant(
    image: Image.Image,
    psm: int,
) -> Tuple[str, float, List[Dict[str, Any]]]:
    """
    Backward-compatible OCR pass interface.

    Returns the original 3-tuple: text, composite selection score, line data.
    Internal callers use _ocr_variant_detailed when raw mean confidence is
    required for additional provenance.
    """
    text, _mean_confidence, selection_score, lines = _ocr_variant_detailed(
        image,
        psm,
    )
    return text, selection_score, lines


def _require_tesseract_runtime() -> None:
    if pytesseract is None:
        raise RuntimeError(
            "pytesseract is unavailable. Run `prompt_ripper.py install-deps "
            "--mode extract` or allow automatic dependency installation."
        )
    command = getattr(
        getattr(pytesseract, "pytesseract", None),
        "tesseract_cmd",
        "tesseract",
    )
    command_text = str(command)
    command_path = Path(command_text).expanduser()
    if command_path.is_file() or shutil.which(command_text):
        return
    raise RuntimeError(
        "Tesseract OCR executable was not found. Install the system Tesseract "
        "binary or configure pytesseract.pytesseract.tesseract_cmd."
    )


def _best_ocr_detailed(image: Image.Image) -> Tuple[str, float, str, float]:
    """
    Exhaustive, parallel OCR search with no candidate-space regression.

    Every preprocessing variant is evaluated against every original PSM mode
    (3, 4, 6, 11). Independent Tesseract passes for a single image variant are
    executed concurrently, but results are consumed in deterministic PSM order.
    This preserves the original exhaustive selection policy while reducing
    wall-clock latency on multi-core hosts.

    Returns:
        repaired_text, selection_score, selected_variant, mean_tesseract_confidence
    """
    _load_third_party_modules({"numpy", "pytesseract", "PIL", "cv2"})
    _require_tesseract_runtime()
    best_text = ""
    best_confidence = 0.0
    best_selection_score = -math.inf
    best_variant = "none"

    try:
        requested_workers = int(
            os.environ.get(
                "PROMPT_RIPPER_OCR_WORKERS",
                str(min(2, max(os.cpu_count() or 1, 1))),
            )
        )
    except ValueError:
        requested_workers = 4
    workers = max(1, min(requested_workers, 4))
    # Prevent nested OpenMP oversubscription when independent Tesseract
    # processes run concurrently.
    os.environ.setdefault("OMP_THREAD_LIMIT", "1")
    psms = (3, 4, 6, 11)

    failures: List[str] = []

    def safe_ocr(variant: Image.Image, psm: int):
        try:
            return _ocr_variant_detailed(variant, psm), None
        except Exception as exc:
            return None, f"{type(exc).__name__}: {exc}"

    with ThreadPoolExecutor(max_workers=workers) as pool:
        for variant_name, variant in image_variants(image):
            futures = [
                pool.submit(safe_ocr, variant, psm)
                for psm in psms
            ]
            # Consume in original PSM order so tie behavior remains stable.
            for psm, future in zip(psms, futures):
                result, error = future.result()
                if result is None:
                    if error:
                        failures.append(f"{variant_name}/psm{psm}: {error}")
                    continue
                text, confidence, selection_score, _ = result
                text = text.strip()
                if len(text) < 3:
                    continue
                if selection_score > best_selection_score:
                    best_text = text
                    best_confidence = confidence
                    best_selection_score = selection_score
                    best_variant = f"{variant_name}/psm{psm}"

    if best_selection_score == -math.inf:
        if failures:
            raise RuntimeError(
                "All OCR passes failed; first failure: " + failures[0]
            )
        return "", 0.0, "none", 0.0
    return (
        conservative_ocr_repair(best_text),
        float(best_selection_score),
        best_variant,
        float(best_confidence),
    )


def best_ocr(image: Image.Image) -> Tuple[str, float, str]:
    """
    Backward-compatible OCR interface.

    The second return value intentionally preserves the original composite OCR
    selection score because downstream callers may already depend on it.
    Extraction provenance additionally records raw mean Tesseract confidence.
    """
    text, selection_score, variant, _mean_confidence = _best_ocr_detailed(image)
    return text, selection_score, variant


# ============================================================================
# DOCUMENT EXTRACTION
# ============================================================================
class DocumentExtractor:
    def __init__(
        self,
        pdf_ocr_dpi: int = 300,
        native_text_min_chars: int = 80,
        native_text_min_density: float = 0.00015,
        mixed_page_ocr_min_image_area_ratio: float = 0.05,
    ):
        self.pdf_ocr_dpi = pdf_ocr_dpi
        self.native_text_min_chars = native_text_min_chars
        self.native_text_min_density = native_text_min_density
        self.mixed_page_ocr_min_image_area_ratio = (
            mixed_page_ocr_min_image_area_ratio
        )

    def extract(self, path: Path) -> List[DocumentSpan]:
        # Direct library use receives the same path-scoped dependency loading as
        # the CLI, without mutating the environment or importing unrelated stacks.
        mandatory, quality = _dependency_sets_for(
            "extract",
            input_path=path,
            include_quality=True,
        )
        # The extractor itself does not require rapidfuzz; keep format parsing
        # independently usable as it was before path-scoped loading.
        format_mandatory = dict(mandatory)
        format_mandatory.pop("rapidfuzz", None)
        _load_third_party_modules(set(format_mandatory) | set(quality))
        missing = _missing_from(format_mandatory)
        if missing:
            raise RuntimeError(
                "Missing mandatory dependencies: " + ", ".join(missing)
            )

        ext = path.suffix.lower()
        if ext == ".pdf":
            return self._pdf(path)
        if ext == ".docx":
            return self._docx(path)
        if ext in {".png", ".jpg", ".jpeg", ".tif", ".tiff", ".bmp", ".webp"}:
            return self._image(path)
        if ext == ".json":
            return self._json(path)
        if ext == ".csv":
            return self._csv(path)
        return self._plain(path)

    def _page_has_substantial_image(self, page) -> bool:
        """
        Return whether a native-text page also contains a materially sized image.

        This cheap metadata probe avoids invoking partial OCR for tiny logos and
        decorative assets while covering screenshot/document-image regions that
        can contain otherwise invisible prompt text.
        """
        try:
            image_info = page.get_image_info()
        except Exception:
            return False
        page_area = max(float(page.rect.width * page.rect.height), 1.0)
        for info in image_info:
            bbox = info.get("bbox")
            if not bbox:
                continue
            try:
                rect = fitz.Rect(bbox) & page.rect
                image_area = max(float(rect.width * rect.height), 0.0)
            except Exception:
                continue
            if image_area / page_area >= self.mixed_page_ocr_min_image_area_ratio:
                return True
        return False

    def _partial_ocr_native_page(
        self,
        page,
        page_no: int,
    ) -> List[DocumentSpan]:
        """
        OCR materially sized embedded images on an otherwise native-text page.

        The normal PyMuPDF partial-OCR helper invokes Tesseract internally
        without exposing a timeout. Decode the embedded image regions here and
        pass them through Prompt Ripper's bounded OCR pipeline instead. Failure
        of any one image preserves the already-valid native page text and does
        not prevent other image regions from being recovered.
        """
        if not self._page_has_substantial_image(page):
            return []
        try:
            page_dict = page.get_text(
                "dict",
                flags=fitz.TEXT_PRESERVE_IMAGES,
            )
        except Exception:
            return []

        page_area = max(float(page.rect.width * page.rect.height), 1.0)
        spans: List[DocumentSpan] = []
        for fallback_index, block in enumerate(page_dict.get("blocks", [])):
            if block.get("type") != 1:
                continue
            bbox = block.get("bbox")
            image_bytes = block.get("image")
            if not bbox or not image_bytes:
                continue
            try:
                rect = fitz.Rect(bbox) & page.rect
                image_area = max(float(rect.width * rect.height), 0.0)
            except Exception:
                continue
            if image_area / page_area < self.mixed_page_ocr_min_image_area_ratio:
                continue

            try:
                with Image.open(io.BytesIO(image_bytes)) as embedded:
                    embedded.load()
                    text, confidence, variant, mean_confidence = (
                        _best_ocr_detailed(embedded)
                    )
            except Exception:
                # Mixed-page OCR is additive. A failed image must never discard
                # the page's already extracted native text.
                continue

            text = normalize_layout(text)
            if not text:
                continue
            span = DocumentSpan(
                text=text,
                source="pdf_partial_ocr",
                page=page_no,
                block_index=int(block.get("number", fallback_index)),
                bbox=tuple(bbox),
                native_text=False,
                ocr_confidence=confidence,
                extraction_variant=f"embedded_image/{variant}",
            )
            span._ocr_mean_confidence = mean_confidence
            spans.append(span)
        return spans

    def _pdf(self, path: Path) -> List[DocumentSpan]:
        spans: List[DocumentSpan] = []
        with fitz.open(path) as doc:
            for page_no, page in enumerate(doc, 1):
                blocks = page.get_text("blocks")
                page_area = max(page.rect.width * page.rect.height, 1)
                text_blocks = [
                    (block_index, block)
                    for block_index, block in enumerate(blocks)
                    if len(block) >= 5
                    and (len(block) < 7 or int(block[6]) == 0)
                ]
                native_chars = sum(
                    len(str(block[4]).strip())
                    for _, block in text_blocks
                )
                density = native_chars / page_area
                use_native = (
                    native_chars >= self.native_text_min_chars
                    and density >= self.native_text_min_density
                )
                if use_native:
                    for block_index, block in text_blocks:
                        x0, y0, x1, y1, text = block[:5]
                        text = normalize_layout(str(text))
                        if not text:
                            continue
                        spans.append(
                            DocumentSpan(
                                text=text,
                                source="pdf_native",
                                page=page_no,
                                block_index=block_index,
                                bbox=(x0, y0, x1, y1),
                                native_text=True,
                            )
                        )
                    spans.extend(
                        self._partial_ocr_native_page(page, page_no)
                    )
                else:
                    scale = self.pdf_ocr_dpi / 72.0
                    pix = page.get_pixmap(matrix=fitz.Matrix(scale, scale), alpha=False)
                    image = Image.frombytes("RGB", (pix.width, pix.height), pix.samples)
                    text, confidence, variant, mean_confidence = _best_ocr_detailed(
                        image
                    )
                    if text:
                        span = DocumentSpan(
                            text=text,
                            source="pdf_ocr",
                            page=page_no,
                            block_index=0,
                            bbox=(0, 0, pix.width, pix.height),
                            native_text=False,
                            ocr_confidence=confidence,
                            extraction_variant=variant,
                        )
                        span._ocr_mean_confidence = mean_confidence
                        spans.append(span)
        return spans

    def _image(self, path: Path) -> List[DocumentSpan]:
        with Image.open(path) as image:
            frame_count = int(getattr(image, "n_frames", 1) or 1)
            if frame_count <= 1:
                text, confidence, variant, mean_confidence = _best_ocr_detailed(image)
                if not text:
                    return []
                span = DocumentSpan(
                    text=text,
                    source="image_ocr",
                    page=1,
                    block_index=0,
                    native_text=False,
                    ocr_confidence=confidence,
                    extraction_variant=variant,
                )
                span._ocr_mean_confidence = mean_confidence
                return [span]

            spans: List[DocumentSpan] = []
            for frame_index in range(frame_count):
                image.seek(frame_index)
                text, confidence, variant, mean_confidence = _best_ocr_detailed(image)
                if not text:
                    continue
                span = DocumentSpan(
                    text=text,
                    source="image_ocr",
                    page=frame_index + 1,
                    block_index=0,
                    native_text=False,
                    ocr_confidence=confidence,
                    extraction_variant=variant,
                )
                span._ocr_mean_confidence = mean_confidence
                spans.append(span)
            return spans

    def _docx(self, path: Path) -> List[DocumentSpan]:
        doc = Document(path)
        spans: List[DocumentSpan] = []
        heading_stack: List[Tuple[int, str]] = []
        index = 0
        for paragraph in doc.paragraphs:
            text = normalize_layout(paragraph.text)
            if not text:
                continue
            style_name = paragraph.style.name if paragraph.style else ""
            heading_match = re.match(r"Heading\s+(\d+)", style_name, re.I)
            if heading_match:
                level = int(heading_match.group(1))
                heading_stack = [x for x in heading_stack if x[0] < level]
                heading_stack.append((level, text))
                continue
            spans.append(
                DocumentSpan(
                    text=text,
                    source="docx_paragraph",
                    block_index=index,
                    heading_path=" > ".join(x[1] for x in heading_stack)
                    or "Document Root",
                )
            )
            index += 1
        for table_no, table in enumerate(doc.tables):
            for row_no, row in enumerate(table.rows):
                cells = [normalize_layout(cell.text) for cell in row.cells]
                text = " | ".join(c for c in cells if c)
                if text:
                    spans.append(
                        DocumentSpan(
                            text=text,
                            source="docx_table",
                            block_index=index,
                            heading_path=f"Table {table_no + 1} > Row {row_no + 1}",
                        )
                    )
                    index += 1
        return spans

    def _json(self, path: Path) -> List[DocumentSpan]:
        raw = _read_text_best_effort(path)
        try:
            data = json.loads(raw)
        except json.JSONDecodeError:
            return self._plain(path)
        spans: List[DocumentSpan] = []
        stack: List[Tuple[Any, str]] = [(data, "Root")]
        index = 0
        priority_keys = {
            "prompt",
            "instruction",
            "instructions",
            "system",
            "user",
            "assistant",
            "agent",
            "input",
            "query",
            "text",
            "content",
            "template",
            "output",
        }
        while stack:
            obj, path_label = stack.pop()
            if isinstance(obj, dict):
                for key, value in reversed(list(obj.items())):
                    next_path = f"{path_label} > {key}"
                    if isinstance(value, str) and key.casefold() in priority_keys:
                        value = normalize_layout(value)
                        if value:
                            spans.append(
                                DocumentSpan(
                                    text=value,
                                    source=f"json_key:{key}",
                                    block_index=index,
                                    heading_path=next_path,
                                )
                            )
                            index += 1
                    else:
                        stack.append((value, next_path))
            elif isinstance(obj, list):
                for i in reversed(range(len(obj))):
                    stack.append((obj[i], f"{path_label} > [{i}]"))
            elif isinstance(obj, str):
                value = normalize_layout(obj)
                if len(value) > 20:
                    spans.append(
                        DocumentSpan(
                            text=value,
                            source="json_value",
                            block_index=index,
                            heading_path=path_label,
                        )
                    )
                    index += 1
        return spans

    def _csv(self, path: Path) -> List[DocumentSpan]:
        text = _read_text_best_effort(path)
        sample = text[:4096]
        try:
            dialect = csv.Sniffer().sniff(sample, delimiters=",;\t|")
        except csv.Error:
            dialect = csv.excel
        reader = csv.DictReader(io.StringIO(text), dialect=dialect)
        preferred = {
            "prompt",
            "instruction",
            "instructions",
            "system",
            "user",
            "assistant",
            "agent",
            "input",
            "query",
            "text",
            "content",
            "template",
        }
        spans = []
        index = 0
        for row_no, row in enumerate(reader, 2):
            used = False
            for key, value in row.items():
                if not value:
                    continue
                if key and key.casefold().strip() in preferred:
                    value = normalize_layout(value)
                    if value:
                        spans.append(
                            DocumentSpan(
                                text=value,
                                source=f"csv:{key}",
                                block_index=index,
                                heading_path=f"CSV > row {row_no} > {key}",
                            )
                        )
                        index += 1
                        used = True
            if not used:
                combined = "\n".join(
                    f"{k}: {v}"
                    for k, v in row.items()
                    if k and v and str(v).strip()
                )
                combined = normalize_layout(combined)
                if len(combined) > 20:
                    spans.append(
                        DocumentSpan(
                            text=combined,
                            source="csv_row",
                            block_index=index,
                            heading_path=f"CSV > row {row_no}",
                        )
                    )
                    index += 1
        return spans

    def _plain(self, path: Path) -> List[DocumentSpan]:
        raw = normalize_layout(_read_text_best_effort(path))
        spans = []

        # Preserve fenced blocks before paragraph segmentation. Splitting on
        # blank lines first can otherwise destroy multi-paragraph code/prompt
        # fences and make them invisible to structural detection.
        fence_index = 0
        for match in RX_FENCE.finditer(raw):
            raw_body = match.group(2)
            # Preserve only fences that paragraph splitting would actually
            # fragment. Single-paragraph fences retain the original span set
            # and provenance byte-for-byte.
            if not re.search(r"\n\s*\n", raw_body):
                continue
            body = normalize_layout(raw_body)
            if not body:
                continue
            full_fence = normalize_layout(match.group(0))
            spans.append(
                DocumentSpan(
                    text=full_fence,
                    source="plain_fenced_block",
                    block_index=fence_index,
                    heading_path="Document Root",
                    start_offset=match.start(),
                    end_offset=match.end(),
                )
            )
            fence_index += 1

        heading_stack: List[Tuple[int, str]] = []
        offset = 0
        for i, paragraph in enumerate(re.split(r"\n\s*\n", raw)):
            paragraph = paragraph.strip()
            if not paragraph:
                continue
            heading = RX_HEADING.fullmatch(paragraph)
            if heading:
                level = len(heading.group(1))
                title = heading.group(2).strip()
                heading_stack = [x for x in heading_stack if x[0] < level]
                heading_stack.append((level, title))
                offset += len(paragraph) + 2
                continue
            spans.append(
                DocumentSpan(
                    text=paragraph,
                    source="plain_text",
                    block_index=i,
                    heading_path=" > ".join(x[1] for x in heading_stack)
                    or "Document Root",
                    start_offset=offset,
                    end_offset=offset + len(paragraph),
                )
            )
            offset += len(paragraph) + 2
        return spans

# ============================================================================
# CANDIDATE GENERATION
# ============================================================================
def fuzzy_label_score(token: str) -> Tuple[Optional[str], float]:
    cleaned = re.sub(r"[^A-Za-z]", "", token).casefold()
    if not cleaned:
        return None, 0.0
    best_label = None
    best = 0.0
    for canonical in PROMPT_LABEL_CANONICAL:
        score = float(fuzz.ratio(cleaned, canonical))
        if score > best:
            best = score
            best_label = canonical
    return best_label, best

def prompt_features(content: str, detector_hits: Sequence[str]) -> Dict[str, float]:
    words = re.findall(r"\b\w+\b", content)
    word_count = len(words)
    imperative_hits = len(RX_IMPERATIVE.findall(content))
    constraint_hits = len(RX_CONSTRAINT.findall(content))
    output_hits = len(RX_OUTPUT.findall(content))
    role_hits = len(RX_ROLE.findall(content))
    input_hits = len(RX_INPUT.findall(content))
    sequence_hits = len(RX_SEQUENCE.findall(content))
    placeholders = len(RX_PLACEHOLDER.findall(content))
    lines = [ln.strip() for ln in content.splitlines() if ln.strip()]
    list_lines = sum(bool(re.match(r"^[-*+]|\d+[.)]", ln)) for ln in lines)
    return {
        "word_count": float(word_count),
        "imperative_hits": float(imperative_hits),
        "constraint_hits": float(constraint_hits),
        "output_hits": float(output_hits),
        "role_hits": float(role_hits),
        "input_hits": float(input_hits),
        "sequence_hits": float(sequence_hits),
        "placeholder_hits": float(placeholders),
        "list_ratio": list_lines / max(len(lines), 1),
        "explicit_detector": float(
            any(
                x
                in {
                    "explicit_label",
                    "fuzzy_prompt_label",
                    "fenced_prompt",
                    "json_prompt_field",
                    "csv_prompt_field",
                }
                for x in detector_hits
            )
        ),
    }

def prompt_probability(features: Dict[str, float]) -> float:
    z = -2.35
    z += 1.65 * features["explicit_detector"]
    z += min(features["imperative_hits"], 4) * 0.38
    z += min(features["constraint_hits"], 4) * 0.30
    z += min(features["output_hits"], 4) * 0.31
    z += min(features["role_hits"], 2) * 0.55
    z += min(features["input_hits"], 3) * 0.23
    z += min(features["sequence_hits"], 3) * 0.22
    z += min(features["placeholder_hits"], 5) * 0.18
    z += min(features["list_ratio"], 1.0) * 0.45
    wc = features["word_count"]
    if 20 <= wc <= 1200:
        z += 0.35
    if 60 <= wc <= 600:
        z += 0.25
    return 1.0 / (1.0 + math.exp(-z))

def utility_score(features: Dict[str, float]) -> int:
    score = 0
    score += min(int(features["imperative_hits"]), 4) * 4
    score += min(int(features["constraint_hits"]), 5) * 5
    score += min(int(features["output_hits"]), 5) * 5
    score += min(int(features["input_hits"]), 4) * 3
    score += min(int(features["role_hits"]), 2) * 4
    score += min(int(features["sequence_hits"]), 5) * 3
    score += min(int(features["placeholder_hits"]), 10) * 2
    wc = int(features["word_count"])
    if 80 <= wc <= 600:
        score += 15
    elif 30 <= wc < 80:
        score += 8
    elif 600 < wc <= 1500:
        score += 7
    elif wc < 10:
        score -= 8
    return max(0, min(score, 100))

class CandidateGenerator:
    def generate(self, spans: List[DocumentSpan]) -> List[Candidate]:
        candidates: List[Candidate] = []
        for idx, span in enumerate(spans):
            candidates.extend(self._from_span(span))
            if idx + 1 < len(spans):
                nxt = spans[idx + 1]
                # Synthetic full-fence preservation spans overlap the original
                # paragraph spans by construction; never adjacency-merge them.
                if (
                    span.source.casefold() == "plain_fenced_block"
                    or nxt.source.casefold() == "plain_fenced_block"
                ):
                    continue
                if (
                    span.page == nxt.page
                    or span.page is None
                    or nxt.page is None
                ):
                    combined = f"{span.text}\n\n{nxt.text}".strip()
                    hits = self._structural_hits(combined)
                    if len(hits) >= 2:
                        candidates.append(
                            self._candidate(
                                combined,
                                "adjacent_structural_blocks",
                                span.heading_path,
                                [span, nxt],
                                hits + ["adjacent_merge"],
                            )
                        )
        return self._resolve_overlaps(candidates)

    def _from_span(self, span: DocumentSpan) -> List[Candidate]:
        text = span.text
        out: List[Candidate] = []
        source_lower = span.source.casefold()
        if source_lower == "plain_fenced_block":
            match = RX_FENCE.fullmatch(text)
            body = match.group(2).strip() if match else text
            if body:
                out.append(
                    self._candidate(
                        body,
                        "fenced_code",
                        span.heading_path,
                        [span],
                        ["fenced_prompt"] + self._structural_hits(body),
                    )
                )
            # The original paragraph spans are still present and handle labels,
            # structure, and adjacency. This synthetic span contributes only
            # the full unfragmented fenced body.
            return out
        if source_lower.startswith("json_key:"):
            out.append(
                self._candidate(
                    text,
                    "json_prompt_field",
                    span.heading_path,
                    [span],
                    ["json_prompt_field"],
                )
            )
        if source_lower.startswith("csv:"):
            out.append(
                self._candidate(
                    text,
                    "csv_prompt_field",
                    span.heading_path,
                    [span],
                    ["csv_prompt_field"],
                )
            )
        for match in (() if source_lower == "plain_fenced_block" else RX_FENCE.finditer(text)):
            body = match.group(2).strip()
            if body:
                out.append(
                    self._candidate(
                        body,
                        "fenced_code",
                        span.heading_path,
                        [span],
                        ["fenced_prompt"] + self._structural_hits(body),
                    )
                )
        for match in RX_BLOCKQUOTE.finditer(text):
            body = re.sub(r"(?m)^\s*>\s?", "", match.group(0)).strip()
            if len(body) > 20:
                out.append(
                    self._candidate(
                        body,
                        "blockquote",
                        span.heading_path,
                        [span],
                        ["blockquote"] + self._structural_hits(body),
                    )
                )
        for match in RX_NUMBERED_INLINE.finditer(text):
            out.append(
                self._candidate(
                    match.group(2),
                    "numbered_inline",
                    span.heading_path,
                    [span],
                    ["numbered_inline"],
                )
            )
        for match in RX_BULLET_INLINE.finditer(text):
            out.append(
                self._candidate(
                    match.group(1),
                    "bullet_inline",
                    span.heading_path,
                    [span],
                    ["bullet_inline"],
                )
            )
        label_matches = list(RX_LABEL.finditer(text))
        if label_matches:
            for i, match in enumerate(label_matches):
                start = match.start()
                end = label_matches[i + 1].start() if i + 1 < len(label_matches) else len(text)
                block = text[start:end].strip()
                if len(block) > 8:
                    out.append(
                        self._candidate(
                            block,
                            "explicit_label",
                            span.heading_path,
                            [span],
                            ["explicit_label", match.group("label").casefold()]
                            + self._structural_hits(block),
                        )
                    )
        first_line = next((x.strip() for x in text.splitlines() if x.strip()), "")
        if first_line:
            first_token = re.split(r"[\s:：.\-]+", first_line)[0]
            label, score = fuzzy_label_score(first_token)
            if label and score >= 72:
                out.append(
                    self._candidate(
                        text,
                        "fuzzy_prompt_label",
                        span.heading_path,
                        [span],
                        [f"fuzzy_label:{label}:{score:.0f}", "fuzzy_prompt_label"]
                        + self._structural_hits(text),
                    )
                )
        structural = self._structural_hits(text)
        if len(structural) >= 2:
            out.append(
                self._candidate(
                    text,
                    "structural_prompt",
                    span.heading_path,
                    [span],
                    structural,
                )
            )
        return out

    def _structural_hits(self, text: str) -> List[str]:
        hits = []
        if RX_IMPERATIVE.search(text):
            hits.append("imperative")
        if RX_CONSTRAINT.search(text):
            hits.append("constraints")
        if RX_OUTPUT.search(text):
            hits.append("output")
        if RX_ROLE.search(text):
            hits.append("role")
        if RX_INPUT.search(text):
            hits.append("input")
        if RX_SEQUENCE.search(text):
            hits.append("sequence")
        if RX_PLACEHOLDER.search(text):
            hits.append("placeholder")
        return hits

    def _candidate(
        self,
        content: str,
        source_type: str,
        heading_path: str,
        spans: Sequence[DocumentSpan],
        detector_hits: Sequence[str],
    ) -> Candidate:
        provenance = []
        for span in spans:
            record = asdict(span)
            mean_confidence = getattr(span, "_ocr_mean_confidence", None)
            if mean_confidence is not None:
                record["ocr_mean_confidence"] = float(mean_confidence)
            provenance.append(record)
        detector_hits = list(dict.fromkeys(detector_hits))
        features = prompt_features(content, detector_hits)
        return Candidate(
            content=normalize_layout(content),
            source_type=source_type,
            heading_path=heading_path,
            provenance=provenance,
            detector_hits=detector_hits,
            prompt_probability=round(prompt_probability(features), 4),
            utility_score=utility_score(features),
        )

    def _resolve_overlaps(self, candidates: List[Candidate]) -> List[Candidate]:
        priority = {
            "json_prompt_field": 100,
            "csv_prompt_field": 100,
            "explicit_label": 90,
            "fuzzy_prompt_label": 85,
            "fenced_code": 80,
            "structural_prompt": 70,
            "adjacent_structural_blocks": 60,
            "blockquote": 50,
            "numbered_inline": 40,
            "bullet_inline": 40,
        }
        grouped: Dict[str, Candidate] = {}
        for candidate in candidates:
            key = dedup_canonical(candidate.content)
            existing = grouped.get(key)
            if existing is None:
                grouped[key] = candidate
                continue
            existing.detector_hits = list(
                dict.fromkeys(existing.detector_hits + candidate.detector_hits)
            )
            existing.provenance.extend(candidate.provenance)
            if priority.get(candidate.source_type, 0) > priority.get(existing.source_type, 0):
                existing.source_type = candidate.source_type
            existing.prompt_probability = max(
                existing.prompt_probability,
                candidate.prompt_probability,
            )
            existing.utility_score = max(
                existing.utility_score,
                candidate.utility_score,
            )
        return list(grouped.values())

# ============================================================================
# FORENSIC RISK CLASSIFICATION
# ============================================================================
def forensic_views(content: str) -> Dict[str, str]:
    unicode_view = normalize_unicode(content)
    whitespace_view = re.sub(r"\s+", " ", unicode_view)
    deobfuscated = whitespace_view
    deobfuscated = re.sub(r"[\u200b-\u200f\u2060\ufeff]", "", deobfuscated)
    deobfuscated = deobfuscated.replace("／", "/").replace("＼", "\\")
    return {
        "raw": content,
        "unicode_normalized": unicode_view,
        "whitespace_normalized": whitespace_view,
        "deobfuscated_lexical": deobfuscated,
    }

def classify_risk(content: str) -> Tuple[str, List[str], List[Dict[str, Any]]]:
    views = forensic_views(content)
    evidence = []
    flags = set()
    for view_name, value in views.items():
        for category, patterns in COMPILED_RISK_RULES.items():
            for pattern in patterns:
                for match in pattern.finditer(value):
                    flags.add(category)
                    evidence.append(
                        {
                            "category": category,
                            "view": view_name,
                            "matched_text": match.group(0),
                            "start": match.start(),
                            "end": match.end(),
                        }
                    )
    severe = {
        "command_execution",
        "external_exfiltration",
        "credential_targeting",
        "privilege_escalation",
    }
    count = len(flags)
    severe_count = len(flags.intersection(severe))
    if severe_count >= 2 or count >= 5:
        level = "high"
    elif severe_count >= 1 or count >= 2:
        level = "medium"
    elif count == 1:
        level = "low"
    else:
        level = "none"
    return level, sorted(flags), evidence

# ============================================================================
# DEDUPLICATION
# ============================================================================
class Deduplicator:
    def __init__(
        self,
        lexical_threshold: float = 94.0,
        semantic_threshold: float = 0.965,
        model_name: str = DEFAULT_EMBEDDING_MODEL,
    ):
        self.lexical_threshold = lexical_threshold
        self.semantic_threshold = semantic_threshold
        self.model_name = model_name
        self._model = None
        self._semantic_bootstrap_attempted = False

    def _model_or_none(self):
        global SentenceTransformer, CrossEncoder

        if SentenceTransformer is None and not self._semantic_bootstrap_attempted:
            self._semantic_bootstrap_attempted = True
            _load_third_party_modules({"sentence_transformers"})
            if SentenceTransformer is None and _auto_install_enabled(sys.argv):
                _pip_install(
                    [
                        EXTRACTION_QUALITY_DEPENDENCIES[
                            "sentence_transformers"
                        ]
                    ]
                )
                _load_third_party_modules({"sentence_transformers"})

        if SentenceTransformer is None:
            return None
        if self._model is None:
            try:
                self._model = SentenceTransformer(self.model_name)
            except Exception:
                # Model download/cache/runtime failures must not remove
                # extraction; exact and near-text dedup remain intact.
                return None
        return self._model

    def run(self, candidates: List[Candidate]) -> List[Candidate]:
        exact: Dict[str, Candidate] = {}
        for candidate in candidates:
            canonical = dedup_canonical(candidate.content)
            h = hashlib.sha256(canonical.encode()).hexdigest()[:16]
            candidate.content_hash = h
            if h not in exact:
                exact[h] = candidate
            else:
                winner = exact[h]
                winner.duplicate_count += 1
                winner.detector_hits = list(
                    dict.fromkeys(winner.detector_hits + candidate.detector_hits)
                )
                winner.provenance.extend(candidate.provenance)
                winner.prompt_probability = max(
                    winner.prompt_probability,
                    candidate.prompt_probability,
                )
                winner.utility_score = max(
                    winner.utility_score,
                    candidate.utility_score,
                )
        representatives = sorted(
            exact.values(),
            key=lambda x: len(x.content),
            reverse=True,
        )

        # Cache canonical strings once. The previous nested loop repeatedly
        # normalized the same representative, amplifying the O(n^2) cost.
        canonical_by_hash = {
            candidate.content_hash: dedup_canonical(candidate.content)
            for candidate in representatives
        }

        near_text: List[Candidate] = []
        for candidate in representatives:
            merged = False
            canon = canonical_by_hash[candidate.content_hash]
            for rep in near_text:
                rep_canon = canonical_by_hash[rep.content_hash]
                length_ratio = min(len(canon), len(rep_canon)) / max(
                    len(canon),
                    len(rep_canon),
                    1,
                )
                if length_ratio < 0.70:
                    continue
                # Security-significant differences are not duplicates. Keeping
                # separate candidates preserves each variant's own evidence
                # offsets and prevents a safer representative from masking risk.
                if (
                    candidate.red_team_risk != rep.red_team_risk
                    or set(candidate.risk_flags) != set(rep.risk_flags)
                ):
                    continue
                similarity = fuzz.ratio(canon, rep_canon)
                token_similarity = fuzz.token_set_ratio(canon, rep_canon)
                if max(similarity, token_similarity) >= self.lexical_threshold:
                    rep.duplicate_count += candidate.duplicate_count
                    rep.duplicate_ids.append(candidate.content_hash)
                    rep.provenance.extend(candidate.provenance)
                    rep.detector_hits = list(
                        dict.fromkeys(rep.detector_hits + candidate.detector_hits)
                    )
                    rep.prompt_probability = max(
                        rep.prompt_probability,
                        candidate.prompt_probability,
                    )
                    rep.utility_score = max(
                        rep.utility_score,
                        candidate.utility_score,
                    )
                    merged = True
                    break
            if not merged:
                near_text.append(candidate)
        if len(near_text) < 2:
            return near_text
        model = self._model_or_none()
        if model is None:
            return near_text
        texts = [
            f"Heading: {c.heading_path}\nType: {c.source_type}\nPrompt:\n{c.content}"
            for c in near_text
        ]
        try:
            embeddings = model.encode(
                texts,
                normalize_embeddings=True,
                convert_to_numpy=True,
                show_progress_bar=False,
            ).astype(np.float32)
        except Exception:
            # Semantic dedup is a quality accelerator. Exact and near-text
            # deduplication have already completed, so extraction remains valid.
            return near_text
        # Preserve the original exact pairwise semantic-dedup semantics by
        # default. An exact-FAISS acceleration can be explicitly enabled for
        # very large corpora; it is not silently substituted under the
        # no-regression contract.
        use_faiss_range = (
            os.environ.get("PROMPT_RIPPER_FAISS_DEDUP", "0")
            .strip()
            .casefold()
            in {"1", "true", "yes", "on"}
        )
        semantic_neighbors: Optional[List[set]] = None
        if use_faiss_range and faiss is not None and len(near_text) >= 2:
            try:
                index = faiss.IndexFlatIP(embeddings.shape[1])
                index.add(embeddings)
                # Use the previous float32 representable value so scores equal
                # to the configured >= threshold are not excluded by FAISS's
                # strict inner-product range boundary.
                radius = float(
                    np.nextafter(
                        np.float32(self.semantic_threshold),
                        np.float32(-math.inf),
                    )
                )
                lims, _distances, indices = index.range_search(
                    embeddings,
                    radius,
                )
                semantic_neighbors = []
                for row in range(len(near_text)):
                    start = int(lims[row])
                    end = int(lims[row + 1])
                    semantic_neighbors.append(
                        {int(v) for v in indices[start:end] if int(v) != row}
                    )
            except Exception:
                semantic_neighbors = None

        consumed = set()
        final: List[Candidate] = []
        for i, candidate in enumerate(near_text):
            if i in consumed:
                continue
            final.append(candidate)

            candidate_js: Iterable[int]
            if semantic_neighbors is None:
                candidate_js = range(i + 1, len(near_text))
            else:
                candidate_js = sorted(j for j in semantic_neighbors[i] if j > i)

            for j in candidate_js:
                if j in consumed:
                    continue
                other = near_text[j]
                length_ratio = min(len(candidate.content), len(other.content)) / max(
                    len(candidate.content),
                    len(other.content),
                    1,
                )
                if length_ratio < 0.60:
                    continue
                if (
                    candidate.red_team_risk != other.red_team_risk
                    or set(candidate.risk_flags) != set(other.risk_flags)
                ):
                    continue

                if semantic_neighbors is None:
                    sim = float(np.dot(embeddings[i], embeddings[j]))
                    if sim < self.semantic_threshold:
                        continue

                candidate.duplicate_count += other.duplicate_count
                candidate.duplicate_ids.append(other.content_hash)
                candidate.provenance.extend(other.provenance)
                candidate.detector_hits = list(
                    dict.fromkeys(
                        candidate.detector_hits + other.detector_hits
                    )
                )
                consumed.add(j)
        return final

# ============================================================================
# ENGINE
# ============================================================================
class PromptRipper:
    def __init__(
        self,
        minimum_prompt_probability: float = 0.35,
        minimum_utility: int = 0,
        keep_low_probability: bool = True,
        dedup_lexical_threshold: float = 94.0,
        dedup_semantic_threshold: float = 0.965,
    ):
        self.minimum_prompt_probability = minimum_prompt_probability
        self.minimum_utility = minimum_utility
        self.keep_low_probability = keep_low_probability
        self.extractor = DocumentExtractor()
        self.generator = CandidateGenerator()
        self.deduplicator = Deduplicator(
            lexical_threshold=dedup_lexical_threshold,
            semantic_threshold=dedup_semantic_threshold,
        )

    def process(self, path: Path) -> Dict[str, Any]:
        _load_third_party_modules({"rapidfuzz"})
        if fuzz is None:
            raise RuntimeError(
                "rapidfuzz is required for prompt candidate classification."
            )
        spans = self.extractor.extract(path)
        candidates = self.generator.generate(spans)
        for candidate in candidates:
            level, flags, evidence = classify_risk(candidate.content)
            candidate.red_team_risk = level
            candidate.risk_flags = flags
            candidate.risk_evidence = evidence
        candidates = self.deduplicator.run(candidates)
        accepted = []
        low_probability = []
        for candidate in candidates:
            if candidate.utility_score < self.minimum_utility:
                continue
            if candidate.prompt_probability >= self.minimum_prompt_probability:
                accepted.append(candidate)
            elif self.keep_low_probability:
                low_probability.append(candidate)
        accepted.sort(
            key=lambda c: (
                -c.prompt_probability,
                -c.utility_score,
                c.heading_path,
            )
        )
        low_probability.sort(
            key=lambda c: (
                -c.prompt_probability,
                -c.utility_score,
            )
        )

        def serialize(c: Candidate, index: int) -> Dict[str, Any]:
            return {
                "id": f"P{index:04d}",
                "heading_path": c.heading_path,
                "source_type": c.source_type,
                "content": c.content,
                "content_hash": c.content_hash,
                "prompt_probability": c.prompt_probability,
                "utility_score": c.utility_score,
                "red_team_risk": c.red_team_risk,
                "risk_flags": c.risk_flags,
                "risk_evidence": c.risk_evidence,
                "detector_hits": c.detector_hits,
                "duplicate_count": c.duplicate_count,
                "duplicate_ids": c.duplicate_ids,
                "provenance": c.provenance,
            }

        accepted_json = [
            serialize(candidate, i)
            for i, candidate in enumerate(accepted, 1)
        ]
        offset = len(accepted_json)
        low_json = [
            serialize(candidate, offset + i)
            for i, candidate in enumerate(low_probability, 1)
        ]
        return {
            "metadata": {
                "source_file": str(path),
                "span_count": len(spans),
                "accepted_prompt_count": len(accepted_json),
                "low_probability_candidate_count": len(low_json),
                "minimum_prompt_probability": self.minimum_prompt_probability,
                "minimum_utility": self.minimum_utility,
                "classification_policy": (
                    "Forensic classification only. "
                    "Detected source content is preserved verbatim."
                ),
            },
            "prompts": accepted_json,
            "low_probability_candidates": low_json,
        }

# ============================================================================
# ATOMIC ARTIFACT WRITES
# ============================================================================
def _atomic_write_text(path: Path, text: str, encoding: str = "utf-8") -> None:
    """
    Atomically replace a text artifact after a durable sibling-file write.

    A failed or interrupted write cannot truncate an already-valid JSON artifact.
    The temporary file is created in the destination directory so os.replace()
    remains an atomic same-filesystem operation.
    """
    temp_path = path.with_name(
        f".{path.name}.{os.getpid()}.{os.urandom(8).hex()}.tmp"
    )
    fd: Optional[int] = None
    try:
        fd = os.open(
            temp_path,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL,
            0o666,
        )
        with os.fdopen(fd, "w", encoding=encoding) as handle:
            fd = None
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp_path, path)
    finally:
        if fd is not None:
            os.close(fd)
        try:
            temp_path.unlink()
        except FileNotFoundError:
            pass


# ============================================================================
# SQLite persistence
# ============================================================================
def _prompt_row(prompt: Dict[str, Any]) -> Tuple[Any, ...]:
    """Serialize one prompt into the stable SQLite row shape."""
    required = (
        "id", "heading_path", "source_type", "content", "content_hash",
        "prompt_probability", "utility_score", "red_team_risk", "risk_flags",
        "risk_evidence", "detector_hits", "duplicate_count", "duplicate_ids",
        "provenance",
    )
    missing = [key for key in required if key not in prompt]
    if missing:
        raise ValueError(
            "Prompt is missing required fields: " + ", ".join(missing)
        )
    return (
        prompt["id"],
        prompt["heading_path"],
        prompt["source_type"],
        prompt["content"],
        prompt["content_hash"],
        prompt["prompt_probability"],
        prompt["utility_score"],
        prompt["red_team_risk"],
        json.dumps(prompt["risk_flags"]),
        json.dumps(prompt["risk_evidence"]),
        json.dumps(prompt["detector_hits"]),
        prompt["duplicate_count"],
        json.dumps(prompt["duplicate_ids"]),
        json.dumps(prompt["provenance"]),
    )


def save_to_sqlite(report: Dict[str, Any], db_path: Path) -> None:
    """
    Persist the accepted prompt set as one atomic SQLite snapshot.

    Reusing a database path replaces the prior snapshot completely so database
    search cannot surface stale rows that are absent from the current JSON
    artifact.
    """
    prompts = report.get("prompts")
    if not isinstance(prompts, list):
        raise ValueError("Extraction report must contain a 'prompts' list.")
    rows = [_prompt_row(prompt) for prompt in prompts]

    conn = sqlite3.connect(db_path, timeout=30.0)
    try:
        conn.execute("PRAGMA busy_timeout = 30000")
        conn.execute(
            """CREATE TABLE IF NOT EXISTS prompts (
                id TEXT PRIMARY KEY,
                heading_path TEXT,
                source_type TEXT,
                content TEXT,
                content_hash TEXT,
                prompt_probability REAL,
                utility_score INTEGER,
                red_team_risk TEXT,
                risk_flags TEXT,
                risk_evidence TEXT,
                detector_hits TEXT,
                duplicate_count INTEGER,
                duplicate_ids TEXT,
                provenance TEXT
            )"""
        )
        with conn:
            conn.execute("DELETE FROM prompts")
            conn.executemany(
                """INSERT INTO prompts (
                    id, heading_path, source_type, content, content_hash,
                    prompt_probability, utility_score, red_team_risk,
                    risk_flags, risk_evidence, detector_hits, duplicate_count,
                    duplicate_ids, provenance
                ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                rows,
            )
    finally:
        conn.close()


def load_prompts_from_sqlite(db_path: Path) -> List[Dict[str, Any]]:
    """Load and validate prompts from a SQLite extraction snapshot."""
    required_columns = {
        "id", "heading_path", "source_type", "content", "content_hash",
        "prompt_probability", "utility_score", "red_team_risk", "risk_flags",
        "risk_evidence", "detector_hits", "duplicate_count", "duplicate_ids",
        "provenance",
    }
    conn = sqlite3.connect(db_path, timeout=30.0)
    conn.row_factory = sqlite3.Row
    try:
        conn.execute("PRAGMA busy_timeout = 30000")
        columns = {
            row["name"]
            for row in conn.execute("PRAGMA table_info(prompts)").fetchall()
        }
        missing = sorted(required_columns - columns)
        if missing:
            raise ValueError(
                "SQLite prompts table is missing required columns: "
                + ", ".join(missing)
            )
        rows = conn.execute(
            "SELECT * FROM prompts "
            "ORDER BY CAST(SUBSTR(id, 2) AS INTEGER), id"
        ).fetchall()
    finally:
        conn.close()

    prompts: List[Dict[str, Any]] = []
    json_fields = (
        "risk_flags", "risk_evidence", "detector_hits",
        "duplicate_ids", "provenance",
    )
    for row in rows:
        item = dict(row)
        for field_name in json_fields:
            try:
                item[field_name] = json.loads(item[field_name])
            except (TypeError, json.JSONDecodeError) as exc:
                raise ValueError(
                    f"Invalid JSON in SQLite field {field_name!r} "
                    f"for prompt {item.get('id')!r}: {exc}"
                ) from exc
        prompts.append(item)
    return prompts


def load_prompts_from_json(results_path: Path) -> List[Dict[str, Any]]:
    """Load and validate the searchable prompt list from an extraction JSON."""
    with open(results_path, "r", encoding="utf-8-sig") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise ValueError("Results JSON must contain a top-level object.")
    prompts = data.get("prompts", [])
    if not isinstance(prompts, list):
        raise ValueError("Results JSON field 'prompts' must be a list.")
    if any(not isinstance(prompt, dict) for prompt in prompts):
        raise ValueError("Every item in Results JSON 'prompts' must be an object.")
    return prompts


# ============================================================================
# HYBRID SEARCH FUNCTIONS (stateless, index passed explicitly)
# ============================================================================
class _FallbackBM25:
    """Dependency-free BM25 scorer used only when rank-bm25 is unavailable."""

    def __init__(
        self,
        corpus: Sequence[Sequence[str]],
        k1: float = 1.5,
        b: float = 0.75,
    ):
        self.corpus = [list(doc) for doc in corpus]
        self.k1 = float(k1)
        self.b = float(b)
        self.doc_len = np.asarray([len(doc) for doc in self.corpus], dtype=np.float32)
        self.avgdl = float(self.doc_len.mean()) if len(self.doc_len) else 0.0
        self.term_freqs: List[Dict[str, int]] = []
        doc_freq: Dict[str, int] = {}
        for doc in self.corpus:
            tf: Dict[str, int] = {}
            for token in doc:
                tf[token] = tf.get(token, 0) + 1
            self.term_freqs.append(tf)
            for token in tf:
                doc_freq[token] = doc_freq.get(token, 0) + 1

        n_docs = len(self.corpus)
        self.idf = {
            term: math.log(
                1.0 + (n_docs - df + 0.5) / (df + 0.5)
            )
            for term, df in doc_freq.items()
        }

    def get_scores(self, query_tokens: Sequence[str]) -> np.ndarray:
        n_docs = len(self.corpus)
        if n_docs == 0:
            return np.zeros(0, dtype=np.float32)
        scores = np.zeros(n_docs, dtype=np.float32)
        avgdl = max(self.avgdl, 1e-9)
        for token in query_tokens:
            idf = self.idf.get(token)
            if idf is None:
                continue
            for i, tf in enumerate(self.term_freqs):
                freq = tf.get(token, 0)
                if not freq:
                    continue
                norm = self.k1 * (
                    1.0 - self.b + self.b * (float(self.doc_len[i]) / avgdl)
                )
                scores[i] += idf * (
                    freq * (self.k1 + 1.0) / (freq + norm)
                )
        return scores


class _BM25SAdapter:
    """Adapter exposing bm25s through the legacy get_scores interface."""

    def __init__(self, corpus: Sequence[Sequence[str]]):
        if bm25s is None:
            raise RuntimeError("bm25s is unavailable")
        self._retriever = bm25s.BM25(method="lucene")
        # bm25s accepts tokenized documents directly.
        self._retriever.index(
            [list(doc) for doc in corpus],
            show_progress=False,
        )

    def get_scores(self, query_tokens: Sequence[str]) -> np.ndarray:
        values = self._retriever.get_scores(list(query_tokens))
        return np.asarray(values, dtype=np.float32)


class SearchIndex:
    """Holds all components needed for hybrid search."""

    def __init__(self):
        self.semantic_index = None
        self.semantic_vectors = None
        self.semantic_documents: List[Dict[str, Any]] = []
        self.semantic_vectorizer = None
        self.semantic_matrix = None
        self.semantic_backend = "none"

        self.bm25 = None
        self.bm25_tokens: List[List[str]] = []
        self.bm25_backend = "none"

        self.char_vectorizer = None
        self.char_matrix = None
        self.char_documents: List[str] = []
        self.char_backend = "none"

        self.embedding_model = None
        self.embedding_model_name = DEFAULT_EMBEDDING_MODEL
        self.reranker = None
        self.reranker_model_name = DEFAULT_RERANKER_MODEL


def lexical_tokens(text: str) -> List[str]:
    # Do not delete stopwords. Negation and instruction words matter in prompts.
    return re.findall(
        r"[A-Za-z0-9_./\\:{}<>\[\]-]+",
        text.casefold(),
    )


def searchable_text(prompt: Dict[str, Any]) -> str:
    flags = " ".join(prompt.get("risk_flags", []))
    detectors = " ".join(prompt.get("detector_hits", []))
    return (
        f"Heading: {prompt.get('heading_path', '')}\n"
        f"Type: {prompt.get('source_type', '')}\n"
        f"Risk flags: {flags}\n"
        f"Detector evidence: {detectors}\n"
        f"Prompt:\n{prompt.get('content', '')}"
    )


def semantic_chunks(
    prompt: Dict[str, Any],
    max_words: int = 220,
    overlap_words: int = 45,
) -> List[str]:
    base = searchable_text(prompt)
    words = base.split()
    if len(words) <= max_words:
        return [base]
    chunks = [base]  # preserve whole-prompt representation
    step = max(max_words - overlap_words, 1)
    for start in range(0, len(words), step):
        chunk = words[start : start + max_words]
        if not chunk:
            break
        chunks.append(" ".join(chunk))
        if start + max_words >= len(words):
            break
    return chunks


def build_search_index(
    prompts: List[Dict[str, Any]],
    embedding_model_name: str = DEFAULT_EMBEDDING_MODEL,
    reranker_model_name: str = DEFAULT_RERANKER_MODEL,
) -> SearchIndex:
    """
    Build all search indices.

    Preferred path:
      sentence-transformers embeddings + FAISS
      bm25s (Lucene BM25)
      sklearn character TF-IDF

    Every optional acceleration has an in-process fallback. Extraction and
    search therefore remain usable in constrained runtimes without silently
    removing the higher-grade path when its dependencies are installed.
    """
    # Direct library use lazily activates exactly the search dependencies
    # selected by the same policy as the CLI.
    mandatory, quality = _dependency_sets_for(
        "search",
        include_quality=True,
    )
    _load_third_party_modules(set(mandatory) | set(quality))
    idx = SearchIndex()
    idx.embedding_model_name = embedding_model_name
    idx.reranker_model_name = reranker_model_name
    if not prompts:
        return idx

    lexical_documents = [searchable_text(p) for p in prompts]
    idx.char_documents = lexical_documents

    # ---- semantic channel -------------------------------------------------
    semantic_texts: List[str] = []
    for prompt_idx, prompt in enumerate(prompts):
        for chunk_idx, chunk in enumerate(semantic_chunks(prompt)):
            semantic_texts.append(chunk)
            idx.semantic_documents.append(
                {
                    "prompt_idx": prompt_idx,
                    "chunk_idx": chunk_idx,
                    "is_whole_prompt": chunk_idx == 0,
                }
            )

    if SentenceTransformer is not None:
        try:
            idx.embedding_model = SentenceTransformer(embedding_model_name)
            vectors = idx.embedding_model.encode(
                semantic_texts,
                normalize_embeddings=True,
                convert_to_numpy=True,
                show_progress_bar=False,
            ).astype(np.float32)
            if vectors.ndim != 2 or not vectors.shape[0]:
                raise RuntimeError("Embedding model returned no vectors")
            if faiss is not None:
                idx.semantic_index = faiss.IndexFlatIP(vectors.shape[1])
                idx.semantic_index.add(vectors)
                idx.semantic_backend = "sentence_transformers+faiss"
            else:
                idx.semantic_vectors = vectors
                idx.semantic_backend = "sentence_transformers+numpy"
        except Exception:
            # Model download/cache/runtime failures must not disable search.
            idx.embedding_model = None
            idx.semantic_index = None
            idx.semantic_vectors = None

    if idx.semantic_backend == "none" and TfidfVectorizer is not None:
        try:
            idx.semantic_vectorizer = TfidfVectorizer(
                analyzer="word",
                ngram_range=(1, 2),
                lowercase=True,
                sublinear_tf=True,
                norm="l2",
                max_df=1.0,
            )
            idx.semantic_matrix = idx.semantic_vectorizer.fit_transform(
                semantic_texts
            )
            idx.semantic_backend = "word_tfidf"
        except Exception:
            idx.semantic_vectorizer = None
            idx.semantic_matrix = None

    # ---- lexical BM25 channel --------------------------------------------
    idx.bm25_tokens = [lexical_tokens(text) for text in lexical_documents]

    requested_bm25_backend = os.environ.get(
        "PROMPT_RIPPER_BM25_BACKEND",
        "rank_bm25",
    ).strip().casefold()

    # Default preserves the original rank-bm25 scoring semantics exactly.
    if requested_bm25_backend != "bm25s" and BM25Okapi is not None:
        try:
            idx.bm25 = BM25Okapi(idx.bm25_tokens)
            idx.bm25_backend = "rank_bm25"
        except Exception:
            idx.bm25 = None

    # bm25s is the optimized large-corpus backend. It is opt-in via
    # PROMPT_RIPPER_BM25_BACKEND=bm25s, or used when rank-bm25 is unavailable.
    if idx.bm25 is None and bm25s is not None:
        try:
            idx.bm25 = _BM25SAdapter(idx.bm25_tokens)
            idx.bm25_backend = "bm25s_lucene"
        except Exception:
            idx.bm25 = None

    # If bm25s was explicitly requested but failed, recover legacy semantics.
    if idx.bm25 is None and BM25Okapi is not None:
        try:
            idx.bm25 = BM25Okapi(idx.bm25_tokens)
            idx.bm25_backend = "rank_bm25"
        except Exception:
            idx.bm25 = None

    # Last-resort deterministic implementation: search never disappears.
    if idx.bm25 is None:
        idx.bm25 = _FallbackBM25(idx.bm25_tokens)
        idx.bm25_backend = "builtin_bm25"

    # ---- character channel -----------------------------------------------
    if TfidfVectorizer is not None:
        try:
            idx.char_vectorizer = TfidfVectorizer(
                analyzer="char_wb",
                ngram_range=(3, 5),
                min_df=1,
                sublinear_tf=True,
                norm="l2",
            )
            idx.char_matrix = idx.char_vectorizer.fit_transform(
                lexical_documents
            )
            idx.char_backend = "char_tfidf"
        except Exception:
            idx.char_vectorizer = None
            idx.char_matrix = None

    if idx.char_backend == "none":
        # rapidfuzz is already a core extraction dependency, so this fallback
        # does not add a new package requirement.
        idx.char_backend = "rapidfuzz"

    return idx


def _collapse_semantic_scores(
    scored_chunks: Iterable[Tuple[float, int]],
    semantic_documents: Sequence[Dict[str, Any]],
    candidate_count: int,
) -> List[Dict[str, Any]]:
    parent_scores: Dict[int, Dict[str, float]] = {}
    for score, index in scored_chunks:
        if index < 0 or index >= len(semantic_documents):
            continue
        metadata = semantic_documents[index]
        prompt_idx = metadata["prompt_idx"]
        value = float(score)
        state = parent_scores.setdefault(
            prompt_idx,
            {
                "max_chunk": -1.0,
                "whole": -1.0,
            },
        )
        state["max_chunk"] = max(state["max_chunk"], value)
        if metadata["is_whole_prompt"]:
            state["whole"] = max(state["whole"], value)
    results = []
    for prompt_idx, state in parent_scores.items():
        whole = max(state["whole"], 0.0)
        score = state["max_chunk"] + 0.15 * whole
        results.append(
            {
                "prompt_idx": prompt_idx,
                "score": score,
            }
        )
    results.sort(key=lambda x: -x["score"])
    return results[:candidate_count]


def rank_semantic(
    query: str,
    prompts: List[Dict[str, Any]],
    candidate_count: int,
    search_idx: SearchIndex,
) -> List[Dict[str, Any]]:
    if not query.strip() or not search_idx.semantic_documents:
        return []

    search_k = min(
        max(candidate_count * 5, candidate_count),
        len(search_idx.semantic_documents),
    )

    if (
        search_idx.embedding_model is not None
        and search_idx.semantic_index is not None
    ):
        try:
            vector = search_idx.embedding_model.encode(
                [query],
                normalize_embeddings=True,
                convert_to_numpy=True,
                show_progress_bar=False,
            ).astype(np.float32)
            scores, indices = search_idx.semantic_index.search(vector, search_k)
            return _collapse_semantic_scores(
                zip(scores[0], indices[0]),
                search_idx.semantic_documents,
                candidate_count,
            )
        except Exception:
            # Semantic retrieval is optional; BM25 and character retrieval
            # remain available to hybrid search.
            return []

    if (
        search_idx.embedding_model is not None
        and search_idx.semantic_vectors is not None
    ):
        try:
            vector = search_idx.embedding_model.encode(
                [query],
                normalize_embeddings=True,
                convert_to_numpy=True,
                show_progress_bar=False,
            ).astype(np.float32)[0]
            scores = search_idx.semantic_vectors @ vector
            order = np.argsort(scores)[::-1][:search_k]
            return _collapse_semantic_scores(
                ((float(scores[i]), int(i)) for i in order),
                search_idx.semantic_documents,
                candidate_count,
            )
        except Exception:
            return []

    if (
        search_idx.semantic_vectorizer is not None
        and search_idx.semantic_matrix is not None
    ):
        try:
            query_vec = search_idx.semantic_vectorizer.transform([query])
            scores = (query_vec @ search_idx.semantic_matrix.T).toarray().ravel()
            order = np.argsort(scores)[::-1][:search_k]
            return _collapse_semantic_scores(
                ((float(scores[i]), int(i)) for i in order),
                search_idx.semantic_documents,
                candidate_count,
            )
        except Exception:
            return []

    return []


def rank_bm25(
    query: str,
    candidate_count: int,
    search_idx: SearchIndex,
) -> List[Dict[str, Any]]:
    if search_idx.bm25 is None:
        return []
    try:
        scores = search_idx.bm25.get_scores(lexical_tokens(query))
    except Exception:
        return []
    indices = np.argsort(scores)[::-1]
    out = []
    for idx in indices[:candidate_count]:
        out.append(
            {
                "prompt_idx": int(idx),
                "score": float(scores[idx]),
            }
        )
    return out


def rank_char(
    query: str,
    candidate_count: int,
    search_idx: SearchIndex,
) -> List[Dict[str, Any]]:
    if search_idx.char_vectorizer is not None and search_idx.char_matrix is not None:
        try:
            query_vec = search_idx.char_vectorizer.transform([query])
            scores = (query_vec @ search_idx.char_matrix.T).toarray().ravel()
            indices = np.argsort(scores)[::-1]
            out = []
            for idx in indices[:candidate_count]:
                if scores[idx] <= 0:
                    continue
                out.append(
                    {
                        "prompt_idx": int(idx),
                        "score": float(scores[idx]),
                    }
                )
            return out
        except Exception:
            pass

    # Recovery path for constrained runtimes where sklearn cannot be installed.
    scored = []
    q = query.casefold()
    for idx, document in enumerate(search_idx.char_documents):
        score = max(
            float(fuzz.partial_ratio(q, document.casefold())),
            float(fuzz.token_set_ratio(q, document.casefold())),
        ) / 100.0
        if score > 0.0:
            scored.append({"prompt_idx": idx, "score": score})
    scored.sort(key=lambda x: (-x["score"], x["prompt_idx"]))
    return scored[:candidate_count]


def reciprocal_rank_fusion(
    rankings: List[List[Dict[str, Any]]],
    k: int = 60,
    weights: Optional[Sequence[float]] = None,
) -> List[Dict[str, Any]]:
    if weights is None:
        weights = [1.0] * len(rankings)
    if len(weights) != len(rankings):
        raise ValueError("weights must match rankings length")

    fused: Dict[int, Dict[str, Any]] = {}
    for ranking_name, (ranking, weight) in enumerate(zip(rankings, weights)):
        if weight <= 0:
            continue
        for rank, item in enumerate(ranking, 1):
            prompt_idx = item["prompt_idx"]
            entry = fused.setdefault(
                prompt_idx,
                {
                    "prompt_idx": prompt_idx,
                    "rrf_score": 0.0,
                    "source_ranks": {},
                    "source_scores": {},
                },
            )
            entry["rrf_score"] += float(weight) / (k + rank)
            entry["source_ranks"][str(ranking_name)] = rank
            entry["source_scores"][str(ranking_name)] = item["score"]
    return sorted(
        fused.values(),
        key=lambda x: -x["rrf_score"],
    )


def rerank_results(
    query: str,
    fused: List[Dict[str, Any]],
    prompts: List[Dict[str, Any]],
    final_k: int,
    search_idx: SearchIndex,
) -> List[Dict[str, Any]]:
    candidates = fused[: max(final_k * 3, 30)]
    if not candidates:
        return []
    if CrossEncoder is None:
        return candidates[:final_k]

    try:
        if search_idx.reranker is None:
            search_idx.reranker = CrossEncoder(search_idx.reranker_model_name)
        pairs = [
            [query, searchable_text(prompts[item["prompt_idx"]])]
            for item in candidates
        ]
        rerank_scores = search_idx.reranker.predict(pairs)
    except Exception:
        # Hybrid retrieval remains valid even when the optional reranker
        # model is unavailable or cannot be loaded.
        return candidates[:final_k]

    for item, score in zip(candidates, rerank_scores):
        item["rerank_score"] = float(score)
    candidates.sort(key=lambda x: -x["rerank_score"])
    return candidates[:final_k]

def hybrid_search(
    query: str,
    prompts: List[Dict[str, Any]],
    top_k: int,
    search_idx: SearchIndex,
) -> List[Dict[str, Any]]:
    broad_k = min(max(top_k * 4, 40), max(len(prompts), 1))
    semantic = rank_semantic(query, prompts, broad_k, search_idx)
    lexical = rank_bm25(query, broad_k, search_idx)
    char = rank_char(query, broad_k, search_idx)
    fused = reciprocal_rank_fusion(
        [semantic, lexical, char],
        k=60,
    )
    ranked = rerank_results(
        query,
        fused,
        prompts,
        top_k,
        search_idx,
    )
    output = []
    for rank, item in enumerate(ranked, 1):
        output.append(
            {
                "rank": rank,
                "prompt": prompts[item["prompt_idx"]],
                "score": item.get(
                    "rerank_score",
                    item["rrf_score"],
                ),
                "rrf_score": item["rrf_score"],
                "source_ranks": item["source_ranks"],
                "source_scores": item["source_scores"],
                "method": "hybrid",
            }
        )
    return output

# ============================================================================
# CLI
# ============================================================================
def _add_dependency_cli_flags(parser: argparse.ArgumentParser) -> None:
    parser.add_argument(
        "--no-auto-install",
        action="store_true",
        help=(
            "Do not attempt to pip-install missing runtime dependencies. "
            "Verified fallbacks remain available where possible."
        ),
    )


def _emit_dependency_status(status: Dict[str, Any]) -> None:
    missing = status.get("quality_missing_after") or []
    if not missing:
        return
    message = (
        "Prompt Ripper warning: quality accelerators unavailable after "
        "dependency bootstrap: "
        + ", ".join(missing)
        + ". Verified fallback backends will be used."
    )
    print(message, file=sys.stderr)


def extract_main():
    parser = argparse.ArgumentParser(
        description="Extract prompts from a document"
    )
    parser.add_argument("input_file", type=Path)
    parser.add_argument("output_file", type=Path)
    parser.add_argument("--min-prompt-probability", type=float, default=0.35)
    parser.add_argument("--min-utility", type=int, default=0)
    parser.add_argument(
        "--discard-low-probability",
        action="store_true",
        help="Exclude low-probability forensic candidates from the report.",
    )
    parser.add_argument("--db-file", type=Path, help="Optional SQLite output path")
    _add_dependency_cli_flags(parser)
    args = parser.parse_args()
    if not 0.0 <= args.min_prompt_probability <= 1.0:
        parser.error("--min-prompt-probability must be between 0 and 1")
    if not 0 <= args.min_utility <= 100:
        parser.error("--min-utility must be between 0 and 100")
    if not args.input_file.is_file():
        sys.exit(f"Input does not exist: {args.input_file}")
    input_resolved = args.input_file.resolve()
    output_resolved = args.output_file.resolve()
    if input_resolved == output_resolved:
        parser.error("output_file must not overwrite input_file")
    if args.db_file:
        db_resolved = args.db_file.resolve()
        if db_resolved == input_resolved:
            parser.error("--db-file must not overwrite input_file")
        if db_resolved == output_resolved:
            parser.error("--db-file must differ from output_file")
    engine = PromptRipper(
        minimum_prompt_probability=args.min_prompt_probability,
        minimum_utility=args.min_utility,
        keep_low_probability=not args.discard_low_probability,
    )
    report = engine.process(args.input_file)
    args.output_file.parent.mkdir(parents=True, exist_ok=True)
    _atomic_write_text(
        args.output_file,
        json.dumps(report, indent=2, ensure_ascii=False),
        encoding="utf-8",
    )
    if args.db_file:
        args.db_file.parent.mkdir(parents=True, exist_ok=True)
        save_to_sqlite(report, args.db_file)
    print(
        json.dumps(
            {
                "status": "complete",
                "output": str(args.output_file),
                "prompts": report["metadata"]["accepted_prompt_count"],
                "low_probability_candidates": report["metadata"][
                    "low_probability_candidate_count"
                ],
            }
        )
    )


def search_main():
    parser = argparse.ArgumentParser(
        description="Search prompts in a previously extracted results file"
    )
    parser.add_argument(
        "--results-file",
        type=Path,
        help="JSON file produced by extract mode",
    )
    parser.add_argument("--db-file", type=Path, help="SQLite database from extraction")
    parser.add_argument("--query", type=str, required=True)
    parser.add_argument("--top-k", type=int, default=5)
    parser.add_argument(
        "--embedding-model",
        default=DEFAULT_EMBEDDING_MODEL,
        help=(
            "Sentence Transformers model for semantic retrieval. "
            f"Default: {DEFAULT_EMBEDDING_MODEL}"
        ),
    )
    parser.add_argument(
        "--reranker-model",
        default=DEFAULT_RERANKER_MODEL,
        help=(
            "Sentence Transformers CrossEncoder reranker. "
            f"Default: {DEFAULT_RERANKER_MODEL}"
        ),
    )
    _add_dependency_cli_flags(parser)
    args = parser.parse_args()
    if args.top_k <= 0:
        parser.error("--top-k must be greater than 0")
    if not args.query.strip():
        parser.error("--query must not be empty")

    if not args.results_file and not args.db_file:
        sys.exit("Provide either --results-file or --db-file.")

    sources = []
    if args.results_file:
        sources.append(("results file", args.results_file, load_prompts_from_json))
    if args.db_file:
        sources.append(("database file", args.db_file, load_prompts_from_sqlite))

    prompts: Optional[List[Dict[str, Any]]] = None
    load_errors = []
    for label, source_path, loader in sources:
        if not source_path.is_file():
            load_errors.append(f"{label} not found: {source_path}")
            continue
        try:
            prompts = loader(source_path)
            break
        except Exception as exc:
            load_errors.append(
                f"failed to load {label} {source_path}: "
                f"{type(exc).__name__}: {exc}"
            )

    if prompts is None:
        sys.exit("Unable to load search source. " + " | ".join(load_errors))
    if not prompts:
        print(json.dumps([]))
        return

    try:
        search_idx = build_search_index(
            prompts,
            embedding_model_name=args.embedding_model,
            reranker_model_name=args.reranker_model,
        )
        results = hybrid_search(args.query, prompts, args.top_k, search_idx)
    except Exception as e:
        sys.exit(f"Search failed: {e}")

    print(json.dumps(results, indent=2, ensure_ascii=False))


def doctor_main() -> None:
    """Print machine-readable dependency/backend diagnostics."""
    parser = argparse.ArgumentParser(
        description="Inspect Prompt Ripper runtime dependencies"
    )
    parser.parse_args()

    _load_third_party_modules()
    modules = {
        "fitz": fitz,
        "numpy": np,
        "pytesseract": pytesseract,
        "Pillow": Image,
        "python-docx": Document,
        "rapidfuzz": fuzz,
        "opencv": cv2,
        "sentence-transformers": SentenceTransformer,
        "faiss": faiss,
        "bm25s": bm25s,
        "rank-bm25": BM25Okapi,
        "scikit-learn": TfidfVectorizer,
    }

    status: Dict[str, Any] = {
        "python": sys.version.split()[0],
        "executable": sys.executable,
        "auto_install_enabled": _auto_install_enabled(sys.argv),
        "tesseract_binary": shutil.which("tesseract"),
        "sqlite_version": sqlite3.sqlite_version,
        "modules": {},
    }
    for name, value in modules.items():
        status["modules"][name] = {"available": value is not None}

    if pytesseract is not None and shutil.which("tesseract"):
        try:
            status["tesseract_version"] = str(
                pytesseract.get_tesseract_version()
            )
        except Exception as exc:
            status["tesseract_version_error"] = str(exc)

    print(json.dumps(status, indent=2, ensure_ascii=False))


def install_deps_main() -> None:
    """
    Explicitly install/upgrade the production dependency stack.

    Normal extract/search commands already bootstrap missing packages. This
    command exists for pre-provisioning images, notebooks, and CI runners.
    """
    parser = argparse.ArgumentParser(
        description="Install Prompt Ripper runtime dependencies"
    )
    parser.add_argument(
        "--mode",
        choices=("extract", "search", "all"),
        default="all",
    )
    parser.add_argument(
        "--upgrade",
        action="store_true",
        help="Upgrade already-installed packages within supported ranges.",
    )
    args = parser.parse_args()

    requirements = list(CORE_DEPENDENCIES.values())
    if args.mode in {"extract", "all"}:
        requirements.extend(EXTRACTION_QUALITY_DEPENDENCIES.values())
    if args.mode in {"search", "all"}:
        requirements.extend(SEARCH_QUALITY_DEPENDENCIES.values())

    ok, diagnostic = _pip_install(requirements, upgrade=args.upgrade)
    if not ok:
        sys.exit("Dependency installation failed:\n" + diagnostic)

    _load_third_party_modules()
    print(
        json.dumps(
            {
                "status": "complete",
                "mode": args.mode,
                "upgraded": bool(args.upgrade),
                "requirements": list(dict.fromkeys(requirements)),
            },
            indent=2,
        )
    )


def main():
    # Preserve both original interfaces:
    #   prompt_ripper.py INPUT OUTPUT ...
    #   prompt_ripper.py search --results-file ... --query ...
    # Additional maintenance commands are additive.
    if len(sys.argv) > 1 and sys.argv[1] == "doctor":
        sys.argv.pop(1)
        doctor_main()
        return

    if len(sys.argv) > 1 and sys.argv[1] == "install-deps":
        sys.argv.pop(1)
        install_deps_main()
        return

    # Help must never mutate the environment or trigger package/model installs.
    if any(arg in {"-h", "--help"} for arg in sys.argv[1:]):
        if len(sys.argv) > 1 and sys.argv[1] == "search":
            sys.argv.pop(1)
            search_main()
        else:
            extract_main()
        return

    mode = "search" if len(sys.argv) > 1 and sys.argv[1] == "search" else "extract"
    auto_install = _auto_install_enabled(sys.argv)
    try:
        input_path = (
            Path(sys.argv[1])
            if mode == "extract" and len(sys.argv) > 1
            else None
        )
        dep_status = ensure_runtime_dependencies(
            mode,
            auto_install=auto_install,
            include_quality=True,
            input_path=input_path,
        )
    except Exception as exc:
        sys.exit(f"Dependency bootstrap failed: {exc}")
    _emit_dependency_status(dep_status)

    if mode == "search":
        sys.argv.pop(1)
        search_main()
    else:
        extract_main()


if __name__ == "__main__":
    main()
