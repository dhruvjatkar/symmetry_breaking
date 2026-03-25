# PySAT SAT-Circuit Package

This directory contains the Python port of the MATLAB SAT-based NOR circuit
enumeration code.

## Layout

- `src/__init__.py`: package exports
- `src/sat_problem.py`: SAT helper class that wraps PySAT with a MATLAB-like API
- `src/min_gates_unique_sat.py`: CNF encoding and minimum-circuit enumeration
- `src/batch_job_scripts/`: batch runners and campaign utilities

There is now a single canonical code location under `src/`; the older nested
`src/src/` compatibility layer has been removed.

## Install

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r src/requirements.txt
```

## Usage

```python
from src import min_gates_unique_sat

n = 3
F = [1, 0, 0, 0, 0, 0, 0, 0]  # 3-input NOR
rmax = 15

min_gates, min_W, min_A, W_list, A_list = min_gates_unique_sat(
    n_bits=n,
    F=F,
    rmax=rmax,
    order="MSBfirst",
    solver="glucose",
)
```

Accepted solvers: `glucose`, `glucose4`, `glucose3`, `minisat`, `minisat22`.

## Notes

- The SAT builder keeps MATLAB-style 1-based indexing on its public API.
- Truth table ordering supports `MSBfirst` and `LSBfirst`.
- Minimum circuits are found by trying increasing gate counts until SAT.
- Additional minimum circuits are enumerated by blocking previously found models.


