# Minimal PySAT-backed SAT helper and enumerator (self-contained)
from __future__ import annotations

import os
import csv
import time
from datetime import datetime
from typing import Dict, List, Tuple, Any

import numpy as np

# Indices to enumerate: use ONLY this list (no start/end idx)
list3 = [
    *[i for i in range(37411, 37417)],
    37419, 37420,
    37422, 37423,
    37425,
    37428, 37429,
    37450, 37451, 37452, 37453,
    37464, 37465,
    37467,
    37472,
    37476,
    37480, 37481, 37482, 37483, 37484,
    37486,
    37489,
    37492, 37493,
    *[i for i in range(37496, 37503)],
    37505,
    37509,
    37513,
    37540,
    37544, 37545,
    37547, 37548, 37549,
    37551,
    37553,
    *[i for i in range(37556, 40000)],
    40037,
    40045,
    40138,
    40167,
    40289,
    40299,
    40551, 40552,
    40577,
    40615,
    40647,
    40672,
    40679, 40680,
    40697,
    40801,
    40830,
    41350,
    41364,
    42057,
    42091,
    42105,
    42130,
    42571,
    42603,
    42680,
    42715,
    42825,
    42873,
    43030,
    43158,
    43222,
    43284,
    43330,
    43398,
    43410,
    43412,
    43415,
    43458,
    43462,
    43474,
    43476,
    43479,
    43880,
    44137,
    44178,
    44182,
    44233,
    44246,
    44315,
    44395,
    44422,
    44434,
    44436,
    44439,
    44486,
    45604,
    45732,
    46169,
    46201,
    46281,
    46299,
    46306,
    46313,
    46409,
    46443,
    46633,
    46683,
    46686,
    46689,
    46692,
    46696, 46697,
    46700,
    46721,
    46729,
    46734,
    46747,
    46761,
    46776,
    46785, 46786,
    46792, 46793,
    46803, 46804,
    46811,
    46814,
    46816, 46817, 46818,
    46824, 46825,
    46829,
    46857,
    46913,
    46921,
    46952,
    46974,
    47066,
    47081,
    47110,
    47169,
    47177,
    47201,
    47209,
    47214,
    47233,
    47238,
    47254,
    47270,
    47286,
    47297,
    47302,
    47314, 47315,
    47318,
    47329,
    47337,
    47378,
    47382,
    47399,
    47405, 47406, 47407,
    47414, 47415,
    *[i for i in range(47420, 50000)],
    50797,
    50904,
]

# Try to import PySAT backends; show a helpful error if missing
try:
    from pysat.solvers import Glucose4, Glucose3, Minisat22
except Exception as exc:
    raise ImportError("python-sat (PySAT) is required. Install with: pip install python-sat") from exc


SolverType = Any

def _select_solver(name: str) -> SolverType:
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
    try:
        return Glucose4
    except Exception:
        return Glucose3


class SatProblem:
    def __init__(self) -> None:
        self.decision_variables: Dict[str, np.ndarray] = {}
        self.n_decision_variables: int = 0
        self.clauses: List[List[int]] = []
        self._solver = None
        self._solver_name: str | None = None
        self._n_clauses_in_solver: int = 0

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
        clause = [int(l) for l in vec if int(l) != 0]
        if len(clause) == 0:
            return
        self.clauses.append(clause)
        if self._solver is not None:
            try:
                self._solver.add_clause(clause)
                self._n_clauses_in_solver += 1
            except Exception:
                self._solver = None
                self._solver_name = None
                self._n_clauses_in_solver = 0

    def var(self, varName: str, *idx: int) -> int:
        arr = self.decision_variables[varName]
        if len(idx) == 0:
            raise ValueError("Index required for var() access")
        zero_based: Tuple[int, ...] = tuple(i - 1 for i in idx)
        return int(arr[zero_based])

    def isSat(self, solver: str) -> Dict[str, Any]:
        if (self._solver is None) or (self._solver_name != (solver or '').strip().lower()):
            SolverCls = _select_solver(solver)
            self._solver = SolverCls(bootstrap_with=self.clauses)
            self._solver_name = (solver or '').strip().lower()
            self._n_clauses_in_solver = len(self.clauses)
        else:
            if self._n_clauses_in_solver < len(self.clauses):
                for i in range(self._n_clauses_in_solver, len(self.clauses)):
                    self._solver.add_clause(self.clauses[i])
                self._n_clauses_in_solver = len(self.clauses)

        sat = self._solver.solve()
        result: Dict[str, Any] = {}
        if sat:
            model = self._solver.get_model() or []
            trimmed: List[int] = []
            maxvar = self.n_decision_variables
            sign_map = {}
            for lit in model:
                v = abs(int(lit))
                if v <= maxvar:
                    sign_map[v] = 1 if int(lit) > 0 else -1
            for v in range(1, maxvar + 1):
                sign = sign_map.get(v, 1)
                trimmed.append(v if sign > 0 else -v)
            result["sat"] = 1
            result["assignment"] = trimmed
            result["values"] = self._values_from_assignment(trimmed)
        else:
            result["sat"] = 0
        return result

    def reset_solver(self) -> None:
        try:
            if self._solver is not None:
                self._solver.delete()
        except Exception:
            pass
        self._solver = None
        self._solver_name = None
        self._n_clauses_in_solver = 0

    def _values_from_assignment(self, assignment: List[int]) -> Dict[str, np.ndarray]:
        maxvar = self.n_decision_variables
        truth = np.zeros(maxvar + 1, dtype=int)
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


