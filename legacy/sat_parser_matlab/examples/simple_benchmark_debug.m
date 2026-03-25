%% diagnose_and_issue.m - Diagnose why 2-input AND is failing

clear; close all; clc;

% Resolve paths relative to this script's location and add src
script_dir = fileparts(mfilename('fullpath'));
parser_root = fileparts(script_dir);
addpath(fullfile(parser_root, 'src'));

% Test the actual minGatesUniqueSAT function
solver = 'glucose';
order = 'MSBfirst';
n_ = 2;
F = [0 0 0 1];  % 2-input AND

fprintf('Testing 2-input AND with minGatesUniqueSAT.m directly...\n');
fprintf('Truth table: [%s]\n\n', num2str(F));

% Try with small rmax first
try
    [min_gates, min_W, min_A, W, A] = minGatesUniqueSAT(n_, F, 5, order, solver);
    fprintf('SUCCESS with minGatesUniqueSAT! Found %d gates\n', min_gates);
    fprintf('W matrix:\n'); disp(min_W);
    fprintf('A matrix:\n'); disp(min_A);
catch ME
    fprintf('FAILED with minGatesUniqueSAT: %s\n', ME.message);
end

%% Now let's manually trace through what should happen for r=3
fprintf('\n\nManual trace for r=3 gates:\n');
fprintf('================================\n');

