"""
PySAT-backed SAT problem helper mirroring MATLAB satProblem.m behavior.

This module provides a SatProblem class that:
- Tracks named decision variable tensors (with sparse masks)
- Assigns DIMACS-style variable indices (1..N) to masked positions
- Accumulates CNF clauses in-memory
- Solves with a chosen PySAT backend and exposes a MATLAB-like result
- Reuses a persistent PySAT solver instance across calls (incremental mode)

Intended to be API-compatible with the MATLAB usage pattern inside
minGatesUniqueSAT, including addDecisionVariable, addClause, var, and isSat.
"""

from __future__ import annotations

from typing import Any, Dict, List, Tuple

import numpy as np

try:
    from pysat.solvers import Glucose3, Glucose4, Minisat22
except Exception as exc:  # pragma: no cover - import guidance
    raise ImportError(
        "python-sat (PySAT) is required. Install with: pip install python-sat"
    ) from exc


SolverType = Any


def _select_solver(name: str) -> SolverType:
    """Map a user-provided solver name to a PySAT solver class.

    Accepted names (case-insensitive):
    - 'glucose' -> Glucose4 (fallback to Glucose3)
    - 'glucose4' -> Glucose4
    - 'glucose3' -> Glucose3
    - 'minisat' or 'minisat22' -> Minisat22
    Default: Glucose4
    """
    key = (name or "").strip().lower()
    if key in {"glucose", "glucose4"}:
        try:
            return Glucose4
        except Exception:
            return Glucose3
    if key == "glucose3":
        return Glucose3
    if key in {"minisat", "minisat22"}:
        return Minisat22
    # default
    try:
        return Glucose4
    except Exception:
        return Glucose3


class SatProblem:
    """A minimal SAT builder compatible with the MATLAB satProblem.m API.

    Notes on indexing:
    - var() accepts 1-based indices (to mirror MATLAB). Internally we store
      numpy arrays and translate to 0-based for access.
    - addDecisionVariable takes a numeric/boolean mask; positions where mask
      is truthy receive sequential variable IDs (DIMACS-style, starting at 1).
    - addClause takes a list of integer literals (no trailing 0). Any zeros are
      filtered out automatically to keep CNF valid.
    - isSat builds the PySAT solver on first call and reuses it thereafter.
    """

    def __init__(self) -> None:
        self.decision_variables: Dict[str, np.ndarray] = {}
        self.n_decision_variables: int = 0
        self.clauses: List[List[int]] = []
        # Incremental solver state
        self._solver = None
        self._solver_name: str | None = None
        self._n_clauses_in_solver: int = 0

    # MATLAB-compatible naming
    def addDecisionVariable(self, varName: str, mask: np.ndarray) -> None:
        mask_arr = np.asarray(mask)
        mask_bool = mask_arr.astype(bool)

        first = self.n_decision_variables + 1
        count = int(mask_bool.sum())
        last = self.n_decision_variables + count
        self.n_decision_variables = last

        indices = np.zeros(mask_bool.shape, dtype=int)
        if count > 0:
            indices.flat[mask_bool.ravel()] = np.arange(first, last + 1, dtype=int)

        self.decision_variables[varName] = indices

    def addClause(self, vec: List[int]) -> None:
        if not isinstance(vec, (list, tuple)):
            raise TypeError("Clause must be a list/tuple of integers")
        # filter out zeros silently (MATLAB sometimes passes 0 for non-variables)
        clause = [int(l) for l in vec if int(l) != 0]
        if len(clause) == 0:
            # A pure-zero clause would be invalid; skip it.
            return
        self.clauses.append(clause)
        # If a solver exists, add incrementally
        if self._solver is not None:
            try:
                self._solver.add_clause(clause)
                self._n_clauses_in_solver += 1
            except Exception:
                # Fallback: mark out-of-sync; rebuild on next solve
                self._solver = None
                self._solver_name = None
                self._n_clauses_in_solver = 0

    # MATLAB-compatible naming
    def var(self, varName: str, *idx: int) -> int:
        arr = self.decision_variables[varName]
        if len(idx) == 0:
            raise ValueError("Index required for var() access")
        # convert 1-based -> 0-based
        zero_based: Tuple[int, ...] = tuple(i - 1 for i in idx)
        return int(arr[zero_based])

    # MATLAB-compatible naming
    def isSat(self, solver: str) -> Dict[str, Any]:
        """Solve using a persistent PySAT solver instance.

        If the solver has not been created or the requested backend changed,
        a new instance is constructed and bootstrapped with all accumulated
        clauses. Otherwise, we reuse the existing instance and call solve()
        incrementally (useful after addClause calls such as blocking)."""
        # Ensure solver exists and is in sync
        if (self._solver is None) or (self._solver_name != (solver or '').strip().lower()):
            # Create or recreate solver
            SolverCls = _select_solver(solver)
            self._solver = SolverCls(bootstrap_with=self.clauses)
            self._solver_name = (solver or '').strip().lower()
            self._n_clauses_in_solver = len(self.clauses)
        else:
            # If clauses were appended without being added to solver (rare), sync now
            if self._n_clauses_in_solver < len(self.clauses):
                for i in range(self._n_clauses_in_solver, len(self.clauses)):
                    self._solver.add_clause(self.clauses[i])
                self._n_clauses_in_solver = len(self.clauses)

        sat = self._solver.solve()
        result: Dict[str, Any] = {}
        if sat:
            model = self._solver.get_model() or []
            # Some solvers may return assignments beyond our declared range
            # Keep only 1..n_decision_variables, preserving sign.
            trimmed = []
            maxvar = self.n_decision_variables
            # Build a sign map for quick lookup
            sign_map = {}
            for lit in model:
                v = abs(int(lit))
                if v <= maxvar:
                    sign_map[v] = 1 if int(lit) > 0 else -1
            for v in range(1, maxvar + 1):
                sign = sign_map.get(v, 1)  # default True if missing
                trimmed.append(v if sign > 0 else -v)

            result["sat"] = 1
            result["assignment"] = trimmed
            result["values"] = self._values_from_assignment(trimmed)
        else:
            result["sat"] = 0
        return result

    def reset_solver(self) -> None:
        """Dispose of the current incremental solver instance.

        Clauses and decision variable mappings remain; a subsequent isSat()
        will create a fresh solver bootstrapped with current clauses."""
        try:
            if self._solver is not None:
                self._solver.delete()  # type: ignore[attr-defined]
        except Exception:
            pass
        self._solver = None
        self._solver_name = None
        self._n_clauses_in_solver = 0

    def _values_from_assignment(self, assignment: List[int]) -> Dict[str, np.ndarray]:
        """Map the assignment into named tensors with -1/0/1 values.

        -1 => position has no variable (masked out)
         0 => assigned False
         1 => assigned True
        """
        # Build boolean truth vector indexed by variable id (1..N)
        maxvar = self.n_decision_variables
        truth = np.zeros(maxvar + 1, dtype=int)  # 1-based index
        for lit in assignment:
            v = abs(int(lit))
            if v <= maxvar:
                truth[v] = 1 if int(lit) > 0 else 0

        out: Dict[str, np.ndarray] = {}
        for name, idx_arr in self.decision_variables.items():
            vals = np.full(idx_arr.shape, -1, dtype=int)
            pos = idx_arr > 0
            if np.any(pos):
                vals[pos] = truth[idx_arr[pos]]
            out[name] = vals
        return out


__all__ = [
    'SatProblem',
]


