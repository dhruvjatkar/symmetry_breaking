%% enumerate_all_boolean_functions.m
% Enumerate the minimum NOR-circuit for all k-input Boolean functions.
% Parallel, with per-worker CNF core caching, streaming CNF write, and a progress bar.
%
% Key speedups:
% - Process-based pool (system() OK).
% - CNF core built once per (k, r, order) per worker; only append output clauses per F.
% - Optional solver threading via cfg.solverArgs; otherwise cap OMP threads to avoid oversubscription.
% - Quiet solver to reduce I/O.
% - DataQueue-backed progress (GUI waitbar or single-line console with ETA).

clear; clc;

%--------------------------------------------------------------------------
% Configuration
%--------------------------------------------------------------------------
% Resolve important paths first so they're available to config
script_dir = fileparts(mfilename('fullpath'));
parser_root = fileparts(fileparts(script_dir));
addpath(fullfile(parser_root, 'src'));
cfg = struct();
cfg.k = 3;                        % number of primary Boolean inputs
cfg.order = 'MSBfirst';           % 'MSBfirst' or 'LSBfirst'
cfg.rmax = 15;                    % maximum number of gates to try
cfg.timeLimitSec = 100;           % per-function wall-time limit in seconds (e.g., 300 = 5 minutes)
cfg.solver = 'glucose';           % 'glucose' | 'minisat' | 'glucose-syrup'
cfg.solverArgs = '';              % extra args (e.g., for parallel solvers). Leave '' if unsure.
cfg.maxFunctions = inf;           % limit number of functions (inf for all)
cfg.startIndex = 0;               % start function index (0..2^(2^k)-1)
cfg.verbose = true;               % summary logging
cfg.compareSymmetryBreaking = true; % run WITH and WITHOUT lexicographic symmetry breaking
cfg.useParallel = true;           % toggle parallel computing (parfor + pools)
% Incremental solver proxy (incsats + IPASIR)
project_root = fileparts(parser_root);
cfg.proxyExe = fullfile(project_root, 'incsats');
cfg.ipasirLib = fullfile(project_root, 'external', 'glucose4j', 'glucose', 'src', 'main', 'native', 'libipasirglucose.dylib');
cfg.useIncremental = (exist(cfg.proxyExe, 'file') == 2) && isfile(cfg.ipasirLib);

% Performance / environment
cfg.poolWorkers = max(1, feature('numcores') - 1);  % size of MATLAB pool
cfg.limitThreadedLibs = true;    % set OMP/MKL/OPENBLAS threads to 1 unless you want solver to multithread
cfg.tmpdir = tempdir;            % change to a RAM disk if you have one (Linux /tmp is often tmpfs)

% (paths already resolved above)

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

% Cap threaded math libs (prevents oversub unless you *want* a threaded solver)
if cfg.limitThreadedLibs
    setenv('OMP_NUM_THREADS','1');
    setenv('MKL_NUM_THREADS','1');
    setenv('OPENBLAS_NUM_THREADS','1');
end

%--------------------------------------------------------------------------
% Build the work list of functions F
%--------------------------------------------------------------------------
L = 2^cfg.k;                    % truth table length
numAll = 2^L;                   % number of Boolean functions
maxCount = min(numAll - cfg.startIndex, cfg.maxFunctions);
indices = uint64(cfg.startIndex) + uint64(0:(maxCount-1));

if cfg.verbose
    fprintf('Enumerating k=%d (%d-input) Boolean functions: %d total (from %d to %d)\n', ...
        cfg.k, cfg.k, maxCount, cfg.startIndex, cfg.startIndex + maxCount - 1);
    fprintf('Solver: %s %s, rmax=%d, order=%s, parallel=%s\n', ...
        cfg.solver, cfg.solverArgs, cfg.rmax, cfg.order, string(cfg.useParallel));
    if cfg.useIncremental
        fprintf('Incremental mode: ON via incsats="%s" with IPASIR lib="%s"\n', ...
            cfg.proxyExe, cfg.ipasirLib);
    else
        fprintf('Incremental mode: OFF (spawning external solver per function)\n');
    end
