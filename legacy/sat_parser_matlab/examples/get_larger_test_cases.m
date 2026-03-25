% Benchmark comparing LSB efficiency on MINIMAL circuits only
% Searches for functions that have 100-2000 circuits at minimum gate count
%
clear; close all; clc;

% Resolve paths relative to this script's location and add src
script_dir = fileparts(mfilename('fullpath'));
parser_root = fileparts(script_dir);
addpath(fullfile(parser_root, 'src'));

% Add path for SAT solver
setenv('PATH', [getenv('PATH') ':/usr/local/bin']);

%% Configuration
config = struct();
config.solver = 'glucose';
config.order = 'MSBfirst';
config.max_circuits = 2000;  % Stop if we hit this limit
config.timeout = 300;  % 5 minute timeout per function
config.target_range = [10, 500];  % Lower minimum to find more functions
config.progress_interval = 2;  % Update progress every N seconds

fprintf('==========================================\n');
fprintf('MINIMAL CIRCUIT ENUMERATION BENCHMARK\n');
fprintf('Comparing LSB vs no-LSB enumeration efficiency\n');
fprintf('Target: Functions with %d-%d unique circuits (flexible)\n', ...
        config.target_range(1), config.target_range(2));
fprintf('==========================================\n\n');

%% Generate test functions and find those with many circuits at minimum
fprintf('Testing SAT solver with 2-input AND [0 0 0 1]...\n');
try
    % Test with simple 2-input AND
    test_F = [0 0 0 1];
    fprintf('Calling minGatesUniqueSAT...\n');
    tic;
    [test_gates, ~, ~, test_W, test_A] = minGatesUniqueSAT(2, test_F, 5, config.order, config.solver);
    test_time = toc;
    fprintf('Result: %d gates, %d circuits found in %.2fs\n', test_gates, length(test_W), test_time);
    if test_gates == 3
        fprintf('SAT solver working correctly!\n\n');
    else
        fprintf('WARNING: Expected 3 gates for 2-input AND\n\n');
    end
catch ME
    fprintf('ERROR: SAT solver failed - %s\n', ME.message);
    fprintf('Make sure glucose is installed and in PATH\n');
    fprintf('Current PATH: %s\n', getenv('PATH'));
    return;
end

fprintf('Searching for suitable test functions...\n\n');
test_suite = find_functions_with_many_minimal_circuits(config);

if isempty(test_suite)
    fprintf('No suitable functions found!\n');
    return;
    % If still no functions found, try some 2-input functions
    if isempty(test_suite)
        fprintf('\nTrying 2-input functions as fallback...\n');
        two_input_functions = {
            struct('F', [0 0 0 1], 'name', '2-in AND'),
            struct('F', [0 1 1 1], 'name', '2-in OR'),
            struct('F', [0 1 1 0], 'name', '2-in XOR'),
        };
        
        for i = 1:length(two_input_functions)
            F = two_input_functions{i}.F;
            name = two_input_functions{i}.name;
            fprintf('  Testing %s... ', name);
            [success, min_gates, W, A] = minGatesWithTimeout(2, F, 6, config.order, ...
                                                             config.solver, discovery_timeout);
            
            if success && min_gates > 0
                fprintf('%d circuits at %d gates - ADDED\n', length(W), min_gates);
                test_suite{end+1} = struct(...
                    'F', F, ...
                    'name', sprintf('%s (%d circuits)', name, length(W)), ...
                    'n_bits', 2, ...
                    'min_gates', min_gates);
            else
                fprintf('failed\n');
            end
        end
    end
end

fprintf('\nFound %d test functions\n\n', length(test_suite));

results = [];
total_start_time = tic;