% Setup
m = 0:2^n_-1;
U = dec2bin(m', n_) == '1';
U = [U, zeros(2^n_, 1)];  % Add constant-0
n = n_ + 1;

fprintf('Input matrix U (rows are truth table entries):\n');
fprintf('     A  B  0\n');
for i = 1:size(U,1)
    fprintf('     %d  %d  %d\n', U(i,1), U(i,2), U(i,3));
end

% Expected solution for 2-input AND using NOR gates:
fprintf('\nExpected solution:\n');
fprintf('Gate 1: NOR(A, A) = NOT(A)\n');
fprintf('Gate 2: NOR(B, B) = NOT(B)\n');
fprintf('Gate 3: NOR(Gate1, Gate2) = NOR(NOT(A), NOT(B)) = AND(A,B)\n');

% Let's verify this works
fprintf('\nVerifying expected solution:\n');
for t = 1:4
    a = U(t,1);
    b = U(t,2);
    gate1 = ~(a || a);  % NOR(A,A) = NOT(A)
    gate2 = ~(b || b);  % NOR(B,B) = NOT(B)
    gate3 = ~(gate1 || gate2);  % NOR(NOT(A), NOT(B)) = AND(A,B)
    fprintf('Input: A=%d B=%d => Gate1=%d Gate2=%d Gate3=%d (expect %d)\n', ...
            a, b, gate1, gate2, gate3, F(t));
end

%% Check if the issue is in the benchmarking functions
fprintf('\n\nChecking clause generation in benchmark...\n');

% Create a minimal SAT problem for r=3
sat = satProblem();
r = 3;

% Decision variables
sat.addDecisionVariable('x', [zeros(n, 2^n_); ones(r, 2^n_)]);
s_mask = zeros(n+r, n+r, n+r);
for i = n+1:n+r
    for k = 1:i-1
        for j = 1:k-1
            s_mask(i,j,k) = 1;
        end
    end
end
sat.addDecisionVariable('s', s_mask);

% Let's count clauses being added
fprintf('\nCounting clauses for each gate:\n');
for i = n+1:n+r
    gate_clauses = 0;
    fprintf('Gate %d can connect to:\n', i-n);
    for k = 1:i-1
        for j = 1:k-1
            fprintf('  (%d,%d)', j, k);
            % Count clauses for this connection
            for t = 1:2^n_
                if (j > n) && (k > n)
                    gate_clauses = gate_clauses + 4;
                elseif (j > n) || (k > n)
                    gate_clauses = gate_clauses + 2;
                else
                    gate_clauses = gate_clauses + 1;
                end
            end
        end
    end
    fprintf('\n  Total clauses for gate %d: %d\n', i-n, gate_clauses);
end

%% Test with corrected addNorGateClauses
fprintf('\n\nTesting with inline NOR clause generation...\n');

sat2 = satProblem();
sat2.addDecisionVariable('x', [zeros(n, 2^n_); ones(r, 2^n_)]);
sat2.addDecisionVariable('s', s_mask);

% Add NOR clauses with correct logic
total_clauses = 0;
for i = n+1:n+r
    for k = 1:i-1
        for j = 1:k-1
            for t = 1:2^n_
                if (j > n) && (k > n)
                    % Both inputs from gates
                    sat2.addClause([-sat2.var('s', i, j, k),  sat2.var('x', j, t),  sat2.var('x', k, t),  sat2.var('x', i, t)]);
                    sat2.addClause([-sat2.var('s', i, j, k),  sat2.var('x', j, t), -sat2.var('x', k, t), -sat2.var('x', i, t)]);
                    sat2.addClause([-sat2.var('s', i, j, k), -sat2.var('x', j, t),  sat2.var('x', k, t), -sat2.var('x', i, t)]);
                    sat2.addClause([-sat2.var('s', i, j, k), -sat2.var('x', j, t), -sat2.var('x', k, t), -sat2.var('x', i, t)]);
                    total_clauses = total_clauses + 4;
                elseif (j > n) && (k <= n)
                    % j from gate, k from input
                    if U(t, k)
                        sat2.addClause([-sat2.var('s', i, j, k),  sat2.var('x', j, t), -sat2.var('x', i, t)]);
                        sat2.addClause([-sat2.var('s', i, j, k), -sat2.var('x', j, t), -sat2.var('x', i, t)]);
                    else
                        sat2.addClause([-sat2.var('s', i, j, k),  sat2.var('x', j, t),  sat2.var('x', i, t)]);
                        sat2.addClause([-sat2.var('s', i, j, k), -sat2.var('x', j, t), -sat2.var('x', i, t)]);
                    end
                    total_clauses = total_clauses + 2;
                elseif (j <= n) && (k > n)
                    % j from input, k from gate
                    if U(t, j)
                        sat2.addClause([-sat2.var('s', i, j, k),  sat2.var('x', k, t), -sat2.var('x', i, t)]);
                        sat2.addClause([-sat2.var('s', i, j, k), -sat2.var('x', k, t), -sat2.var('x', i, t)]);
                    else
                        sat2.addClause([-sat2.var('s', i, j, k),  sat2.var('x', k, t),  sat2.var('x', i, t)]);
                        sat2.addClause([-sat2.var('s', i, j, k), -sat2.var('x', k, t), -sat2.var('x', i, t)]);
                    end
                    total_clauses = total_clauses + 2;
                else
                    % Both from inputs
                    if U(t, j) && U(t, k)
                        sat2.addClause([-sat2.var('s', i, j, k), -sat2.var('x', i, t)]);
                    elseif U(t, j) && ~U(t, k)
                        sat2.addClause([-sat2.var('s', i, j, k), -sat2.var('x', i, t)]);
                    elseif ~U(t, j) && U(t, k)
                        sat2.addClause([-sat2.var('s', i, j, k), -sat2.var('x', i, t)]);
                    else
                        sat2.addClause([-sat2.var('s', i, j, k),  sat2.var('x', i, t)]);
                    end
                    total_clauses = total_clauses + 1;
                end
            end
        end
    end
end

% One-hot selector
for i = n+1:n+r
    C = [];
    for k = 1:i-1
        for j = 1:k-1
            C(end+1) = sat2.var('s', i, j, k);
        end
    end
    sat2.addClause(C);
    total_clauses = total_clauses + 1;
end

% At most one
for i = n+1:n+r
    for k = 1:i-1
        for j = 1:k-1
            for k_ = 1:i-1
                for j_ = 1:k_-1
                    if (j_ ~= j) || (k_ ~= k)
                        sat2.addClause([-sat2.var('s', i, j, k), -sat2.var('s', i, j_, k_)]);
                        total_clauses = total_clauses + 1;
                    end
                end
            end
        end
    end
end

% Output matching
for t = 1:2^n_
    if F(t)
        sat2.addClause([sat2.var('x', n+r, t)]);
    else
        sat2.addClause([-sat2.var('x', n+r, t)]);
    end
    total_clauses = total_clauses + 1;
end

fprintf('Total clauses: %d\n', total_clauses);

fprintf('\nSolving SAT problem...\n');
s = sat2.isSat(solver);

if s.sat == 1
    fprintf('SUCCESS! Found solution with r=3\n');
    
    % Extract solution
    S = s.values('s');
    S = S{1};
    X = s.values('x');
    X = X{1};
    
    fprintf('\nGate connections:\n');
    for i = n+1:n+r
        [~, J, K] = ind2sub(size(S(i,:,:)), find(S(i,:,:) == 1));
        if ~isempty(J) && ~isempty(K)
            fprintf('  Gate %d: NOR(signal %d, signal %d)\n', i-n, J, K);
        end
    end
else
    fprintf('FAILED! No solution with r=3\n');
    
    % Let's check what the fixed minGatesUniqueSAT would say
    fprintf('\nDouble-checking with fixed minGatesUniqueSAT...\n');
    try
        [gates, ~, ~] = minGatesUniqueSAT(2, [0 0 0 1], 5, 'MSBfirst', 'glucose');
        fprintf('minGatesUniqueSAT found solution with %d gates\n', gates);
    catch ME
        fprintf('minGatesUniqueSAT also failed: %s\n', ME.message);
    end
end