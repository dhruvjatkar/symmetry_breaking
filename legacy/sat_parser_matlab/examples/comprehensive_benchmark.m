%% benchmark_enumeration_efficiency.m
% Benchmark comparing efficiency of finding all UNIQUE circuits
% WITH LSB: Generates only canonical circuits (all unique)
% WITHOUT LSB: Generates many redundant circuits, must check for uniqueness

clear; close all; clc;

% Add path for SAT solver
setenv('PATH', [getenv('PATH') ':/usr/local/bin']);

% Resolve paths relative to this script's location
script_dir = fileparts(mfilename('fullpath'));
parser_root = fileparts(script_dir);
project_root = fileparts(parser_root);
addpath(fullfile(parser_root, 'src'));

%% Configuration
config = struct();
config.solver = 'glucose';
config.order = 'MSBfirst';
config.rmax = 15;
config.timeout = 180;  % 3 minute timeout
config.max_attempts = 5000;  % Stop after examining this many circuits
% Incremental proxy configuration (set paths to enable incremental mode)
config.proxy_exe = fullfile(project_root, 'incsats');
config.ipasir_lib = fullfile(project_root, 'external', 'glucose4j', 'glucose', 'src', 'main', 'native', 'libipasirglucose.dylib'); % IPASIR-enabled Glucose dylib
config.use_incremental = (exist(config.proxy_exe, 'file') == 2) && ~isempty(config.ipasir_lib) && isfile(config.ipasir_lib);

% Initialize results
results = struct('function_name', {}, 'n_inputs', {}, 'truth_table', {}, ...
                 'min_gates', {}, 'unique_circuits', {}, ...
                 'examined_with_lsb', {}, 'examined_without_lsb', {}, ...
                 'redundant_without_lsb', {}, 'efficiency_gain', {}, ...
                 'time_with_lsb', {}, 'time_without_lsb', {}, ...
                 'speedup', {}, 'timeout_without', {});

%% Test suite
fprintf('==========================================\n');
fprintf('CIRCUIT ENUMERATION EFFICIENCY BENCHMARK\n');
fprintf('Comparing efficiency of finding all unique circuits\n');
fprintf('==========================================\n\n');

test_suite = {};

% Simple functions
test_suite{end+1} = struct('F', [1 0 0 0], 'name', '2-in NOR');
test_suite{end+1} = struct('F', [0 1 1 1], 'name', '2-in OR');
test_suite{end+1} = struct('F', [0 0 0 1], 'name', '2-in AND');
test_suite{end+1} = struct('F', [1 1 1 0], 'name', '2-in NAND');
test_suite{end+1} = struct('F', [0 1 1 0], 'name', '2-in XOR');
test_suite{end+1} = struct('F', [1 0 0 1], 'name', '2-in XNOR');

% A few 3-input functions
test_suite{end+1} = struct('F', [1 0 0 0 0 0 0 0], 'name', '3-in NOR');
test_suite{end+1} = struct('F', [0 0 0 0 0 0 0 1], 'name', '3-in AND');

%% Run benchmarks
total_tests = length(test_suite);