end

%--------------------------------------------------------------------------
% Parallel execution — process-based pool (needed for system())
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
% Progress setup (DataQueue -> waitbar or console progress)
%--------------------------------------------------------------------------
useWaitbar = false; wb = [];
if cfg.useParallel
    dq = parallel.pool.DataQueue;
    try
        wb = waitbar(0, 'Starting...', 'Name', 'Enumerating Boolean Functions');
        useWaitbar = true;
    catch
        useWaitbar = false; wb = [];
    end
    progressTracker('init', maxCount, useWaitbar, wb);
    afterEach(dq, @(~) progressTracker('tick'));
else
    progressTracker('init', maxCount, false, []);
end

%--------------------------------------------------------------------------
% Preallocate results and launch work
%--------------------------------------------------------------------------
if cfg.compareSymmetryBreaking
    results(maxCount) = struct('idx', [], 'F', [], ...
                               'withSB', struct('min_gates', [], 'W', [], 'A', [], 'time_s', [], 'status', []), ...
                               'noSB',   struct('min_gates', [], 'W', [], 'A', [], 'time_s', [], 'status', []));
else
    results(maxCount) = struct('idx', [], 'F', [], 'min_gates', [], 'W', [], 'A', [], ...
                               'time_s', [], 'status', []);
end

tic_total = tic;

if cfg.useParallel
parfor t = 1:maxCount
    funcIdx = indices(t);
    F = truthVectorFromIndex(funcIdx, L); % 1xL vector of 0/1 (MSB-first ordering)
    t_start_func = tic;

    if cfg.compareSymmetryBreaking
        % WITH symmetry breaking
        t_start = tic;
        try
            if cfg.useIncremental
                [min_gates_w, W_w, A_w, status_w] = solveMinimalCanonicalCircuit_inc(cfg.k, F, cfg.order, cfg.rmax, cfg.proxyExe, cfg.ipasirLib, true, cfg.tmpdir, t_start_func, cfg.timeLimitSec);
            else
                [min_gates_w, W_w, A_w, status_w] = solveMinimalCanonicalCircuit_cached(cfg.k, F, cfg.order, cfg.solver, cfg.solverArgs, cfg.rmax, cfg.tmpdir, true, t_start_func, cfg.timeLimitSec);
            end
            time_w = toc(t_start);
        catch ME
            min_gates_w = -1; W_w = []; A_w = [];
            status_w = sprintf('ERROR: %s', ME.message);
            time_w = toc(t_start);
        end

        % If time limit exceeded during WITH SB, skip WITHOUT SB
        if strcmp(status_w, 'TIMEOUT') || (toc(t_start_func) > cfg.timeLimitSec)
            fprintf('TIMEOUT on idx %d (WITH SB), limit %.1fs — skipping WITHOUT SB\n', double(funcIdx), cfg.timeLimitSec);
            r = struct();
            r.idx = double(funcIdx);
            r.F = F;
            r.withSB = struct('min_gates', min_gates_w, 'W', W_w, 'A', A_w, 'time_s', time_w, 'status', status_w);
            r.noSB   = struct('min_gates', -1, 'W', [], 'A', [], 'time_s', 0, 'status', 'SKIPPED_DUE_TO_TIMEOUT');
            results(t) = r; %#ok<PFOUS>
            if cfg.useParallel, send(dq, 1); end
            continue;
        end

        % WITHOUT symmetry breaking
        t_start = tic;
        try
            if cfg.useIncremental
                [min_gates_n, W_n, A_n, status_n] = solveMinimalCanonicalCircuit_inc(cfg.k, F, cfg.order, cfg.rmax, cfg.proxyExe, cfg.ipasirLib, false, cfg.tmpdir, t_start_func, cfg.timeLimitSec);
            else
                [min_gates_n, W_n, A_n, status_n] = solveMinimalCanonicalCircuit_cached(cfg.k, F, cfg.order, cfg.solver, cfg.solverArgs, cfg.rmax, cfg.tmpdir, false, t_start_func, cfg.timeLimitSec);
            end
            time_n = toc(t_start);
        catch ME
            min_gates_n = -1; W_n = []; A_n = [];
            status_n = sprintf('ERROR: %s', ME.message);
            time_n = toc(t_start);
        end

        if strcmp(status_n, 'TIMEOUT') || (toc(t_start_func) > cfg.timeLimitSec)
            fprintf('TIMEOUT on idx %d (WITHOUT SB), limit %.1fs\n', double(funcIdx), cfg.timeLimitSec);
        end

        r = struct();
        r.idx = double(funcIdx);
        r.F = F;
        r.withSB = struct('min_gates', min_gates_w, 'W', W_w, 'A', A_w, 'time_s', time_w, 'status', status_w);
        r.noSB   = struct('min_gates', min_gates_n, 'W', W_n, 'A', A_n, 'time_s', time_n, 'status', status_n);
        results(t) = r; %#ok<PFOUS>
    else
        t_start = tic;
        try
            [min_gates, W, A, status] = solveMinimalCanonicalCircuit_cached(cfg.k, F, cfg.order, cfg.solver, cfg.solverArgs, cfg.rmax, cfg.tmpdir, true, t_start_func, cfg.timeLimitSec);
            time_s = toc(t_start);
        catch ME
            min_gates = -1; W = []; A = [];
            status = sprintf('ERROR: %s', ME.message);
            time_s = toc(t_start);
        end

        if strcmp(status, 'TIMEOUT') || (toc(t_start_func) > cfg.timeLimitSec)
            fprintf('TIMEOUT on idx %d, limit %.1fs\n', double(funcIdx), cfg.timeLimitSec);
        end

        r = struct();
        r.idx = double(funcIdx);
        r.F = F;
        r.min_gates = min_gates;
        r.W = W;
        r.A = A;
        r.time_s = time_s;
        r.status = status;
        results(t) = r; %#ok<PFOUS>
    end

    if cfg.useParallel, send(dq, 1); end % progress tick
