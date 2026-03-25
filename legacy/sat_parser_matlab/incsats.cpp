// Incremental SAT proxy using IPASIR-compatible solver (e.g., Glucose/CaDiCaL/Kissat)
// Build (macOS):
//   clang++ -O3 -std=c++17 -o incsats incsats.cpp
// Run:
//   ./incsats --lib /absolute/path/to/libipasir*.dylib
// Protocol on stdin:
//   loadcnf <path>   -> load DIMACS CNF file
//   add <l1> <l2> ... 0
//   assume <l1> <l2> ... 0
//   solve            -> prints SAT + model line, or UNSAT/UNKNOWN
//   model            -> reprints last model
//   reset            -> reset solver
//   quit             -> exit

#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>
#include <dlfcn.h>

struct IpasirAPI {
    void *handle = nullptr;
    void *solver = nullptr;
    void *(*init)() = nullptr;
    void (*release)(void *) = nullptr;
    void (*add)(void *, int) = nullptr;
    void (*assume)(void *, int) = nullptr;
    int (*solve)(void *) = nullptr;   // 10 = SAT, 20 = UNSAT, 0 = UNKNOWN
    int (*val)(void *, int) = nullptr; // returns v or -v
    const char *(*signature)() = nullptr; // optional
} api;

static void *load_sym(void *lib, const char *name) {
    void *p = dlsym(lib, name);
    if (!p) {
        std::cerr << "error: missing symbol " << name << "\n";
        std::exit(1);
    }
    return p;
}

static void load_ipasir(const std::string &libpath) {
    api.handle = dlopen(libpath.c_str(), RTLD_NOW);
    if (!api.handle) {
        std::cerr << "error: dlopen failed: " << dlerror() << "\n";
        std::exit(1);
    }
    api.init = (void *(*)())load_sym(api.handle, "ipasir_init");
    api.release = (void (*)(void *))load_sym(api.handle, "ipasir_release");
    api.add = (void (*)(void *, int))load_sym(api.handle, "ipasir_add");
    api.assume = (void (*)(void *, int))load_sym(api.handle, "ipasir_assume");
    api.solve = (int (*)(void *))load_sym(api.handle, "ipasir_solve");
    api.val = (int (*)(void *, int))load_sym(api.handle, "ipasir_val");
    api.signature = (const char *(*)())dlsym(api.handle, "ipasir_signature");
    api.solver = api.init();
    if (!api.solver) {
        std::cerr << "error: ipasir_init failed\n";
        std::exit(1);
    }
}

static void unload_ipasir() {
    if (api.solver && api.release) api.release(api.solver);
    if (api.handle) dlclose(api.handle);
    api = {};
}

static int max_var_seen = 0;

static void add_clause(const std::vector<int> &lits) {
    for (int lit : lits) {
        if (lit != 0) max_var_seen = std::max(max_var_seen, std::abs(lit));
        api.add(api.solver, lit);
    }
    if (lits.empty() || lits.back() != 0) api.add(api.solver, 0);
}

static void load_dimacs(const std::string &path) {
    std::ifstream in(path);
    if (!in) {
        std::cout << "ERR could_not_open " << path << std::endl;
        std::cout.flush();
        return;
    }
    std::string line;
    int declared_vars = 0;
    while (std::getline(in, line)) {
        if (line.empty() || line[0] == 'c') continue;
        if (line[0] == 'p') {
            std::istringstream ps(line);
            std::string p, cnf;
            int v = 0, cls = 0;
            ps >> p >> cnf >> v >> cls;
            if (v > 0) declared_vars = v;
            continue;
        }
        std::istringstream ls(line);
        std::vector<int> clause;
        int lit;
        while (ls >> lit) {
            clause.push_back(lit);
            if (lit == 0) {
                add_clause(clause);
                clause.clear();
            }
        }
        if (!clause.empty()) {
            // Continue consuming subsequent lines until a trailing 0 is found
            while (true) {
                if (!std::getline(in, line)) break;
                std::istringstream more(line);
                while (more >> lit) {
                    clause.push_back(lit);
                    if (lit == 0) {
                        add_clause(clause);
                        clause.clear();
                        break;
                    }
                }
                if (clause.empty()) break;
            }
            if (!clause.empty()) add_clause(clause);
        }
    }
    if (declared_vars > max_var_seen) max_var_seen = declared_vars;
    std::cout << "OK LOADED " << path << " VARS " << max_var_seen << std::endl;
    std::cout.flush();
}

int main(int argc, char **argv) {
    std::string libpath;
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if ((a == "--lib" || a == "-l") && i + 1 < argc) {
            libpath = argv[++i];
        } else if (a == "--help" || a == "-h") {
            std::cout << "usage: incsats --lib /path/to/libipasirXXX.dylib\n"
                         "stdin protocol:\n"
                         "  loadcnf <path>\n"
                         "  add <l1> <l2> ... 0\n"
                         "  assume <l1> <l2> ... 0\n"
                         "  solve\n"
                         "  model\n"
                         "  reset\n"
                         "  quit\n";
            return 0;
        }
    }
    if (libpath.empty()) {
        std::cerr << "error: missing --lib /path/to/libipasir*.dylib\n";
        return 1;
    }
    load_ipasir(libpath);

    if (api.signature) {
        std::cerr << "using: " << api.signature() << "\n";
    }

    std::string line;
    std::vector<int> last_model;
    while (std::getline(std::cin, line)) {
        std::istringstream ss(line);
        std::string cmd;
        if (!(ss >> cmd)) continue;

        if (cmd == "quit" || cmd == "exit") {
            std::cout << "BYE" << std::endl;
            break;
        } else if (cmd == "loadcnf" || cmd == "load") {
            std::string path;
            ss >> path;
            load_dimacs(path);
        } else if (cmd == "add") {
            std::vector<int> lits;
            int lit;
            while (ss >> lit) {
                lits.push_back(lit);
                if (lit == 0) break;
            }
            add_clause(lits);
            std::cout << "OK ADD" << std::endl;
        } else if (cmd == "assume") {
            int lit;
            while (ss >> lit) {
                if (lit == 0) break;
                api.assume(api.solver, lit);
            }
            std::cout << "OK ASSUME" << std::endl;
        } else if (cmd == "solve") {
            int res = api.solve(api.solver); // 10=SAT, 20=UNSAT, 0=UNKNOWN
            if (res == 10) {
                std::cout << "SAT" << std::endl;
                last_model.clear();
                last_model.reserve(std::max(1, max_var_seen));
                std::ostringstream model;
                for (int v = 1; v <= std::max(1, max_var_seen); ++v) {
                    int val = api.val(api.solver, v);
                    int lit = (val > 0) ? v : -v;
                    last_model.push_back(lit);
                    model << lit << ' ';
                }
                model << 0;
                std::cout << model.str() << std::endl;
            } else if (res == 20) {
                std::cout << "UNSAT" << std::endl;
            } else {
                std::cout << "UNKNOWN" << std::endl;
            }
        } else if (cmd == "model") {
            if (last_model.empty()) {
                std::cout << "NO MODEL" << std::endl;
            } else {
                std::ostringstream model;
                for (int lit : last_model) model << lit << ' ';
                model << 0;
                std::cout << model.str() << std::endl;
            }
        } else if (cmd == "reset") {
            api.release(api.solver);
            api.solver = api.init();
            max_var_seen = 0;
            last_model.clear();
            std::cout << "OK RESET" << std::endl;
        } else {
            std::cout << "ERR unknown_cmd" << std::endl;
        }
        std::cout.flush();
    }

    unload_ipasir();
    return 0;
}


