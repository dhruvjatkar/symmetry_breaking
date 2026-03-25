%% enumerate_all_circuits_size_k.m
% Enumerate ALL NOR circuits that implement a specified Boolean function using
% AT MOST k gates, for a fixed number of primary inputs.
% Uses the same SAT encoding core as enumerate_all_boolean_functions.m, but instead of
% minimizing gate count or enumerating topologies without a target function, this script:
% - Accepts a target function F (via cfg.functionIdx or cfg.F) and a maximum gate count cfg.k
% - For each r = 1..cfg.k, enumerates all satisfying assignments (circuits) that realize F
%   by iteratively adding blocking clauses that exclude previously found selector assignments.
%
% Supports two modes:
% - Incremental (preferred if incsats proxy + IPASIR lib available): add a blocking
%   clause per found model and call solve again.
% - External solver fallback: rewrite the CNF each iteration and append all accumulated
%   blocking clauses, then call the external solver.
%
% Results are saved as a MAT file (with full circuit data) and as a CSV table with a
% concise per-circuit summary (index, r used, function index, solve time). A short summary is
% printed at the end (number of circuits and unique functions discovered).

clear; clc;

%--------------------------------------------------------------------------
% Configuration
%--------------------------------------------------------------------------
% Resolve important paths first so they're available to config
script_dir = fileparts(mfilename('fullpath'));
parser_root = fileparts(fileparts(script_dir));
addpath(fullfile(parser_root, 'src'));

cfg = struct();
cfg.nInputs = 10;                  % number of primary Boolean inputs
cfg.k = 3;                        % maximum number of NOR gates (enumerate for r=1..k)
cfg.order = 'MSBfirst';           % 'MSBfirst' or 'LSBfirst'
cfg.timeLimitSec = inf;           % global wall-time limit (seconds) across all r
cfg.maxCircuits = inf;            % stop after enumerating this many circuits (across all r)
cfg.useSymmetryBreaking = true;   % enable lexicographic symmetry breaking to reduce duplicates
cfg.compareSymmetryBreaking = true; % run WITH and WITHOUT symmetry breaking for timing comparison
% Choose target function: either set cfg.F (1xL logical/double) or cfg.functionIdx (0..2^L-1)
cfg.functionIdx = 0;              % default: constant 0 function; override as needed

cfg.solver = 'glucose';           % 'glucose' | 'minisat' | 'glucose-syrup'
cfg.solverArgs = '';              % extra args for your solver (e.g., threads for syrup)
cfg.verbose = true;               % summary logging

% Incremental solver proxy (incsats + IPASIR)
project_root = fileparts(parser_root);
cfg.proxyExe = fullfile(project_root, 'incsats');
cfg.ipasirLib = fullfile(project_root, 'external', 'glucose4j', 'glucose', 'src', 'main', 'native', 'libipasirglucose.dylib');
cfg.useIncremental = (exist(cfg.proxyExe, 'file') == 2) && isfile(cfg.ipasirLib);

% Performance / environment
cfg.limitThreadedLibs = true;     % set OMP/MKL/OPENBLAS threads to 1 unless you want solver to multithread
cfg.tmpdir = tempdir;             % change to a RAM disk if available

%--------------------------------------------------------------------------
% Ensure solver is reachable in PATH (adjust these to your installs)
%--------------------------------------------------------------------------
switch cfg.solver
    case 'glucose'
        addDirToPATH('/opt/homebrew/bin');   % Homebrew (Apple Silicon)
        addDirToPATH('/usr/local/bin');      % Homebrew (Intel) / general
        addDirToPATH('/Applications/glucose-main/simp');  % optional manual build
    case 'glucose-syrup'
        addDirToPATH('/opt/homebrew/bin');
        addDirToPATH('/usr/local/bin');
        addDirToPATH('/Applications/glucose-main/parallel'); % optional manual build
    case 'minisat'
        addDirToPATH('/opt/homebrew/bin');
        addDirToPATH('/usr/local/bin');
        addDirToPATH('/opt/local/bin');
end