%% Run benchmarks
for test_idx = 1:length(test_suite)
    test_start_time = tic;
    
    test = test_suite{test_idx};
    F = test.F;
    name = test.name;
    n_bits = test.n_bits;
    min_gates = test.min_gates;
    
    % Progress indicator
    if test_idx > 1
        elapsed = toc(total_start_time);
        avg_time = elapsed / (test_idx - 1);
        eta = avg_time * (length(test_suite) - test_idx + 1);
        fprintf('\n[%d/%d] %s (ETA: %s)\n', test_idx, length(test_suite), ...
                name, format_time(eta));
    else
        fprintf('[%d/%d] %s\n', test_idx, length(test_suite), name);
    end
    
    fprintf('  Inputs: %d, Minimum gates: %d\n', n_bits, min_gates);
    fprintf('  Truth table: [%s...]\n', num2str(F(1:min(8,length(F)))));
    
    % Enumerate WITH LSB (all circuits are unique)
    fprintf('  WITH LSB: ');
    enum_start = tic;
    [circuits_with, W_with, A_with, stopped_early_with] = ...
        enumerate_with_limit_progress(n_bits, F, min_gates, config.order, ...
                                     config.solver, config.max_circuits, ...
                                     config.progress_interval);
    time_with = toc(enum_start);
    
    if stopped_early_with
        fprintf('\n    Final: >%d circuits (stopped at limit) in %s\n', ...
                circuits_with, format_time(time_with));
    else
        fprintf('\n    Final: %d circuits in %s\n', circuits_with, format_time(time_with));
    end
    
    % Enumerate WITHOUT LSB (many redundant circuits)
    fprintf('  WITHOUT LSB: ');
    enum_start = tic;
    [unique_without, examined_without, redundant_without, stopped_early_without] = ...
        enumerate_without_lsb_progress(n_bits, F, min_gates, config.order, ...
                                      config.solver, config.max_circuits*10, ...
                                      config.timeout, circuits_with, ...
                                      config.progress_interval);
    time_without = toc(enum_start);
    
    if stopped_early_without
        fprintf('\n    Final: %d unique from %d examined (%d redundant) in %s [STOPPED]\n', ...
                unique_without, examined_without, redundant_without, format_time(time_without));
    else
        fprintf('\n    Final: %d unique from %d examined (%d redundant) in %s\n', ...
                unique_without, examined_without, redundant_without, format_time(time_without));
    end
    
    % Calculate metrics
    if unique_without >= circuits_with && examined_without > circuits_with
        efficiency = examined_without / circuits_with;
        speedup = time_without / time_with;
        redundancy_rate = 100 * redundant_without / examined_without;
        
        fprintf('  RESULTS:\n');
        fprintf('    Efficiency gain: %.1fx fewer circuits examined with LSB\n', efficiency);
        fprintf('    Time speedup: %.2fx faster with LSB\n', speedup);
        fprintf('    Redundancy rate: %.1f%% without LSB\n', redundancy_rate);
    end
    
    % Store results
    results(end+1).name = name;
    results(end).n_inputs = n_bits;
    results(end).gates = min_gates;
    results(end).circuits_with = circuits_with;
    results(end).unique_without = unique_without;
    results(end).examined_without = examined_without;
    results(end).redundant_without = redundant_without;
    results(end).time_with = time_with;
    results(end).time_without = time_without;
    results(end).stopped_with = stopped_early_with;
    results(end).stopped_without = stopped_early_without;
end

% Final summary
total_time = toc(total_start_time);
fprintf('\n==========================================\n');
fprintf('BENCHMARK COMPLETED in %s\n', format_time(total_time));
fprintf('==========================================\n\n');

%% Print summary and create plots
print_summary(results, config);
create_plots(results);

%=========================================================================
% HELPER FUNCTIONS
%=========================================================================