def _truth_table_matrix(n_bits: int, order: str) -> Tuple[np.ndarray, int]:
    m = np.arange(0, 2**n_bits, dtype=int)
    U = (((m[:, None] >> np.arange(n_bits - 1, -1, -1)) & 1) == 1)
    if order == 'LSBfirst':
        U = np.fliplr(U)
    elif order != 'MSBfirst':
        raise ValueError('unknown option for order')
    U = np.concatenate([U, np.zeros((2**n_bits, 1), dtype=bool)], axis=1)
    n = n_bits + 1
    return U, n


def _build_sat_problem(n_bits: int, F: List[int], r: int, order: str, solver: str, symmetry_breaking: bool):
    U, n = _truth_table_matrix(n_bits, order)
    T = 2**n_bits
    sat = SatProblem()

    x_mask = np.vstack([
        np.zeros((n, T), dtype=int),
        np.ones((r, T), dtype=int)
    ])
    sat.addDecisionVariable('x', x_mask)

    s_mask = np.zeros((n + r, n + r, n + r), dtype=int)
    for i in range(n + 1, n + r + 1):
        for k in range(1, i):
            for j in range(1, k):
                s_mask[i - 1, j - 1, k - 1] = 1
    sat.addDecisionVariable('s', s_mask)

    for i in range(n + 1, n + r + 1):
        for k in range(1, i):
            for j in range(1, k):
                s_lit = sat.var('s', i, j, k)
                if s_lit == 0:
                    continue
                for t in range(1, T + 1):
                    if (j > n) and (k > n):
                        sat.addClause([-s_lit, sat.var('x', j, t),  sat.var('x', k, t),  sat.var('x', i, t)])
                        sat.addClause([-s_lit, sat.var('x', j, t), -sat.var('x', k, t), -sat.var('x', i, t)])
                        sat.addClause([-s_lit, -sat.var('x', j, t),  sat.var('x', k, t), -sat.var('x', i, t)])
                        sat.addClause([-s_lit, -sat.var('x', j, t), -sat.var('x', k, t), -sat.var('x', i, t)])
                    elif (j > n) and (k <= n):
                        if U[t - 1, k - 1]:
                            sat.addClause([-s_lit,  sat.var('x', j, t),                     -sat.var('x', i, t)])
                            sat.addClause([-s_lit, -sat.var('x', j, t),                     -sat.var('x', i, t)])
                        else:
                            sat.addClause([-s_lit,  sat.var('x', j, t),                      sat.var('x', i, t)])
                            sat.addClause([-s_lit, -sat.var('x', j, t),                     -sat.var('x', i, t)])
                    elif (j <= n) and (k > n):
                        if U[t - 1, j - 1]:
                            sat.addClause([-s_lit,                      sat.var('x', k, t), -sat.var('x', i, t)])
                            sat.addClause([-s_lit,                     -sat.var('x', k, t), -sat.var('x', i, t)])
                        else:
                            sat.addClause([-s_lit,                      sat.var('x', k, t),  sat.var('x', i, t)])
                            sat.addClause([-s_lit,                     -sat.var('x', k, t), -sat.var('x', i, t)])
                    else:
                        if U[t - 1, j - 1] and U[t - 1, k - 1]:
                            sat.addClause([-s_lit,                                            -sat.var('x', i, t)])
                        elif U[t - 1, j - 1] and (not U[t - 1, k - 1]):
                            sat.addClause([-s_lit,                                            -sat.var('x', i, t)])
                        elif (not U[t - 1, j - 1]) and U[t - 1, k - 1]:
                            sat.addClause([-s_lit,                                            -sat.var('x', i, t)])
                        else:
                            sat.addClause([-s_lit,                                             sat.var('x', i, t)])

    for i in range(n + 1, n + r + 1):
        C: List[int] = []
        for k in range(1, i):
            for j in range(1, k):
                lit = sat.var('s', i, j, k)
                if lit > 0:
                    C.append(lit)
        if C:
            sat.addClause(C)

    for i in range(n + 1, n + r + 1):
        for k in range(1, i):
            for j in range(1, k):
                this_lit = sat.var('s', i, j, k)
                if this_lit == 0:
                    continue
                for k_ in range(1, i):
                    for j_ in range(1, k_):
                        other_lit = sat.var('s', i, j_, k_)
                        if other_lit > 0 and (j_ != j or k_ != k):
                            sat.addClause([-this_lit, -other_lit])

    out_node = n + r
    for t in range(1, T + 1):
        if int(F[t - 1]) == 1:
            sat.addClause([sat.var('x', out_node, t)])
        else:
            sat.addClause([-sat.var('x', out_node, t)])

    if symmetry_breaking:
        for i in range(n + 1, n + r):
            for k in range(1, i):
                for k_ in range(1, k):
                    for j in range(1, k):
                        for j_ in range(1, k_):
                            a = sat.var('s', i, j, k)
                            b = sat.var('s', i + 1, j_, k_)
                            if a > 0 and b > 0:
                                sat.addClause([-a, -b])
                k_ = k
                for j in range(1, k):
                    for j_ in range(1, j + 1):
                        a = sat.var('s', i, j, k)
                        b = sat.var('s', i + 1, j_, k_)
                        if a > 0 and b > 0:
                            sat.addClause([-a, -b])

    return sat, U, n