end
else
for t = 1:maxCount
    funcIdx = indices(t);
    F = truthVectorFromIndex(funcIdx, L); % 1xL vector of 0/1 (MSB-first ordering)
    t_start_func = tic;

    if cfg.compareSymmetryBreaking
        % WITH symmetry breaking
        t_start = tic;
        try
            if cfg.useIncremental
                [min_gates_w, W_w, A_w, status_w] = solveMinimalCanonicalCircuit_inc(cfg.k, F, cfg.order, cfg.rmax, cfg.proxyExe, cfg.ipasirLib, true, cfg.tmpdir, t_start_func, cfg.timeLimitSec);
            else
                [min_gates_w, W_w, A_w, status_w] = solveMinimalCanonicalCircuit_cached(cfg.k, F, cfg.order, cfg.solver, cfg.solverArgs, cfg.rmax, cfg.tmpdir, true, t_start_func, cfg.timeLimitSec);
            end
            time_w = toc(t_start);
        catch ME
            min_gates_w = -1; W_w = []; A_w = [];
            status_w = sprintf('ERROR: %s', ME.message);
            time_w = toc(t_start);
        end

        if strcmp(status_w, 'TIMEOUT') || (toc(t_start_func) > cfg.timeLimitSec)
            fprintf('TIMEOUT on idx %d (WITH SB), limit %.1fs — skipping WITHOUT SB\n', double(funcIdx), cfg.timeLimitSec);
            r = struct();
            r.idx = double(funcIdx);
            r.F = F;
            r.withSB = struct('min_gates', min_gates_w, 'W', W_w, 'A', A_w, 'time_s', time_w, 'status', status_w);
            r.noSB   = struct('min_gates', -1, 'W', [], 'A', [], 'time_s', 0, 'status', 'SKIPPED_DUE_TO_TIMEOUT');
            results(t) = r; %#ok<PFOUS>
            progressTracker('tick');
            continue;
        end

        % WITHOUT symmetry breaking
        t_start = tic;
        try
            if cfg.useIncremental
                [min_gates_n, W_n, A_n, status_n] = solveMinimalCanonicalCircuit_inc(cfg.k, F, cfg.order, cfg.rmax, cfg.proxyExe, cfg.ipasirLib, false, cfg.tmpdir, t_start_func, cfg.timeLimitSec);
            else
                [min_gates_n, W_n, A_n, status_n] = solveMinimalCanonicalCircuit_cached(cfg.k, F, cfg.order, cfg.solver, cfg.solverArgs, cfg.rmax, cfg.tmpdir, false, t_start_func, cfg.timeLimitSec);
            end
            time_n = toc(t_start);
        catch ME
            min_gates_n = -1; W_n = []; A_n = [];
            status_n = sprintf('ERROR: %s', ME.message);
            time_n = toc(t_start);
        end

        if strcmp(status_n, 'TIMEOUT') || (toc(t_start_func) > cfg.timeLimitSec)
            fprintf('TIMEOUT on idx %d (WITHOUT SB), limit %.1fs\n', double(funcIdx), cfg.timeLimitSec);
        end

        r = struct();
        r.idx = double(funcIdx);
        r.F = F;
        r.withSB = struct('min_gates', min_gates_w, 'W', W_w, 'A', A_w, 'time_s', time_w, 'status', status_w);
        r.noSB   = struct('min_gates', min_gates_n, 'W', W_n, 'A', A_n, 'time_s', time_n, 'status', status_n);
        results(t) = r; %#ok<PFOUS>
    else
        t_start = tic;
        try
            [min_gates, W, A, status] = solveMinimalCanonicalCircuit_cached(cfg.k, F, cfg.order, cfg.solver, cfg.solverArgs, cfg.rmax, cfg.tmpdir, true, t_start_func, cfg.timeLimitSec);
            time_s = toc(t_start);
        catch ME
            min_gates = -1; W = []; A = [];
            status = sprintf('ERROR: %s', ME.message);
            time_s = toc(t_start);
        end

        if strcmp(status, 'TIMEOUT') || (toc(t_start_func) > cfg.timeLimitSec)
            fprintf('TIMEOUT on idx %d, limit %.1fs\n', double(funcIdx), cfg.timeLimitSec);
        end

        r = struct();
        r.idx = double(funcIdx);
        r.F = F;
        r.min_gates = min_gates;
        r.W = W;
        r.A = A;
        r.time_s = time_s;
        r.status = status;
        results(t) = r; %#ok<PFOUS>
    end

    progressTracker('tick');
