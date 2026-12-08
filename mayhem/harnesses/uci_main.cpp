// UCI command-stream target (file input, AFL-instrumented).
//
// Replaces upstream's src/main.cpp: reads a UCI command script from argv[1], keeps only the
// commands on an allow-list, bounds the resources a command may ask for, and feeds the result
// to the real UCIEngine::loop() through std::cin, exactly as a GUI would over stdin.
//
// This is a file-input target and not libFuzzer because upstream answers a bad FEN, a bad move
// or a bad `go` argument with UCIEngine::terminate_on_critical_error(), which calls exit(1).
//
// Allow-list (everything else is dropped): position, go, setoption, ucinewgame, isready, flip,
// d, eval, uci, ponderhit, stop, help. Dropped on purpose: bench/speedtest (fixed built-in long
// searches), export_net (writes a file at an input-chosen path), quit.
// setoption: Threads, Hash, EvalFile and "Debug Log File" are dropped (thread/memory blow-ups,
// replacing the network, writing a file at an input-chosen path); every other name, including
// unknown names and NumaPolicy, reaches OptionsMap::setoption.
// go: `infinite` and `ponder` are dropped, `depth 4` is prepended, and the numeric arguments of
// depth (to 1..4), perft (to <= 3) and nodes (to <= 20000) are clamped (an unbounded search never ends on its own). Non-numeric arguments are passed through
// unchanged, so upstream's argument-error path stays reachable. After a search `go`, an
// `ucinewgame` is appended: it waits for the search to finish, so the next command never races
// a running search and the result depends only on the input.
#include <cctype>
#include <fstream>
#include <iostream>
#include <iterator>
#include <memory>
#include <sstream>
#include <string>
#include <vector>

#include "misc.h"
#include "tune.h"
#include "uci.h"

using namespace Stockfish;

namespace {

std::string lower(std::string s) {
    for (auto& c : s)
        c = char(std::tolower((unsigned char) c));
    return s;
}

bool is_number(const std::string& s) {
    if (s.empty() || s.size() > 18)
        return false;
    usize i = (s[0] == '-' || s[0] == '+') ? 1 : 0;
    if (i == s.size())
        return false;
    for (; i < s.size(); ++i)
        if (!std::isdigit((unsigned char) s[i]))
            return false;
    return true;
}

// Returns the filtered line, or "" to drop it. *search is set when it is a searching `go`.
std::string filter(const std::string& line, bool* search) {
    *search = false;
    std::istringstream       is(line);
    std::vector<std::string> tok{std::istream_iterator<std::string>(is),
                                 std::istream_iterator<std::string>()};
    if (tok.empty())
        return "";
    const std::string& cmd = tok[0];
    static const char* simple[] = {"position", "ucinewgame", "isready", "flip", "d",
                                   "eval",     "uci",        "ponderhit", "stop", "help"};
    for (const char* s : simple)
        if (cmd == s)
            return line;

    if (cmd == "setoption")
    {
        std::string name;
        for (usize i = 1; i < tok.size(); ++i)
        {
            if (tok[i] == "name")
                continue;
            if (tok[i] == "value")
                break;
            name += (name.empty() ? "" : " ") + tok[i];
        }
        name = lower(name);
        if (name == "threads" || name == "hash" || name == "evalfile" || name == "debug log file")
            return "";
        return line;
    }

    if (cmd == "go")
    {
        // A depth limit first, so a search always ends on its own (depth 0 means "no limit",
        // and `searchmoves` swallows everything after it); a later `depth` overrides it.
        std::string out   = "go depth 4";
        bool        perft = false;
        for (usize i = 1; i < tok.size(); ++i)
        {
            const std::string& t = tok[i];
            if (t == "infinite" || t == "ponder")
                continue;
            out += " " + t;
            if ((t == "depth" || t == "perft" || t == "nodes") && i + 1 < tok.size())
            {
                std::string v = tok[++i];
                if (is_number(v))
                {
                    long long n = std::stoll(v);
                    if (t == "depth")
                        n = n < 1 ? 1 : n > 4 ? 4 : n;
                    else if (t == "perft")
                        n = n > 3 ? 3 : n;
                    else
                        n = n > 20000 ? 20000 : n;
                    v = std::to_string(n);
                    if (t == "perft")
                        perft = n != 0;
                }
                out += " " + v;
            }
            if (t == "searchmoves")
            {
                while (++i < tok.size())
                    out += " " + tok[i];
                break;
            }
        }
        *search = !perft;
        return out;
    }
    return "";
}

}  // namespace

int main(int argc, char* argv[]) {
    if (argc < 2)
    {
        std::cerr << "usage: " << argv[0] << " <uci-script>\n";
        return 1;
    }
    std::ifstream in(argv[1], std::ios::binary);
    std::string   data((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());

    std::string script;
    std::string line;
    std::istringstream lines(data);
    while (std::getline(lines, line))
    {
        if (!line.empty() && line.back() == '\r')
            line.pop_back();
        bool        search = false;
        std::string f      = filter(line, &search);
        if (f.empty())
            continue;
        script += f + "\n";
        if (search)
            script += "ucinewgame\n";
    }

    std::istringstream feed(script);
    std::cin.rdbuf(feed.rdbuf());

    char* av[] = {argv[0], nullptr};
    auto  uci  = std::make_unique<UCIEngine>(CommandLine(1, av));
    Tune::init(uci->engine_options());
    uci->loop();
    return 0;
}