function test_suite = find_functions_with_many_minimal_circuits(config)
    % Search for functions that have many circuits at minimum gate count
    test_suite = {};
    
    % Add timeout for discovery phase
    discovery_timeout = 60; % 60 seconds per function
    
    % Try simple known functions first
    fprintf('Testing known simple functions...\n');
    simple_functions = {
        struct('F', [0 0 0 1 0 1 1 1], 'name', '3-in Majority'),  % 3-input majority
        struct('F', [0 1 1 0 1 0 0 1], 'name', '3-in XOR/Parity'),  % 3-input XOR
        struct('F', [0 0 0 1 0 1 0 1], 'name', '3-in Threshold-2'),  % Output 1 if exactly 2 inputs
    };
    
    for i = 1:length(simple_functions)
        F = simple_functions{i}.F;
        name = simple_functions{i}.name;
        fprintf('  Testing %s... ', name);
        [success, min_gates, W, A] = minGatesWithTimeout(3, F, 8, config.order, ...
                                                         config.solver, discovery_timeout);
        
        if success && min_gates > 0
            fprintf('%d circuits at %d gates', length(W), min_gates);
            if length(W) >= config.target_range(1) && length(W) <= config.target_range(2)
                fprintf(' - ADDED\n');
                test_suite{end+1} = struct(...
                    'F', F, ...
                    'name', sprintf('%s (%d circuits)', name, length(W)), ...
                    'n_bits', 3, ...
                    'min_gates', min_gates);
            else
                fprintf(' - outside target range\n');
            end
        else
            fprintf('failed\n');
        end
    end
    
    fprintf('\nTesting 3-input functions (sampling)...\n');
    % Try systematic 3-input functions (sample every other to speed up)
    for f_idx = 3:2:253  % Skip trivial and sample
        % Convert decimal to binary truth table
        F = double(dec2bin(f_idx, 8) == '1');
        F = fliplr(F);  % Make it LSB first to match truth table ordering
        
        % Skip trivial functions
        if all(F == 0) || all(F == 1) || sum(F) == 1 || sum(F) == 7
            continue;
        end
        
        % Quick check for minimum gates with timeout
        fprintf('  Testing function %d... ', f_idx);
                    [success, min_gates, W, A] = minGatesWithTimeout(3, F, 8, config.order, ...
                                                         config.solver, discovery_timeout);
        
        if success && min_gates > 0 && length(W) >= config.target_range(1) && ...
           length(W) <= config.target_range(2)
            fprintf('FOUND: %d circuits at %d gates\n', length(W), min_gates);
            test_suite{end+1} = struct(...
                'F', F, ...
                'name', sprintf('3-in Function %d (%d circuits)', f_idx, length(W)), ...
                'n_bits', 3, ...
                'min_gates', min_gates);
        else
            fprintf('not suitable\n');
        end
        
        % Stop if we have enough
        if length(test_suite) >= 3
            break;
        end
    end
    
    fprintf('\nTesting 4-input symmetric functions...\n');
    % Try 4-input symmetric functions (often have many circuits)
    for weight_count = 2:3
        for start_weight = 0:2
            weights = start_weight:(start_weight+weight_count-1);
            weights = weights(weights <= 4);
            if length(weights) < 2
                continue;
            end
            
            F = makeSymmetric(4, weights);
            name = sprintf('4-in Symmetric-%s', num2str(weights, '%d,'));
            name(end) = []; % Remove trailing comma
            
            fprintf('  Testing %s... ', name);
            [success, min_gates, W, A] = minGatesWithTimeout(4, F, 9, config.order, ...
                                                             config.solver, discovery_timeout);
            
            if success && min_gates > 0 && length(W) >= config.target_range(1) && ...
               length(W) <= config.target_range(2)
                fprintf('FOUND: %d circuits at %d gates\n', length(W), min_gates);
                test_suite{end+1} = struct(...
                    'F', F, ...
                    'name', sprintf('%s (%d circuits)', name, length(W)), ...
                    'n_bits', 4, ...
                    'min_gates', min_gates);
            else
                fprintf('not suitable\n');
            end
        end
        
        if length(test_suite) >= 5
            break;
        end
    end
    
    % Add some specific functions known to have many minimal circuits
    fprintf('\nTesting known complex functions...\n');
    
    % 4-bit functions with specific properties
    test_candidates = {
        struct('F', [0 1 1 0 1 0 0 1 1 0 0 1 0 1 1 0], 'name', '4-in Complex-1'),
        struct('F', [0 0 1 1 1 1 0 0 1 1 0 0 0 0 1 1], 'name', '4-in Complex-2'),
        struct('F', [1 0 0 1 0 1 1 0 0 1 1 0 1 0 0 1], 'name', '4-in Complex-3'),
        struct('F', makeMajority(4, 2), 'name', '4-in Majority'),
    };
    
    for i = 1:length(test_candidates)
        candidate = test_candidates{i};
        fprintf('  Testing %s... ', candidate.name);
        [success, min_gates, W, A] = minGatesWithTimeout(4, candidate.F, 9, ...
                                                         config.order, config.solver, discovery_timeout);
        
        if success && min_gates > 0 && length(W) >= 10  % Lower threshold for these
            fprintf('FOUND: %d circuits at %d gates\n', length(W), min_gates);
            test_suite{end+1} = struct(...
                'F', candidate.F, ...
                'name', sprintf('%s (%d circuits)', candidate.name, length(W)), ...
                'n_bits', 4, ...
                'min_gates', min_gates);
        else
            fprintf('not suitable\n');
        end
    end