end
end

progressTracker('finish');
wall_total = toc(tic_total);

%--------------------------------------------------------------------------
% Save and summarize
%--------------------------------------------------------------------------
timestamp = datestr(now, 'yyyymmdd_HHMMSS');
out_base = sprintf('k%d_all_functions_%s', cfg.k, timestamp);

% Build per-function wall-time table
if cfg.compareSymmetryBreaking
    idx_col = arrayfun(@(s) double(s.idx), results)';
    mg_with_col = arrayfun(@(s) s.withSB.min_gates, results)';
    time_with_col = arrayfun(@(s) s.withSB.time_s, results)';
    status_with_col = arrayfun(@(s) string(s.withSB.status), results)';
    mg_no_col = arrayfun(@(s) s.noSB.min_gates, results)';
    time_no_col = arrayfun(@(s) s.noSB.time_s, results)';
    status_no_col = arrayfun(@(s) string(s.noSB.status), results)';
    timeTable = table(idx_col, mg_with_col, time_with_col, status_with_col, ...
                      mg_no_col, time_no_col, status_no_col, ...
                      'VariableNames', {'idx','min_gates_withSB','time_withSB_s','status_withSB', ...
                                        'min_gates_noSB','time_noSB_s','status_noSB'});
else
    idx_col = arrayfun(@(s) double(s.idx), results)';
    mg_col = arrayfun(@(s) s.min_gates, results)';
    time_col = arrayfun(@(s) s.time_s, results)';
    status_col = arrayfun(@(s) string(s.status), results)';
    timeTable = table(idx_col, mg_col, time_col, status_col, ...
                      'VariableNames', {'idx','min_gates','time_s','status'});
