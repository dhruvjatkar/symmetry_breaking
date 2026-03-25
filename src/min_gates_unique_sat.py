"""
Port of MATLAB minGatesUniqueSAT.m using PySAT.

API:
    min_gates_unique_sat(
        n_bits, F, rmax, order='MSBfirst', solver='glucose', symmetry_breaking=True
    ) -> (min_gates, min_W, min_A, W_list, A_list)

Where:
- n_bits: number of primary inputs
- F: length-2**n_bits list/array of 0/1 truth table values (MSB/LSB as selected)
- rmax: maximum number of NOR gates to try
- order: 'MSBfirst' or 'LSBfirst' to order rows of the truth table matrix
- solver: one of 'glucose', 'glucose4', 'glucose3', 'minisat', 'minisat22'
- symmetry_breaking: if True, add lexicographic symmetry-breaking clauses (default True)

Returns:
- min_gates: smallest r such that a solution exists or -1 if none <= rmax
- min_W: (n x r) array wiring inputs to gates
- min_A: (r x r) array wiring gates to gates
- W_list: list of all W for additional unique circuits at r (found by blocking)
- A_list: list of all A for additional unique circuits at r (found by blocking)
"""

from __future__ import annotations

from typing import List, Tuple

import numpy as np

from .sat_problem import SatProblem


def _truth_table_matrix(n_bits: int, order: str) -> Tuple[np.ndarray, int]:
    m = np.arange(0, 2**n_bits, dtype=int)
    # Build bits matrix: rows are inputs vectors, columns are inputs
    U = (((m[:, None] >> np.arange(n_bits - 1, -1, -1)) & 1) == 1)
    if order == 'LSBfirst':
        U = np.fliplr(U)
    elif order != 'MSBfirst':
        raise ValueError('unknown option for order')
    # Append a constant-0 input as in MATLAB version
    U = np.concatenate([U, np.zeros((2**n_bits, 1), dtype=bool)], axis=1)
    n = n_bits + 1
    return U, n


