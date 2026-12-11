/**
 * Coyote Example 19: QLink tree on two boards -- host app
 *
 * Usage:  sudo ./qlink_tree <mode> [options]
 *
 *   status  link, calibration and the selected node's counters
 *   cal     trigger a TICK calibration, report the one-way link delay
 *   run     the tree: --role hub on the hub board FIRST, then --role root on
 *           the other. Both sides: calibrate, write their timetables, enable
 *           scheduling; the root STARTs. The program runs phase 0 x --rounds0,
 *           phase 1 x --rounds1, then stops; each side reads its nodes back
 *           and judges PASS/FAIL. Pass the SAME --rounds*, --win and --fault-*
 *           to both sides, and --peer-d = the other side's CAL_D for exact
 *           timetables (each side otherwise assumes a symmetric link).
 *
 * Mirrors examples/19_qlink_tree/sim/tb_qlink_tree_top.sv, which runs the same
 * register sequence on two simulated cards. Registers: hw/src/vfpga_top.svh.
 */

#include <chrono>
#include <cstdint>
#include <iomanip>
#include <iostream>
#include <string>
#include <thread>
#include <vector>
#include <unistd.h>
#include <boost/program_options.hpp>

#include <coyote/cThread.hpp>

namespace po = boost::program_options;

// ---------------------------------------------------------------- registers
namespace reg {
constexpr uint32_t CTRL = 0, STATUS = 1, SCHED_CTRL = 2, CAL_CTRL = 3, CAL_D = 4,
                   ROUND_CYC = 5, WIN = 6, PROG_CFG = 7, CTRL_CAL_D = 8, FAULT = 9,
                   NODE_SEL = 10, SYN_LEN = 11, FRM_LEN = 12, RX_FRAMES = 13,
                   RX_ERRORS = 14, RX_CDC_DROP = 15, CNT = 32, TBL = 256;
}
constexpr uint64_t SCHED = 1, HUB = 2, CLEAR = 4;
// counter window words (qlink_tree_pkg order for 0..14)
constexpr int PC_LAUNCH = 0, PC_LATE = 1, PC_LATCH = 2, PC_UNSCHED = 3, PC_HDR_BAD = 4,
              PC_ROW_MISS = 5, PC_CAL_STALE = 6, PC_DROPPED = 7, PC_PHASE_SW = 8,
              PC_START_RX = 9, PC_SLIP = 10, PC_SKIP = 11, PC_LOCK_ERR = 12,
              PC_RESYNC = 13, PC_PHASE_LATE = 14, CW_ROUND = 15, CW_PHASE = 16, CW_X = 17;
constexpr int    NCH = 8, HUB_NODE = 8, ROOT_NODE = 9;
constexpr double TXCLK_MHZ = 390.625;
// Emulated LVDS (hw: qlink_phy_lvds, 1 beat = 1 tx cycle): 5-beat intercept,
// 12 bits per beat. SYN 18 B; FRM 16+i B (the frame is bytes 8..15).
constexpr int SYN_B = 18, FRMB0 = 16;
static int lvds_beats(int bytes) { return (bytes * 8 + 11) / 12; }
static const int D_SYN = 5 + lvds_beats(SYN_B), D_START = 5 + lvds_beats(64);

// ------------------------------------------------------------- record content
// qlink_pkg::pattern / syn_payload, low 64 bits: a controller's syndrome events
// for round r (its payload is seeded with round ^ (src << 24), seq 0).
static uint64_t events(uint32_t r, uint32_t src) {
    uint32_t x = r ^ (src << 24);
    uint32_t w0 = x ^ (0x9E3779B9u * 1u), w1 = x ^ (0x9E3779B9u * 2u);
    return (uint64_t(w1) << 32) | w0;
}

// ------------------------------------------------------------------ helpers
static uint64_t row(int tk, int rx, int rt, int s, int d, int ln, int lane, int fw) {
    return uint64_t(tk) | uint64_t(lane) << 16 | uint64_t(rx) << 21 | uint64_t(rt) << 22 |
           uint64_t(s) << 24 | uint64_t(d) << 32 | uint64_t(ln) << 42 | uint64_t(fw) << 52;
}
constexpr int RT_SYN = 0, RT_FRM = 1;

