/**
 * Coyote Example 17: QLINK — host app
 *
 * Usage:  sudo ./qlink <mode> [options]
 *
 *   arm     clear counters, arm the checker, exit (stays armed)
 *   send    generate synthetic SYN frames at the configured cadence
 *   report  read counters and judge pass/fail, changing nothing
 *   recv    arm + collect + report in one go (needs the sender to overlap)
 *   echo    reflect received frames back, retagged as FRM
 *   bench   round-trip latency measurement
 *   status  print link and PHY diagnostics, changing nothing
 *   clock   measure the real tx_clk against the host clock
 *   cal     trigger a TICK calibration and report measured one-way D
 *   sched   the scheduled network: --role root on one card, --role ctrl on
 *           the other (start the ctrl side first). Calibrates, loads the
 *           timetable, STARTs, runs the phase program, reports.
 *
 * Bench workflow:  'arm' on card A, 'send' on card B, 'report' on A.
 * Scheduled:       'sched --role ctrl' on B, then 'sched --role root' on A.
 */

#include <algorithm>
#include <chrono>
#include <cmath>
#include <iomanip>
#include <iostream>
#include <string>
#include <vector>
#include <thread>
#include <unistd.h>
#include <boost/program_options.hpp>

#include <coyote/cThread.hpp>

#include "constants.hpp"

namespace po = boost::program_options;
using namespace qlink;

static const char* type_name(uint8_t t) {
    switch (t) {
        case type::SYN: return "SYN";
        case type::FRM: return "FRM";
        case type::FUS: return "FUS";
        case type::CTL: return "CTL";
        default:        return "?";
    }
}

static void print_counters(coyote::cThread& t) {
    uint64_t last_type = t.getCSR(reg::LAST_TYPE) & 0xF;
    std::cout << "  tx_frames="  << t.getCSR(reg::TX_FRAMES)
              << " tx_dropped="  << t.getCSR(reg::TX_DROPPED) << "\n"
              << "  rx_frames="  << t.getCSR(reg::RX_FRAMES)
              << " rx_errors="   << t.getCSR(reg::RX_ERRORS)
              << " mismatches="  << t.getCSR(reg::RX_MISMATCH)
              << " cdc_drops="   << t.getCSR(reg::RX_CDC_DROP) << "\n"
              << "  last_round=" << t.getCSR(reg::LAST_ROUND)
              << " last_type="   << type_name(static_cast<uint8_t>(last_type))
              << " (" << last_type << ")\n"
              << "  class: syn="      << t.getCSR(reg::RX_SYN)
              << " frm="              << t.getCSR(reg::RX_FRM)
              << " fus="              << t.getCSR(reg::RX_FUS)
              << " ctl="              << t.getCSR(reg::RX_CTL) << "\n";
}

