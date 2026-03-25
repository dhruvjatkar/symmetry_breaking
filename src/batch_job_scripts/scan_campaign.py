"""
Scan a campaign directory and build comparison summaries plus rerun manifests.
"""

from __future__ import annotations

import argparse
import csv
import statistics
import sys
from pathlib import Path
from typing import Any, Dict, List


if __package__ in {None, ""}:
    REPO_ROOT = Path(__file__).resolve().parents[2]
    if str(REPO_ROOT) not in sys.path:
        sys.path.insert(0, str(REPO_ROOT))
    from src.batch_job_scripts.common import (
        base_status,
        ensure_layout,
        read_json,
        status_path,
        summaries_dir,
        total_functions,
        write_function_indices,
        write_json_atomic,
    )
else:
    from .common import (
        base_status,
        ensure_layout,
        read_json,
        status_path,
        summaries_dir,
        total_functions,
        write_function_indices,
        write_json_atomic,
    )


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Summarize a paired sb/nosb campaign.")
    parser.add_argument("--results-root", type=Path, default=Path(__file__).resolve().parent / "results")
    parser.add_argument("--n-bits", type=int, default=4)
    return parser


def _row_from_status(function_idx: int, status: Dict[str, Any], missing: bool) -> Dict[str, Any]:
    sb = status["modes"]["sb"]
    nosb = status["modes"]["nosb"]
    pair = status["pair"]

    row = {
        "function_idx": int(function_idx),
        "missing_status_file": bool(missing),
        "sb_status": sb.get("status"),
        "sb_elapsed_s": sb.get("elapsed_s"),
        "sb_min_gates": sb.get("min_gates"),
        "sb_num_min_circuits": sb.get("num_min_circuits"),
        "sb_hostname": sb.get("hostname"),
        "sb_hardware_signature": sb.get("hardware_signature"),
        "nosb_status": nosb.get("status"),
        "nosb_elapsed_s": nosb.get("elapsed_s"),
        "nosb_min_gates": nosb.get("min_gates"),
        "nosb_num_min_circuits": nosb.get("num_min_circuits"),
        "nosb_hostname": nosb.get("hostname"),
        "nosb_hardware_signature": nosb.get("hardware_signature"),
        "pair_status": "missing" if missing else pair.get("status"),
        "same_hostname": pair.get("same_hostname"),
        "same_hardware_signature": pair.get("same_hardware_signature"),
        "speedup_exact": pair.get("speedup_exact"),
        "speedup_lower_bound": pair.get("speedup_lower_bound"),
    }

    if missing:
        row["comparison_class"] = "missing"
    elif row["sb_status"] == "completed" and row["nosb_status"] == "completed":
        row["comparison_class"] = (
            "completed_same_hardware" if row["same_hardware_signature"] else "completed_hardware_mismatch"
        )
    elif row["sb_status"] == "completed" and row["nosb_status"] == "timeout":
        row["comparison_class"] = "lower_bound_available"
    elif row["sb_status"] == "timeout":
        row["comparison_class"] = "sb_timeout"
    elif row["nosb_status"] == "timeout":
        row["comparison_class"] = "nosb_timeout"
    elif row["sb_status"] == "error" or row["nosb_status"] == "error":
        row["comparison_class"] = "error"
    else:
        row["comparison_class"] = "partial"

    return row


