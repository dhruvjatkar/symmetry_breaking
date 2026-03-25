%% enumerate_all_circuits_size_k.m
% Enumerate ALL canonical NOR-circuits with exactly k gates for n-input Boolean logic.
% Parallel-ready scaffolding (process pools), per-worker CNF core caching, streaming CNF I/O,
% optional incremental SAT via incsats+IPASIR, and a progress display.
%
% Key changes vs previous "minimum circuit" search:
% - cfg.k now denotes the fixed circuit size (# of NOR gates) to enumerate.
% - We enumerate ALL satisfying circuits of size k by iteratively adding blocking clauses
%   over selector variables 's' (one-hot fanin selectors for each gate).
% - No per-function output clauses are appended; the SAT core itself constrains x-values.
% - Optional symmetry breaking reduces isomorphic duplicates between gate orderings.

clear; clc;

%--------------------------------------------------------------------------
% Configuration
%--------------------------------------------------------------------------
script_dir = fileparts(mfilename('fullpath'));
parser_root = fileparts(fileparts(script_dir));
addpath(fullfile(parser_root, 'src'));

cfg = struct();

cfg.nInputs = 3;                  % number of primary Boolean inputs
cfg.k       = 7;                  % <-- number of NOR gates (circuit size) TO ENUMERATE
cfg.order   = 'MSBfirst';         % 'MSBfirst' or 'LSBfirst' (truth table input ordering used internally)
cfg.timeLimitSec = inf;           % global wall-time limit for the enumeration
cfg.maxCircuits  = inf;           % cap on number of circuits to enumerate (inf = enumerate all)
cfg.solver       = 'glucose';     % 'glucose' | 'minisat' | 'glucose-syrup'
cfg.solverArgs   = '';            % extra args for your solver; leave '' if unsure
cfg.verbose      = true;          % summary logging
cfg.compareSymmetryBreaking = true; % enumerate WITH and WITHOUT lexicographic SB (two runs)
cfg.useParallel  = false;         % enumeration is inherently serial; keep false unless you partition search

% Incremental solver proxy (incsats + IPASIR). If available, enumeration will run inside
% a single long-lived solver process for speed. Otherwise, we respawn external solver.
project_root = fileparts(parser_root);
cfg.proxyExe  = fullfile(project_root, 'incsats');
cfg.ipasirLib = fullfile(project_root, 'external', 'glucose4j', 'glucose', 'src', 'main', 'native', 'libipasirglucose.dylib');
cfg.useIncremental = (exist(cfg.proxyExe, 'file') == 2) && isfile(cfg.ipasirLib);

% Performance / environment
cfg.poolWorkers = max(1, feature('numcores') - 1);
cfg.limitThreadedLibs = true;     % cap OMP/MKL/OPENBLAS to 1 unless you want a multithreaded solver
cfg.tmpdir = tempdir;             % use a RAM disk if you have one (Linux /tmp is often tmpfs)

%--------------------------------------------------------------------------
% Ensure solver is reachable in PATH (adjust these to your installs)
%--------------------------------------------------------------------------
switch cfg.solver
    case 'glucose'
        addDirToPATH('/opt/homebrew/bin');
        addDirToPATH('/usr/local/bin');
        addDirToPATH('/Applications/glucose-main/simp');    % optional
    case 'glucose-syrup'
        addDirToPATH('/opt/homebrew/bin');
        addDirToPATH('/usr/local/bin');
        addDirToPATH('/Applications/glucose-main/parallel'); % optional
    case 'minisat'
        addDirToPATH('/opt/homebrew/bin');
        addDirToPATH('/usr/local/bin');
        addDirToPATH('/opt/local/bin');
end

preferred = cfg.solver;
cfg.solver = chooseAvailableSolver(preferred);
if ~strcmp(preferred, cfg.solver)
    fprintf('Solver "%s" not found on PATH; falling back to "%s".\n', preferred, cfg.solver);
end
if ~isCommandAvailable(cfg.solver)
    error('No SAT solver found on PATH. Tried: glucose, glucose-syrup, minisat.');
end

if cfg.limitThreadedLibs
    setenv('OMP_NUM_THREADS','1');
    setenv('MKL_NUM_THREADS','1');
    setenv('OPENBLAS_NUM_THREADS','1');
end

%--------------------------------------------------------------------------
% Parallel (process pool) — not necessary for pure enumeration but kept available
%--------------------------------------------------------------------------
if cfg.useParallel
    pool = gcp('nocreate');
    if ~isempty(pool)
        isThreadPool = isa(pool,'parallel.ThreadPool');
        try
            isThreadPool = isThreadPool || ~strcmpi(pool.Type,'process');
        catch
        end
        if isThreadPool
            delete(pool);
            pool = [];
        end
    end
    if isempty(pool)
        try
            parpool('local', cfg.poolWorkers);
        catch
            parpool('local');
        end
    end

    % broadcast environment to workers
    pctRunOnAll setenv('PATH', getenv('PATH'));
    if cfg.limitThreadedLibs
        pctRunOnAll setenv('OMP_NUM_THREADS', getenv('OMP_NUM_THREADS'));
        pctRunOnAll setenv('MKL_NUM_THREADS', getenv('MKL_NUM_THREADS'));
        pctRunOnAll setenv('OPENBLAS_NUM_THREADS', getenv('OPENBLAS_NUM_THREADS'));
    end
end

%--------------------------------------------------------------------------
% Summary banner
%--------------------------------------------------------------------------
if cfg.verbose
    fprintf('Enumerating ALL n-input NOR-circuits of EXACTLY k gates\n');
    fprintf('nInputs=%d, k=%d, order=%s, solver=%s %s\n', ...
        cfg.nInputs, cfg.k, cfg.order, cfg.solver, cfg.solverArgs);
    if cfg.useIncremental
        fprintf('Incremental mode: ON via incsats="%s" with IPASIR lib="%s"\n', cfg.proxyExe, cfg.ipasirLib);
    else
        fprintf('Incremental mode: OFF (respawning external solver each iteration)\n');
    end
end

%--------------------------------------------------------------------------
% Progress setup (open-ended enumeration)
%--------------------------------------------------------------------------
progressTracker('init_open', true);  % prints count + elapsed, unknown total

%--------------------------------------------------------------------------
% Enumerate circuits
%--------------------------------------------------------------------------
tic_total = tic;

if cfg.compareSymmetryBreaking
    res_withSB = struct('circuits', [], 'num', 0, 'status', 'INIT', 'time_s', 0);
    res_noSB   = struct('circuits', [], 'num', 0, 'status', 'INIT', 'time_s', 0);

    % WITH symmetry breaking
    t0 = tic;
    try
        res_withSB = enumerateAllCircuits_wrapper(cfg.nInputs, cfg.k, cfg.order, ...
            cfg, true, @progressTracker);
        res_withSB.time_s = toc(t0);
        res_withSB.status = 'OK';
    catch ME
        res_withSB.status = sprintf('ERROR: %s', ME.message);
        res_withSB.time_s = toc(t0);
    end

    % WITHOUT symmetry breaking
    t0 = tic;
    try
        res_noSB = enumerateAllCircuits_wrapper(cfg.nInputs, cfg.k, cfg.order, ...
            cfg, false, @progressTracker);
        res_noSB.time_s = toc(t0);
        res_noSB.status = 'OK';
    catch ME
        res_noSB.status = sprintf('ERROR: %s', ME.message);
        res_noSB.time_s = toc(t0);
    end

    wall_total = toc(tic_total);
else
    res = struct('circuits', [], 'num', 0, 'status', 'INIT', 'time_s', 0);
    t0 = tic;
    try
        res = enumerateAllCircuits_wrapper(cfg.nInputs, cfg.k, cfg.order, cfg, true, @progressTracker);
        res.time_s = toc(t0);
        res.status = 'OK';
    catch ME
        res.status = sprintf('ERROR: %s', ME.message);
        res.time_s = toc(t0);
    end
    wall_total = toc(tic_total);
end

progressTracker('finish');

%--------------------------------------------------------------------------
% Save and summarize
%--------------------------------------------------------------------------
timestamp = datestr(now, 'yyyymmdd_HHMMSS');
out_base = sprintf('n%d_k%d_all_circuits_%s', cfg.nInputs, cfg.k, timestamp);

if cfg.compareSymmetryBreaking
    % Build per-circuit table for WITH SB
    [timeTable_with, funcTable_with] = buildTablesFromCircuits(res_withSB.circuits, cfg.order);
    % Build per-circuit table for WITHOUT SB
    [timeTable_no, funcTable_no] = buildTablesFromCircuits(res_noSB.circuits, cfg.order);

    save(fullfile(script_dir, [out_base, '.mat']), ...
         'cfg', 'res_withSB', 'res_noSB', 'wall_total', ...
         'timeTable_with', 'funcTable_with', 'timeTable_no', 'funcTable_no');

    try
        writetable(timeTable_with, fullfile(script_dir, [out_base, '_WITH_SB_circuits.csv']));
        writetable(funcTable_with, fullfile(script_dir, [out_base, '_WITH_SB_function_counts.csv']));
        writetable(timeTable_no,   fullfile(script_dir, [out_base, '_NO_SB_circuits.csv']));
        writetable(funcTable_no,   fullfile(script_dir, [out_base, '_NO_SB_function_counts.csv']));
    catch
    end

    if cfg.verbose
        fprintf('\n=== Summary (WITH SB) ===\n');
        fprintf('Circuits enumerated: %d in %.2fs\n', res_withSB.num, res_withSB.time_s);
        fprintf('Unique functions:    %d\n', height(funcTable_with));

        fprintf('\n=== Summary (WITHOUT SB) ===\n');
        fprintf('Circuits enumerated: %d in %.2fs\n', res_noSB.num, res_noSB.time_s);
        fprintf('Unique functions:    %d\n', height(funcTable_no));

        fprintf('\nSaved MAT + CSVs with circuit lists and function counts to %s\n', script_dir);
    end
else
    [timeTable, funcTable] = buildTablesFromCircuits(res.circuits, cfg.order);

    save(fullfile(script_dir, [out_base, '.mat']), 'cfg', 'res', 'wall_total', 'timeTable', 'funcTable');
    try
        writetable(timeTable, fullfile(script_dir, [out_base, '_circuits.csv']));
        writetable(funcTable, fullfile(script_dir, [out_base, '_function_counts.csv']));
    catch
    end

    if cfg.verbose
        fprintf('\n=== Summary ===\n');
        fprintf('Circuits enumerated: %d in %.2fs\n', res.num, res.time_s);
        fprintf('Unique functions:    %d\n', height(funcTable));
        fprintf('Saved outputs to %s\n', script_dir);
    end
end

%==========================================================================
% Wrapper that picks incremental vs external solver path
%==========================================================================
function result = enumerateAllCircuits_wrapper(n_inputs, k_gates, order, cfg, useSymmetryBreaking, progressFn)
    base = getSATBaseCached(n_inputs, order, k_gates, useSymmetryBreaking);

    if cfg.useIncremental
        [circuits, num] = enumerateAllCircuits_inc(base, cfg.proxyExe, cfg.ipasirLib, ...
            cfg.tmpdir, cfg.timeLimitSec, cfg.maxCircuits, progressFn);
    else
        [circuits, num] = enumerateAllCircuits_ext(base, cfg.solver, cfg.solverArgs, ...
            cfg.tmpdir, cfg.timeLimitSec, cfg.maxCircuits, progressFn);
    end

    result = struct();
    result.circuits = circuits;
    result.num = num;
    result.status = 'OK';
end

%==========================================================================
% Build summary tables from circuits
%==========================================================================
function [timeTable, funcTable] = buildTablesFromCircuits(circuits, order)
    if isempty(circuits)
        timeTable = table([], [], [], [], 'VariableNames', {'cid','truth_idx','time_s','num_gates'});
        funcTable = table([], [], 'VariableNames', {'truth_idx','count'});
        return
    end
    N = numel(circuits);
    cid = (1:N).';
    truth_idx = zeros(N,1,'uint64');
    time_s = zeros(N,1);
    num_gates = zeros(N,1);
    for i = 1:N
        truth_idx(i) = truthIndexFromVector(circuits(i).truth, order);
        time_s(i) = circuits(i).time_s;
        num_gates(i) = circuits(i).num_gates;
    end
    timeTable = table(cid, truth_idx, time_s, num_gates, ...
        'VariableNames', {'cid','truth_idx','time_s','num_gates'});

    % counts per function
    [u, ~, ic] = unique(truth_idx);
    counts = accumarray(ic, 1);
    funcTable = table(u, counts, 'VariableNames', {'truth_idx','count'});
end

%==========================================================================
% Incremental enumeration (incsats + IPASIR)
%==========================================================================
function [circuits, count] = enumerateAllCircuits_inc(base, proxyExe, ipasirLib, tmpdir, timeLimitSec, maxCircuits, progressFn)
    sat = base.sat;
    n_inputs = base.n_inputs;
    k_gates  = base.k;
    L = 2^n_inputs;

    if nargin < 6 || isempty(maxCircuits), maxCircuits = inf; end
    if nargin < 5 || isempty(timeLimitSec), timeLimitSec = inf; end
    if nargin < 4 || isempty(tmpdir), tmpdir = tempdir; end

    circuits = struct('W', {}, 'A', {}, 'truth', {}, 'time_s', {}, 'num_gates', {});
    count = 0;

    % Write base CNF to disk once.
    baseName = tempname(tmpdir);
    fh = fopen([baseName, '.in'], 'w');
    if fh < 0, error('Cannot open base CNF file for writing.'); end
    fprintf(fh, 'p cnf %d %d\n', sat.nDecisionVariables, numel(sat.clauses));
    C = sat.clauses;
    for i = 1:numel(C)
        fprintf(fh, '%d ', C{i}); fprintf(fh, '0\n');
    end
    fclose(fh);

    % Start proxy and load CNF
    h = startProxy_local(proxyExe, ipasirLib);
    sendCmd_local(h, sprintf('loadcnf %s.in', baseName));
    readLine_local(h); % expect "OK LOADED"

    tStart = tic;
    while true
        if toc(tStart) > timeLimitSec, break; end
        if count >= maxCircuits, break; end

        sendCmd_local(h, 'solve');
        status = readLine_local(h);
        if ~ischar(status), status = ''; end

        if strcmp(status, 'UNSAT')
            break;
        elseif strcmp(status, 'SAT')
            model_line = readLine_local(h);
            assignment = parseModelLine_local(model_line);

            s = struct('sat', 1, 'assignment', assignment, 'values', assignmentToValues(sat, assignment));

            % Extract a concrete circuit (W, A) and its output truth vector
            t0 = tic;
            [W, A] = extractCircuitFromAssignment(s, n_inputs + 1, k_gates);
            X = s.values('x'); X = X{1};
            truth = double(reshape(X(n_inputs + 1 + k_gates, :), 1, L));
            dt = toc(t0);

            count = count + 1;
            circuits(count) = struct('W', W, 'A', A, 'truth', truth, ...
                                     'time_s', dt, 'num_gates', k_gates); %#ok<AGROW>

            % Build & add a blocking clause using the k TRUE selector literals (one per gate)
            blk = buildBlockingClause_fromTrueSelectors(s, sat, n_inputs, k_gates);
            % Emit one add-line with all literals
            addline = sprintf('add %s 0', sprintf('%d ', blk));
            sendCmd_local(h, addline);
            readLine_local(h); % "OK ADD"

            progressFn('tick_open', count);
        else
            % Unknown response; treat as UNSAT to stop
            break;
        end
    end

    % Cleanup
    stopProxy_local(h);
    try, delete([baseName, '.in']); catch, end
end

%==========================================================================
% External enumeration (respawn solver each time; appends blocking clauses)
%==========================================================================
function [circuits, count] = enumerateAllCircuits_ext(base, solver, solverArgs, tmpdir, timeLimitSec, maxCircuits, progressFn)
    sat = base.sat;
    n_inputs = base.n_inputs;
    k_gates  = base.k;
    L = 2^n_inputs;

    if nargin < 6 || isempty(maxCircuits), maxCircuits = inf; end
    if nargin < 5 || isempty(timeLimitSec), timeLimitSec = inf; end
    if nargin < 4 || isempty(tmpdir), tmpdir = tempdir; end

    circuits = struct('W', {}, 'A', {}, 'truth', {}, 'time_s', {}, 'num_gates', {});
    count = 0;

    extraClauses = {}; % accumulate blocking clauses

    tStart = tic;
    while true
        if toc(tStart) > timeLimitSec, break; end
        if count >= maxCircuits, break; end

        s = solveCNFWithExternalSolver_FromBase_NoF(base, solver, solverArgs, tmpdir, extraClauses);
        if s.sat ~= 1
            break;
        end

        t0 = tic;
        [W, A] = extractCircuitFromAssignment(s, n_inputs + 1, k_gates);
        X = s.values('x'); X = X{1};
        truth = double(reshape(X(n_inputs + 1 + k_gates, :), 1, L));
        dt = toc(t0);

        count = count + 1;
        circuits(count) = struct('W', W, 'A', A, 'truth', truth, ...
                                 'time_s', dt, 'num_gates', k_gates); %#ok<AGROW>

        blk = buildBlockingClause_fromTrueSelectors(s, base.sat, n_inputs, k_gates);
        extraClauses{end+1} = blk; %#ok<AGROW>
        progressFn('tick_open', count);
    end
end

% Build a blocking clause that forbids the same selector choices (one per gate).
% For each gate i, exactly one selector s(i,a,b) is TRUE. The blocking clause is
%  (-s(i1,a1,b1) v -s(i2,a2,b2) v ... v -s(ik,ak,bk)).
function clause = buildBlockingClause_fromTrueSelectors(s, sat, n_inputs, k_gates)
    S = s.values('s'); S = S{1};  % 3D mask over (i, a, b)
    clause = [];
    for i = (n_inputs + 1):(n_inputs + k_gates)
        Si = squeeze(S(i, :, :));
        [a, b] = find(Si == 1, 1);
        if isempty(a)
            % Fallback: scan model for a positive literal among s(i,*,*)
            lit_found = false;
            for bb = 1:i-1
                for aa = 1:bb-1
                    vid = sat.var('s', i, aa, bb);
                    if vid > 0 && any(s.assignment == vid)
                        clause(end+1) = -vid; %#ok<AGROW>
                        lit_found = true; break;
                    end
                end
                if lit_found, break; end
            end
            if ~lit_found
                error('Could not locate TRUE selector for gate i=%d in model.', i);
            end
        else
            vid = sat.var('s', i, a, b);
            clause(end+1) = -vid; %#ok<AGROW>
        end
    end
    clause = int32(reshape(clause, 1, []));
end

%==========================================================================
% Cached SAT core per worker
%==========================================================================
function base = getSATBaseCached(n_inputs, order, k_gates, useSymmetryBreaking)
    persistent CACHE
    if isempty(CACHE)
        CACHE = containers.Map('KeyType','char','ValueType','any');
    end
    key = sprintf('%d|%s|%d|%d', n_inputs, order, k_gates, logical(useSymmetryBreaking));
    if isKey(CACHE, key)
        base = CACHE(key);
        return
    end
    [sat, xOutVarIds] = buildSATCore_LSB(n_inputs, order, k_gates, useSymmetryBreaking);
    base = struct('sat', sat, 'xOutVarIds', xOutVarIds, ...
                  'n_inputs', n_inputs, 'k', k_gates, 'order', order);
    CACHE(key) = base;
end

%==========================================================================
% SAT core builder (no output clauses)
%==========================================================================
function [sat, xOutVarIds] = buildSATCore_LSB(n_inputs, order, k_gates, useSymmetryBreaking)
    % Generate all 2^n input assignments U as rows, respecting order.
    m = 0:(2^n_inputs - 1);
    U = dec2bin(m', n_inputs) == '1';
    if strcmp(order, 'LSBfirst')
        U = fliplr(U);
    end
    U = [U, zeros(2^n_inputs, 1)];  % append a constant-0 input
    n = n_inputs + 1;               % primary inputs + const-0 "wire"

    sat = satProblem();

    % Decision variables:
    % x: truth values for wires (only gates are decision vars; inputs/const-0 are fixed)
    sat.addDecisionVariable('x', [zeros(n, 2^n_inputs); ones(k_gates, 2^n_inputs)]);

    % s: one-hot fanin selectors; only defined where j< b < i (using a,b to avoid shadowing)
    s_mask = zeros(n + k_gates, n + k_gates, n + k_gates);
    for i = n+1:n+k_gates
        for b = 1:i-1
            for a = 1:b-1
                s_mask(i, a, b) = 1;
            end
        end
    end
    sat.addDecisionVariable('s', s_mask);

    % NOR semantics constraints
    for i = n+1:n+k_gates
        for b = 1:i-1
            for a = 1:b-1
                for t = 1:2^n_inputs
                    if (a > n) && (b > n)
                        sat.addClause([-sat.var('s', i, a, b),  sat.var('x', a, t),  sat.var('x', b, t),  sat.var('x', i, t)]);
                        sat.addClause([-sat.var('s', i, a, b),  sat.var('x', a, t), -sat.var('x', b, t), -sat.var('x', i, t)]);
                        sat.addClause([-sat.var('s', i, a, b), -sat.var('x', a, t),  sat.var('x', b, t), -sat.var('x', i, t)]);
                        sat.addClause([-sat.var('s', i, a, b), -sat.var('x', a, t), -sat.var('x', b, t), -sat.var('x', i, t)]);
                    elseif (a > n) && (b <= n)
                        if U(t, b)
                            sat.addClause([-sat.var('s', i, a, b),  sat.var('x', a, t), -sat.var('x', i, t)]);
                            sat.addClause([-sat.var('s', i, a, b), -sat.var('x', a, t), -sat.var('x', i, t)]);
                        else
                            sat.addClause([-sat.var('s', i, a, b),  sat.var('x', a, t),  sat.var('x', i, t)]);
                            sat.addClause([-sat.var('s', i, a, b), -sat.var('x', a, t), -sat.var('x', i, t)]);
                        end
                    elseif (a <= n) && (b > n)
                        if U(t, a)
                            sat.addClause([-sat.var('s', i, a, b),  sat.var('x', b, t), -sat.var('x', i, t)]);
                            sat.addClause([-sat.var('s', i, a, b), -sat.var('x', b, t), -sat.var('x', i, t)]);
                        else
                            sat.addClause([-sat.var('s', i, a, b),  sat.var('x', b, t),  sat.var('x', i, t)]);
                            sat.addClause([-sat.var('s', i, a, b), -sat.var('x', b, t), -sat.var('x', i, t)]);
                        end
                    else
                        if U(t, a) && U(t, b)
                            sat.addClause([-sat.var('s', i, a, b), -sat.var('x', i, t)]);
                        elseif U(t, a) && ~U(t, b)
                            sat.addClause([-sat.var('s', i, a, b), -sat.var('x', i, t)]);
                        elseif ~U(t, a) && U(t, b)
                            sat.addClause([-sat.var('s', i, a, b), -sat.var('x', i, t)]);
                        else
                            sat.addClause([-sat.var('s', i, a, b),  sat.var('x', i, t)]);
                        end
                    end
                end
            end
        end
    end

    % One-hot (exactly one TRUE) for selectors per gate
    for i = n+1:n+k_gates
        C = [];
        for b = 1:i-1
            for a = 1:b-1
                C(end+1) = sat.var('s', i, a, b); %#ok<AGROW>
            end
        end
        sat.addClause(C); % at least one
    end
    for i = n+1:n+k_gates
        for b = 1:i-1
            for a = 1:b-1
                for bb = 1:i-1
                    for aa = 1:bb-1
                        if (aa ~= a) || (bb ~= b)
                            sat.addClause([-sat.var('s', i, a, b), -sat.var('s', i, aa, bb)]);
                        end
                    end
                end
            end
        end
    end

    % Optional lexicographic symmetry breaking between successive gates
    if useSymmetryBreaking
        for i = n+1:n+k_gates-1
            for b = 1:i-1
                for bb = 1:b-1
                    for a = 1:b-1
                        for aa = 1:bb-1
                            if (sat.var('s', i, a, b) > 0) && (sat.var('s', i+1, aa, bb) > 0)
                                sat.addClause([-sat.var('s', i, a, b), -sat.var('s', i+1, aa, bb)]);
                            end
                        end
                    end
                end
                bb = b; %#ok<NASGU>
                for a = 1:b-1
                    for aa = 1:a
                        if (sat.var('s', i, a, b) > 0) && (sat.var('s', i+1, aa, bb) > 0)
                            sat.addClause([-sat.var('s', i, a, b), -sat.var('s', i+1, aa, bb)]);
                        end
                    end
                end
            end
        end
    end

    % Precompute the var ids for x at the final output node (n+k, :)
    xOutVarIds = zeros(2^n_inputs, 1);
    for t = 1:2^n_inputs
        xOutVarIds(t) = sat.var('x', n + k_gates, t);
    end
end

%==========================================================================
% External solver: single solve on (base + extraClauses); no F constraints
%==========================================================================
function s = solveCNFWithExternalSolver_FromBase_NoF(base, solver, solverArgs, tmpdir, extraClauses)
    sat = base.sat;

    if nargin < 5 || isempty(extraClauses), extraClauses = {}; end
    if nargin < 4 || isempty(tmpdir), tmpdir = tempdir; end

    baseName = tempname(tmpdir);
    cnf = [baseName, '.in']; out = [baseName, '.out'];

    nVars = sat.nDecisionVariables;
    nClauses = numel(sat.clauses) + numel(extraClauses);

    fh = fopen(cnf, 'w');
    if fh < 0, error('Cannot open CNF temp file for writing: %s', cnf); end
    fprintf(fh, 'p cnf %d %d\n', nVars, nClauses);

    % Base clauses
    C = sat.clauses;
    for i = 1:numel(C)
        fprintf(fh, '%d ', C{i}); fprintf(fh, '0\n');
    end
    % Extra (blocking) clauses
    for i = 1:numel(extraClauses)
        fprintf(fh, '%d ', extraClauses{i});
        fprintf(fh, '0\n');
    end
    fclose(fh);

    % Build command
    switch lower(solver)
        case 'minisat'
            cmd = sprintf('minisat %s %s %s', quote(cnf), quote(out), strtrim(solverArgs));
        case 'glucose-syrup'
            cmd = sprintf('glucose-syrup %s %s %s', quote(cnf), quote(out), strtrim(solverArgs));
        otherwise % glucose
            if contains(solverArgs, '-verb')
                args = strtrim(solverArgs);
            else
                args = strtrim(sprintf('-verb=0 %s', solverArgs));
            end
            cmd = sprintf('glucose %s %s %s', quote(cnf), quote(out), args);
    end

    try
        [~, ~] = system(cmd); %#ok<ASGLU>
    catch
    end

    s = struct('sat', 0, 'assignment', [], 'values', []);
    if exist(out, 'file') ~= 2
        try, delete(cnf); catch, end
        return
    end
    txt = fileread(out);
    s = parseSolverOutput_fast(txt, sat);

    try, delete(cnf); catch, end
    try, delete(out); catch, end
end

%==========================================================================
% Helpers: truth-table index <-> vector
%==========================================================================
function F = truthVectorFromIndex(idx, L)
    bits = dec2bin(idx, L) == '1';
    F = double(bits);    % row vector
end

function idx = truthIndexFromVector(F, order)
    v = double(F(:)).';
    if strcmp(order, 'LSBfirst')
        v = fliplr(v);
    end
    % v is MSB-first now
    idx = uint64(bin2dec(char('0' + v)));
end

%==========================================================================
% Solver output parsing / mapping
%==========================================================================
function s = parseSolverOutput_fast(txt, sat)
    s = struct('sat', 0, 'assignment', [], 'values', []);
    if isempty(txt), return; end
    if contains(txt, 'UNSAT', 'IgnoreCase', true)
        s.sat = 0; return
    end
    if ~(contains(txt, 'SAT', 'IgnoreCase', true) || contains(txt, 's SATISFIABLE', 'IgnoreCase', true))
        % some solvers print only model lines; continue anyway
    end
    model_tokens = regexp(txt, '[-+]?\d+', 'match');
    if ~isempty(model_tokens)
        vals = str2double(model_tokens);
        vals(vals == 0) = [];
        if ~isempty(vals)
            s.sat = 1;
            s.assignment = double(vals(:)).';
            s.values = assignmentToValues(sat, s.assignment);
            return
        end
    end
    if contains(txt, 'SAT', 'IgnoreCase', true)
        s.sat = 1; s.assignment = []; s.values = dictionary();
    end
end

function values = assignmentToValues(sat, assignment)
    values = dictionary();
    k = keys(sat.decisionVariables, 'cell');
    for idx = 1:length(k)
        I = sat.decisionVariables(k{idx}); I = I{1};
        M = -ones(size(I));
        pos = I(:) > 0;
        if any(pos)
            lo = min(I(pos)); hi = max(I(pos));
            V = (abs(assignment) >= lo) & (abs(assignment) <= hi);
            M(pos) = assignment(V) > 0;
        end
        values(k{idx}) = {M};
    end
end

function [W, A] = extractCircuitFromAssignment(s, n, k_gates)
    S = s.values('s'); S = S{1};
    WA = zeros(n + k_gates, n + k_gates);
    for i = n+1:n+k_gates
        Si = squeeze(S(i, :, :));
        [a, b] = find(Si == 1, 1);
        if ~isempty(a) && ~isempty(b)
            WA(a, i) = 1; WA(b, i) = 1;
        end
    end
    W = WA(1:n, n+1:end);
    A = WA(n+1:end, n+1:end);
end

%==========================================================================
% Utilities: PATH, solver choice, quoting
%==========================================================================
function tf = isCommandAvailable(cmd)
    tf = false;
    try
        [status, ~] = system(sprintf('which %s >/dev/null 2>&1', cmd));
        if status ~= 0
            [status, ~] = system(sprintf('type -P %s >/dev/null 2>&1', cmd));
        end
        tf = (status == 0);
    catch
        tf = false;
    end
end

function solver = chooseAvailableSolver(preferred)
    candidates = {preferred, 'glucose', 'glucose-syrup', 'minisat'};
    uniq = {};
    for i = 1:numel(candidates)
        c = candidates{i};
        if any(strcmp(uniq, c)), continue; end
        uniq{end+1} = c; %#ok<AGROW>
    end
    for i = 1:numel(uniq)
        if isCommandAvailable(uniq{i})
            solver = uniq{i};
            return
        end
    end
    solver = preferred;
end

function addDirToPATH(dirToAdd)
    if nargin < 1 || isempty(dirToAdd) || ~ischar(dirToAdd), return; end
    if ~isempty(dirToAdd) && (dirToAdd(end) == filesep)
        dirToAdd = dirToAdd(1:end-1);
    end
    p = getenv('PATH');
    if isempty(p)
        setenv('PATH', dirToAdd); return;
    end
    parts = regexp(p, pathsep, 'split');
    if ispc, present = any(strcmpi(parts, dirToAdd)); else, present = any(strcmp(parts, dirToAdd)); end
    if ~present, setenv('PATH', [p, pathsep, dirToAdd]); end
end

function s = quote(pathstr)
    s = ['"', pathstr, '"'];
end

%==============================
% Progress tracker (open-ended)
%==============================
function progressTracker(action, varargin)
    persistent P
    switch lower(action)
        case 'init_open'
            P = struct();
            P.count = 0; P.t0 = tic; P.lastClock = tic; P.lastLen = 0;
            P.useWB = false; P.wb = [];
            fprintf('Enumerated %d circuits | Elapsed 0:00:00', 0);
            P.lastLen = numel('Enumerated 0 circuits | Elapsed 0:00:00');
        case 'tick_open'
            if isempty(P), return; end
            P.count = varargin{1};
            elapsed = toc(P.t0);
            if toc(P.lastClock) > 0.1 || mod(P.count, 50)==0
                msg = sprintf('Enumerated %d circuits | Elapsed %s', P.count, sec2hms(elapsed));
                backline = sprintf('\r%s', msg);
                pad = blanks(max(0, P.lastLen - numel(msg)));
                fprintf('%s%s', backline, pad); P.lastLen = numel(msg);
                drawnow limitrate; P.lastClock = tic;
            end
        case 'finish'
            if isempty(P), return; end
            fprintf('\n');
            P = [];
    end
end

function s = sec2hms(sec)
    if ~isfinite(sec) || sec < 0, sec = 0; end
    hours = floor(sec/3600); sec = sec - hours*3600;
    mins = floor(sec/60); secs = floor(sec - mins*60);
    s = sprintf('%d:%02d:%02d', hours, mins, secs);
end

%==========================================================================
% Minimal incsats proxy helpers
%==========================================================================
function h = startProxy_local(exe, lib)
    pb = java.lang.ProcessBuilder({exe, '--lib', lib});
    pb.redirectErrorStream(false);
    p = pb.start();
    h.proc = p;
    h.in  = java.io.BufferedWriter(java.io.OutputStreamWriter(p.getOutputStream()));
    h.out = java.io.BufferedReader(java.io.InputStreamReader(p.getInputStream()));
end

function sendCmd_local(h, line)
    h.in.write([line, char(10)]); h.in.flush();
end

function line = readLine_local(h)
    line = char(h.out.readLine());
end

function stopProxy_local(h)
    try
        sendCmd_local(h, 'quit');
    catch
    end
    try
        h.in.close();
        h.out.close();
        h.proc.destroy();
    catch
    end
end