def _sat2dag(s_result, n: int, r: int) -> Tuple[np.ndarray, np.ndarray]:
    S = s_result['values']['s']
    WA = np.zeros((n + r, r), dtype=int)
    for i in range(n + 1, n + r + 1):
        slice2d = S[i - 1, :, :]
        pos = np.argwhere(slice2d == 1)
        if pos.shape[0] != 1:
            raise ValueError(f'Selector for gate {i} not uniquely set')
        j = int(pos[0, 0]) + 1
        k = int(pos[0, 1]) + 1
        col = i - n
        WA[j - 1, col - 1] = 1
        WA[k - 1, col - 1] = 1
    W = WA[0:n, :]
    A = WA[n:n + r, :]
    return W, A


def min_gates_unique_sat(n_bits: int, F: List[int], rmax: int, order: str = 'MSBfirst', solver: str = 'glucose', symmetry_breaking: bool = True, verbose: bool = False, circuits_print_mod: int = 3000):
    min_gates = -1
    for r in range(1, int(rmax) + 1):
        if verbose:
            print(f'Trying {r} gates...', end='', flush=True)
        sat, U, n = _build_sat_problem(n_bits, F, r, order, solver, symmetry_breaking)
        s = sat.isSat(solver)
        if s['sat'] == 1:
            min_gates = r
            if verbose:
                print('done. Feasible')
            break
        else:
            if verbose:
                print('done. Not feasible')
    if min_gates == -1:
        if verbose:
            print('went up to rmax and did not find any circuits')
        return -1, None, None, [], []

    min_W, min_A = _sat2dag(s, n, min_gates)
    W_list = [min_W]
    A_list = [min_A]

    if verbose:
        print('Finding additional circuits...', flush=True)
    Ncircuits = 1
    while s['sat'] == 1:
        block = [-lit for lit in s['assignment']]
        sat.addClause(block)
        s = sat.isSat(solver)
        if s['sat'] == 1:
            Ncircuits += 1
            if verbose and circuits_print_mod and (Ncircuits % circuits_print_mod == 0):
                print(Ncircuits, flush=True)
            W_i, A_i = _sat2dag(s, n, min_gates)
            W_list.append(W_i)
            A_list.append(A_i)
        else:
            if verbose:
                print('', flush=True)
            break

    try:
        sat.reset_solver()
    except Exception:
        pass

    return min_gates, min_W, min_A, W_list, A_list


def truth_vector_from_index(idx: int, L: int) -> List[int]:
    s = format(idx, '0{}b'.format(L))
    return [1 if ch == '1' else 0 for ch in s]


# In-notebook enumeration (self-contained, parallel)
import os
import csv
import time
import multiprocessing
import concurrent.futures
import sys
try:
    from tqdm import tqdm
except Exception:
    tqdm = None

