"""
Compute one `(function_idx, mode)` result and write all minimal circuits.

This script is intended to be launched as a child process so the parent runner
can enforce a hard timeout per mode.
"""

from __future__ import annotations

import argparse
import contextlib
import io
import json
import sys
import time
import traceback
from pathlib import Path

import numpy as np


if __package__ in {None, ""}:
    REPO_ROOT = Path(__file__).resolve().parents[2]
    if str(REPO_ROOT) not in sys.path:
        sys.path.insert(0, str(REPO_ROOT))
    from src import min_gates_unique_sat
    from src.batch_job_scripts.common import (
        ensure_layout,
        mode_result_json_path,
        mode_result_npz_path,
        node_metadata,
        normalize_mode,
        symmetry_breaking_for_mode,
        truth_vector_from_index,
        utcnow_iso,
        write_json_atomic,
        write_npz_atomic,
    )
else:
    from src import min_gates_unique_sat
    from .common import (
        ensure_layout,
        mode_result_json_path,
        mode_result_npz_path,
        node_metadata,
        normalize_mode,
        symmetry_breaking_for_mode,
        truth_vector_from_index,
        utcnow_iso,
        write_json_atomic,
        write_npz_atomic,
    )


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Run one SAT enumeration mode for one function.")
    parser.add_argument("--results-root", type=Path, default=Path(__file__).resolve().parent / "results")
    parser.add_argument("--function-idx", type=int, required=True)
    parser.add_argument("--mode", required=True, choices=["sb", "nosb"])
    parser.add_argument("--n-bits", type=int, default=4)
    parser.add_argument("--rmax", type=int, default=16)
    parser.add_argument("--order", default="MSBfirst")
    parser.add_argument("--solver", default="glucose")
    return parser


def _stack_circuits(
    n_bits: int,
    min_gates: int,
    W_list: list[np.ndarray] | None,
    A_list: list[np.ndarray] | None,
) -> tuple[np.ndarray, np.ndarray]:
    width = max(int(min_gates), 0)
    if W_list:
        W_all = np.stack([np.asarray(W, dtype=np.uint8) for W in W_list], axis=0)
    else:
        W_all = np.zeros((0, n_bits + 1, width), dtype=np.uint8)

    if A_list:
        A_all = np.stack([np.asarray(A, dtype=np.uint8) for A in A_list], axis=0)
    else:
        A_all = np.zeros((0, width, width), dtype=np.uint8)

    return W_all, A_all


def main() -> int:
    args = _build_parser().parse_args()
    mode = normalize_mode(args.mode)
    ensure_layout(args.results_root, args.n_bits)

    function_idx = int(args.function_idx)
    started_at = utcnow_iso()
    started = time.monotonic()
    node_info = node_metadata()
    truth_table = truth_vector_from_index(function_idx, args.n_bits)
    symmetry_breaking = symmetry_breaking_for_mode(mode)

    log_sink = io.StringIO()
    try:
        with contextlib.redirect_stdout(log_sink), contextlib.redirect_stderr(log_sink):
            min_gates, _min_W, _min_A, W_list, A_list = min_gates_unique_sat(
                n_bits=args.n_bits,
                F=truth_table.tolist(),
                rmax=args.rmax,
                order=args.order,
                solver=args.solver,
                symmetry_breaking=symmetry_breaking,
            )
    except Exception:
        traceback.print_exc(file=sys.stderr)
        return 1

    finished_at = utcnow_iso()
    elapsed_s = time.monotonic() - started
    W_all, A_all = _stack_circuits(args.n_bits, min_gates, W_list, A_list)
    num_min_circuits = int(W_all.shape[0])

    npz_path = mode_result_npz_path(args.results_root, args.n_bits, mode, function_idx)
    json_path = mode_result_json_path(args.results_root, args.n_bits, mode, function_idx)

    write_npz_atomic(
        npz_path,
        W=W_all,
        A=A_all,
        truth_table=np.asarray(truth_table, dtype=np.uint8),
        min_gates=np.asarray([int(min_gates)], dtype=np.int16),
    )

    payload = {
        "function_idx": function_idx,
        "mode": mode,
        "symmetry_breaking": symmetry_breaking,
        "n_bits": int(args.n_bits),
        "rmax": int(args.rmax),
        "order": args.order,
        "solver": args.solver,
        "started_at": started_at,
        "finished_at": finished_at,
        "elapsed_s": float(elapsed_s),
        "min_gates": int(min_gates),
        "num_min_circuits": num_min_circuits,
        "result_npz_path": str(npz_path),
        "result_json_path": str(json_path),
        "hostname": node_info["hostname"],
        "hardware_signature": node_info["hardware_signature"],
        "job_id": node_info["slurm_job_id"],
        "truth_table_length": int(truth_table.shape[0]),
        "constant_zero_row_included": True,
    }
    write_json_atomic(json_path, payload)
    print(json.dumps(payload, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