static void sleep_ms(int ms) { std::this_thread::sleep_for(std::chrono::milliseconds(ms)); }

static uint32_t cnt(coyote::cThread& t, int node, int k) {
    t.setCSR(node, reg::NODE_SEL);
    sleep_ms(1);                               // the snapshot crosses clocks
    return uint32_t(t.getCSR(reg::CNT + k));
}

static bool wait_link(coyote::cThread& t) {
    for (int i = 0; i < 100; i++) {
        if ((t.getCSR(reg::STATUS) >> 1) & 1) return true;
        sleep_ms(50);
    }
    std::cerr << "[FAIL] link not up (STATUS=0x" << std::hex << t.getCSR(reg::STATUS) << std::dec << ")\n";
    return false;
}

static bool calibrate(coyote::cThread& t, uint32_t& d) {
    t.setCSR(3, reg::CAL_CTRL);                // trigger + retrain clear
    t.setCSR(0, reg::CAL_CTRL);
    for (int i = 0; i < 1000; i++) {
        if (t.getCSR(reg::CAL_CTRL) & 1) { sleep_ms(1); d = uint32_t(t.getCSR(reg::CAL_D)); return true; }
        sleep_ms(1);
    }
    return false;
}

// ---------------------------------------------------------------- timetables
// Same arithmetic as tb_qlink_tree_top::load_tables. dr = root's CAL_D, dh = hub's.
struct Plan {
    int cs[NCH], hu[NCH], rf[NCH], hd[NCH], bar, rc;
};
static Plan plan(int dr, int dh, int win) {
    Plan p;
    for (int i = 0; i < NCH; i++) p.cs[i] = dh + 10 + 8 * i;                  // controller SYNs
    for (int k = 0; k < NCH; k++) p.hu[k] = p.cs[NCH - 1] + D_SYN + 10 + 20 * k; // hub up, 1 link slot apart
    p.bar = p.hu[NCH - 1] + dr + win + 10;
    for (int i = 0; i < NCH; i++) p.rf[i] = p.bar + 10 + 20 * i;               // root FRMs
    for (int i = 0; i < NCH; i++) p.hd[i] = p.rf[NCH - 1] + dh + 10 + 8 * i;  // hub FRMs down
    p.rc = p.hd[NCH - 1] + 5 + lvds_beats(FRMB0 + NCH - 1) + 160;
    return p;
}

static void write_table(coyote::cThread& t, int node, const std::vector<uint64_t>& rows,
                        uint64_t hdr, uint64_t r0, uint64_t r1) {
    t.setCSR(node, reg::NODE_SEL);
    for (size_t a = 0; a < rows.size(); a++) t.setCSR(rows[a], reg::TBL + a);
    t.setCSR(hdr, reg::TBL + 128);
    t.setCSR(r0 << 32, reg::TBL + 144);        // phase 0: table 0, r0 rounds
    t.setCSR(r1 << 32, reg::TBL + 145);        // phase 1: table 0, r1 rounds, then stop
}

// ------------------------------------------------------------------ reports
static void dump(coyote::cThread& t, const std::vector<int>& nodes) {
    std::cout << "  node  launch late latch unsch hdrbad rowmiss calst drop phsw startrx"
                 " slip skip lockerr resync phlate | round run.ph | x0 x1 x2 x3 x4\n";
    for (int n : nodes) {
        std::cout << "  " << std::setw(4) << n << ":";
        for (int k = 0; k < 22; k++) {
            uint32_t v = cnt(t, n, k);
            if (k == CW_PHASE) std::cout << " " << ((v >> 8) & 1) << "." << (v & 0xFF);
            else std::cout << " " << int32_t(v);
        }
        std::cout << "\n";
    }
}

static int fails = 0;
static void expect(const std::string& what, int64_t got, int64_t want) {
    bool ok = got == want;
    if (!ok) fails++;
    std::cout << (ok ? "  [OK]   " : "  [FAIL] ") << what << ": " << got
              << (ok ? "" : "  (want " + std::to_string(want) + ")") << "\n";
}