% Pick an available solver (fallback order) and fail early if none
preferred = cfg.solver;
cfg.solver = chooseAvailableSolver(preferred);
if ~strcmp(preferred, cfg.solver)
    fprintf('Solver "%s" not found on PATH; falling back to "%s".\n', preferred, cfg.solver);
end
if ~isCommandAvailable(cfg.solver)
    error('No SAT solver found on PATH. Tried: glucose, glucose-syrup, minisat.');
end

% Cap threaded math libs (prevents oversub unless you want a threaded solver)
if cfg.limitThreadedLibs
    setenv('OMP_NUM_THREADS','1');
    setenv('MKL_NUM_THREADS','1');
    setenv('OPENBLAS_NUM_THREADS','1');
end

%--------------------------------------------------------------------------
% Build the target function vector F (length L=2^nInputs)
%--------------------------------------------------------------------------
L = 2^cfg.nInputs;
if isfield(cfg, 'F') && ~isempty(cfg.F)
    F_target = double(cfg.F(:)).';
    if numel(F_target) ~= L
        error('cfg.F length (%d) must equal 2^nInputs (%d).', numel(F_target), L);
    end
else
    F_target = truthVectorFromIndex(uint64(cfg.functionIdx), L); % MSB-first
end

if cfg.verbose
    fprintf('Enumerating ALL NOR circuits for target function (idx=%s) with nInputs=%d, up to k=%d gates, order=%s\n', ...
        num2str(cfg.functionIdx), cfg.nInputs, cfg.k, cfg.order);
    fprintf('Solver: %s %s | incremental=%s | symmetryBreaking=%s\n', ...
        cfg.solver, cfg.solverArgs, string(cfg.useIncremental), string(cfg.useSymmetryBreaking));
    if cfg.compareSymmetryBreaking
        fprintf('Compare symmetry breaking: ON (will run WITH and WITHOUT SB)\n');
    end
end

%--------------------------------------------------------------------------
% Enumerate
%--------------------------------------------------------------------------
tic_total = tic;

if cfg.compareSymmetryBreaking
    circuits_with = struct('idx', {}, 'r', {}, 'F', {}, 'W', {}, 'A', {}, 'time_s', {});
    circuits_noSB = struct('idx', {}, 'r', {}, 'F', {}, 'W', {}, 'A', {}, 'time_s', {});
    numFound_with = 0; numFound_no = 0;
    time_with = zeros(cfg.k, 1); count_with = zeros(cfg.k, 1);
    time_no = zeros(cfg.k, 1);   count_no = zeros(cfg.k, 1);

    for r = 1:cfg.k
        % WITH SB
        t_start = tic;
        timeLeft = cfg.timeLimitSec;
        if isfinite(cfg.timeLimitSec)
            timeLeft = max(0, cfg.timeLimitSec - toc(tic_total));
        end
        base_w = getSATBaseCached(cfg.nInputs, cfg.order, r, true);
        remaining = max(0, cfg.maxCircuits - numFound_with);
        circuits_r = struct('idx', {}, 'F', {}, 'W', {}, 'A', {}, 'time_s', {}); count_r = 0;
        if (timeLeft > 0) && (remaining > 0)
            if cfg.useIncremental
                [circuits_r, count_r] = enumerateAllCircuits_inc(base_w, F_target, cfg.nInputs, r, cfg.proxyExe, cfg.ipasirLib, cfg.tmpdir, remaining, timeLeft);
            else
                [circuits_r, count_r] = enumerateAllCircuits_external(base_w, F_target, cfg.nInputs, r, cfg.solver, cfg.solverArgs, cfg.tmpdir, remaining, timeLeft);
            end
        end
        for i = 1:count_r
            item = circuits_r(i);
            item.idx = numFound_with + i;
            item.r = r;
            circuits_with(end+1) = item; %#ok<AGROW>
        end
        numFound_with = numFound_with + count_r;
        time_with(r) = toc(t_start);
        count_with(r) = count_r;

        % WITHOUT SB
        t_start = tic;
        timeLeft = cfg.timeLimitSec;
        if isfinite(cfg.timeLimitSec)
            timeLeft = max(0, cfg.timeLimitSec - toc(tic_total));
        end
        base_n = getSATBaseCached(cfg.nInputs, cfg.order, r, false);
        remaining = max(0, cfg.maxCircuits - numFound_no);
        circuits_r = struct('idx', {}, 'F', {}, 'W', {}, 'A', {}, 'time_s', {}); count_r = 0;
        if (timeLeft > 0) && (remaining > 0)
            if cfg.useIncremental
                [circuits_r, count_r] = enumerateAllCircuits_inc(base_n, F_target, cfg.nInputs, r, cfg.proxyExe, cfg.ipasirLib, cfg.tmpdir, remaining, timeLeft);
            else
                [circuits_r, count_r] = enumerateAllCircuits_external(base_n, F_target, cfg.nInputs, r, cfg.solver, cfg.solverArgs, cfg.tmpdir, remaining, timeLeft);
            end
        end
        for i = 1:count_r
            item = circuits_r(i);
            item.idx = numFound_no + i;
            item.r = r;
            circuits_noSB(end+1) = item; %#ok<AGROW>
        end
        numFound_no = numFound_no + count_r;
        time_no(r) = toc(t_start);
        count_no(r) = count_r;
    end
