%% simple_min_gates_benchmark_fixed.m
% Simple benchmark to compare finding minimum gates WITH vs WITHOUT LSB
% Make sure all required files are in the same directory:
% - minGatesUniqueSAT.m
% - satProblem.m
% - This script

clear; close all; clc;

% Resolve paths relative to this script's location and add src
script_dir = fileparts(mfilename('fullpath'));
parser_root = fileparts(script_dir);
addpath(fullfile(parser_root, 'src'));

% Configuration
solver = 'glucose';
order = 'MSBfirst';
rmax = 15;

% Check if solver is available
setenv('PATH', [getenv('PATH') ':/usr/local/bin']);

fprintf('==========================================\n');
fprintf('SIMPLE MIN GATES BENCHMARK\n');
fprintf('==========================================\n\n');

% Test solver availability
fprintf('Testing SAT solver availability...\n');
try
    test_sat = satProblem();
    test_sat.addDecisionVariable('x', ones(2,2));
    test_sat.addClause([1 -2]);
    test_result = test_sat.isSat(solver);
    fprintf('SAT solver %s is working!\n\n', solver);
catch ME
    fprintf('WARNING: SAT solver test failed - %s\n', ME.message);
    fprintf('Make sure %s is installed and in PATH\n', solver);
    fprintf('Current PATH: %s\n\n', getenv('PATH'));
end

% Test functions
test_functions = {
    struct('F', [1 0 0 0], 'name', '2-in NOR', 'n', 2);
    struct('F', [0 0 0 1], 'name', '2-in AND', 'n', 2);
    struct('F', [0 1 1 0], 'name', '2-in XOR', 'n', 2);
    struct('F', [1 0 0 0 0 0 0 0], 'name', '3-in NOR', 'n', 3);
    struct('F', [0 0 0 1 0 1 1 1], 'name', '3-in Majority', 'n', 3);
};

results = [];

for i = 1:length(test_functions)
    test = test_functions{i};
    fprintf('\n[%d/%d] Testing %s...\n', i, length(test_functions), test.name);
    fprintf('  Truth table: [%s]\n', num2str(test.F));
    
    % WITH LSB (using standard minGatesUniqueSAT)
    fprintf('  WITH LSB: ');
    tic_with = tic;
    try
        [min_with, ~, ~, W, A] = minGatesUniqueSAT(test.n, test.F, rmax, order, solver);
        time_with = toc(tic_with);
        if min_with > 0
            fprintf('%d gates found (found %d circuits) in %.3fs\n', min_with, length(W), time_with);
        else
            fprintf('No solution found up to %d gates\n', rmax);
            continue;
        end
    catch ME
        fprintf('ERROR: %s\n', ME.message);
        fprintf('    Stack trace:\n');
        for j = 1:min(3, length(ME.stack))
            fprintf('      In %s at line %d\n', ME.stack(j).name, ME.stack(j).line);
        end
        continue;
    end
    
    % WITHOUT LSB (manual implementation)
    fprintf('  WITHOUT LSB: ');
    tic_without = tic;
    try
        min_without = find_min_gates_no_lsb(test.n, test.F, rmax, order, solver);
        time_without = toc(tic_without);
        
        if min_without > 0
            fprintf('%d gates found in %.3fs\n', min_without, time_without);
        else
            fprintf('No solution found up to %d gates\n', rmax);
            continue;
        end
    catch ME
        fprintf('ERROR: %s\n', ME.message);
        continue;
    end
    
    % Compare results
    if min_with == min_without
        speedup = time_without / time_with;
        fprintf('  RESULT: Same minimum (%d gates), LSB is %.2fx %s\n', ...
                min_with, abs(speedup), iif(speedup > 1, 'faster', 'slower'));
        
        results(end+1).name = test.name;
        results(end).min_gates = min_with;
        results(end).time_with = time_with;
        results(end).time_without = time_without;
        results(end).speedup = speedup;
    else
        fprintf('  ERROR: Different results! WITH=%d, WITHOUT=%d\n', min_with, min_without);
    end
end

% Summary
if ~isempty(results)
    fprintf('\n==========================================\n');
    fprintf('SUMMARY\n');
    fprintf('==========================================\n\n');
    
    fprintf('%-15s %6s %10s %10s %8s\n', 'Function', 'Gates', 'With LSB', 'No LSB', 'Speedup');
    fprintf('%s\n', repmat('-', 1, 59));
    
    for i = 1:length(results)
        r = results(i);
        fprintf('%-15s %6d %10.3fs %10.3fs %8.2fx\n', ...
                r.name, r.min_gates, r.time_with, r.time_without, r.speedup);
    end
    
    fprintf('\n');
    speedups = [results.speedup];
    fprintf('Functions where LSB is faster: %d/%d\n', sum(speedups > 1), length(results));
    if ~isempty(speedups)
        fprintf('Average speedup with LSB: %.2fx\n', geomean(speedups));
        fprintf('Median speedup with LSB: %.2fx\n', median(speedups));
    end
else
    fprintf('\n==========================================\n');
    fprintf('No successful results to summarize.\n');
    fprintf('Please check that all required files are present and the SAT solver is installed.\n');
    fprintf('==========================================\n');
end

%% Helper function - find minimum gates without LSB
function min_gates = find_min_gates_no_lsb(n_, F, rmax, order, solver)
    % Setup
    m = 0:2^n_-1;
    U = dec2bin(m', n_) == '1';
    if strcmp(order,'LSBfirst'), U = fliplr(U); end
    U = [U, zeros(2^n_, 1)];
    n = n_ + 1;
    
    min_gates = -1;
    
    % Try each gate count
    for r = 1:rmax
        % Build SAT problem WITHOUT LSB constraints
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
        
        % Selector clauses - exactly one connection pattern per gate
        for i = n+1:n+r
            C = [];
            for k = 1:i-1
                for j = 1:k-1
                    C(end+1) = sat.var('s', i, j, k);
                end
            end
            sat.addClause(C);
        end
        
        % At most one selector per gate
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
        
        % Output constraints
        for t = 1:2^n_
            if F(t)
                sat.addClause([sat.var('x', n+r, t)]);
            else
                sat.addClause([-sat.var('x', n+r, t)]);
            end
        end
        
        % IMPORTANT: NO LSB constraints added here!
        % This is the key difference from minGatesUniqueSAT
        
        % Check satisfiability
        s = sat.isSat(solver);
        
        if s.sat == 1
            min_gates = r;
            return;
        end
    end
end

function result = iif(condition, true_val, false_val)
    if condition
        result = true_val;
    else
        result = false_val;
    end
end