for test_idx = 1:total_tests
    test = test_suite{test_idx};
    F = test.F;
    name = test.name;
    n_bits = round(log2(length(F)));
    
    fprintf('[%d/%d] %s\n', test_idx, total_tests, name);
    fprintf('Truth table: [%s]\n', num2str(F));
    
    % Find minimum gate count
    fprintf('  Finding minimum gates... ');
    try
        min_gates = findMinGateCount(n_bits, F, config.rmax, config.order, config.solver);
        fprintf('%d gates\n', min_gates);
    catch
        fprintf('FAILED\n');
        continue;
    end
    
    % Test WITH symmetry breaking
    fprintf('  WITH LSB: ');
    test_start = tic;
    try
        if config.use_incremental
            [unique_with, examined_with, circuits_with] = ...
                enumerateWithLSB_inc(n_bits, F, min_gates, config.order, config.solver, ...
                                     config.proxy_exe, config.ipasir_lib);
        else
            [unique_with, examined_with, circuits_with] = ...
                enumerateWithLSB(n_bits, F, min_gates, config.order, config.solver);
        end
        time_with = toc(test_start);
        fprintf('%d unique circuits found (examined %d) in %.3fs\n', ...
                unique_with, examined_with, time_with);
    catch ME
        fprintf('ERROR: %s\n', ME.message);
        continue;
    end
    
    % Test WITHOUT symmetry breaking
    fprintf('  WITHOUT LSB: ');
    test_start = tic;
    timeout_flag = false;
    try
        if config.use_incremental
            [unique_without, examined_without, redundant_without, circuits_without, timeout_flag] = ...
                enumerateWithoutLSB_inc(n_bits, F, min_gates, config.order, config.solver, ...
                                        config.proxy_exe, config.ipasir_lib, ...
                                        circuits_with, config.max_attempts, config.timeout, test_start);
        else
            [unique_without, examined_without, redundant_without, circuits_without, timeout_flag] = ...
                enumerateWithoutLSB(n_bits, F, min_gates, config.order, config.solver, ...
                                   circuits_with, config.max_attempts, config.timeout, test_start);
        end
        time_without = toc(test_start);
        
        if timeout_flag
            fprintf('TIMEOUT after examining %d circuits (found %d/%d unique) in %.3fs\n', ...
                    examined_without, unique_without, unique_with, time_without);
        elseif examined_without >= config.max_attempts
            fprintf('STOPPED after examining %d circuits (found %d/%d unique) in %.3fs\n', ...
                    examined_without, unique_without, unique_with, time_without);
        else
            fprintf('%d unique circuits found (examined %d, %d redundant) in %.3fs\n', ...
                    unique_without, examined_without, redundant_without, time_without);
        end
    catch ME
        fprintf('ERROR: %s\n', ME.message);
        continue;
    end
    
    % Calculate efficiency metrics
    if unique_with == unique_without && ~timeout_flag
        efficiency_gain = examined_without / examined_with;
        speedup = time_without / time_with;
        fprintf('  EFFICIENCY: %.1fx fewer circuits examined with LSB\n', efficiency_gain);
        fprintf('  SPEEDUP: %.2fx faster with LSB\n', speedup);
        fprintf('  Symmetry eliminated %d redundant examinations (%.1f%%)\n', ...
                redundant_without, 100 * redundant_without / examined_without);
    else
        efficiency_gain = NaN;
        speedup = time_without / time_with;
        if timeout_flag || examined_without >= config.max_attempts
            fprintf('  Estimated efficiency gain: >%.1fx\n', examined_without / examined_with);
        end
    end
    
    fprintf('\n');
    
    % Store results
    results(test_idx).function_name = name;
    results(test_idx).n_inputs = n_bits;
    results(test_idx).truth_table = F;
    results(test_idx).min_gates = min_gates;
    results(test_idx).unique_circuits = unique_with;
    results(test_idx).examined_with_lsb = examined_with;
    results(test_idx).examined_without_lsb = examined_without;
    results(test_idx).redundant_without_lsb = redundant_without;
    results(test_idx).efficiency_gain = efficiency_gain;
    results(test_idx).time_with_lsb = time_with;
    results(test_idx).time_without_lsb = time_without;
    results(test_idx).speedup = speedup;
    results(test_idx).timeout_without = timeout_flag;
end

%% Summary
fprintf('\n==========================================\n');
fprintf('SUMMARY - Enumeration Efficiency\n');
fprintf('==========================================\n\n');

fprintf('%-15s %5s %7s %10s %10s %10s %10s %8s\n', ...
        'Function', 'Gates', 'Unique', 'Exam(LSB)', 'Exam(No)', 'Redundant', 'Effic.', 'Speedup');
fprintf('%s\n', repmat('-', 1, 85));

for i = 1:length(results)
    if results(i).timeout_without || results(i).examined_without_lsb >= config.max_attempts
        exam_str = sprintf('%d+', results(i).examined_without_lsb);
        effic_str = sprintf('>%.1fx', results(i).examined_without_lsb / results(i).examined_with_lsb);
    else
        exam_str = sprintf('%d', results(i).examined_without_lsb);
        effic_str = sprintf('%.1fx', results(i).efficiency_gain);
    end
    
    fprintf('%-15s %5d %7d %10d %10s %10d %10s %8.2fx\n', ...
            results(i).function_name, ...
            results(i).min_gates, ...
            results(i).unique_circuits, ...
            results(i).examined_with_lsb, ...
            exam_str, ...
            results(i).redundant_without_lsb, ...
            effic_str, ...
            results(i).speedup);
end

% Calculate averages for complete results
complete_idx = ~isnan([results.efficiency_gain]);
if any(complete_idx)
    complete_results = results(complete_idx);
    fprintf('\nFor functions where enumeration completed:\n');
    fprintf('  Average efficiency gain: %.1fx\n', mean([complete_results.efficiency_gain]));
    fprintf('  Average speedup: %.2fx\n', mean([complete_results.speedup]));
    fprintf('  Average redundancy: %.1f%%\n', ...
            100 * mean([complete_results.redundant_without_lsb] ./ ...
                       [complete_results.examined_without_lsb]));
