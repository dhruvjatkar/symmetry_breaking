"""
Run a shard of Boolean functions, typically with both `sb` and `nosb`.

Each mode is launched in its own child process so the parent can apply a hard
per-mode timeout and leave behind structured rerun markers.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List


if __package__ in {None, ""}:
    REPO_ROOT = Path(__file__).resolve().parents[2]
    if str(REPO_ROOT) not in sys.path:
        sys.path.insert(0, str(REPO_ROOT))
    from src.batch_job_scripts.common import (
        attempt_log_path,
        clip_text,
        ensure_layout,
        load_status,
        mode_result_json_path,
        node_metadata,
        parse_mode_list,
        read_function_indices,
        remove_file,
        rerun_marker_path,
        status_path,
        timestamp_slug,
        total_functions,
        update_pair_summary,
        utcnow_iso,
        write_json_atomic,
        write_status,
    )
else:
    REPO_ROOT = Path(__file__).resolve().parents[2]
    from .common import (
        attempt_log_path,
        clip_text,
        ensure_layout,
        load_status,
        mode_result_json_path,
        node_metadata,
        parse_mode_list,
        read_function_indices,
        remove_file,
        rerun_marker_path,
        status_path,
        timestamp_slug,
        total_functions,
        update_pair_summary,
        utcnow_iso,
        write_json_atomic,
        write_status,
    )


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Run a shard of paired sb/nosb SAT jobs.")
    parser.add_argument("--results-root", type=Path, default=Path(__file__).resolve().parent / "results")
    parser.add_argument("--n-bits", type=int, default=4)
    parser.add_argument("--rmax", type=int, default=16)
    parser.add_argument("--order", default="MSBfirst")
    parser.add_argument("--solver", default="glucose")
    parser.add_argument("--modes", default="sb,nosb", help="Comma-separated subset of: sb,nosb")
    parser.add_argument("--mode-timeout-s", type=int, default=3600)
    parser.add_argument("--max-workers", type=int, default=None)
    parser.add_argument("--manifest-path", type=Path, default=None)
    parser.add_argument("--start-idx", type=int, default=None)
    parser.add_argument("--end-idx", type=int, default=None)
    parser.add_argument("--shard-id", type=int, default=None)
    parser.add_argument("--num-shards", type=int, default=None)
    parser.add_argument("--max-functions", type=int, default=None)
    parser.add_argument("--max-job-seconds", type=int, default=None)
    parser.add_argument("--drain-buffer-s", type=int, default=900)
    parser.add_argument(
        "--overwrite-completed",
        action="store_true",
        help="Re-run modes even if their result files already exist.",
    )
    return parser


def _load_function_ids(args: argparse.Namespace) -> List[int]:
    selection_flags = [
        args.manifest_path is not None,
        args.start_idx is not None or args.end_idx is not None,
        args.shard_id is not None or args.num_shards is not None,
    ]
    if sum(bool(flag) for flag in selection_flags) > 1:
        raise ValueError("Use only one of manifest, explicit range, or shard selection.")

    if args.manifest_path is not None:
        ids = read_function_indices(args.manifest_path)
    elif args.start_idx is not None or args.end_idx is not None:
        if args.start_idx is None or args.end_idx is None:
            raise ValueError("Both --start-idx and --end-idx are required for range selection.")
        if args.end_idx < args.start_idx:
            raise ValueError("--end-idx must be >= --start-idx.")
        ids = list(range(int(args.start_idx), int(args.end_idx) + 1))
    elif args.shard_id is not None or args.num_shards is not None:
        if args.shard_id is None or args.num_shards is None:
            raise ValueError("Both --shard-id and --num-shards are required for shard selection.")
        if args.num_shards <= 0:
            raise ValueError("--num-shards must be positive.")
        if not (0 <= args.shard_id < args.num_shards):
            raise ValueError("--shard-id must satisfy 0 <= shard-id < num-shards.")
        ids = [
            function_idx
            for function_idx in range(total_functions(args.n_bits))
            if function_idx % int(args.num_shards) == int(args.shard_id)
        ]
    else:
        ids = list(range(total_functions(args.n_bits)))

    if args.max_functions is not None:
        ids = ids[: int(args.max_functions)]

    return ids


def _mode_completed(mode_state: Dict[str, Any]) -> bool:
    if mode_state.get("status") != "completed":
        return False
    npz_path = mode_state.get("result_npz_path")
    json_path = mode_state.get("result_json_path")
    return bool(npz_path and json_path and Path(npz_path).exists() and Path(json_path).exists())


def _child_command(args: argparse.Namespace, function_idx: int, mode: str) -> List[str]:
    return [
        sys.executable,
        "-m",
        "src.batch_job_scripts.run_single_mode",
        "--results-root",
        str(args.results_root),
        "--function-idx",
        str(int(function_idx)),
        "--mode",
        mode,
        "--n-bits",
        str(int(args.n_bits)),
        "--rmax",
        str(int(args.rmax)),
        "--order",
        args.order,
        "--solver",
        args.solver,
    ]


def _write_mode_rerun_marker(
    args: argparse.Namespace,
    function_idx: int,
    mode: str,
    payload: Dict[str, Any],
) -> None:
    write_json_atomic(rerun_marker_path(args.results_root, args.n_bits, mode, function_idx), payload)


def _remove_mode_rerun_marker(args: argparse.Namespace, function_idx: int, mode: str) -> None:
    remove_file(rerun_marker_path(args.results_root, args.n_bits, mode, function_idx))


def _write_paired_rerun_marker(args: argparse.Namespace, function_idx: int, payload: Dict[str, Any]) -> None:
    write_json_atomic(rerun_marker_path(args.results_root, args.n_bits, "paired", function_idx), payload)


def _remove_paired_rerun_marker(args: argparse.Namespace, function_idx: int) -> None:
    remove_file(rerun_marker_path(args.results_root, args.n_bits, "paired", function_idx))


def _run_mode(
    args: argparse.Namespace,
    function_idx: int,
    mode: str,
    status: Dict[str, Any],
    runner_node: Dict[str, Any],
) -> Dict[str, Any]:
    mode_state = status["modes"][mode]
    if not args.overwrite_completed and _mode_completed(mode_state):
        return {
            "mode": mode,
            "status": "skipped_existing",
            "elapsed_s": mode_state.get("elapsed_s"),
            "min_gates": mode_state.get("min_gates"),
            "num_min_circuits": mode_state.get("num_min_circuits"),
        }

    command = _child_command(args, function_idx, mode)
    started_at = utcnow_iso()
    started = time.monotonic()
    stamp = timestamp_slug()

    mode_state["attempt_count"] = int(mode_state.get("attempt_count", 0)) + 1
    mode_state["timeout_s"] = int(args.mode_timeout_s)
    mode_state["last_attempt_started_at"] = started_at
    status["updated_at"] = utcnow_iso()
    write_status(args.results_root, args.n_bits, function_idx, status)

    attempt_payload: Dict[str, Any] = {
        "function_idx": int(function_idx),
        "mode": mode,
        "command": command,
        "started_at": started_at,
        "timeout_s": int(args.mode_timeout_s),
        "runner_node": runner_node,
    }

    try:
        completed = subprocess.run(
            command,
            cwd=REPO_ROOT,
            check=False,
            capture_output=True,
            text=True,
            timeout=int(args.mode_timeout_s),
        )
        elapsed_s = time.monotonic() - started
        finished_at = utcnow_iso()
        result_json = mode_result_json_path(args.results_root, args.n_bits, mode, function_idx)

        if completed.returncode == 0 and result_json.exists():
            payload = json.loads(result_json.read_text(encoding="utf-8"))
            payload.setdefault("elapsed_s", elapsed_s)
            mode_state.update(
                {
                    "status": "completed",
                    "elapsed_s": float(payload["elapsed_s"]),
                    "min_gates": payload.get("min_gates"),
                    "num_min_circuits": payload.get("num_min_circuits"),
                    "result_npz_path": payload.get("result_npz_path"),
                    "result_json_path": payload.get("result_json_path"),
                    "hostname": payload.get("hostname"),
                    "hardware_signature": payload.get("hardware_signature"),
                    "job_id": payload.get("job_id"),
                    "last_error": None,
                    "last_return_code": 0,
                    "last_attempt_finished_at": finished_at,
                }
            )
            attempt_payload.update(
                {
                    "status": "completed",
                    "finished_at": finished_at,
                    "elapsed_s": float(payload["elapsed_s"]),
                    "return_code": 0,
                    "summary": payload,
                }
            )
            _remove_mode_rerun_marker(args, function_idx, mode)
            result = {
                "mode": mode,
                "status": "completed",
                "elapsed_s": float(payload["elapsed_s"]),
                "min_gates": payload.get("min_gates"),
                "num_min_circuits": payload.get("num_min_circuits"),
            }
        else:
            stderr_text = clip_text(completed.stderr)
            stdout_text = clip_text(completed.stdout)
            error_message = stderr_text or stdout_text or f"Child exited with return code {completed.returncode}."
            mode_state.update(
                {
                    "status": "error",
                    "elapsed_s": float(elapsed_s),
                    "hostname": runner_node["hostname"],
                    "hardware_signature": runner_node["hardware_signature"],
                    "job_id": runner_node.get("slurm_job_id"),
                    "last_error": error_message,
                    "last_return_code": int(completed.returncode),
                    "last_attempt_finished_at": finished_at,
                }
            )
            attempt_payload.update(
                {
                    "status": "error",
                    "finished_at": finished_at,
                    "elapsed_s": float(elapsed_s),
                    "return_code": int(completed.returncode),
                    "stdout_tail": stdout_text,
                    "stderr_tail": stderr_text,
                }
            )
            _write_mode_rerun_marker(
                args,
                function_idx,
                mode,
                {
                    "function_idx": int(function_idx),
                    "mode": mode,
                    "reason": "error",
                    "last_error": error_message,
                    "elapsed_s": float(elapsed_s),
                    "timeout_s": int(args.mode_timeout_s),
                    "hostname": runner_node["hostname"],
                    "hardware_signature": runner_node["hardware_signature"],
                    "updated_at": finished_at,
                },
            )
            result = {"mode": mode, "status": "error", "elapsed_s": float(elapsed_s)}
    except subprocess.TimeoutExpired as exc:
        elapsed_s = time.monotonic() - started
        finished_at = utcnow_iso()
        timeout_message = f"Timed out after {int(args.mode_timeout_s)} seconds."
        mode_state.update(
            {
                "status": "timeout",
                "elapsed_s": float(elapsed_s),
                "timeout_s": int(args.mode_timeout_s),
                "hostname": runner_node["hostname"],
                "hardware_signature": runner_node["hardware_signature"],
                "job_id": runner_node.get("slurm_job_id"),
                "last_error": timeout_message,
                "last_return_code": None,
                "last_attempt_finished_at": finished_at,
            }
        )
        attempt_payload.update(
            {
                "status": "timeout",
                "finished_at": finished_at,
                "elapsed_s": float(elapsed_s),
                "stdout_tail": clip_text(exc.stdout),
                "stderr_tail": clip_text(exc.stderr),
            }
        )
        _write_mode_rerun_marker(
            args,
            function_idx,
            mode,
            {
                "function_idx": int(function_idx),
                "mode": mode,
                "reason": "timeout",
                "elapsed_s": float(elapsed_s),
                "timeout_s": int(args.mode_timeout_s),
                "hostname": runner_node["hostname"],
                "hardware_signature": runner_node["hardware_signature"],
                "updated_at": finished_at,
            },
        )
        result = {"mode": mode, "status": "timeout", "elapsed_s": float(elapsed_s)}
    except Exception as exc:
        elapsed_s = time.monotonic() - started
        finished_at = utcnow_iso()
        error_message = str(exc)
        mode_state.update(
            {
                "status": "error",
                "elapsed_s": float(elapsed_s),
                "hostname": runner_node["hostname"],
                "hardware_signature": runner_node["hardware_signature"],
                "job_id": runner_node.get("slurm_job_id"),
                "last_error": error_message,
                "last_return_code": None,
                "last_attempt_finished_at": finished_at,
            }
        )
        attempt_payload.update(
            {
                "status": "error",
                "finished_at": finished_at,
                "elapsed_s": float(elapsed_s),
                "stderr_tail": clip_text(error_message),
            }
        )
        _write_mode_rerun_marker(
            args,
            function_idx,
            mode,
            {
                "function_idx": int(function_idx),
                "mode": mode,
                "reason": "error",
                "last_error": error_message,
                "elapsed_s": float(elapsed_s),
                "timeout_s": int(args.mode_timeout_s),
                "hostname": runner_node["hostname"],
                "hardware_signature": runner_node["hardware_signature"],
                "updated_at": finished_at,
            },
        )
        result = {"mode": mode, "status": "error", "elapsed_s": float(elapsed_s)}

    status = update_pair_summary(status, int(args.mode_timeout_s))
    write_status(args.results_root, args.n_bits, function_idx, status)

    paired_payload = read_status_payload(args, function_idx, status)
    if status["pair"]["status"] == "needs_rerun":
        _write_paired_rerun_marker(args, function_idx, paired_payload)
    else:
        _remove_paired_rerun_marker(args, function_idx)

    write_json_atomic(
        attempt_log_path(args.results_root, args.n_bits, function_idx, mode, stamp),
        attempt_payload,
    )

    return result


def read_status_payload(args: argparse.Namespace, function_idx: int, status: Dict[str, Any]) -> Dict[str, Any]:
    payload = dict(status)
    payload["status_path"] = str(status_path(args.results_root, args.n_bits, function_idx))
    return payload


def _process_function(args: argparse.Namespace, function_idx: int, modes: List[str], runner_node: Dict[str, Any]) -> Dict[str, Any]:
    status = load_status(args.results_root, args.n_bits, function_idx)
    mode_results = []
    for mode in modes:
        result = _run_mode(args, function_idx, mode, status, runner_node)
        status = load_status(args.results_root, args.n_bits, function_idx)
        mode_results.append(result)

    status = load_status(args.results_root, args.n_bits, function_idx)
    return {
        "function_idx": int(function_idx),
        "mode_results": mode_results,
        "pair_status": status["pair"]["status"],
        "same_hostname": status["pair"]["same_hostname"],
        "same_hardware_signature": status["pair"]["same_hardware_signature"],
        "speedup_exact": status["pair"]["speedup_exact"],
        "speedup_lower_bound": status["pair"]["speedup_lower_bound"],
    }


def _can_launch_more(job_started: float, args: argparse.Namespace, modes: List[str]) -> bool:
    if args.max_job_seconds is None:
        return True
    latest_launch = job_started + int(args.max_job_seconds) - int(args.drain_buffer_s) - (len(modes) * int(args.mode_timeout_s))
    return time.monotonic() <= latest_launch


def _format_result(result: Dict[str, Any], index: int, total: int) -> str:
    mode_bits = []
    for mode_result in result["mode_results"]:
        elapsed = mode_result.get("elapsed_s")
        elapsed_text = "" if elapsed is None else f":{elapsed:.2f}s"
        mode_bits.append(f"{mode_result['mode']}={mode_result['status']}{elapsed_text}")

    extras = []
    if result.get("speedup_exact") is not None:
        extras.append(f"speedup={result['speedup_exact']:.3f}x")
    elif result.get("speedup_lower_bound") is not None:
        extras.append(f"speedup>={result['speedup_lower_bound']:.3f}x")
    if result.get("same_hostname") is not None:
        extras.append(f"same_host={result['same_hostname']}")
    if result.get("same_hardware_signature") is not None:
        extras.append(f"same_hw={result['same_hardware_signature']}")

    suffix = ""
    if extras:
        suffix = " | " + " | ".join(extras)
    return (
        f"[{index}/{total}] function={result['function_idx']} | "
        + " ".join(mode_bits)
        + f" | pair={result['pair_status']}{suffix}"
    )


def main() -> int:
    args = _build_parser().parse_args()
    ensure_layout(args.results_root, args.n_bits)
    modes = parse_mode_list(args.modes)
    function_ids = _load_function_ids(args)
    total = len(function_ids)
    if total == 0:
        print("No function IDs selected.")
        return 0

    max_workers = args.max_workers or (os.cpu_count() or 1)
    max_workers = max(1, min(int(max_workers), total))
    runner_node = node_metadata()

    print(
        f"Starting shard with {total} functions | modes={','.join(modes)} | "
        f"workers={max_workers} | timeout={int(args.mode_timeout_s)}s | host={runner_node['hostname']}"
    )

    job_started = time.monotonic()
    submitted = 0
    completed = 0
    closed_submissions = False
    future_to_idx: Dict[concurrent.futures.Future[Dict[str, Any]], int] = {}
    pending_ids = iter(function_ids)

    with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as executor:
        while True:
            while (not closed_submissions) and len(future_to_idx) < max_workers:
                if not _can_launch_more(job_started, args, modes):
                    closed_submissions = True
                    print("Stopping new launches to honor the job drain buffer.")
                    break
                try:
                    function_idx = next(pending_ids)
                except StopIteration:
                    closed_submissions = True
                    break
                future = executor.submit(_process_function, args, function_idx, modes, runner_node)
                future_to_idx[future] = function_idx
                submitted += 1

            if not future_to_idx:
                break

            done, _pending = concurrent.futures.wait(
                future_to_idx,
                return_when=concurrent.futures.FIRST_COMPLETED,
            )
            for future in done:
                function_idx = future_to_idx.pop(future)
                completed += 1
                try:
                    result = future.result()
                    print(_format_result(result, completed, total))
                except Exception as exc:
                    print(f"[{completed}/{total}] function={function_idx} | coordinator_error={exc}")

    print(f"Finished shard: submitted={submitted}, completed={completed}, requested={total}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