def _build_sat_problem(
    n_bits: int,
    F: List[int],
    r: int,
    order: str,
    solver: str,
    symmetry_breaking: bool,
) -> Tuple[SatProblem, np.ndarray, int]:
    U, n = _truth_table_matrix(n_bits, order)
    T = 2**n_bits

    sat = SatProblem()

    # Decision variables x: shape (n + r) x T; only rows for gates are variables
    x_mask = np.vstack([
        np.zeros((n, T), dtype=int),
        np.ones((r, T), dtype=int)
    ])
    sat.addDecisionVariable('x', x_mask)

    # Selector variables s(i,j,k) for i in [n+1..n+r], 1 <= j < k < i
    s_mask = np.zeros((n + r, n + r, n + r), dtype=int)
    for i in range(n + 1, n + r + 1):
        for k in range(1, i):
            for j in range(1, k):
                s_mask[i - 1, j - 1, k - 1] = 1
    sat.addDecisionVariable('s', s_mask)

    # Add NOR gate semantics clauses
    for i in range(n + 1, n + r + 1):
        for k in range(1, i):
            for j in range(1, k):
                s_lit = sat.var('s', i, j, k)
                if s_lit == 0:
                    continue
                for t in range(1, T + 1):
                    if (j > n) and (k > n):
                        # both from gates
                        sat.addClause([-s_lit, sat.var('x', j, t),  sat.var('x', k, t),  sat.var('x', i, t)])
                        sat.addClause([-s_lit, sat.var('x', j, t), -sat.var('x', k, t), -sat.var('x', i, t)])
                        sat.addClause([-s_lit, -sat.var('x', j, t),  sat.var('x', k, t), -sat.var('x', i, t)])
                        sat.addClause([-s_lit, -sat.var('x', j, t), -sat.var('x', k, t), -sat.var('x', i, t)])
                    elif (j > n) and (k <= n):
                        # j from gate, k from input
                        if U[t - 1, k - 1]:
                            sat.addClause([-s_lit,  sat.var('x', j, t),                     -sat.var('x', i, t)])
                            sat.addClause([-s_lit, -sat.var('x', j, t),                     -sat.var('x', i, t)])
                        else:
                            sat.addClause([-s_lit,  sat.var('x', j, t),                      sat.var('x', i, t)])
                            sat.addClause([-s_lit, -sat.var('x', j, t),                     -sat.var('x', i, t)])
                    elif (j <= n) and (k > n):
                        # j from input, k from gate
                        if U[t - 1, j - 1]:
                            sat.addClause([-s_lit,                      sat.var('x', k, t), -sat.var('x', i, t)])
                            sat.addClause([-s_lit,                     -sat.var('x', k, t), -sat.var('x', i, t)])
                        else:
                            sat.addClause([-s_lit,                      sat.var('x', k, t),  sat.var('x', i, t)])
                            sat.addClause([-s_lit,                     -sat.var('x', k, t), -sat.var('x', i, t)])
                    else:
                        # both from inputs
                        if U[t - 1, j - 1] and U[t - 1, k - 1]:
                            sat.addClause([-s_lit,                                            -sat.var('x', i, t)])
                        elif U[t - 1, j - 1] and (not U[t - 1, k - 1]):
                            sat.addClause([-s_lit,                                            -sat.var('x', i, t)])
                        elif (not U[t - 1, j - 1]) and U[t - 1, k - 1]:
                            sat.addClause([-s_lit,                                            -sat.var('x', i, t)])
                        else:
                            sat.addClause([-s_lit,                                             sat.var('x', i, t)])

    # Each gate i must choose exactly one (j,k)
    for i in range(n + 1, n + r + 1):
        C: List[int] = []
        for k in range(1, i):
            for j in range(1, k):
                lit = sat.var('s', i, j, k)
                if lit > 0:
                    C.append(lit)
        if C:
            sat.addClause(C)  # at least one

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
                            sat.addClause([-this_lit, -other_lit])  # at most one

    # Output matches F at node (n + r)
    out_node = n + r
    for t in range(1, T + 1):
        if int(F[t - 1]) == 1:
            sat.addClause([sat.var('x', out_node, t)])
        else:
            sat.addClause([-sat.var('x', out_node, t)])

    # Lexicographic Symmetry Breaking (LSB)
    if symmetry_breaking:
        for i in range(n + 1, n + r):  # up to n+r-1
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
    S = s_result['values']['s']  # shape (n+r, n+r, n+r) with -1/0/1
    # Build combined wiring matrix WA with rows [inputs(1..n), gates(n+1..n+r)] and r columns (gates)
    WA = np.zeros((n + r, r), dtype=int)
    for i in range(n + 1, n + r + 1):
        slice2d = S[i - 1, :, :]
        pos = np.argwhere(slice2d == 1)
        if pos.shape[0] != 1:
            raise ValueError('Selector for gate {} not uniquely set'.format(i))
        j = int(pos[0, 0]) + 1
        k = int(pos[0, 1]) + 1
        col = i - n  # 1..r
        WA[j - 1, col - 1] = 1
        WA[k - 1, col - 1] = 1

    W = WA[0:n, :]
    A = WA[n:n + r, :]
    return W, A


def min_gates_unique_sat(
    n_bits: int,
    F: List[int],
    rmax: int,
    order: str = 'MSBfirst',
    solver: str = 'glucose',
    symmetry_breaking: bool = True,
):
    # Try increasing gate counts until SAT
    min_gates = -1
    for r in range(1, int(rmax) + 1):
        print(f'Trying {r} gates...', end='', flush=True)
        sat, U, n = _build_sat_problem(n_bits, F, r, order, solver, symmetry_breaking)
        s = sat.isSat(solver)
        if s['sat'] == 1:
            min_gates = r
            print('done. Feasible')
            break
        else:
            print('done. Not feasible')
    if min_gates == -1:
        print('went up to rmax and did not find any circuits')
        return -1, None, None, [], []

    # Extract first circuit
    min_W, min_A = _sat2dag(s, n, min_gates)
    W_list = [min_W]
    A_list = [min_A]

    # Enumerate additional unique circuits by blocking the exact assignment
    print('Finding additional circuits...', end='', flush=True)
    Ncircuits = 1
    while s['sat'] == 1:
        block = [-lit for lit in s['assignment']]
        sat.addClause(block)
        s = sat.isSat(solver)
        if s['sat'] == 1:
            Ncircuits += 1
            print(f'{Ncircuits}, ', end='', flush=True)
            W_i, A_i = _sat2dag(s, n, min_gates)
            W_list.append(W_i)
            A_list.append(A_i)
        else:
            print('')
            break

    # Dispose of underlying solver explicitly
    try:
        sat.reset_solver()
    except Exception:
        pass

    return min_gates, min_W, min_A, W_list, A_list


__all__ = [
    'min_gates_unique_sat',
]