static void print_sched(coyote::cThread& t) {
    const double ns = 1000.0 / TXCLK_MHZ;
    uint64_t ps = t.getCSR(reg::PHASE_STATE);
    auto g = [&](uint32_t r) { return t.getCSR(r) & 0xFFFFFFFFULL; };
    std::cout << "  time:   round=" << g(reg::CUR_ROUND)
              << " running=" << ((ps >> 17) & 1)
              << " phase=" << (ps & 0xFF) << " pending=" << ((ps >> 16) & 1)
              << "/" << ((ps >> 8) & 0xFF) << "@" << g(reg::PEND_R0)
              << " phase_switches=" << g(reg::PHASE_SW)
              << " late_switches=" << g(reg::PHASE_LATE)
              << " start_rx=" << g(reg::START_RX) << "\n"
              << "  port:   launched=" << g(reg::S_LAUNCH)
              << " late=" << g(reg::S_LATE)
              << " latched=" << g(reg::S_LATCH)
              << " row_miss=" << g(reg::S_ROW_MISS)
              << " unscheduled=" << g(reg::S_UNSCHED)
              << " hdr_bad=" << g(reg::S_HDR_BAD)
              << " cal_stale=" << g(reg::S_CAL_STALE)
              << " fault_drops=" << g(reg::S_DROPPED) << "\n"
              << "  lock:   slips=" << g(reg::LOCK_SLIP)
              << " skips=" << g(reg::LOCK_SKIP)
              << " last_err=" << int32_t(g(reg::LOCK_ERR))
              << " resyncs=" << g(reg::RESYNC) << "\n"
              << "  root:   barriers=" << g(reg::B_ROUNDS)
              << " complete=" << g(reg::B_COMPLETE)
              << " erased=" << g(reg::B_ERASED)
              << " stale=" << g(reg::B_STALE)
              << " flagged=" << g(reg::B_FLAGGED) << "\n"
              << "  ctrl:   committed=" << g(reg::F_COMMIT)
              << " truncated=" << g(reg::F_TRUNC)
              << " refused_old=" << g(reg::F_OLD)
              << " held_round=" << g(reg::HELD_ROUND)
              << " fence_ok=" << g(reg::FENCE_OK)
              << " fence_miss=" << g(reg::FENCE_MISS) << "\n";
    uint64_t cnt = g(reg::LOOP_CNT);
    if (cnt) {
        double mean = double(g(reg::LOOP_SUM)) / double(cnt);
        std::cout << std::fixed << std::setprecision(1)
                  << "  loop:   SYN launch -> FRM in register, " << cnt << " rounds: min "
                  << g(reg::LOOP_MIN) * ns << " ns, mean " << mean * ns
                  << " ns, max " << g(reg::LOOP_MAX) * ns << " ns\n";
    }
}

static void print_cal(coyote::cThread& t, double ns_per_cycle) {
    uint64_t c   = t.getCSR(reg::CAL_CTRL);
    uint64_t d   = t.getCSR(reg::CAL_D);
    uint64_t ds  = t.getCSR(reg::CAL_D_SHADOW);
    uint64_t rc  = t.getCSR(reg::RETRAIN_CNT);

    const char* state_name[] = {"IDLE", "SEND", "WAIT", "HOLD"};
    uint64_t state = (c >> cal::STATE_LSB) & cal::STATE_MASK;

    std::cout << "  cal_valid=" << ((c >> cal::VALID_BIT) & 1)
              << "  retrain_sticky=" << ((c >> cal::RETRAIN_STICKY) & 1)
              << "  state=" << state_name[state]
              << "  retrain_count=" << rc << "\n"
              << "  cal_d="        << d  << " cycles ("
              << std::fixed << std::setprecision(1)
              << (d  * ns_per_cycle) << " ns)"
              << "  shadow=" << ds << " cycles ("
              << (ds * ns_per_cycle) << " ns)\n";
}

// PHY diagnostics ride on the four wires that used to carry lane_up.
static void print_phy_dbg(uint64_t s) {
    uint64_t d = (s >> status::LANE_UP_LSB) & 0xF;
    const bool aligned    = (d >> 0) & 1;
    const bool ber_any    = (d >> 1) & 1;
    const bool ber_heavy  = (d >> 2) & 1;
    const bool bypass_err = (d >> 3) & 1;

    std::cout << "  phy_dbg=0x" << std::hex << d << std::dec
              << "  rx_aligned="  << aligned
              << " ber_any="      << ber_any
              << " ber_heavy="    << ber_heavy
              << " bypass_err="   << bypass_err << "\n";

    if (bypass_err)
        std::cout << "  >> RX buffer-bypass alignment FAILED. The RX datapath is "
                     "sampling at the wrong phase.\n";
    else if (!aligned)
        std::cout << "  >> the framer never found the ALIGN pattern: nothing is "
                     "arriving, or the far card is not transmitting.\n";
    else if (ber_heavy)
        std::cout << "  >> aligned, but erroring continuously (>=256). Line "
                     "quality problem.\n";
    else if (ber_any)
        std::cout << "  >> aligned, with a few errors. Benign if during bring-up.\n";
}