end

% Create visualizations
create_efficiency_plots(results, config);

%=========================================================================
% HELPER FUNCTIONS
%=========================================================================

function min_gates = findMinGateCount(n_, F, rmax, order, solver)
    % Find minimum gate count
    m = 0:2^n_-1;
    U = dec2bin(m', n_) == '1';
    if strcmp(order,'LSBfirst'), U = fliplr(U); end
    U = [U, zeros(2^n_, 1)];
    n = n_ + 1;
    
    for r = 1:rmax
        sat = buildSATProblem(n, n_, r, U, F, true);
        s = sat.isSat(solver);
        if s.sat == 1
            min_gates = r;
            return;
        end
    end
    error('No circuit found up to rmax = %d', rmax);
end

function [unique_count, examined_count, all_circuits] = enumerateWithLSB(n_, F, r, order, solver)
    % Enumerate with LSB - all circuits are unique by construction
    
    m = 0:2^n_-1;
    U = dec2bin(m', n_) == '1';
    if strcmp(order,'LSBfirst'), U = fliplr(U); end
    U = [U, zeros(2^n_, 1)];
    n = n_ + 1;
    
    sat = buildSATProblem(n, n_, r, U, F, true);
    
    all_circuits = {};
    examined_count = 0;
    
    s = sat.isSat(solver);
    while s.sat == 1
        examined_count = examined_count + 1;
        [W, A] = extractCircuit(s, n, r);
        all_circuits{end+1} = struct('W', W, 'A', A);
        
        % Add blocking clause
        sat.addClause(-s.assignment);
        s = sat.isSat(solver);
    end
    
    unique_count = examined_count;  % All are unique with LSB
end

function [unique_count, examined_count, redundant_count, unique_circuits, timeout_flag] = ...
    enumerateWithoutLSB(n_, F, r, order, solver, target_circuits, max_attempts, timeout, start_time)
    % Enumerate without LSB - must check for uniqueness
    
    m = 0:2^n_-1;
    U = dec2bin(m', n_) == '1';
    if strcmp(order,'LSBfirst'), U = fliplr(U); end
    U = [U, zeros(2^n_, 1)];
    n = n_ + 1;
    
    sat = buildSATProblem(n, n_, r, U, F, false);
    
    unique_circuits = {};
    examined_count = 0;
    redundant_count = 0;
    timeout_flag = false;
    
    % Convert target circuits to canonical form for comparison
    target_canonical = {};
    for i = 1:length(target_circuits)
        target_canonical{i} = getCanonicalForm(target_circuits{i}.W, target_circuits{i}.A);
    end
    target_count = length(target_circuits);
    
    s = sat.isSat(solver);
    while s.sat == 1 && examined_count < max_attempts
        if toc(start_time) > timeout
            timeout_flag = true;
            break;
        end
        
        examined_count = examined_count + 1;
        [W, A] = extractCircuit(s, n, r);
        
        % Check if this circuit is equivalent to any we've seen
        canonical = getCanonicalForm(W, A);
        is_new = true;
        
        for i = 1:length(unique_circuits)
            if isequal(canonical, unique_circuits{i}.canonical)
                is_new = false;
                redundant_count = redundant_count + 1;
                break;
            end
        end
        
        if is_new
            unique_circuits{end+1} = struct('W', W, 'A', A, 'canonical', canonical);
            
            % Check if we've found all target circuits
            if length(unique_circuits) == target_count
                all_found = true;
                for i = 1:target_count
                    found_this = false;
                    for j = 1:length(unique_circuits)
                        if isequal(target_canonical{i}, unique_circuits{j}.canonical)
                            found_this = true;
                            break;
                        end
                    end
                    if ~found_this
                        all_found = false;
                        break;
                    end
                end
                
                if all_found
                    % We've found all unique circuits!
                    unique_count = length(unique_circuits);
                    return;
                end
            end
        end
        
        % Add blocking clause
        sat.addClause(-s.assignment);
        s = sat.isSat(solver);
    end
    
    unique_count = length(unique_circuits);
end

%==========================================================================
% Incremental enumeration helpers using external proxy (incsats/IPASIR)
%==========================================================================

function [unique_count, examined_count, all_circuits] = enumerateWithLSB_inc(n_, F, r, order, solver, proxyExe, ipasirLib)
    m = 0:2^n_-1;
    U = dec2bin(m', n_) == '1';
    if strcmp(order,'LSBfirst'), U = fliplr(U); end
    U = [U, zeros(2^n_, 1)];
    n = n_ + 1;

    sat = buildSATProblem(n, n_, r, U, F, true);
    problemBase = tempname;
    writeCNFToFile_local(sat, problemBase);

    h = startProxy_local(proxyExe, ipasirLib);
    sendCmd_local(h, sprintf('loadcnf %s.in', [problemBase]));
    readLine_local(h);  % expect OK LOADED

    all_circuits = {};
    examined_count = 0;

    while true
        sendCmd_local(h, 'solve');
        status = readLine_local(h);
        if strcmp(status, 'SAT')
            model = parseModelLine_local(readLine_local(h));
            s = struct();
            s.sat = 1;
            s.assignment = model;
            s.values = assignmentToValues_local(sat, model);

            examined_count = examined_count + 1;
            [W, A] = extractCircuit(s, n, r);
            all_circuits{end+1} = struct('W', W, 'A', A);

            sendCmd_local(h, ['add ', fmtClause_local(-model)]);
            readLine_local(h); % OK ADD
        elseif strcmp(status, 'UNSAT')
            break
        else
            break
        end
    end

    stopProxy_local(h);
    unique_count = examined_count;  % all unique due to LSB
end

function [unique_count, examined_count, redundant_count, unique_circuits, timeout_flag] = ...
    enumerateWithoutLSB_inc(n_, F, r, order, solver, proxyExe, ipasirLib, target_circuits, max_attempts, timeout, start_time)

    m = 0:2^n_-1;
    U = dec2bin(m', n_) == '1';
    if strcmp(order,'LSBfirst'), U = fliplr(U); end
    U = [U, zeros(2^n_, 1)];
    n = n_ + 1;

    sat = buildSATProblem(n, n_, r, U, F, false);
    problemBase = tempname;
    writeCNFToFile_local(sat, problemBase);

    h = startProxy_local(proxyExe, ipasirLib);
    sendCmd_local(h, sprintf('loadcnf %s.in', [problemBase]));
    readLine_local(h);  % expect OK LOADED

    unique_circuits = {};
    examined_count = 0;
    redundant_count = 0;
    timeout_flag = false;

    target_canonical = {};
    for i = 1:length(target_circuits)
        target_canonical{i} = getCanonicalForm(target_circuits{i}.W, target_circuits{i}.A);
    end
    target_count = length(target_circuits);

    while examined_count < max_attempts
        if toc(start_time) > timeout
            timeout_flag = true;
            break;
        end

        sendCmd_local(h, 'solve');
        status = readLine_local(h);
        if strcmp(status, 'SAT')
            model = parseModelLine_local(readLine_local(h));
            s = struct();
            s.sat = 1;
            s.assignment = model;
            s.values = assignmentToValues_local(sat, model);

            examined_count = examined_count + 1;
            [W, A] = extractCircuit(s, n, r);

            canonical = getCanonicalForm(W, A);
            is_new = true;
            for j = 1:length(unique_circuits)
                if isequal(canonical, unique_circuits{j}.canonical)
                    is_new = false; redundant_count = redundant_count + 1; break;
                end
            end
            if is_new
                unique_circuits{end+1} = struct('W', W, 'A', A, 'canonical', canonical);
                if length(unique_circuits) == target_count
                    all_found = true;
                    for i = 1:target_count
                        found = false;
                        for j = 1:length(unique_circuits)
                            if isequal(target_canonical{i}, unique_circuits{j}.canonical)
                                found = true; break;
                            end
                        end
                        if ~found, all_found = false; break; end
                    end
                    if all_found
                        stopProxy_local(h);
                        unique_count = length(unique_circuits);
                        return;
                    end
                end
            end

            sendCmd_local(h, ['add ', fmtClause_local(-model)]);
            readLine_local(h); % OK ADD
        elseif strcmp(status, 'UNSAT')
            break
        else
            break
        end
    end

    stopProxy_local(h);
    unique_count = length(unique_circuits);
end

function writeCNFToFile_local(sat, problemBase)
    h = fopen([problemBase, '.in'], 'w');
    fprintf(h, 'p cnf %d %d\n', sat.nDecisionVariables, numel(sat.clauses));
    for i = 1:numel(sat.clauses)
        fprintf(h, '%d ', sat.clauses{i});
        fprintf(h, '0');
        if i < numel(sat.clauses)
            fprintf(h, '\n');
        end
    end
    fclose(h);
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

function values = assignmentToValues_local(sat, assignment)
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

function canonical = getCanonicalForm(W, A)
    % Convert a circuit to canonical form for comparison
    % This is a simplified version - a full implementation would need
    % to handle all graph isomorphisms
    
    % For now, use a simple signature based on connectivity
    WA = [W; A];
    r = size(A, 1);
    
    % Compute properties of each gate
    gate_props = zeros(r, 3);
    for i = 1:r
        gate_props(i,1) = sum(W(:,i));  % inputs from primary
        gate_props(i,2) = sum(A(:,i));  % inputs from gates
        gate_props(i,3) = sum(A(i,:));  % outputs to gates
    end
    
    % Sort gates by properties to get a canonical ordering
    [~, perm] = sortrows(gate_props);
    
    % Apply permutation
    W_canon = W(:, perm);
    A_canon = A(perm, perm);
    
    canonical = struct('W', W_canon, 'A', A_canon, 'props', sort(gate_props(:))');
end

function sat = buildSATProblem(n, n_, r, U, F, includeLSB)
    % Build SAT problem (same as before)
    sat = satProblem();
    
    sat.addDecisionVariable('x', [zeros(n, 2^n_); ones(r, 2^n_)]);
    
    s_mask = zeros(n+r,n+r, n+r);
    for i = n+1:n+r
        for k = 1:i-1
            for j = 1:k-1
                s_mask(i,j,k) = 1;
            end
        end
    end
    sat.addDecisionVariable('s', s_mask);
    
    % Add NOR gate clauses
    for i = n+1:n+r
        for k = 1:i-1
            for j = 1:k-1
                for t = 1:2^n_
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
    
    % One-hot and at-most-one selector clauses
    for i = n+1:n+r
        C = [];
        for k = 1:i-1
            for j = 1:k-1
                C(end+1) = sat.var('s', i, j, k);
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
    
    % Output matching
    for t = 1:2^n_
        if F(t)
            sat.addClause([sat.var('x', n+r, t)]);
        else
            sat.addClause([-sat.var('x', n+r, t)]);
        end
    end
    
    % Lexicographic symmetry breaking
    if includeLSB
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
                k_ = k;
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
end

function [W, A] = extractCircuit(s, n, r)
    S = s.values('s');
    S = S{1};
    
    WA = zeros(n+r, r);
    for i = n+1:n+r
        [~, J, K] = ind2sub(size(S(i,:,:)), find(S(i,:,:) == 1));
        if ~isempty(J) && ~isempty(K)
            WA(J, i) = 1;
            WA(K, i) = 1;
        end
    end
    
    W = WA(1:n, n+1:end);
    A = WA(n+1:end, n+1:end);
end

function create_efficiency_plots(results, config)
    figure('Name', 'Enumeration Efficiency Results', 'Position', [100 100 1200 600]);
    
    valid_idx = ~isnan([results.efficiency_gain]);
    valid_results = results(valid_idx);
    
    if isempty(valid_results)
        return;
    end
    
    % Plot 1: Circuits examined comparison
    subplot(2,2,1);
    bar([valid_results.examined_with_lsb; valid_results.examined_without_lsb]', 'grouped');
    set(gca, 'XTickLabel', {valid_results.function_name}, 'XTickLabelRotation', 45);
    ylabel('Circuits Examined');
    legend('With LSB', 'Without LSB');
    title('Circuits Examined to Find All Unique');
    grid on;
    
    % Plot 2: Efficiency gain
    subplot(2,2,2);
    bar([valid_results.efficiency_gain]);
    set(gca, 'XTickLabel', {valid_results.function_name}, 'XTickLabelRotation', 45);
    ylabel('Efficiency Gain Factor');
    title('Reduction in Circuits Examined');
    hold on;
    plot(xlim, [1 1], 'r--', 'LineWidth', 2);
    grid on;
    
    % Plot 3: Time comparison
    subplot(2,2,3);
    bar([valid_results.time_with_lsb; valid_results.time_without_lsb]', 'grouped');
    set(gca, 'XTickLabel', {valid_results.function_name}, 'XTickLabelRotation', 45);
    ylabel('Time (seconds)');
    legend('With LSB', 'Without LSB');
    title('Time to Find All Unique Circuits');
    grid on;
    
    % Plot 4: Redundancy percentage
    subplot(2,2,4);
    redundancy_pct = 100 * [valid_results.redundant_without_lsb] ./ ...
                           [valid_results.examined_without_lsb];
    bar(redundancy_pct);
    set(gca, 'XTickLabel', {valid_results.function_name}, 'XTickLabelRotation', 45);
    ylabel('Redundancy (%)');
    title('Percentage of Redundant Circuits Without LSB');
    grid on;
end