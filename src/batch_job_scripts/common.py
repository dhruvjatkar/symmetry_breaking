"""
Shared helpers for large `n=4` batch campaigns.

The new batch scripts store one current status file per Boolean function, one
result file per `(function, mode)`, and optional rerun markers for any mode
that times out or errors.
"""

from __future__ import annotations

import json
import os
import platform
import socket
import subprocess
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, Iterable, List, Sequence

import numpy as np


VALID_MODES = ("sb", "nosb")
DEFAULT_MODE_ORDER = ("sb", "nosb")
DEFAULT_TIMEOUT_S = 3600
BUCKET_WIDTH = 1000


def utcnow_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def timestamp_slug() -> str:
    return datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def normalize_mode(mode: str) -> str:
    key = (mode or "").strip().lower()
    if key not in VALID_MODES:
        raise ValueError(f"Unknown mode: {mode!r}. Expected one of {VALID_MODES}.")
    return key


def parse_mode_list(raw: str | Sequence[str] | None) -> List[str]:
    if raw is None:
        return list(DEFAULT_MODE_ORDER)
    if isinstance(raw, str):
        items = [item.strip() for item in raw.split(",") if item.strip()]
    else:
        items = [str(item).strip() for item in raw if str(item).strip()]
    modes: List[str] = []
    for item in items:
        mode = normalize_mode(item)
        if mode not in modes:
            modes.append(mode)
    if not modes:
        raise ValueError("At least one mode must be selected.")
    return modes


def symmetry_breaking_for_mode(mode: str) -> bool:
    return normalize_mode(mode) == "sb"


def truth_table_length(n_bits: int) -> int:
    return 1 << int(n_bits)


def total_functions(n_bits: int) -> int:
    return 1 << truth_table_length(n_bits)


def truth_vector_from_index(function_idx: int, n_bits: int) -> np.ndarray:
    length = truth_table_length(n_bits)
    bits = format(int(function_idx), f"0{length}b")
    return np.fromiter((1 if ch == "1" else 0 for ch in bits), dtype=np.uint8)


def shard_bucket(function_idx: int) -> str:
    return f"{int(function_idx) // BUCKET_WIDTH:03d}"


def campaign_dir(results_root: str | Path, n_bits: int) -> Path:
    return Path(results_root).expanduser().resolve() / f"n{int(n_bits)}"


def status_path(results_root: str | Path, n_bits: int, function_idx: int) -> Path:
    return campaign_dir(results_root, n_bits) / "status" / shard_bucket(function_idx) / f"{int(function_idx):05d}.json"


def attempt_log_path(results_root: str | Path, n_bits: int, function_idx: int, mode: str, stamp: str) -> Path:
    return (
        campaign_dir(results_root, n_bits)
        / "attempts"
        / shard_bucket(function_idx)
        / f"{int(function_idx):05d}_{normalize_mode(mode)}_{stamp}.json"
    )


def mode_result_npz_path(results_root: str | Path, n_bits: int, mode: str, function_idx: int) -> Path:
    mode = normalize_mode(mode)
    return (
        campaign_dir(results_root, n_bits)
        / mode
        / "final"
        / shard_bucket(function_idx)
        / f"{int(function_idx):05d}.npz"
    )


def mode_result_json_path(results_root: str | Path, n_bits: int, mode: str, function_idx: int) -> Path:
    mode = normalize_mode(mode)
    return (
        campaign_dir(results_root, n_bits)
        / mode
        / "final"
        / shard_bucket(function_idx)
        / f"{int(function_idx):05d}.json"
    )


def rerun_marker_path(results_root: str | Path, n_bits: int, marker_kind: str, function_idx: int) -> Path:
    kind = normalize_mode(marker_kind) if marker_kind != "paired" else "paired"
    return (
        campaign_dir(results_root, n_bits)
        / "to_be_rerun"
        / kind
        / shard_bucket(function_idx)
        / f"{int(function_idx):05d}.json"
    )


def summaries_dir(results_root: str | Path, n_bits: int) -> Path:
    return campaign_dir(results_root, n_bits) / "summaries"


def ensure_layout(results_root: str | Path, n_bits: int) -> Path:
    root = campaign_dir(results_root, n_bits)
    dirs = [
        root / "status",
        root / "attempts",
        root / "sb" / "final",
        root / "nosb" / "final",
        root / "to_be_rerun" / "sb",
        root / "to_be_rerun" / "nosb",
        root / "to_be_rerun" / "paired",
        root / "summaries",
    ]
    for directory in dirs:
        directory.mkdir(parents=True, exist_ok=True)
    return root