# Parameters
n = 4
order = 'MSBfirst'
solver = 'glucose'
rmax = 16
use_SB = True  # <<< toggle symmetry breaking here (True = SB, False = no-SB)
use_processes = True  # auto-fallback to threads if processes fail
max_workers = None    # set to an int to override; None uses CPU count

# Output directory (robust, user-writable)
outdir = None
# 1) Environment override
env_outdir = os.environ.get('PYTHON_OUTDIR')
if env_outdir:
    try:
        os.makedirs(env_outdir, exist_ok=True)
        outdir = env_outdir
    except Exception:
        outdir = None
# 2) Current working dir
if outdir is None:
    try:
        cwd_out = os.path.abspath('python_out')
        os.makedirs(cwd_out, exist_ok=True)
        outdir = cwd_out
    except Exception:
        outdir = None
# 3) User home
if outdir is None:
    try:
        home_out = os.path.join(os.path.expanduser('~'), 'python_out')
        os.makedirs(home_out, exist_ok=True)
        outdir = home_out
    except Exception:
        outdir = None
# 4) System temp
if outdir is None:
    import tempfile
    tmp_out = os.path.join(tempfile.gettempdir(), f'python_out_{os.getpid()}')
    os.makedirs(tmp_out, exist_ok=True)
    outdir = tmp_out

mode_tag = 'sb' if use_SB else 'nosb'
summary_csv = os.path.join(outdir, f'n{n}_min_circuits_{datetime.now().strftime("%Y%m%d_%H%M%S")}_{mode_tag}.csv')

L = 1 << n

def _truth_vector_from_index(idx: int, L: int):
    s = format(idx, '0{}b'.format(L))
    return [1 if ch == '1' else 0 for ch in s]

def _worker_min_circuit(idx: int, L: int, n: int, order: str, solver: str, rmax: int, use_SB: bool):
    F = _truth_vector_from_index(idx, L)
    t0 = time.time()
    mg, W, A, Wlist, Alist = min_gates_unique_sat(
        n_bits=n, F=F, rmax=rmax, order=order, solver=solver, symmetry_breaking=use_SB
    )
    dt = time.time() - t0
    num_circuits = 0 if Wlist is None else len(Wlist)
    return [idx, mg, num_circuits, f"{dt:.6f}", int(use_SB)]

# Enumerate ONLY over list3 (no start/end idx)
rng_funcs = list3
steps_total = len(rng_funcs)

if max_workers is None:
    try:
        max_workers = min(steps_total, os.cpu_count() or 1)
    except Exception:
        max_workers = 1

# Print max workers first and flush to ensure ordering before tqdm output
print(f"Max workers: {max_workers}")
sys.stdout.flush()

# Minimal progress bar: show how many remain
pbar = tqdm(total=steps_total, desc=f"Remaining={steps_total}") if tqdm is not None else None

with open(summary_csv, 'w', newline='') as fh:
    writer = csv.writer(fh)
    writer.writerow(['function_idx', 'min_gates', 'num_min_circuits', 'time_s', 'symmetry_breaking'])
    fh.flush()

    tasks = [(idx, L, n, order, solver, rmax, use_SB) for idx in rng_funcs]
    backend_used = None

    def _run_with_executor(executor):
        futures = [executor.submit(_worker_min_circuit, *args) for args in tasks]
        for fut in concurrent.futures.as_completed(futures):
            row = fut.result()
            writer.writerow(row)
            fh.flush()
            if pbar is not None:
                pbar.update(1)
                # Compute remaining from tqdm's internal counter
                remaining_now = steps_total - pbar.n
                pbar.set_description(f"Remaining={remaining_now}")

    ran = False
    if use_processes:
        try:
            try:
                mp_ctx = multiprocessing.get_context("fork")
            except Exception:
                mp_ctx = None
            with concurrent.futures.ProcessPoolExecutor(max_workers=max_workers, mp_context=mp_ctx) as ex:
                _run_with_executor(ex)
                backend_used = f"processes ({'fork' if mp_ctx is not None else 'default'})"
                ran = True
        except Exception as e:
            # Keep this single-line fallback notice minimal
            print("Process-based parallelization failed; falling back to threads.")

    if not ran:
        with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as ex:
            _run_with_executor(ex)
            backend_used = "threads"

if pbar is not None:
    pbar.close()

# Print path and backend once at the end
if backend_used:
    print(f"Wrote summary to {summary_csv} | backend={backend_used} | workers={max_workers}")
else:
    print(f"Wrote summary to {summary_csv} | backend=unknown | workers={max_workers}")