end

% Save MAT (include timeTable) and CSV
save(fullfile(script_dir, [out_base, '.mat']), 'cfg', 'results', 'wall_total', 'timeTable');
try
    writetable(timeTable, fullfile(script_dir, [out_base, '_walltimes.csv']));
catch
end

% Build a concise timing summary comparing WITH vs WITHOUT symmetry breaking
if cfg.compareSymmetryBreaking
    ok_with = arrayfun(@(s) isstruct(s.withSB) && isnumeric(s.withSB.min_gates) && s.withSB.min_gates >= 0 ...
        && isnumeric(s.withSB.time_s) && isfinite(s.withSB.time_s) && (s.withSB.time_s > 0), results);
    ok_no   = arrayfun(@(s) isstruct(s.noSB)   && isnumeric(s.noSB.min_gates) && s.noSB.min_gates >= 0   ...
        && isnumeric(s.noSB.time_s)   && isfinite(s.noSB.time_s)   && (s.noSB.time_s > 0), results);
    ok_both = ok_with & ok_no;

    num_both = sum(ok_both);
    summary_lines = {};
    if num_both > 0
        time_with = arrayfun(@(s) s.withSB.time_s, results(ok_both));
        time_no   = arrayfun(@(s) s.noSB.time_s,   results(ok_both));
        ratio = time_no ./ time_with;  % >1 => WITH SB is faster
        tol = 1.01;                    % 1% tolerance for ties
        wins_with = sum(ratio > tol);
        wins_no   = sum(ratio < 1/tol);
        ties = num_both - wins_with - wins_no;
        gm_speedup = exp(mean(log(ratio)));
        mean_with = mean(time_with);
        mean_no   = mean(time_no);
        median_with = median(time_with);
        median_no   = median(time_no);
        faster_side = 'tie';
        if gm_speedup > 1
            faster_side = 'WITH symmetry breaking';
        elseif gm_speedup < 1
            faster_side = 'WITHOUT symmetry breaking';
        end
        summary_lines = {
            sprintf('Functions compared (solved by both): %d', num_both)
            sprintf('Mean time: WITH=%.4fs, WITHOUT=%.4fs', mean_with, mean_no)
            sprintf('Median time: WITH=%.4fs, WITHOUT=%.4fs', median_with, median_no)
            sprintf('Geomean speedup (WITHOUT/WITH): %.3fx -> %s faster on average', gm_speedup, faster_side)
            sprintf('Wins: WITH SB=%d, WITHOUT SB=%d, ties=%d', wins_with, wins_no, ties)
        };
    else
        summary_lines = {'No functions were solved by both configurations; cannot compare times.'};
    end

    summary_path = fullfile(script_dir, [out_base, '_summary.txt']);
    try
        fh = fopen(summary_path, 'w');
        if fh > 0
            fprintf(fh, 'Speed comparison: WITH symmetry breaking vs WITHOUT\n');
            for i = 1:numel(summary_lines), fprintf(fh, '%s\n', summary_lines{i}); end
            fclose(fh);
        end
    catch
    end
end