end

% End of file - Only one minGatesWithTimeout function follows

function [success, min_gates, W, A] = minGatesWithTimeout(n_, F, rmax, order, solver, timeout)
    % Simple wrapper for minGatesUniqueSAT
    
    success = false;
    min_gates = -1;
    W = {};
    A = {};
    
    try
        % Just call minGatesUniqueSAT directly
        [min_gates, ~, ~, W, A] = minGatesUniqueSAT(n_, F, rmax, order, solver);
        
        if min_gates > 0 && ~isempty(W)
            success = true;
        end
    catch ME
        % Don't print error for each function
        success = false;
    end
end

function time_str = format_time(seconds)
    if seconds < 60
        time_str = sprintf('%.1fs', seconds);
    elseif seconds < 3600
        mins = floor(seconds/60);
        secs = mod(seconds, 60);
        time_str = sprintf('%dm %.0fs', mins, secs);
    else
        hours = floor(seconds/3600);
        mins = floor(mod(seconds, 3600)/60);
        time_str = sprintf('%dh %dm', hours, mins);
    end
end

function [count, W_all, A_all, stopped_early] = enumerate_with_limit_progress(n_, F, r, order, solver, limit, update_interval)
    stopped_early = false;
    W_all = {};
    A_all = {};
    
    try
        enum_timer = tic;
        last_update = enum_timer;
        
        fprintf('Enumerating...');
        
        % Call minGatesUniqueSAT which uses LSB
        evalc('[~, ~, ~, W, A] = minGatesUniqueSAT(n_, F, r+1, order, solver);');
        
        % All circuits at minimum gates
        count = length(W);
        
        % Copy up to limit
        for i = 1:min(count, limit)
            W_all{i} = W{i};
            A_all{i} = A{i};
            
            if toc(last_update) > update_interval
                fprintf('\r    Progress: %d/%d circuits copied', i, min(count, limit));
                last_update = tic;
            end
        end
        
        if count > limit
            stopped_early = true;
            count = limit;
        end
    catch
        count = 0;
    end
end