def _jsonable(value: Any) -> Any:
    if isinstance(value, Path):
        return str(value)
    if isinstance(value, np.generic):
        return value.item()
    if isinstance(value, np.ndarray):
        return value.tolist()
    if isinstance(value, dict):
        return {str(k): _jsonable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_jsonable(v) for v in value]
    return value


def read_json(path: str | Path, default: Any = None) -> Any:
    file_path = Path(path)
    if not file_path.exists():
        return default
    with file_path.open("r", encoding="utf-8") as fh:
        return json.load(fh)


def write_json_atomic(path: str | Path, payload: Dict[str, Any]) -> None:
    file_path = Path(path)
    file_path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", delete=False, dir=file_path.parent, encoding="utf-8") as tmp:
        json.dump(_jsonable(payload), tmp, indent=2, sort_keys=True)
        tmp.write("\n")
        tmp_path = Path(tmp.name)
    os.replace(tmp_path, file_path)


def write_npz_atomic(path: str | Path, **arrays: np.ndarray) -> None:
    file_path = Path(path)
    file_path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(delete=False, dir=file_path.parent, suffix=".npz") as tmp:
        tmp_path = Path(tmp.name)
    np.savez_compressed(tmp_path, **arrays)
    os.replace(tmp_path, file_path)


def remove_file(path: str | Path) -> None:
    try:
        Path(path).unlink()
    except FileNotFoundError:
        pass


def clip_text(text: str | None, max_chars: int = 4000) -> str | None:
    if text is None:
        return None
    if len(text) <= max_chars:
        return text
    return text[-max_chars:]


def read_cpu_model() -> str:
    proc_cpuinfo = Path("/proc/cpuinfo")
    if proc_cpuinfo.exists():
        try:
            for line in proc_cpuinfo.read_text(encoding="utf-8", errors="ignore").splitlines():
                if ":" in line:
                    key, value = line.split(":", 1)
                    if key.strip().lower() == "model name":
                        return value.strip()
        except Exception:
            pass

    if platform.system().lower() == "darwin":
        try:
            out = subprocess.run(
                ["sysctl", "-n", "machdep.cpu.brand_string"],
                check=False,
                capture_output=True,
                text=True,
            )
            model = out.stdout.strip()
            if model:
                return model
        except Exception:
            pass

    return platform.processor() or "unknown-cpu"


def node_metadata() -> Dict[str, Any]:
    hostname = socket.gethostname()
    cpu_count = os.cpu_count() or 1
    cpu_model = read_cpu_model()
    metadata = {
        "hostname": hostname,
        "slurm_nodename": os.environ.get("SLURMD_NODENAME"),
        "platform_system": platform.system(),
        "platform_release": platform.release(),
        "platform_machine": platform.machine(),
        "platform_version": platform.version(),
        "cpu_model": cpu_model,
        "cpu_count": cpu_count,
        "slurm_job_id": os.environ.get("SLURM_JOB_ID"),
        "slurm_array_job_id": os.environ.get("SLURM_ARRAY_JOB_ID"),
        "slurm_array_task_id": os.environ.get("SLURM_ARRAY_TASK_ID"),
        "slurm_job_name": os.environ.get("SLURM_JOB_NAME"),
        "slurm_cluster_name": os.environ.get("SLURM_CLUSTER_NAME"),
    }
    metadata["hardware_signature"] = "|".join(
        [
            metadata["platform_system"],
            metadata["platform_machine"],
            metadata["cpu_model"],
            str(metadata["cpu_count"]),
        ]
    )
    return metadata


def base_mode_status(mode: str) -> Dict[str, Any]:
    return {
        "mode": normalize_mode(mode),
        "symmetry_breaking": symmetry_breaking_for_mode(mode),
        "status": "not_started",
        "attempt_count": 0,
        "elapsed_s": None,
        "timeout_s": None,
        "min_gates": None,
        "num_min_circuits": None,
        "result_npz_path": None,
        "result_json_path": None,
        "hostname": None,
        "hardware_signature": None,
        "job_id": None,
        "last_error": None,
        "last_return_code": None,
        "last_attempt_started_at": None,
        "last_attempt_finished_at": None,
    }