if cfg.verbose
    if cfg.compareSymmetryBreaking
        num_ok_with = sum(arrayfun(@(s) isstruct(s.withSB) && isnumeric(s.withSB.min_gates) && s.withSB.min_gates >= 0, results));
        num_ok_without = sum(arrayfun(@(s) isstruct(s.noSB) && isnumeric(s.noSB.min_gates) && s.noSB.min_gates >= 0, results));
        fprintf('Completed WITH SB: %d/%d | WITHOUT SB: %d/%d | total wall-time %.2fs\n', ...
                num_ok_with, maxCount, num_ok_without, maxCount, wall_total);
        fprintf('Saved per-function wall-time table to %s\n', fullfile(script_dir, [out_base, '_walltimes.csv']));
        % Print concise timing comparison
        if exist('summary_lines','var')
            fprintf('Speed comparison summary (WITH SB vs WITHOUT):\n');
            for i = 1:numel(summary_lines)
                fprintf('  %s\n', summary_lines{i});
            end
            if exist('summary_path','var')
                fprintf('Saved summary to %s\n', summary_path);
            end
        end
    else
        num_ok = sum(arrayfun(@(s) isnumeric(s.min_gates) && s.min_gates >= 0, results));
        fprintf('Completed: %d/%d solved, total wall-time %.2fs\n', num_ok, maxCount, wall_total);
        fprintf('Saved per-function wall-time table to %s\n', fullfile(script_dir, [out_base, '_walltimes.csv']));
    end
end

%=========================================================================
% Helpers (local functions)
%=========================================================================

function F = truthVectorFromIndex(idx, L)
    bits = dec2bin(idx, L) == '1';
    F = double(bits);    % row vector
end

function [min_gates, W, A, status] = solveMinimalCanonicalCircuit_cached(n_inputs, F, order, solver, solverArgs, rmax, tmpdir, useSymmetryBreaking, tStartGlobal, timeLimitSec)
    if nargin < 8 || isempty(tmpdir)
        tmpdir = tempdir;
    end
    if nargin < 9
        useSymmetryBreaking = true;
    end
    if nargin < 10 || isempty(tStartGlobal)
        tStartGlobal = tic;
    end
    if nargin < 11 || isempty(timeLimitSec)
        timeLimitSec = inf;
    end
    % As r grows, reuse a cached CNF core per worker; only append the output clauses for F.
    % Returns min_gates and one canonical circuit (W, A).

    % Early trivial short-circuits (optional; safe)
    if all(F == 0)
        % Output constant 0: one NOR with both inputs tied to 1? (depends on encoding).
        % We keep solver path for correctness across encodings.
    elseif all(F == 1)
        % Same as above; leave to solver to obey your chosen canonicalization.
    end

    min_gates = -1; W = []; A = []; status = 'UNSOLVED_WITHIN_RMAX';
    for r = 1:rmax
        if toc(tStartGlobal) > timeLimitSec
            status = 'TIMEOUT';
            return;
        end
        base = getSATBaseCached(n_inputs, order, r, useSymmetryBreaking);   % cached per worker
        s = solveCNFWithExternalSolver_FromBase(base, F, solver, solverArgs, tmpdir);
        if s.sat == 1
            min_gates = r;
            [W, A] = extractCircuitFromAssignment(s, n_inputs + 1, r);
            status = 'OK';
            return;
        end
    end
end

function [min_gates, W, A, status] = solveMinimalCanonicalCircuit_inc(n_inputs, F, order, rmax, proxyExe, ipasirLib, useSymmetryBreaking, tmpdir, tStartGlobal, timeLimitSec)
    if nargin < 8 || isempty(tmpdir)
        tmpdir = tempdir;
    end
    if nargin < 7
        useSymmetryBreaking = true;
    end
    if nargin < 10 || isempty(tStartGlobal)
        tStartGlobal = tic;
    end
    if nargin < 11 || isempty(timeLimitSec)
        timeLimitSec = inf;
    end

    min_gates = -1; W = []; A = []; status = 'UNSOLVED_WITHIN_RMAX';
    for r = 1:rmax
        if toc(tStartGlobal) > timeLimitSec
            status = 'TIMEOUT';
            return;
        end
        base = getSATBaseCached(n_inputs, order, r, useSymmetryBreaking);   % cached per worker
        s = solveCNFWithIncrementalProxy_FromBase(base, F, proxyExe, ipasirLib, tmpdir);
        if s.sat == 1
            min_gates = r;
            [W, A] = extractCircuitFromAssignment(s, n_inputs + 1, r);
            status = 'OK';
            return;
        end
    end
