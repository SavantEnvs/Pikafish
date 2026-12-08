// NNUE network-file targets (libFuzzer).
//
// The fuzz input becomes the file named by the UCI option `EvalFile`, set through the engine's
// own OptionsMap::setoption, as `setoption name EvalFile value <file>` does. The option's
// callback (Engine::load_network) reads it with read_compressed_nnue() (vendored zstd), then
// Network::load parses the header and the LEB128-compressed parameters.
//
// NNUE_ZSTD_FRAME (target nnue_params): the network file format is a zstd stream, so random
// mutations of a raw file almost never get past the zstd decoder. This build defines the input
// as the DECOMPRESSED network and wraps it in a zstd frame made of raw (stored) blocks before
// writing the file, so mutations land in the header and parameter parser.
//
// State kept across inputs: one Engine, built once. Each input is written to a fresh mkstemp()
// file, so the path differs every time and Network::load never skips it as "already loaded";
// a load overwrites the network it needs, and nothing here evaluates with it.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <sstream>
#include <string>
#include <unistd.h>
#include <vector>

#include "misc.h"
#include "uci.h"

using namespace Stockfish;

static UCIEngine* uci;

extern "C" int LLVMFuzzerInitialize(int* argc, char*** argv) {
    static char  name[] = "pikafish";
    static char* av[]   = {name, nullptr};
    uci                 = new UCIEngine(CommandLine(1, av));
    (void) argc;
    (void) argv;
    return 0;
}

#ifdef NNUE_ZSTD_FRAME
static std::vector<uint8_t> zstd_raw_frame(const uint8_t* data, size_t size) {
    std::vector<uint8_t> out = {0x28, 0xB5, 0x2F, 0xFD,  // magic
                                0x00,                    // FHD: no FCS, no checksum, no dict
                                0x38};                   // window descriptor: 2^(10+7) = 128 KiB
    const size_t         maxBlock = 128 * 1024;
    size_t               pos      = 0;
    do
    {
        size_t   n    = size - pos < maxBlock ? size - pos : maxBlock;
        uint32_t last = pos + n == size ? 1 : 0;
        uint32_t hdr  = last | (0u << 1) | uint32_t(n << 3);  // raw block
        out.push_back(uint8_t(hdr));
        out.push_back(uint8_t(hdr >> 8));
        out.push_back(uint8_t(hdr >> 16));
        out.insert(out.end(), data + pos, data + pos + n);
        pos += n;
    } while (pos < size);
    return out;
}
#endif

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    const char* tmp = getenv("TMPDIR");
    std::string path = std::string(tmp && *tmp ? tmp : "/tmp") + "/pikafish-nnue-XXXXXX";
    std::vector<char> buf(path.begin(), path.end());
    buf.push_back('\0');
    int fd = mkstemp(buf.data());
    if (fd < 0)
        return 0;
#ifdef NNUE_ZSTD_FRAME
    std::vector<uint8_t> file = zstd_raw_frame(data, size);
#else
    std::vector<uint8_t> file(data, data + size);
#endif
    size_t off = 0;
    while (off < file.size())
    {
        ssize_t w = write(fd, file.data() + off, file.size() - off);
        if (w <= 0)
            break;
        off += size_t(w);
    }
    close(fd);

    std::istringstream is(std::string("name EvalFile value ") + buf.data());
    uci->engine_options().setoption(is);

    unlink(buf.data());
    return 0;
}
