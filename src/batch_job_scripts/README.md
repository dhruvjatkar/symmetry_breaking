# Batch Campaign Scripts

This directory now contains a generic batch framework for comparing `sb` and
`nosb` on all Boolean functions for a fixed `n`.

## Main entry points

- `python -m src.batch_job_scripts.run_paired_shard`
  Runs a shard of function IDs. By default it runs both `sb` and `nosb`
  sequentially for each function so the pair is measured on the same node.
- `python -m src.batch_job_scripts.scan_campaign`
  Scans all current status files and writes campaign-wide summaries plus rerun
  manifests.

## Active vs archived

The active batch framework is the small set of top-level modules in this
directory:

- `run_paired_shard.py`
- `run_single_mode.py`
- `scan_campaign.py`
- `common.py`

Older copied range-based scripts have been moved to `archive/` so they remain
available for reference without cluttering the main workflow.

## Output layout

Results live under `src/batch_job_scripts/results/n4/` by default.

- `status/<bucket>/<idx>.json`
  Current per-function status with both modes and pair-level comparison fields.
- `attempts/<bucket>/<idx>_<mode>_<timestamp>.json`
  One log per attempt.
- `sb/final/<bucket>/<idx>.npz`
- `sb/final/<bucket>/<idx>.json`
- `nosb/final/<bucket>/<idx>.npz`
- `nosb/final/<bucket>/<idx>.json`
  Final mode outputs. The `.npz` stores stacked `W` and `A` matrices for all
  minimal circuits for that function.
- `to_be_rerun/sb/<bucket>/<idx>.json`
- `to_be_rerun/nosb/<bucket>/<idx>.json`
- `to_be_rerun/paired/<bucket>/<idx>.json`
  Rerun markers created when a mode times out or errors.
- `summaries/pair_summary.csv`
- `summaries/overview.json`
- `summaries/*.txt`
  Aggregated comparison tables and manifest files.

## Example commands

Run one shard out of 64 with a 1-hour timeout per mode and a 24-hour job wall
clock budget:

```bash
python -m src.batch_job_scripts.run_paired_shard \
  --n-bits 4 \
  --num-shards 64 \
  --shard-id 0 \
  --max-workers 32 \
  --mode-timeout-s 3600 \
  --max-job-seconds 86400 \
  --drain-buffer-s 1800
```

Rescan the campaign and regenerate summaries:

```bash
python -m src.batch_job_scripts.scan_campaign --n-bits 4
```

Re-run only the functions that still need work:

```bash
python -m src.batch_job_scripts.run_paired_shard \
  --n-bits 4 \
  --manifest-path src/batch_job_scripts/results/n4/summaries/paired_rerun_ids.txt \
  --max-workers 32 \
  --mode-timeout-s 3600
```