end

function base = getSATBaseCached(n_inputs, order, r, useSymmetryBreaking)
    % Per-worker persistent cache: build once, reuse many Fs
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
    % Build the SAT *core* (no output clauses). Return mapping to output literals.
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

function s = solveCNFWithExternalSolver_FromBase(base, F, solver, solverArgs, tmpdir)
    % Stream-write a CNF combining cached base.clauses and per-function output clauses, then solve.

    sat = base.sat;                  % satProblem instance (holds var mapping)
    xOut = base.xOutVarIds(:);       % Lx1
    L = numel(xOut);

    % Temp files
    if nargin < 5 || isempty(tmpdir), tmpdir = tempdir; end
    baseName = tempname(tmpdir);
    cnf = [baseName, '.in']; out = [baseName, '.out'];

    % Write CNF with header: nVars and nClauses = base + L
    nVars = sat.nDecisionVariables;
    nClauses = numel(sat.clauses) + L;

    fh = fopen(cnf, 'w');
    if fh < 0, error('Cannot open CNF temp file for writing: %s', cnf); end
    fprintf(fh, 'p cnf %d %d\n', nVars, nClauses);

    % Stream base clauses
    C = sat.clauses;
    for i = 1:numel(C)
        fprintf(fh, '%d ', C{i});
        fprintf(fh, '0\n');
    end
    % Append output clauses for this F
    % If F(t)=1 => clause [ +xOut(t) ], else [ -xOut(t) ]
    for t = 1:L
        lit = xOut(t);
        if F(t) == 0, lit = -lit; end
        fprintf(fh, '%d 0\n', lit);
    end
    fclose(fh);

    % Build command (quiet where possible)
    switch lower(solver)
        case 'minisat'
            cmd = sprintf('minisat %s %s %s', quote(cnf), quote(out), strtrim(solverArgs));
        case 'glucose-syrup'
            % Adjust args via cfg.solverArgs if you want threads; we don’t assume the flag name.
            cmd = sprintf('glucose-syrup %s %s %s', quote(cnf), quote(out), strtrim(solverArgs));
        otherwise % glucose
            % Use low verbosity to reduce I/O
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
        % No output file created => treat as UNSAT/unknown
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