def base_status(function_idx: int, n_bits: int) -> Dict[str, Any]:
    return {
        "function_idx": int(function_idx),
        "n_bits": int(n_bits),
        "truth_table_length": truth_table_length(n_bits),
        "created_at": utcnow_iso(),
        "updated_at": utcnow_iso(),
        "modes": {mode: base_mode_status(mode) for mode in VALID_MODES},
        "pair": {
            "status": "not_started",
            "same_hostname": None,
            "same_hardware_signature": None,
            "speedup_exact": None,
            "speedup_lower_bound": None,
            "timed_out_modes": [],
            "error_modes": [],
            "incomplete_modes": list(VALID_MODES),
        },
    }


def load_status(results_root: str | Path, n_bits: int, function_idx: int) -> Dict[str, Any]:
    status = read_json(status_path(results_root, n_bits, function_idx), default=None)
    if status is None:
        return base_status(function_idx, n_bits)

    merged = base_status(function_idx, n_bits)
    merged.update({k: v for k, v in status.items() if k not in {"modes", "pair"}})
    merged_modes = merged["modes"]
    for mode in VALID_MODES:
        if "modes" in status and mode in status["modes"]:
            merged_modes[mode].update(status["modes"][mode])
    if "pair" in status:
        merged["pair"].update(status["pair"])
    return merged


def update_pair_summary(status: Dict[str, Any], timeout_s: int) -> Dict[str, Any]:
    pair = status.setdefault("pair", {})
    modes = status["modes"]

    timed_out = [mode for mode in VALID_MODES if modes[mode]["status"] == "timeout"]
    errors = [mode for mode in VALID_MODES if modes[mode]["status"] == "error"]
    incomplete = [mode for mode in VALID_MODES if modes[mode]["status"] != "completed"]

    if all(modes[mode]["status"] == "completed" for mode in VALID_MODES):
        pair_status = "completed"
    elif timed_out or errors:
        pair_status = "needs_rerun"
    elif all(modes[mode]["status"] == "not_started" for mode in VALID_MODES):
        pair_status = "not_started"
    else:
        pair_status = "partial"

    pair["status"] = pair_status
    pair["timed_out_modes"] = timed_out
    pair["error_modes"] = errors
    pair["incomplete_modes"] = incomplete

    hostnames = [modes[mode].get("hostname") for mode in VALID_MODES]
    pair["same_hostname"] = None if any(host is None for host in hostnames) else len(set(hostnames)) == 1

    signatures = [modes[mode].get("hardware_signature") for mode in VALID_MODES]
    pair["same_hardware_signature"] = (
        None if any(signature is None for signature in signatures) else len(set(signatures)) == 1
    )

    sb_elapsed = modes["sb"].get("elapsed_s")
    nosb_elapsed = modes["nosb"].get("elapsed_s")
    pair["speedup_exact"] = None
    pair["speedup_lower_bound"] = None

    if (
        modes["sb"]["status"] == "completed"
        and modes["nosb"]["status"] == "completed"
        and sb_elapsed is not None
        and sb_elapsed > 0
        and nosb_elapsed is not None
    ):
        pair["speedup_exact"] = float(nosb_elapsed) / float(sb_elapsed)
    elif (
        modes["sb"]["status"] == "completed"
        and modes["nosb"]["status"] == "timeout"
        and sb_elapsed is not None
        and sb_elapsed > 0
    ):
        pair["speedup_lower_bound"] = float(timeout_s) / float(sb_elapsed)

    status["updated_at"] = utcnow_iso()
    return status


def write_status(results_root: str | Path, n_bits: int, function_idx: int, status: Dict[str, Any]) -> None:
    write_json_atomic(status_path(results_root, n_bits, function_idx), status)


def read_function_indices(manifest_path: str | Path) -> List[int]:
    ids: List[int] = []
    with Path(manifest_path).open("r", encoding="utf-8") as fh:
        for raw_line in fh:
            line = raw_line.split("#", 1)[0].strip()
            if not line:
                continue
            ids.append(int(line))
    return ids


def write_function_indices(manifest_path: str | Path, function_ids: Iterable[int]) -> None:
    file_path = Path(manifest_path)
    file_path.parent.mkdir(parents=True, exist_ok=True)
    with file_path.open("w", encoding="utf-8") as fh:
        for function_idx in function_ids:
            fh.write(f"{int(function_idx)}\n")
