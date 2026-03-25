#!/bin/bash
#SBATCH --job-name=n4_paired
#SBATCH --partition=short
#SBATCH --array=0-63
#SBATCH --cpus-per-task=32
#SBATCH --mem=16G
#SBATCH --time=2-00:00:00
#SBATCH --output=/projects/Sontag_Lab_Storage/symmetry_breaking/slurm/logs/%A_%a.out
#SBATCH --error=/projects/Sontag_Lab_Storage/symmetry_breaking/slurm/logs/%A_%a.err

set -euo pipefail

PROJECT_DIR=/projects/Sontag_Lab_Storage/symmetry_breaking

source "${PROJECT_DIR}/.venv/bin/activate"
cd "${PROJECT_DIR}"

python -m src.batch_job_scripts.run_paired_shard \
  --n-bits 4 \
  --num-shards 64 \
  --shard-id "${SLURM_ARRAY_TASK_ID}" \
  --max-workers 32 \
  --mode-timeout-s 3600 \
  --max-job-seconds 172800 \
  --drain-buffer-s 1800