function s = solveCNFWithIncrementalProxy_FromBase(base, F, proxyExe, ipasirLib, tmpdir)
    % Use incsats proxy: load base CNF once per call (cheap temp), then solve.
    sat = base.sat;
    xOut = base.xOutVarIds(:);
    L = numel(xOut);

    if nargin < 5 || isempty(tmpdir), tmpdir = tempdir; end
    baseName = tempname(tmpdir);

    % Write base CNF to disk
    fh = fopen([baseName, '.in'], 'w');
    fprintf(fh, 'p cnf %d %d\n', sat.nDecisionVariables, numel(sat.clauses) + L);
    C = sat.clauses;
    for i = 1:numel(C)
        fprintf(fh, '%d ', C{i}); fprintf(fh, '0\n');
    end
    fclose(fh);

    % Start proxy
    h = startProxy_local(proxyExe, ipasirLib);
    sendCmd_local(h, sprintf('loadcnf %s.in', baseName));
    readLine_local(h); % OK LOADED

    % Append output clauses for this F
    for t = 1:L
        lit = xOut(t); if F(t) == 0, lit = -lit; end
        sendCmd_local(h, sprintf('add %d 0', lit));
        readLine_local(h); % OK ADD
    end

    % Solve
    sendCmd_local(h, 'solve');
    status = readLine_local(h);
    s = struct('sat', 0, 'assignment', [], 'values', []);
    if strcmp(status, 'SAT')
        model_line = readLine_local(h);
        model = parseModelLine_local(model_line);
        s.sat = 1;
        s.assignment = model;
        s.values = assignmentToValues(base.sat, model);
    elseif strcmp(status, 'UNSAT')
        s.sat = 0;
    else
        s.sat = 0;
    end

    % Cleanup
    stopProxy_local(h);
    try, delete([baseName, '.in']); catch, end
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
    % Support lines starting with 'v ' or raw integers.
    model_tokens = regexp(txt, '[-+]?\d+', 'match');
    if ~isempty(model_tokens)
        vals = str2double(model_tokens);
        % Remove trailing zeros; keep only first contiguous block if necessary.
        vals(vals == 0) = [];
        if ~isempty(vals)
            s.sat = 1;
            s.assignment = double(vals(:)).';
            s.values = assignmentToValues(sat, s.assignment);
            return
        end
    end

    % If we saw 'SAT' but no model, mark sat=1 with empty assignment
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
    % stable-unique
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
    solver = preferred; % none found; return preferred (will error later)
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
% Progress tracker (local)
%==============================
function progressTracker(action, varargin)
    % progressTracker('init', maxCount, useWaitbar, wbHandle)
    % progressTracker('tick')
    % progressTracker('finish')
    persistent P
    switch lower(action)
        case 'init'
            P = struct();
            P.max = varargin{1};
            P.useWB = logical(varargin{2});
            if numel(varargin) >= 3, P.wb = varargin{3}; else, P.wb = []; end
            P.count = 0; P.t0 = tic; P.lastClock = tic; P.lastLen = 0;
            P.printEvery = max(1, floor(P.max/100));   % ~1% console updates
            if ~P.useWB
                msg = sprintf('Solved %d/%d | Elapsed 0:00:00 | ETA --:--:--', 0, P.max);
                fprintf('%s', msg); P.lastLen = numel(msg);
            else
                try, waitbar(0, P.wb, 'Starting...'); catch, end
            end
        case 'tick'
            if isempty(P), return; end
            P.count = P.count + 1; frac = P.count / P.max;
            elapsed = toc(P.t0); eta = elapsed / max(1, P.count) * (P.max - P.count);
            needUpdate = false;
            if P.useWB
                if toc(P.lastClock) > 0.1 || P.count==P.max || P.count==1, needUpdate = true; end
            else
                if P.count==P.max || P.count==1 || mod(P.count, P.printEvery)==0, needUpdate = true; end
            end
            if needUpdate
                msg = sprintf('Solved %d/%d | Elapsed %s | ETA %s', ...
                    P.count, P.max, sec2hms(elapsed), sec2hms(eta));
                if P.useWB && ~isempty(P.wb) && ishandle(P.wb)
                    try, waitbar(frac, P.wb, msg); catch, end
                else
                    backline = sprintf('\r%s', msg);
                    pad = blanks(max(0, P.lastLen - numel(msg)));
                    fprintf('%s%s', backline, pad); P.lastLen = numel(msg);
                end
                drawnow limitrate; P.lastClock = tic;
            end
        case 'finish'
            if isempty(P), return; end
            if P.useWB && ~isempty(P.wb) && ishandle(P.wb), try, close(P.wb); catch, end
            else, fprintf('\n'); end
            P = [];
    end
end

function s = sec2hms(sec)
    if ~isfinite(sec) || sec < 0, sec = 0; end
    hours = floor(sec/3600); sec = sec - hours*3600;
    mins = floor(sec/60); secs = floor(sec - mins*60);
    s = sprintf('%d:%02d:%02d', hours, mins, secs);
end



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