// =========================================================================
int main(int argc, char* argv[]) {
    std::string mode, role;
    int r0, r1, win, fault_ctrl, fault_n, peer_d, start_wait, timeout_s, node_sel;

    po::options_description opts("Options");
    opts.add_options()
        ("help,h", "Show this message")
        ("role",        po::value<std::string>(&role)->default_value(""), "run: hub (start first) or root")
        ("rounds0",     po::value<int>(&r0)->default_value(6),  "run: rounds in phase 0")
        ("rounds1",     po::value<int>(&r1)->default_value(6),  "run: rounds in phase 1 (then stop)")
        ("win",         po::value<int>(&win)->default_value(3), "latch window, +-cycles")
        ("fault-ctrl",  po::value<int>(&fault_ctrl)->default_value(3), "controller that drops SYNs")
        ("fault-n",     po::value<int>(&fault_n)->default_value(5), "it drops every Nth SYN (0 = off)")
        ("peer-d",      po::value<int>(&peer_d)->default_value(-1), "the other side's CAL_D (default: own)")
        ("start-wait",  po::value<int>(&start_wait)->default_value(2), "root: seconds between enabling and START")
        ("timeout",     po::value<int>(&timeout_s)->default_value(60), "run: seconds to wait for the program to end")
        ("node",        po::value<int>(&node_sel)->default_value(-1), "status: node to dump (0..7 ctrl, 8 hub, 9 root; default all)");
    po::options_description hidden;
    hidden.add_options()("mode", po::value<std::string>(&mode)->default_value("status"), "");
    po::positional_options_description pos;
    pos.add("mode", 1);
    po::options_description all;
    all.add(opts).add(hidden);
    po::variables_map vm;
    po::store(po::command_line_parser(argc, argv).options(all).positional(pos).run(), vm);
    po::notify(vm);
    if (vm.count("help")) {
        std::cout << "Usage: sudo ./qlink_tree <status|cal|run> [options]\n"
                     "  run --role hub on the hub board first, then run --role root.\n\n" << opts << "\n";
        return 0;
    }

    std::cout << "=== QLink tree (" << mode << ") ===\n";
    coyote::cThread t(0, getpid());
    const double ns = 1000.0 / TXCLK_MHZ;

    if (mode == "status") {
        uint64_t s = t.getCSR(reg::STATUS);
        std::cout << "  channel_up=" << (s & 1) << " link_up=" << ((s >> 1) & 1)
                  << " role=" << ((t.getCSR(reg::CTRL) & HUB) ? "hub" : "root")
                  << " cal_valid=" << (t.getCSR(reg::CAL_CTRL) & 1)
                  << " CAL_D=" << t.getCSR(reg::CAL_D) << "\n"
                  << "  link rx: frames=" << t.getCSR(reg::RX_FRAMES) << " crc_errors="
                  << t.getCSR(reg::RX_ERRORS) << " cdc_drops=" << t.getCSR(reg::RX_CDC_DROP) << "\n";
        std::vector<int> nodes;
        if (node_sel >= 0) nodes = {node_sel};
        else for (int n = 0; n <= ROOT_NODE; n++) nodes.push_back(n);
        dump(t, nodes);
        return 0;
    }

    if (!wait_link(t)) return 1;

    if (mode == "cal") {
        uint32_t d;
        if (!calibrate(t, d)) { std::cerr << "[FAIL] TICK timed out: is the other board's link up?\n"; return 1; }
        std::cout << "  one-way D = " << d << " cycles (" << std::fixed << std::setprecision(1)
                  << d * ns << " ns)\n";
        return 0;
    }

    if (mode != "run") { std::cerr << "unknown mode '" << mode << "'\n"; return 2; }
    const bool hub = role == "hub";
    if (!hub && role != "root") { std::cerr << "run needs --role hub or --role root\n"; return 2; }
    const uint64_t rolebit = hub ? HUB : 0;
    const int rounds = r0 + r1;

    // Scheduling off (tables are written only while quiescent), counters cleared.
    t.setCSR(rolebit | CLEAR, reg::CTRL);
    t.setCSR(rolebit, reg::CTRL);

    uint32_t d;
    if (!calibrate(t, d)) { std::cerr << "[FAIL] TICK timed out: is the other board's link up?\n"; return 1; }
    const int other = peer_d >= 0 ? peer_d : int(d);
    const int dr = hub ? other : int(d), dh = hub ? int(d) : other;
    const Plan p = plan(dr, dh, win);
    std::cout << "  CAL_D = " << d << " cycles; timetables for root D " << dr << ", hub D " << dh
              << "; round = " << p.rc << " cycles (" << std::fixed << std::setprecision(1)
              << p.rc * ns << " ns)\n";

    if (hub) {
        std::vector<uint64_t> h;
        for (int i = 0; i < NCH; i++) h.push_back(row(p.cs[i] + D_SYN - dh, 1, RT_SYN, i + 1, 0, i, i, 1));
        for (int k = 0; k < NCH; k++) h.push_back(row(p.hu[k], 0, RT_SYN, k + 1, 0, k, 8, 0));
        for (int i = 0; i < NCH; i++) h.push_back(row(p.rf[i], 1, RT_FRM, 0, i + 1, 9 + i, 8, 1));
        for (int i = 0; i < NCH; i++) h.push_back(row(p.hd[i], 0, RT_FRM, 0, i + 1, 9 + i, i, 0));
        write_table(t, HUB_NODE, h, uint64_t(h.size()) << 16, r0, r1);
        for (int i = 0; i < NCH; i++) {
            std::vector<uint64_t> c = {
                row(p.cs[i], 0, RT_SYN, i + 1, 0, 0, 0, 0),
                row(p.hd[i] + 5 + lvds_beats(FRMB0 + i) - D_START, 1, RT_FRM, 0, i + 1, 0, 0, 0)};
            write_table(t, i, c, uint64_t(c.size()) << 16, r0, r1);
        }
        uint64_t syn = 0, frm = 0;
        for (int i = 0; i < NCH; i++) { syn |= uint64_t(SYN_B) << (8 * i); frm |= uint64_t(FRMB0 + i) << (8 * i); }
        t.setCSR(D_START, reg::CTRL_CAL_D);
        t.setCSR(syn, reg::SYN_LEN);
        t.setCSR(frm, reg::FRM_LEN);
        t.setCSR(uint64_t(fault_n) | uint64_t(fault_ctrl) << 16, reg::FAULT);
    } else {
        std::vector<uint64_t> r;
        for (int k = 0; k < NCH; k++) r.push_back(row(p.hu[k], 1, RT_SYN, k + 1, 0, k, 0, 0));
        for (int i = 0; i < NCH; i++) r.push_back(row(p.rf[i], 0, RT_FRM, 0, i + 1, i, 0, 0));
        write_table(t, ROOT_NODE, r, uint64_t(p.bar) | uint64_t(r.size()) << 16 | 0xFFull << 32, r0, r1);
    }
    t.setCSR(p.rc, reg::ROUND_CYC);
    t.setCSR(win, reg::WIN);
    t.setCSR(2 | 4 << 8 | 3 << 16, reg::PROG_CFG);   // 2 phases, START lead 4, ANN lead 3 (>= tree depth + 1)
    t.setCSR(SCHED | rolebit, reg::CTRL);

    const int me = hub ? HUB_NODE : ROOT_NODE;
    if (!hub) {
        std::cout << "  scheduling on; START in " << start_wait << " s (the hub side must be running 'run --role hub')\n";
        std::this_thread::sleep_for(std::chrono::seconds(start_wait));
        t.setCSR(1, reg::SCHED_CTRL);
    } else {
        std::cout << "  scheduling on; waiting for the root's START\n";
    }

    // Wait for the program to end. It lasts microseconds, far below the polling
    // period, so "ended" = three phase switches (phase 0, phase 1, stop) and
    // the node no longer running.
    bool done = false;
    uint32_t sw = 0;
    auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(timeout_s);
    while (!done && std::chrono::steady_clock::now() < deadline) {
        sw = cnt(t, me, PC_PHASE_SW);
        done = sw >= 3 && !((cnt(t, me, CW_PHASE) >> 8) & 1);
        if (!done) sleep_ms(10);
    }
    if (!done) {
        std::cerr << "[FAIL] the program did not " << (sw ? "end" : "start") << " within "
                  << timeout_s << " s (phase switches seen: " << sw << ")\n";
        dump(t, hub ? std::vector<int>{0, 1, 2, 3, 4, 5, 6, 7, 8} : std::vector<int>{9});
        return 1;
    }
    sleep_ms(10);

    // ---- judge
    const int drops = fault_n > 0 ? rounds / fault_n : 0;
    std::cout << "  program ended after " << rounds << " rounds; judging\n";
    auto audit = [&](int n) {
        int64_t s = 0;
        for (int k : {PC_HDR_BAD, PC_UNSCHED, PC_CAL_STALE, PC_PHASE_LATE, PC_LATE}) s += cnt(t, n, k);
        if (n != ROOT_NODE) s += cnt(t, n, PC_RESYNC);
        return s;
    };
    if (!hub) {
        expect("root: latched 8/round minus drops", cnt(t, ROOT_NODE, PC_LATCH), 8 * rounds - drops);
        expect("root: launched 8 FRMs/round",       cnt(t, ROOT_NODE, PC_LAUNCH), 8 * rounds);
        expect("root: row misses == drops",          cnt(t, ROOT_NODE, PC_ROW_MISS), drops);
        expect("root: erasures == drops",            cnt(t, ROOT_NODE, CW_X + 1), drops);
        expect("root: complete rounds",              cnt(t, ROOT_NODE, CW_X + 2), rounds - drops);
        expect("root: audit counters",               audit(ROOT_NODE), 0);
    } else {
        expect("hub: latched 16/round minus drops", cnt(t, HUB_NODE, PC_LATCH), 16 * rounds - drops);
        expect("hub: launched 16/round",            cnt(t, HUB_NODE, PC_LAUNCH), 16 * rounds);
        expect("hub: row misses == drops",          cnt(t, HUB_NODE, PC_ROW_MISS), drops);
        expect("hub: idle slots == drops",          cnt(t, HUB_NODE, CW_X), drops);
        expect("hub: LVDS collisions",              cnt(t, HUB_NODE, CW_X + 1), 0);
        expect("hub: START heard",                  cnt(t, HUB_NODE, PC_START_RX), 1);
        expect("hub: audit counters",               audit(HUB_NODE), 0);
        const int rstart = int(cnt(t, 0, CW_X + 2)) - (rounds - 1);   // controller 0's last FRM round
        for (int i = 0; i < NCH; i++) {
            const bool f = fault_n > 0 && i == fault_ctrl;
            uint64_t e = 0;
            for (int r = 0; r < rounds; r++)
                if (!(f && (r + 1) % fault_n == 0)) e ^= events(uint32_t(rstart + r), uint32_t(i + 1));
            const std::string c = "ctrl " + std::to_string(i) + ": ";
            expect(c + "one FRM per round", cnt(t, i, PC_LATCH), rounds);
            expect(c + "truncated FRMs",    cnt(t, i, CW_X + 3), f ? drops : 0);
            expect(c + "dropped SYNs",      cnt(t, i, PC_DROPPED), f ? drops : 0);
            expect(c + "audit counters",    audit(i), 0);
            uint64_t fr = uint64_t(cnt(t, i, CW_X + 1)) << 32 | cnt(t, i, CW_X);
            expect(c + "frame == XOR of own events", fr == e, 1);
        }
    }
    expect("link CRC errors", int64_t(t.getCSR(reg::RX_ERRORS)), 0);
    expect("link CDC drops",  int64_t(t.getCSR(reg::RX_CDC_DROP)), 0);
    std::cout << "  lock: slips=" << cnt(t, me, PC_SLIP) << " skips=" << cnt(t, me, PC_SKIP)
              << " last error=" << int32_t(cnt(t, me, PC_LOCK_ERR)) << " cycles\n";
    if (fails) dump(t, hub ? std::vector<int>{0, 1, 2, 3, 4, 5, 6, 7, 8} : std::vector<int>{9});
    std::cout << (fails ? "FAIL: " : "PASS: ") << fails << " check(s) failed\n";
    return fails ? 1 : 0;
}