else
    circuits = struct('idx', {}, 'r', {}, 'F', {}, 'W', {}, 'A', {}, 'time_s', {});
    numFound = 0;
    for r = 1:cfg.k
        timeLeft = cfg.timeLimitSec;
        if isfinite(cfg.timeLimitSec)
            timeLeft = max(0, cfg.timeLimitSec - toc(tic_total));
            if timeLeft <= 0, break; end
        end
        base = getSATBaseCached(cfg.nInputs, cfg.order, r, cfg.useSymmetryBreaking);
        remaining = cfg.maxCircuits - numFound;
        if remaining <= 0, break; end
        if cfg.useIncremental
            [circuits_r, count_r] = enumerateAllCircuits_inc(base, F_target, cfg.nInputs, r, cfg.proxyExe, cfg.ipasirLib, cfg.tmpdir, remaining, timeLeft);
        else
            [circuits_r, count_r] = enumerateAllCircuits_external(base, F_target, cfg.nInputs, r, cfg.solver, cfg.solverArgs, cfg.tmpdir, remaining, timeLeft);
        end
        for i = 1:count_r
            item = circuits_r(i);
            item.idx = numFound + i;
            item.r = r;
            circuits(end+1) = item; %#ok<AGROW>
        end
        numFound = numFound + count_r;
    end
end

wall_total = toc(tic_total);

%--------------------------------------------------------------------------
% Save and summarize
%--------------------------------------------------------------------------
timestamp = datestr(now, 'yyyymmdd_HHMMSS');
out_base = sprintf('n%d_k%d_circuits_%s', cfg.nInputs, cfg.k, timestamp);