static bool csr_ok(coyote::cThread& t) {
    const uint64_t pat = 0xB2A1D000C0FFEE01ULL;
    t.setCSR(pat, reg::SCRATCH);
    bool ok = (t.getCSR(reg::SCRATCH) == pat);
    t.setCSR(0, reg::SCRATCH);
    if (!ok)
        std::cerr << "[FAIL] CSR write path broken: scratch does not read back.\n";
    return ok;
}

static bool wait_link(coyote::cThread& t) {
    auto deadline = std::chrono::steady_clock::now()
                  + std::chrono::milliseconds(LINK_TIMEOUT_MS);
    while (std::chrono::steady_clock::now() < deadline) {
        uint64_t s = t.getCSR(reg::STATUS);
        if ((s >> status::LINK_UP) & 1) {
            std::cout << "[OK] link up\n";
            print_phy_dbg(s);
            return true;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    std::cerr << "[FAIL] link did not come up (STATUS=0x" << std::hex
              << t.getCSR(reg::STATUS) << std::dec << ")\n";
    return false;
}

// Pulse CLEAR, then leave CTRL at `bits`.
static void restart(coyote::cThread& t, uint64_t bits) {
    t.setCSR(ctrl::CLEAR, reg::CTRL);
    t.setCSR(0, reg::CTRL);
    if (bits) t.setCSR(bits, reg::CTRL);
}

// Fire one round and wait for its echo. Returns RTT in tx_clk cycles, 0 on timeout.
static uint64_t one_rtt(coyote::cThread& t) {
    restart(t, 0);
    t.setCSR(1, reg::N_ROUNDS);
    t.setCSR(0, reg::INTERVAL);
    t.setCSR(ctrl::ARM | ctrl::RUN, reg::CTRL);
    auto deadline = std::chrono::steady_clock::now()
                  + std::chrono::milliseconds(RTT_TIMEOUT_MS);
    while (std::chrono::steady_clock::now() < deadline)
        if (uint64_t r = t.getCSR(reg::RTT_CYCLES)) return r;
    return 0;
}

static int judge(coyote::cThread& t) {
    print_counters(t);
    uint64_t frames = t.getCSR(reg::RX_FRAMES);
    uint64_t bad    = t.getCSR(reg::RX_ERRORS) + t.getCSR(reg::RX_MISMATCH) +
                      t.getCSR(reg::RX_CDC_DROP);
    if (frames && !bad) {
        std::cout << "*** PASS: " << frames << " frames, no errors / mismatches ***\n";
        return 0;
    }
    if (!frames) {
        std::cout << "No frames received.\n";
        print_phy_dbg(t.getCSR(reg::STATUS));
    }
    std::cout << "*** FAIL ***\n";
    return 1;
}

// Trigger a TICK calibration and wait for it. The far side echoes TICK
// unconditionally (in gap time if it is scheduling).
static bool calibrate(coyote::cThread& t) {
    t.setCSR(cal::TRIGGER | cal::RETRAIN_CLR, reg::CAL_CTRL);
    t.setCSR(0, reg::CAL_CTRL);
    auto deadline = std::chrono::steady_clock::now()
                  + std::chrono::milliseconds(cal::CAL_TIMEOUT_MS);
    while (std::chrono::steady_clock::now() < deadline) {
        if ((t.getCSR(reg::CAL_CTRL) >> cal::VALID_BIT) & 1) return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    return false;
}

int main(int argc, char* argv[]) {
    std::string mode;
    uint64_t    rounds, interval, iters, lb;
    uint64_t    merge, frm_tick, win, round_cyc, fault_syn, fault_frm;
    std::string role;
    int         wait_s;

    po::options_description opts("Options");
    opts.add_options()
        ("help,h", "Show this message")
        ("rounds,r",   po::value<uint64_t>(&rounds)->default_value(DEFAULT_ROUNDS),
         "send: rounds to generate (0 = free-run)")
        ("interval,i", po::value<uint64_t>(&interval)->default_value(DEFAULT_INTERVAL),
         "send: tx_clk cycles between frames (391 = 1 us at 390.625 MHz)")
        ("wait,w",     po::value<int>(&wait_s)->default_value(30),
         "recv: seconds to collect before reporting")
        ("iters,n",    po::value<uint64_t>(&iters)->default_value(DEFAULT_ITERS),
         "bench: iterations")
        ("loopback,l", po::value<uint64_t>(&lb)->default_value(loopback::NORMAL),
         "GT loopback: 0=normal 1=near-PCS 2=near-PMA 4=far-PCS 6=far-PMA")
        ("role",       po::value<std::string>(&role)->default_value(""),
         "sched: root (owns time, closes the barrier, sends FRM) or ctrl")
        ("merge",      po::value<uint64_t>(&merge)->default_value(9),
         "sched: rounds of the middle 'merge' phase (SYN burst of 2); 0 = none")
        ("frm-tick",   po::value<uint64_t>(&frm_tick)->default_value(sched::FRM_TICK),
         "sched: tick of the FRM slot; MUST be the same on both cards")
        ("win",        po::value<uint64_t>(&win)->default_value(sched::WIN),
         "sched: latch window, +- tx_clk cycles")
        ("round-cycles", po::value<uint64_t>(&round_cyc)->default_value(sched::ROUND_CYCLES),
         "sched: tx_clk cycles per round (391 = 1.001 us)")
        ("fault-syn",  po::value<uint64_t>(&fault_syn)->default_value(0),
         "sched ctrl: drop every Nth SYN record (0 = off)")
        ("fault-frm",  po::value<uint64_t>(&fault_frm)->default_value(0),
         "sched root: drop every Nth FRM (0 = off)");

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
        std::cout << "Usage: sudo ./qlink <mode> [options]\n\n"
                  << "  arm     clear counters, arm the checker, exit (stays armed)\n"
                  << "  send    generate synthetic SYN frames\n"
                  << "  report  read counters and judge pass/fail\n"
                  << "  recv    arm + collect + report in one go\n"
                  << "  echo    reflect received frames back, retagged as FRM\n"
                  << "  bench   round-trip latency measurement (fixed 64 B frame)\n"
                  << "  status  print link and PHY diagnostics\n"
                  << "  clock   measure the real tx_clk against the host clock\n"
                  << "  cal     trigger TICK calibration and report one-way D\n"
                  << "  sched   scheduled network: --role ctrl on B first, then --role root on A\n\n"
                  << opts << "\n";
        return 0;
    }

    std::cout << "=== QLINK (" << mode << ") ===\n";
    coyote::cThread t(VFPGA_ID, getpid());

    if (!csr_ok(t)) return 1;

    // Set loopback before anything waits on the link: changing it resets the
    // transceiver, so the link drops and has to come back up.
    if (t.getCSR(reg::LOOPBACK) != lb) {
        t.setCSR(lb, reg::LOOPBACK);
        std::cout << "  loopback -> " << lb << " (GT reset; link will drop)\n";
    }
    if (lb != loopback::NORMAL)
        std::cout << "  NOTE: loopback " << lb << " active -- NOT a link measurement.\n";

    if (mode == "status") {
        uint64_t s = t.getCSR(reg::STATUS);
        std::cout << "  STATUS=0x" << std::hex << s << std::dec
                  << "  link_up=" << ((s >> status::LINK_UP) & 1) << "\n";
        print_phy_dbg(s);
        print_counters(t);
        print_cal(t, 1000.0 / TXCLK_MHZ);
        print_sched(t);
        return 0;
    }

    if (mode == "report") {
        return judge(t);
    }

    if (!wait_link(t)) return 1;

    if (mode == "arm") {
        restart(t, ctrl::ARM);
        std::cout << "Checker armed and left armed. Counters cleared.\n"
                  << "Now run 'qlink send' on the other card, then 'qlink report' here.\n";
        return 0;
    }

    if (mode == "clock") {
        restart(t, 0);
        t.setCSR(0, reg::N_ROUNDS);                  // free-run
        t.setCSR(CLOCK_INTERVAL, reg::INTERVAL);
        t.setCSR(ctrl::RUN, reg::CTRL);

        auto     w0 = std::chrono::steady_clock::now();
        uint64_t f0 = t.getCSR(reg::TX_FRAMES);
        std::this_thread::sleep_for(std::chrono::seconds(CLOCK_SECONDS));
        uint64_t f1 = t.getCSR(reg::TX_FRAMES);
        auto     w1 = std::chrono::steady_clock::now();
        t.setCSR(0, reg::CTRL);

        double secs = std::chrono::duration<double>(w1 - w0).count();
        if (f1 <= f0) {
            std::cerr << "[FAIL] no frames generated (link down?). "
                      << "Try 'qlink clock -l 2'.\n";
            return 1;
        }
        double mhz = (f1 - f0) * double(CLOCK_INTERVAL + 1) / secs / 1e6;

        std::cout << std::fixed << std::setprecision(3)
                  << "  frames=" << (f1 - f0) << " over " << secs << " s\n"
                  << "  tx_clk = " << mhz << " MHz\n";

        struct { double f; const char* what; } cand[] = {
            {TXCLK_IF_12500_MHZ, "refclk 156.25       -> 12.5 Gbps"},
            {TXCLK_IF_16113_MHZ, "refclk 161.1328125  -> 16.1133 Gbps"},
        };
        const char* best = nullptr;
        double best_err = 1e9;
        for (auto& c : cand) {
            double err = std::abs(mhz - c.f) / c.f * 100.0;
            std::cout << "    vs " << std::setw(9) << c.f << " MHz  ("
                      << c.what << ")  error " << std::setprecision(2)
                      << err << "%\n" << std::setprecision(3);
            if (err < best_err) { best_err = err; best = c.what; }
        }
        if (best_err < 0.5)
            std::cout << "  => " << best << "\n";
        else
            std::cout << "  => matches NEITHER candidate within 0.5%.\n";
        return best_err < 0.5 ? 0 : 1;
    }

    if (mode == "echo") {
        restart(t, ctrl::ECHO | ctrl::ARM);
        std::cout << "Reflector active (frames reflected as FRM).\n"
                  << "Run 'qlink bench' on the other card.\n"
                  << "Ctrl-C to stop.\n";
        while (true) std::this_thread::sleep_for(std::chrono::seconds(1));
    }

    if (mode == "bench") {
        // RTT_CYCLES is counted in the GT transmit clock (390.625 MHz / 2.56 ns).
        const double ns_per_cycle = 1000.0 / TXCLK_MHZ;

        std::cout << iters << " iterations at the fixed 64 B frame, tx_clk "
                  << TXCLK_MHZ << " MHz (" << ns_per_cycle << " ns/cycle).\n"
                  << "Round trip; halve for a one-way estimate.\n\n";

        // Pre-flight: one round before committing to the whole sweep.
        {
            bool ok = one_rtt(t) != 0;
            uint64_t sent = t.getCSR(reg::TX_FRAMES);
            t.setCSR(0, reg::CTRL);
            if (!ok) {
                std::cerr << "[FAIL] no echo came back (sent " << sent << " frame).\n"
                          << "       Is 'qlink echo' running on the other card RIGHT NOW?\n";
                if (sent == 0)
                    std::cerr << "       tx_frames=0: this card did not even transmit.\n";
                return 1;
            }
        }

        std::vector<uint64_t> rtt;
        rtt.reserve(iters);
        uint64_t lost = 0, total_bad = 0;

        for (uint64_t i = 0; i < iters; i++) {
            if (uint64_t r = one_rtt(t)) {
                rtt.push_back(r);
                total_bad += t.getCSR(reg::RX_ERRORS) + t.getCSR(reg::RX_MISMATCH);
            } else {
                lost++;
            }
        }
        t.setCSR(0, reg::CTRL);

        if (rtt.empty()) {
            std::cerr << "[FAIL] all " << iters << " iterations timed out.\n";
            return 1;
        }

        std::sort(rtt.begin(), rtt.end());
        auto at = [&](double q) {
            return rtt[static_cast<size_t>(q * (rtt.size() - 1) + 0.5)] * ns_per_cycle;
        };
        double med = at(0.50);

        std::cout << std::left << std::setw(8) << "bytes" << std::right
                  << std::setw(10) << "rtt_min" << std::setw(10) << "rtt_med"
                  << std::setw(10) << "rtt_p99" << std::setw(10) << "one_way"
                  << std::setw(8)  << "lost" << "\n"
                  << std::string(56, '-') << "\n";

        std::cout << std::fixed << std::setprecision(0)
                  << std::left << std::setw(8) << FRAME_BYTES
                  << std::right
                  << std::setw(10) << rtt.front() * ns_per_cycle
                  << std::setw(10) << med
                  << std::setw(10) << at(0.99)
                  << std::setw(10) << med / 2.0
                  << std::setw(8)  << lost << "\n";

        std::cout << "\nLatencies in ns. one_way = rtt_med/2.\n";
        if (total_bad) {
            std::cout << "WARNING: " << total_bad
                      << " errors/mismatches during the sweep -- these numbers "
                         "describe corrupted traffic.\n";
            return 1;
        }
        std::cout << "Payloads matched throughout.\n";
        return 0;
    }

    if (mode == "send") {
        restart(t, 0);
        t.setCSR(rounds, reg::N_ROUNDS);
        t.setCSR(interval, reg::INTERVAL);

        double us = interval / TXCLK_MHZ;
        std::cout << "Generating " << (rounds ? std::to_string(rounds) : "unbounded")
                  << " SYN frames, one every " << interval << " cycles ("
                  << us << " us)\n";

        t.setCSR(ctrl::RUN, reg::CTRL);
        if (rounds) {
            double secs = rounds * us / 1e6;
            std::this_thread::sleep_for(
                std::chrono::milliseconds(static_cast<int>(secs * 1000) + 500));
        } else {
            std::cout << "Free-running. Ctrl-C to stop.\n";
            while (true) std::this_thread::sleep_for(std::chrono::seconds(1));
        }

        t.setCSR(0, reg::CTRL);
        std::cout << "[send] done.\n";
        print_counters(t);
        return 0;
    }

    if (mode == "recv") {
        restart(t, ctrl::ARM);
        std::cout << "Checker armed, collecting for " << wait_s
                  << "s -- start the sender now.\n";

        for (int i = 0; i < wait_s; i++) {
            std::this_thread::sleep_for(std::chrono::seconds(1));
            if (t.getCSR(reg::RX_FRAMES)) break;
        }
        uint64_t prev = 0, now = t.getCSR(reg::RX_FRAMES);
        while (now != prev) {
            prev = now;
            std::this_thread::sleep_for(std::chrono::milliseconds(500));
            now = t.getCSR(reg::RX_FRAMES);
        }
        return judge(t);
    }

    if (mode == "cal") {
        // The far side's vFPGA echoes TICK probes unconditionally.
        const double ns_per_cycle = 1000.0 / TXCLK_MHZ;

        // Clear retrain sticky too: if the link just came up, retrain_sticky
        // is set and the FSM will refuse to run. Trigger with both bits.
        t.setCSR(cal::TRIGGER | cal::RETRAIN_CLR, reg::CAL_CTRL);
        t.setCSR(0, reg::CAL_CTRL);

        auto deadline = std::chrono::steady_clock::now()
                      + std::chrono::milliseconds(cal::CAL_TIMEOUT_MS);
        bool got_valid = false;
        while (std::chrono::steady_clock::now() < deadline) {
            uint64_t c = t.getCSR(reg::CAL_CTRL);
            if ((c >> cal::VALID_BIT) & 1) { got_valid = true; break; }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }

        print_cal(t, ns_per_cycle);
        if (!got_valid) {
            std::cerr << "[FAIL] cal_valid did not come up within "
                      << cal::CAL_TIMEOUT_MS << " ms. Is the far side echoing?\n";
            return 1;
        }
        std::cout << "[OK] calibration complete\n";
        return 0;
    }

    if (mode == "sched") {
        const double ns = 1000.0 / TXCLK_MHZ;
        const bool root = role == "root";
        if (!root && role != "ctrl") {
            std::cerr << "sched needs --role root or --role ctrl.\n";
            return 2;
        }
        if (!rounds) {
            std::cerr << "sched runs a finite program: give --rounds N (N > 0).\n";
            return 2;
        }
        auto g = [&](uint32_t r) { return t.getCSR(r) & 0xFFFFFFFFULL; };

        // Scheduling off: the table RAM may only be written while quiescent.
        restart(t, 0);
        t.setCSR(0, reg::FAULT);

        if (!calibrate(t)) {
            std::cerr << "[FAIL] TICK calibration timed out. Is the other card "
                         "programmed and its link up?\n";
            return 1;
        }
        uint64_t d = t.getCSR(reg::CAL_D);
        std::cout << std::fixed << std::setprecision(1)
                  << "  one-way D = " << d << " cycles (" << d * ns << " ns)\n";

        // Program: memory, merge (SYN burst of 2), memory -- the shape of the
        // paper's T-gate example.
        std::vector<std::pair<uint64_t, uint64_t>> program;   // (table, rounds)
        if (merge && rounds > merge + 1) {
            uint64_t a = (rounds - merge) / 2;
            program = {{0, a}, {1, merge}, {0, rounds - merge - a}};
        } else {
            program = {{0, rounds}};
        }

        // Geometry. The barrier closes after the last record's window; the
        // FRM leaves after the barrier. Both cards must use the same FRM tick,
        // so it is a parameter, not derived from a local D.
        uint64_t bar0  = sched::SYN_TICK + d + tbl::T_REC + win + sched::BARRIER_PAD;
        uint64_t bar1  = sched::SYN_TICK + d + 2 * tbl::T_REC + win + sched::BARRIER_PAD;
        uint64_t fence = round_cyc - sched::FENCE_MARGIN;
        if (root) {
            std::cout << "  barrier tick " << bar0 << " (memory), " << bar1
                      << " (merge); tightest --frm-tick for this link: " << bar1 + 2 << "\n";
            if (frm_tick <= bar1) {
                std::cerr << "[FAIL] --frm-tick " << frm_tick << " is before the barrier ("
                          << bar1 << "). Rerun BOTH cards with --frm-tick " << bar1 + 2 << ".\n";
                return 1;
            }
        }
        if (frm_tick + d + win >= fence) {
            std::cerr << "[FAIL] the FRM window (tick " << frm_tick << " + D " << d
                      << " + win " << win << ") does not end before the fence at "
                      << fence << ". Lower --frm-tick or raise --round-cycles.\n";
            return 1;
        }

        // Timetable. Root id 0, controller id 1; SYN in line 0 (and 1 in a burst).
        std::vector<std::pair<uint32_t, uint64_t>> w;
        for (int tb = 0; tb < 2; tb++) {
            int burst = tb ? 2 : 1;
            uint32_t base = tb * tbl::ROWS;
            w.push_back({base + 0, tbl::row(sched::SYN_TICK, root, tbl::RT_SYN, 1, 0, burst, 0)});
            w.push_back({base + 1, tbl::row(frm_tick, !root, tbl::RT_FRM, 0, 1, 1, 0)});
            w.push_back({tbl::HDR_BASE + tb,
                         root ? tbl::hdr(tb ? bar1 : bar0, 2, tb ? 0x3 : 0x1) : tbl::hdr(0, 2, 0)});
        }
        for (size_t p = 0; p < program.size(); p++)
            w.push_back({tbl::PROG_BASE + uint32_t(p), tbl::prog(program[p].first, program[p].second)});

        t.setCSR(2, reg::SCHED_CTRL);                 // clear the table hash
        uint64_t h = 0;
        for (auto& [a, v] : w) {
            t.setCSR(v, reg::TBL_BASE + a);
            h ^= tbl::mix(a, v);
        }
        uint64_t hb = t.getCSR(reg::TBL_HASH);
        if (hb != h) {
            std::cerr << "[FAIL] table hash: board 0x" << std::hex << hb << ", host 0x"
                      << h << std::dec << "\n";
            return 1;
        }
        std::cout << "  timetable loaded: " << program.size() << " phase(s), "
                  << rounds << " rounds, hash ok\n";

        t.setCSR(round_cyc, reg::ROUND_CYC);
        t.setCSR(win, reg::WIN);
        t.setCSR(program.size() | (sched::START_LEAD << 8) | (sched::ANN_LEAD << 16),
                 reg::PROG_CFG);
        t.setCSR(root ? 0 : fence, reg::FENCE_CFG);   // staleness 0: the FRM of round r by its end
        t.setCSR(root ? (fault_frm << 16) : fault_syn, reg::FAULT);

        if (root) {
            t.setCSR(ctrl::SCHED | ctrl::MASTER | ctrl::ARM, reg::CTRL);
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
            t.setCSR(1, reg::SCHED_CTRL);             // START
            std::cout << "  START sent.\n";
        } else {
            t.setCSR(ctrl::SCHED | ctrl::ARM, reg::CTRL);
            std::cout << "  waiting for START -- run 'qlink sched --role root' on the other card.\n";
        }

        auto running = [&] { return (t.getCSR(reg::PHASE_STATE) >> 17) & 1; };
        auto until = [&](bool want, double secs) {
            auto dl = std::chrono::steady_clock::now() +
                      std::chrono::milliseconds(int64_t(secs * 1000));
            while (std::chrono::steady_clock::now() < dl) {
                if (bool(running()) == want) return true;
                std::this_thread::sleep_for(std::chrono::microseconds(200));
            }
            return false;
        };
        if (!until(true, root ? 1.0 : sched::START_WAIT_S)) {
            std::cerr << "[FAIL] the program never started.\n";
            print_sched(t);
            return 1;
        }
        double run_s = double(rounds + 16) * round_cyc * ns * 1e-9;
        if (!until(false, 2 * run_s + 2.0)) {
            std::cerr << "[FAIL] the program did not end (the stop announcement was lost?).\n";
            print_sched(t);
            return 1;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
        t.setCSR(ctrl::ARM, reg::CTRL);               // stop; counters stay readable
        print_sched(t);

        uint64_t phases = program.size() + 1;         // each phase plus the stop
        bool clean = !g(reg::S_LATE) && !g(reg::S_UNSCHED) && !g(reg::S_HDR_BAD) &&
                     !g(reg::S_CAL_STALE) && !g(reg::PHASE_LATE) &&
                     g(reg::PHASE_SW) == phases && !g(reg::RX_ERRORS) &&
                     !g(reg::RX_MISMATCH) && !g(reg::RX_CDC_DROP);
        bool ok;
        if (root) {
            ok = clean && g(reg::B_ROUNDS) == rounds && !g(reg::B_STALE) && !g(reg::B_ERASED);
            if (g(reg::B_ERASED))
                std::cout << "  " << g(reg::B_ERASED) << " erasure(s) at the barrier"
                          << " (expected if the controller ran with --fault-syn).\n";
        } else {
            ok = clean && g(reg::START_RX) == 1 && g(reg::F_COMMIT) == rounds &&
                 !g(reg::F_OLD) && !g(reg::F_TRUNC) && !g(reg::FENCE_MISS) &&
                 !g(reg::S_ROW_MISS) && !g(reg::RESYNC);
        }
        if (!clean)
            std::cout << "  structural counters are not clean: a record missed its slot, "
                         "its header disagreed with the row, or a phase switch slipped.\n";
        std::cout << (ok ? "*** PASS ***\n" : "*** FAIL ***\n");
        return ok ? 0 : 1;
    }

    std::cerr << "Unknown mode '" << mode << "'. Try --help.\n";
    return 2;
}