def main() -> int:
    args = _build_parser().parse_args()
    ensure_layout(args.results_root, args.n_bits)

    total = total_functions(args.n_bits)
    rows: List[Dict[str, Any]] = []
    missing_ids: List[int] = []
    sb_timeout_ids: List[int] = []
    nosb_timeout_ids: List[int] = []
    paired_rerun_ids: List[int] = []
    hardware_mismatch_ids: List[int] = []
    exact_speedups: List[float] = []
    lower_bound_speedups: List[float] = []

    for function_idx in range(total):
        current_status = read_json(status_path(args.results_root, args.n_bits, function_idx), default=None)
        missing = current_status is None
        if missing:
            current_status = base_status(function_idx, args.n_bits)
            missing_ids.append(function_idx)

        row = _row_from_status(function_idx, current_status, missing)
        rows.append(row)

        if row["sb_status"] == "timeout":
            sb_timeout_ids.append(function_idx)
        if row["nosb_status"] == "timeout":
            nosb_timeout_ids.append(function_idx)
        if row["pair_status"] in {"needs_rerun", "partial", "missing"}:
            paired_rerun_ids.append(function_idx)
        if row["comparison_class"] == "completed_hardware_mismatch":
            hardware_mismatch_ids.append(function_idx)
        if row["speedup_exact"] is not None:
            exact_speedups.append(float(row["speedup_exact"]))
        if row["speedup_lower_bound"] is not None:
            lower_bound_speedups.append(float(row["speedup_lower_bound"]))

    summary_dir = summaries_dir(args.results_root, args.n_bits)
    summary_csv = summary_dir / "pair_summary.csv"
    fieldnames = [
        "function_idx",
        "missing_status_file",
        "sb_status",
        "sb_elapsed_s",
        "sb_min_gates",
        "sb_num_min_circuits",
        "sb_hostname",
        "sb_hardware_signature",
        "nosb_status",
        "nosb_elapsed_s",
        "nosb_min_gates",
        "nosb_num_min_circuits",
        "nosb_hostname",
        "nosb_hardware_signature",
        "pair_status",
        "same_hostname",
        "same_hardware_signature",
        "speedup_exact",
        "speedup_lower_bound",
        "comparison_class",
    ]
    with summary_csv.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.DictWriter(fh, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(rows)

    write_function_indices(summary_dir / "missing_ids.txt", missing_ids)
    write_function_indices(summary_dir / "sb_timeout_ids.txt", sb_timeout_ids)
    write_function_indices(summary_dir / "nosb_timeout_ids.txt", nosb_timeout_ids)
    write_function_indices(summary_dir / "paired_rerun_ids.txt", paired_rerun_ids)
    write_function_indices(summary_dir / "hardware_mismatch_ids.txt", hardware_mismatch_ids)

    overview = {
        "n_bits": int(args.n_bits),
        "expected_functions": int(total),
        "missing_status_files": len(missing_ids),
        "sb_completed": sum(1 for row in rows if row["sb_status"] == "completed"),
        "nosb_completed": sum(1 for row in rows if row["nosb_status"] == "completed"),
        "sb_timeouts": len(sb_timeout_ids),
        "nosb_timeouts": len(nosb_timeout_ids),
        "completed_same_hardware_pairs": sum(1 for row in rows if row["comparison_class"] == "completed_same_hardware"),
        "completed_hardware_mismatch_pairs": len(hardware_mismatch_ids),
        "lower_bound_pairs": sum(1 for row in rows if row["comparison_class"] == "lower_bound_available"),
        "exact_speedup_mean": None if not exact_speedups else statistics.mean(exact_speedups),
        "exact_speedup_median": None if not exact_speedups else statistics.median(exact_speedups),
        "lower_bound_speedup_mean": None if not lower_bound_speedups else statistics.mean(lower_bound_speedups),
        "lower_bound_speedup_median": None if not lower_bound_speedups else statistics.median(lower_bound_speedups),
        "summary_csv": str(summary_csv),
    }
    write_json_atomic(summary_dir / "overview.json", overview)

    print(f"Wrote {summary_csv}")
    print(f"Missing functions: {len(missing_ids)}")
    print(f"SB timeouts: {len(sb_timeout_ids)} | no-SB timeouts: {len(nosb_timeout_ids)}")
    print(f"Completed same-hardware pairs: {overview['completed_same_hardware_pairs']}")
    print(f"Hardware mismatches: {len(hardware_mismatch_ids)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