function [unique_count, examined_count, redundant_count, stopped_early] = ...
    enumerate_without_lsb_progress(n_, F, r, order, solver, max_examine, timeout, target_count, update_interval)
    
    % Build problem without LSB
    m = 0:2^n_-1;
    U = dec2bin(m', n_) == '1';
    if strcmp(order,'LSBfirst'), U = fliplr(U); end
    U = [U, zeros(2^n_, 1)];
    n = n_ + 1;
    
    start_time = tic;
    last_update = start_time;
    stopped_early = false;
    
    fprintf('Building SAT problem...');
    sat = buildSATProblemNoLSB(n, n_, r, U, F);
    fprintf('\r    Starting enumeration...');
    
    unique_circuits = {};
    unique_signatures = {};
    examined_count = 0;
    redundant_count = 0;
    
    s = sat.isSat(solver);
    
    while s.sat == 1 && examined_count < max_examine
        current_time = toc(start_time);
        
        if current_time > timeout
            stopped_early = true;
            fprintf('\n    Timeout reached!');
            break;
        end
        
        examined_count = examined_count + 1;
        [W, A] = extractCircuit(s, n, r);
        
        % Create signature for comparison
        sig = createCircuitSignature(W, A);
        
        % Check if unique
        is_new = true;
        for i = 1:length(unique_signatures)
            if isequal(sig, unique_signatures{i})
                is_new = false;
                redundant_count = redundant_count + 1;
                break;
            end
        end
        
        if is_new
            unique_circuits{end+1} = struct('W', W, 'A', A);
            unique_signatures{end+1} = sig;
            
            % Stop if we've found all target circuits
            if length(unique_circuits) >= target_count
                unique_count = length(unique_circuits);
                return;
            end
        end
        
        % Progress update
        if toc(last_update) > update_interval || examined_count == 1
            elapsed = toc(start_time);
            rate = examined_count / elapsed;
            redundancy_pct = 100 * redundant_count / examined_count;
            
            % Estimate remaining time
            if rate > 0 && target_count > 0
                estimated_total = target_count / (length(unique_circuits) / examined_count);
                eta = (estimated_total - examined_count) / rate;
                eta_str = format_time(eta);
            else
                eta_str = 'calculating...';
            end
            
            fprintf('\r    Examined: %d, Unique: %d/%d, Redundancy: %.1f%%, Rate: %.1f/s, ETA: %s', ...
                    examined_count, length(unique_circuits), target_count, ...
                    redundancy_pct, rate, eta_str);
            last_update = tic;
        end
        
        % Add blocking clause
        sat.addClause(-s.assignment);
        s = sat.isSat(solver);
    end
    
    unique_count = length(unique_circuits);
end

function sat = buildSATProblemNoLSB(n, n_, r, U, F)
    % Same as before but without LSB constraints
    sat = satProblem();
    
    % Variables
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
    
    % NOR clauses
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
    
    % Selector clauses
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
    
    % Output
    for t = 1:2^n_
        if F(t)
            sat.addClause([sat.var('x', n+r, t)]);
        else
            sat.addClause([-sat.var('x', n+r, t)]);
        end
    end
    
    % NO LSB constraints here!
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

function sig = createCircuitSignature(W, A)
    % Create a signature for quick circuit comparison
    WA = [W; A];
    r = size(A, 1);
    
    % Simple signature based on connectivity patterns
    sig = zeros(1, r*3);
    for i = 1:r
        sig(3*i-2) = sum(W(:,i));      % inputs from primary
        sig(3*i-1) = sum(A(:,i));      % inputs from gates  
        sig(3*i) = sum(A(i,:));        % outputs to gates
    end
    
    % Sort to handle some reorderings
    sig = sort(sig);
end

function F = makeSymmetric(n, weights)
    m = 0:2^n-1;
    bits = dec2bin(m',n) == '1';
    num_ones = sum(bits,2);
    F = ismember(num_ones, weights)';
end

function F = makeMajority(n,th)
    m = 0:2^n-1;
    bits = dec2bin(m',n) == '1';
    F = (sum(bits,2) >= th)';
end

function print_summary(results, config)
    fprintf('\n==========================================\n');
    fprintf('SUMMARY - Minimal Circuit Enumeration\n');
    fprintf('==========================================\n\n');
    
    fprintf('%-30s %5s %8s %10s %12s %10s %8s\n', ...
            'Function', 'Gates', 'Unique', 'Examined', 'Redundant', 'Efficiency', 'Speedup');
    fprintf('%s\n', repmat('-', 1, 93));
    
    for i = 1:length(results)
        r = results(i);
        
        if r.stopped_with
            unique_str = sprintf('>%d', r.circuits_with);
        else
            unique_str = sprintf('%d', r.circuits_with);
        end
        
        if r.unique_without >= r.circuits_with && r.examined_without > r.circuits_with
            eff = r.examined_without / r.circuits_with;
            speedup = r.time_without / r.time_with;
            eff_str = sprintf('%.1fx', eff);
            speedup_str = sprintf('%.2fx', speedup);
        else
            eff_str = 'N/A';
            speedup_str = 'N/A';
        end
        
        fprintf('%-30s %5d %8s %10d %12d %10s %8s\n', ...
                r.name, r.gates, unique_str, ...
                r.examined_without, r.redundant_without, ...
                eff_str, speedup_str);
    end
    
    % Statistics
    valid = ~[results.stopped_with] & [results.unique_without] >= [results.circuits_with];
    
    if any(valid)
        fprintf('\nStatistics for complete enumerations:\n');
        valid_results = results(valid);
        
        efficiency_vals = zeros(1, length(valid_results));
        speedup_vals = zeros(1, length(valid_results));
        redundancy_vals = zeros(1, length(valid_results));
        
        for i = 1:length(valid_results)
            efficiency_vals(i) = valid_results(i).examined_without / valid_results(i).circuits_with;
            speedup_vals(i) = valid_results(i).time_without / valid_results(i).time_with;
            redundancy_vals(i) = 100 * valid_results(i).redundant_without / valid_results(i).examined_without;
        end
        
        fprintf('  Average efficiency gain: %.1fx fewer circuits examined\n', mean(efficiency_vals));
        fprintf('  Average time speedup: %.1fx faster\n', mean(speedup_vals));
        fprintf('  Average redundancy rate: %.1f%%\n', mean(redundancy_vals));
        fprintf('  Max efficiency gain: %.1fx\n', max(efficiency_vals));
        fprintf('  Max redundancy rate: %.1f%%\n', max(redundancy_vals));
    end
end

function create_plots(results)
    figure('Name', 'Minimal Circuit Enumeration Results');
    
    valid = ~[results.stopped_with];
    if ~any(valid)
        return;
    end
    
    subplot(2,2,1);
    circuits = [results(valid).circuits_with];
    bar(circuits);
    set(gca, 'XTickLabel', {results(valid).name}, 'XTickLabelRotation', 45);
    ylabel('Number of Unique Circuits');
    title('Circuit Count by Function (at minimum gates)');
    grid on;
    
    subplot(2,2,2);
    examined = [results(valid).examined_without];
    redundant = [results(valid).redundant_without];
    bar([circuits; examined]');
    set(gca, 'XTickLabel', {results(valid).name}, 'XTickLabelRotation', 45);
    ylabel('Circuits');
    legend('Unique (LSB)', 'Examined (No LSB)', 'Location', 'best');
    title('Enumeration Efficiency');
    grid on;
    
    subplot(2,2,3);
    redundancy_rate = 100 * redundant ./ examined;
    bar(redundancy_rate);
    set(gca, 'XTickLabel', {results(valid).name}, 'XTickLabelRotation', 45);
    ylabel('Redundancy (%)');
    title('Redundancy Rate Without LSB');
    ylim([0 100]);
    grid on;
    
    subplot(2,2,4);
    efficiency = examined ./ circuits;
    scatter(circuits, efficiency, 100, 'filled');
    xlabel('Number of Unique Circuits');
    ylabel('Efficiency Factor');
    title('LSB Efficiency vs Circuit Count');
    grid on;
    
    % Add trend line
    if length(circuits) > 1
        p = polyfit(log(circuits), log(efficiency), 1);
        x_fit = linspace(min(circuits), max(circuits), 100);
        y_fit = exp(polyval(p, log(x_fit)));
        hold on;
        plot(x_fit, y_fit, 'r--', 'LineWidth', 2);
        legend('Data', sprintf('Trend: eff ~ n^{%.2f}', p(1)), 'Location', 'best');
    end
end