% Determine a function id string (use cfg.functionIdx if provided, otherwise SHA1 of F)
if isfield(cfg, 'F') && ~isempty(cfg.F)
    func_id = string(sha1HexOfVector(double(cfg.F(:)).'));
else
    func_id = string(num2str(cfg.functionIdx));
end

if cfg.compareSymmetryBreaking
    % WITH SB table
    idx_col = (1:numFound_with)';
    r_col = zeros(numFound_with, 1);
    func_id_col = repmat(func_id, numFound_with, 1);
    time_col = zeros(numFound_with, 1);
    for i = 1:numFound_with
        r_col(i) = circuits_with(i).r;
        time_col(i) = circuits_with(i).time_s;
    end
    timeTable_with = table(idx_col, r_col, func_id_col, time_col, ...
        'VariableNames', {'idx','r','function_id','time_s'});

    % WITHOUT SB table
    idx_col = (1:numFound_no)';
    r_col = zeros(numFound_no, 1);
    func_id_col = repmat(func_id, numFound_no, 1);
    time_col = zeros(numFound_no, 1);
    for i = 1:numFound_no
        r_col(i) = circuits_noSB(i).r;
        time_col(i) = circuits_noSB(i).time_s;
    end
    timeTable_no = table(idx_col, r_col, func_id_col, time_col, ...
        'VariableNames', {'idx','r','function_id','time_s'});

    % Save
    save(fullfile(script_dir, [out_base, '.mat']), 'cfg', 'circuits_with', 'circuits_noSB', 'time_with', 'time_no', 'count_with', 'count_no', 'wall_total', 'timeTable_with', 'timeTable_no');
    try
        writetable(timeTable_with, fullfile(script_dir, [out_base, '_withSB.csv']));
        writetable(timeTable_no,   fullfile(script_dir, [out_base, '_noSB.csv']));
    catch
    end

    % Print concise timing comparison per r
    fprintf('WITH SB:  total circuits=%d | WITHOUT SB: total circuits=%d\n', numFound_with, numFound_no);
    for r = 1:cfg.k
        fprintf('r=%d: WITH count=%d time=%.3fs | WITHOUT count=%d time=%.3fs\n', r, count_with(r), time_with(r), count_no(r), time_no(r));
    end
    fprintf('Saved tables to %s, %s\n', fullfile(script_dir, [out_base, '_withSB.csv']), fullfile(script_dir, [out_base, '_noSB.csv']));

    % Aggregate totals and geomean speedup across r where both timings are valid
    total_time_with = sum(time_with(isfinite(time_with) & (time_with > 0)));
    total_time_no   = sum(time_no(isfinite(time_no) & (time_no > 0)));
    total_count_with = sum(count_with);
    total_count_no   = sum(count_no);
    fprintf('Totals: WITH time=%.3fs, count=%d | WITHOUT time=%.3fs, count=%d\n', total_time_with, total_count_with, total_time_no, total_count_no);

    valid = (isfinite(time_with) & isfinite(time_no) & (time_with > 0) & (time_no > 0));
    if any(valid)
        ratio = time_no(valid) ./ time_with(valid);
        gm_speedup = exp(mean(log(ratio)));
        tol = 1.01; % 1% tolerance for ties
        faster_side = 'tie';
        if gm_speedup > 1
            faster_side = 'WITH symmetry breaking';
        elseif gm_speedup < 1
            faster_side = 'WITHOUT symmetry breaking';
        end
        fprintf('Geomean speedup (WITHOUT/WITH): %.3fx -> %s faster on average\n', gm_speedup, faster_side);

        % Write a text summary
        summary_path = fullfile(script_dir, [out_base, '_summary.txt']);
        try
            fh = fopen(summary_path, 'w');
            if fh > 0
                fprintf(fh, 'WITH vs WITHOUT symmetry breaking summary\n');
                fprintf(fh, 'Totals: WITH time=%.6f s, count=%d | WITHOUT time=%.6f s, count=%d\n', total_time_with, total_count_with, total_time_no, total_count_no);
                for rr = 1:cfg.k
                    fprintf(fh, 'r=%d: WITH count=%d time=%.6f s | WITHOUT count=%d time=%.6f s\n', rr, count_with(rr), time_with(rr), count_no(rr), time_no(rr));
                end
                fprintf(fh, 'Geomean speedup (WITHOUT/WITH): %.6fx -> %s faster on average\n', gm_speedup, faster_side);
                fclose(fh);
            end
        catch
        end
        fprintf('Saved summary to %s\n', summary_path);
    else
        fprintf('Not enough valid timing data to compute geomean speedup.\n');
    end
else
    % Single-mode table
    idx_col = (1:numFound)';
    r_col = zeros(numFound, 1);
    func_id_col = repmat(func_id, numFound, 1);
    time_col = zeros(numFound, 1);
    for i = 1:numFound
        r_col(i) = circuits(i).r;
        time_col(i) = circuits(i).time_s;
    end
    timeTable = table(idx_col, r_col, func_id_col, time_col, ...
        'VariableNames', {'idx','r','function_id','time_s'});

    save(fullfile(script_dir, [out_base, '.mat']), 'cfg', 'circuits', 'wall_total', 'timeTable');
    try
        writetable(timeTable, fullfile(script_dir, [out_base, '.csv']));
    catch
    end

    % Summary
    uniq_funcs = numel(unique(func_id_col));
    fprintf('Enumerated %d circuits (r \u2264 %d) in %.2fs. Unique functions: %d\n', numFound, cfg.k, wall_total, uniq_funcs);
    fprintf('Saved results to %s and %s\n', ...
        fullfile(script_dir, [out_base, '.mat']), fullfile(script_dir, [out_base, '.csv']));
end


%=========================================================================
% Enumerators
%=========================================================================
function [circuits, numFound] = enumerateAllCircuits_external(base, F, n_inputs, r, solver, solverArgs, tmpdir, maxCircuits, timeLimitSec)
    if nargin < 7 || isempty(maxCircuits), maxCircuits = inf; end
    if nargin < 8 || isempty(timeLimitSec), timeLimitSec = inf; end
    if nargin < 6 || isempty(tmpdir), tmpdir = tempdir; end

    circuits = struct('idx', {}, 'F', {}, 'W', {}, 'A', {}, 'time_s', {});
    blockingClauses = {};
    t0 = tic; numFound = 0;
    while (numFound < maxCircuits) && (toc(t0) <= timeLimitSec)
        t_iter = tic;
        s = solveCNFWithExternalSolver_Enumerate(base, F, solver, solverArgs, tmpdir, blockingClauses);
        solve_time = toc(t_iter);
        if s.sat ~= 1
            break;
        end

        % Extract circuit info
        [W, A] = extractCircuitFromAssignment(s, n_inputs + 1, r);
        X = s.values('x'); X = X{1};
        F = X(n_inputs + r, :);

        numFound = numFound + 1;
        circuits(numFound).idx = numFound; %#ok<*AGROW>
        circuits(numFound).F = double(F(:)).';
        circuits(numFound).W = W;
        circuits(numFound).A = A;
        circuits(numFound).time_s = solve_time;

        % Add blocking clause to avoid the same selector assignment
        blockClause = buildBlockingClauseFromS(base, s.values);
        if isempty(blockClause)
            % Should not happen (one-hot per gate), but guard to avoid infinite loop
            break;
        end
        blockingClauses{end+1} = blockClause; %#ok<AGROW>
    end
end

function [circuits, numFound] = enumerateAllCircuits_inc(base, F, n_inputs, r, proxyExe, ipasirLib, tmpdir, maxCircuits, timeLimitSec)
    if nargin < 7 || isempty(maxCircuits), maxCircuits = inf; end
    if nargin < 8 || isempty(timeLimitSec), timeLimitSec = inf; end
    if nargin < 6 || isempty(tmpdir), tmpdir = tempdir; end

    circuits = struct('idx', {}, 'F', {}, 'W', {}, 'A', {}, 'time_s', {});

    % Write base CNF to disk
    baseName = tempname(tmpdir);
    fh = fopen([baseName, '.in'], 'w');
    fprintf(fh, 'p cnf %d %d\n', base.sat.nDecisionVariables, numel(base.sat.clauses));
    C = base.sat.clauses;
    for i = 1:numel(C)
        fprintf(fh, '%d ', C{i}); fprintf(fh, '0\n');
    end
    fclose(fh);

    % Start proxy and load CNF
    h = startProxy_local(proxyExe, ipasirLib);
    sendCmd_local(h, sprintf('loadcnf %s.in', baseName));
    readLine_local(h); % OK LOADED
    % Add per-function output clauses once
    xOut = base.xOutVarIds(:);
    for t = 1:numel(xOut)
        lit = xOut(t); if F(t) == 0, lit = -lit; end
        sendCmd_local(h, sprintf('add %d 0', lit));
        readLine_local(h);
    end

    t0 = tic; numFound = 0;
    while (numFound < maxCircuits) && (toc(t0) <= timeLimitSec)
        t_iter = tic;
        sendCmd_local(h, 'solve');
        status = readLine_local(h);
        if strcmp(status, 'UNSAT')
            break;
        elseif ~strcmp(status, 'SAT')
            % Unknown/error
            break;
        end
        model_line = readLine_local(h);
        model = parseModelLine_local(model_line);
        s = struct('sat', 1, 'assignment', model, 'values', assignmentToValues(base.sat, model));
        solve_time = toc(t_iter);

        % Extract circuit info
        [W, A] = extractCircuitFromAssignment(s, n_inputs + 1, r);
        X = s.values('x'); X = X{1};
        Fout = X(n_inputs + r, :); %#ok<NASGU>

        numFound = numFound + 1;
        circuits(numFound).idx = numFound;
        circuits(numFound).F = double(F(:)).';
        circuits(numFound).W = W;
        circuits(numFound).A = A;
        circuits(numFound).time_s = solve_time;

        % Add blocking clause to avoid the same selector assignment
        blockClause = buildBlockingClauseFromS(base, s.values);
        if isempty(blockClause)
            break;
        end
        sendCmd_local(h, sprintf('add %s', fmtClause_local(blockClause)));
        readLine_local(h); % OK ADD
    end

    % Cleanup
    stopProxy_local(h);
    try, delete([baseName, '.in']); catch, end
end


%=========================================================================
% Core builders and solvers
%=========================================================================
function base = getSATBaseCached(n_inputs, order, r, useSymmetryBreaking)
    % Per-session persistent cache: build once
    persistent CACHE
    if isempty(CACHE)
        CACHE = containers.Map('KeyType','char','ValueType','any');
    end
    key = sprintf('%d|%s|%d|%d', n_inputs, order, r, logical(useSymmetryBreaking));
    if isKey(CACHE, key)
        base = CACHE(key);
        return
    end
    [sat, xOutVarIds] = buildSATCore_LSB(n_inputs, order, r, useSymmetryBreaking);
    base = struct('sat', sat, 'xOutVarIds', xOutVarIds, ...
                  'n_inputs', n_inputs, 'order', order, 'r', r);
    CACHE(key) = base;
end

function [sat, xOutVarIds] = buildSATCore_LSB(n_inputs, order, r, useSymmetryBreaking)
    % Build the SAT core (no per-function output clauses). Return mapping to output literals.
    m = 0:(2^n_inputs - 1);
    U = dec2bin(m', n_inputs) == '1';
    if strcmp(order, 'LSBfirst')
        U = fliplr(U);
    end
    U = [U, zeros(2^n_inputs, 1)];  % append constant-0 input
    n = n_inputs + 1;               % primary inputs + const-0 "wire"

    sat = satProblem();

    % decision variables
    sat.addDecisionVariable('x', [zeros(n, 2^n_inputs); ones(r, 2^n_inputs)]);

    s_mask = zeros(n+r, n+r, n+r);
    for i = n+1:n+r
        for k = 1:i-1
            for j = 1:k-1
                s_mask(i,j,k) = 1;
            end
        end
    end
    sat.addDecisionVariable('s', s_mask);

    % NOR gate semantics
    for i = n+1:n+r
        for k = 1:i-1
            for j = 1:k-1
                for t = 1:2^n_inputs
                    if (j > n) && (k > n)
                        sat.addClause([-sat.var('s', i, j, k),  sat.var('x', j, t),  sat.var('x', k, t),  sat.var('x', i, t)]);
                        sat.addClause([-sat.var('s', i, j, k),  sat.var('x', j, t), -sat.var('x', k, t), -sat.var('x', i, t)]);
                        sat.addClause([-sat.var('s', i, j, k), -sat.var('x', j, t),  sat.var('x', k, t), -sat.var('x', i, t)]);
                        sat.addClause([-sat.var('s', i, j, k), -sat.var('x', j, t), -sat.var('x', k, t), -sat.var('x', i, t)]);
                    elseif (j > n) && (k <= n)
                        if U(t, k)
                            sat.addClause([-sat.var('s', i, j, k),  sat.var('x', j, t), -sat.var('x', i, t)]);
                            sat.addClause([-sat.var('s', i, j, k), -sat.var('x', j, t), -sat.var('x', i, t)]);
                        else
                            sat.addClause([-sat.var('s', i, j, k),  sat.var('x', j, t),  sat.var('x', i, t)]);
                            sat.addClause([-sat.var('s', i, j, k), -sat.var('x', j, t), -sat.var('x', i, t)]);
                        end
                    elseif (j <= n) && (k > n)
                        if U(t, j)
                            sat.addClause([-sat.var('s', i, j, k),  sat.var('x', k, t), -sat.var('x', i, t)]);
                            sat.addClause([-sat.var('s', i, j, k), -sat.var('x', k, t), -sat.var('x', i, t)]);
                        else
                            sat.addClause([-sat.var('s', i, j, k),  sat.var('x', k, t),  sat.var('x', i, t)]);
                            sat.addClause([-sat.var('s', i, j, k), -sat.var('x', k, t), -sat.var('x', i, t)]);
                        end
                    else
                        if U(t, j) && U(t, k)
                            sat.addClause([-sat.var('s', i, j, k), -sat.var('x', i, t)]);
                        elseif U(t, j) && ~U(t, k)
                            sat.addClause([-sat.var('s', i, j, k), -sat.var('x', i, t)]);
                        elseif ~U(t, j) && U(t, k)
                            sat.addClause([-sat.var('s', i, j, k), -sat.var('x', i, t)]);
                        else
                            sat.addClause([-sat.var('s', i, j, k),  sat.var('x', i, t)]);
                        end
                    end
                end
            end
        end
    end

    % one-hot and at-most-one for selectors
    for i = n+1:n+r
        C = [];
        for k = 1:i-1
            for j = 1:k-1
                C(end+1) = sat.var('s', i, j, k); %#ok<AGROW>
            end
        end
        sat.addClause(C);
    end
    for i = n+1:n+r
        for k = 1:i-1
            for j = 1:k-1
                for k_ = 1:i-1
                    for j_ = 1:k_-1
                        if (j_ ~= j) || (k_ ~= k)
                            sat.addClause([-sat.var('s', i, j, k), -sat.var('s', i, j_, k_)]);
                        end
                    end
                end
            end
        end
    end

    % Lexicographic symmetry breaking (optional)
    if useSymmetryBreaking
        for i = n+1:n+r-1
            for k = 1:i-1
                for k_ = 1:k-1
                    for j = 1:k-1
                        for j_ = 1:k_-1
                            if (sat.var('s', i, j, k) > 0) && (sat.var('s', i+1, j_, k_) > 0)
                                sat.addClause([-sat.var('s', i, j, k), -sat.var('s', i+1, j_, k_)]);
                            end
                        end
                    end
                end
                k_ = k; %#ok<NASGU>
                for j = 1:k-1
                    for j_ = 1:j
                        if (sat.var('s', i, j, k) > 0) && (sat.var('s', i+1, j_, k_) > 0)
                            sat.addClause([-sat.var('s', i, j, k), -sat.var('s', i+1, j_, k_)]);
                        end
                    end
                end
            end
        end
    end

    % Precompute the variable IDs for output literals x(n+r, t)
    xOutVarIds = zeros(2^n_inputs, 1);
    for t = 1:2^n_inputs
        xOutVarIds(t) = sat.var('x', n+r, t);  % positive literal when F(t)=1; negate when 0
    end
end

function s = solveCNFWithExternalSolver_Enumerate(base, F, solver, solverArgs, tmpdir, blockingClauses)
    % Write CNF combining cached base.clauses and accumulated blocking clauses, then solve.
    sat = base.sat;
    if nargin < 5 || isempty(blockingClauses), blockingClauses = {}; end
    if nargin < 4 || isempty(tmpdir), tmpdir = tempdir; end

    baseName = tempname(tmpdir);
    cnf = [baseName, '.in']; out = [baseName, '.out'];

    nVars = sat.nDecisionVariables;
    nClauses = numel(sat.clauses) + numel(blockingClauses) + numel(base.xOutVarIds);

    fh = fopen(cnf, 'w');
    if fh < 0, error('Cannot open CNF temp file for writing: %s', cnf); end
    fprintf(fh, 'p cnf %d %d\n', nVars, nClauses);

    % Base clauses
    C = sat.clauses;
    for i = 1:numel(C)
        fprintf(fh, '%d ', C{i}); fprintf(fh, '0\n');
    end

    % Per-function output clauses
    xOut = base.xOutVarIds(:);
    for t = 1:numel(xOut)
        lit = xOut(t); if F(t) == 0, lit = -lit; end
        fprintf(fh, '%d 0\n', lit);
    end

    % Blocking clauses
    for i = 1:numel(blockingClauses)
        clause = blockingClauses{i};
        fprintf(fh, '%s\n', fmtClause_local(clause));
    end
    fclose(fh);

    % Build command (quiet where possible)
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

    % Read and parse result
    txt = fileread(out);
    s = parseSolverOutput_fast(txt, sat);

    % Cleanup
    try, delete(cnf); catch, end
    try, delete(out); catch, end
end


%=========================================================================
% Helpers
%=========================================================================
function blockClause = buildBlockingClauseFromS(base, values)
    % Construct a single blocking clause that forbids the exact same selector assignment.
    % For each gate i, find the unique selected (j,k) where s(i,j,k)=1, collect its var id,
    % and negate them all in one clause: (-s_i_j_k OR -s_i_j_k' OR ...).
    S = values('s'); S = S{1};
    sat = base.sat; n_inputs = base.n_inputs; r = base.r;
    varIds = [];
    for i = n_inputs+1:n_inputs+r
        found = false;
        for k = 1:i-1
            for j = 1:k-1
                if S(i,j,k) == 1
                    varIds(end+1) = sat.var('s', i, j, k); %#ok<AGROW>
                    found = true;
                    break;
                end
            end
            if found, break; end
        end
    end
    blockClause = -double(varIds(:)).';
end

function s = parseSolverOutput_fast(txt, sat)
    % Minimal parser: checks for UNSAT/SAT and extracts model integers when present.
    s = struct('sat', 0, 'assignment', [], 'values', []);

    if isempty(txt)
        return
    end
    if contains(txt, 'UNSAT', 'IgnoreCase', true)
        s.sat = 0; return
    end
    if ~(contains(txt, 'SAT', 'IgnoreCase', true) || contains(txt, 's SATISFIABLE', 'IgnoreCase', true))
        % Some solvers only print model lines; fall back to model scan anyway.
    end

    % Collect all integers that look like a DIMACS model (+/- var ids), ignoring 0 terminators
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

function [W, A] = extractCircuitFromAssignment(s, n, r)
    S = s.values('s'); S = S{1};
    WA = zeros(n+r, n+r);
    for i = n+1:n+r
        Si = squeeze(S(i, :, :));
        [J, K] = find(Si == 1, 1);
        if ~isempty(J) && ~isempty(K)
            WA(J, i) = 1; WA(K, i) = 1;
        end
    end
    W = WA(1:n, n+1:end);
    A = WA(n+1:end, n+1:end);
end

function F = truthVectorFromIndex(idx, L)
    bits = dec2bin(idx, L) == '1';
    F = double(bits);
end

function idx = indexFromTruthVector(F)
    % F is a row vector of 0/1 values (MSB-first ordering assumed)
    b = char('0' + F(:).');
    idx = bin2dec(b);
end

function h = sha1HexOfVector(v)
    % Compute SHA-1 hex string for a numeric row vector v in {0,1}
    if ~isrow(v), v = v(:).'; end
    s = char('0' + (v ~= 0));
    md = java.security.MessageDigest.getInstance('SHA-1');
    md.update(uint8(s));
    bytes = typecast(md.digest(), 'uint8');
    h = lower(reshape(dec2hex(bytes).', 1, []));
end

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
% Proxy helpers (local)
%==============================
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

function s = fmtClause_local(clause)
    clause = int32(clause(:).');
    s = sprintf('%d ', clause);
    s = [s, '0'];
end

function v = parseModelLine_local(line)
    arr = sscanf(line, '%d');
    if ~isempty(arr) && arr(end) == 0, arr(end) = []; end
    v = double(arr(:)).';
end


