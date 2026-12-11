/**
 * Coyote Example 17: QLINK — shared constants.
 *
 * Mirrors the register map in hw/src/vfpga_top.svh. Nothing enforces that
 * at build time, so if you change one, change the other.
 */

#pragma once

#include <cstdint>

namespace qlink {

constexpr uint32_t VFPGA_ID = 0;

// Every cycle count the host reads (INTERVAL, RTT_CYCLES, CAL_D) is in the GT
// transmit clock, not aclk. Raw-mode GT: 12.5 Gbps / 32-bit datapath = 390.625 MHz. See
// scripts/ip_inst/qlink_infrastructure.tcl.
constexpr double   TXCLK_MHZ = 390.625;

namespace reg {
constexpr uint32_t CTRL        = 0;    // RW
constexpr uint32_t STATUS      = 1;    // RO
constexpr uint32_t N_ROUNDS    = 2;    // RW, bench
constexpr uint32_t INTERVAL    = 3;    // RW, bench: tx_clk cycles between rounds
constexpr uint32_t TX_FRAMES   = 4;    // RO
constexpr uint32_t TX_DROPPED  = 5;    // RO
constexpr uint32_t RX_FRAMES   = 6;    // RO
constexpr uint32_t RX_ERRORS   = 7;    // RO: CRC / length / PHY
constexpr uint32_t RX_MISMATCH = 8;    // RO: SYN payload != expected content
constexpr uint32_t LAST_ROUND  = 9;    // RO
constexpr uint32_t LAST_TYPE   = 10;   // RO: TYPE of last good data record
constexpr uint32_t RTT_CYCLES  = 11;   // RO, bench
constexpr uint32_t LOOPBACK    = 12;   // RW
constexpr uint32_t SCRATCH     = 13;
constexpr uint32_t CAL_CTRL    = 14;   // W: pulse bits; R: status
constexpr uint32_t CAL_D       = 15;   // RO, tx_clk cycles (active one-way D)
constexpr uint32_t CAL_D_SHADOW = 16;  // RO, last measured D (not yet committed)
constexpr uint32_t RETRAIN_CNT = 17;   // RO
constexpr uint32_t RX_SYN      = 18;   // RO, CRC-good records per type
constexpr uint32_t RX_FRM      = 19;
constexpr uint32_t RX_FUS      = 20;
constexpr uint32_t RX_CTL      = 21;
constexpr uint32_t RX_CDC_DROP = 22;   // RO, good records lost crossing clocks
// scheduled network
constexpr uint32_t SCHED_CTRL  = 23;   // W: bit0 START (root), bit1 clear table hash
constexpr uint32_t ROUND_CYC   = 24;   // RW, tx_clk cycles per round
constexpr uint32_t WIN         = 25;   // RW, latch window +- cycles
constexpr uint32_t PROG_CFG    = 26;   // RW, [7:0] len, [15:8] START lead, [23:16] announce lead
constexpr uint32_t FENCE_CFG   = 27;   // RW, [15:0] fence tick (0 = off), [31:16] staleness
constexpr uint32_t FAULT       = 28;   // RW, [15:0] drop every Nth SYN, [31:16] every Nth FRM
constexpr uint32_t TBL_HASH    = 29;   // RO
constexpr uint32_t CUR_ROUND   = 32;
constexpr uint32_t PHASE_STATE = 33;   // [7:0] cur, [15:8] pending, [16] pend valid, [17] running
constexpr uint32_t PEND_R0     = 34;
constexpr uint32_t PHASE_START = 35;
constexpr uint32_t S_LAUNCH    = 36;   // scheduled records launched
constexpr uint32_t S_LATE      = 37;   // launches after their tick
constexpr uint32_t S_LATCH     = 38;   // records latched in their slot
constexpr uint32_t S_UNSCHED   = 39;   // arrivals outside every window
constexpr uint32_t S_HDR_BAD   = 40;   // in a window, header disagrees with the row
constexpr uint32_t S_ROW_MISS  = 41;   // windows that closed empty
constexpr uint32_t S_CAL_STALE = 42;   // records dropped: no valid calibration
constexpr uint32_t S_DROPPED   = 43;   // fault-injected drops
constexpr uint32_t PHASE_SW    = 44;   // phases applied (incl. the first and the stop)
constexpr uint32_t START_RX    = 45;
constexpr uint32_t LOCK_SLIP   = 46;   // follower held its tick (it was ahead)
constexpr uint32_t LOCK_SKIP   = 47;   // follower skipped a tick (it was behind)
constexpr uint32_t LOCK_ERR    = 48;   // last FRM arrival error, signed cycles
constexpr uint32_t B_ROUNDS    = 49;   // barriers closed
constexpr uint32_t B_ERASED    = 50;   // expected lines missing at a barrier
constexpr uint32_t B_STALE     = 51;
constexpr uint32_t B_COMPLETE  = 52;   // rounds complete by counting
constexpr uint32_t B_FLAGGED   = 53;
constexpr uint32_t F_COMMIT    = 54;   // FRMs committed to the frame register
constexpr uint32_t F_OLD       = 55;   // FRMs refused: not newer than held
constexpr uint32_t F_TRUNC     = 56;   // committed FRMs flagged truncated
constexpr uint32_t FENCE_OK    = 57;
constexpr uint32_t FENCE_MISS  = 58;
constexpr uint32_t FENCE_LAST  = 59;
constexpr uint32_t HELD_ROUND  = 60;
constexpr uint32_t LOOP_LAST   = 61;   // SYN launch -> FRM committed, tx_clk cycles
constexpr uint32_t LOOP_MIN    = 62;
constexpr uint32_t LOOP_MAX    = 63;
constexpr uint32_t LOOP_SUM    = 64;
constexpr uint32_t LOOP_CNT    = 65;
constexpr uint32_t RESYNC      = 66;
constexpr uint32_t PHASE_LATE  = 67;
constexpr uint32_t FRAME_LO    = 68;
constexpr uint32_t TBL_BASE    = 256;  // table RAM, write-only
}

namespace ctrl {
constexpr uint64_t RUN   = 1ULL << 0;  // run the generator
constexpr uint64_t ARM   = 1ULL << 1;  // arm the checker
constexpr uint64_t CLEAR = 1ULL << 2;  // clear counters
constexpr uint64_t ECHO  = 1ULL << 3;  // reflect received frames back
constexpr uint64_t SCHED = 1ULL << 4;  // run the timetable
constexpr uint64_t MASTER= 1ULL << 5;  // this node is the root (owns time)
}

// GT loopback select (UG578 LOOPBACK[2:0]). NEAR_PMA splits the latency
// budget without a second bitstream.
namespace loopback {
constexpr uint64_t NORMAL   = 0;
constexpr uint64_t NEAR_PCS = 1;
constexpr uint64_t NEAR_PMA = 2;
constexpr uint64_t FAR_PCS  = 4;
constexpr uint64_t FAR_PMA  = 6;
}

namespace status {
constexpr int CHANNEL_UP  = 0;
constexpr int LANE_UP_LSB = 1;         // 4 bits
constexpr int LINK_UP     = 5;
}

// §4 traffic classes. Must match TYPE_* localparams in vfpga_top.svh.
namespace type {
constexpr uint8_t SYN = 1;
constexpr uint8_t FRM = 2;
constexpr uint8_t FUS = 3;
constexpr uint8_t CTL = 4;
}

// Timetable layout (mirrors hw/src/hdl/qlink_pkg.sv).
namespace tbl {
constexpr uint32_t ROWS      = 32;     // per table
constexpr uint32_t HDR_BASE  = 128;
constexpr uint32_t PROG_BASE = 144;
constexpr uint32_t PROG_MAX  = 16;
constexpr uint32_t T_REC     = 17;     // cycles between back-to-back records
constexpr int RT_SYN = 0, RT_FRM = 1;

inline uint64_t row(uint64_t tick, bool rx, int rtype, int src, int dst,
                    int burst, int line) {
    return tick | (uint64_t(rx) << 21) | (uint64_t(rtype) << 22) |
           (uint64_t(src) << 24) | (uint64_t(dst) << 32) |
           (uint64_t(burst - 1) << 40) | (uint64_t(line) << 42);
}
inline uint64_t hdr(uint64_t barrier, uint64_t n_rows, uint64_t exp_mask) {
    return barrier | (n_rows << 16) | (exp_mask << 32);
}
inline uint64_t prog(uint64_t table, uint64_t rounds) {
    return table | (rounds << 32);
}
// What TBL_HASH accumulates per write (vfpga_top.svh).
inline uint64_t mix(uint32_t addr, uint64_t d) {
    unsigned n = addr & 63;
    uint64_t r = n ? (d << n) | (d >> (64 - n)) : d;
    return r ^ (0x0101010101010101ULL * (addr & 0xFF));
}
}

// Defaults for `qlink sched` (the two-card network: root + one controller).
namespace sched {
constexpr uint64_t ROUND_CYCLES = 391;  // 1.001 us at 390.625 MHz
constexpr uint64_t SYN_TICK     = 16;   // controller's SYN slot
constexpr uint64_t WIN          = 4;    // +- cycles: CDC jitter + lock residue
constexpr uint64_t FRM_TICK     = 128;  // root's FRM slot: after the barrier for D <= ~60
constexpr uint64_t BARRIER_PAD  = 8;    // guard after the last record's window
constexpr uint64_t START_LEAD   = 4;    // rounds between START and the first phase
constexpr uint64_t ANN_LEAD     = 2;    // rounds a phase switch is announced ahead
constexpr uint64_t FENCE_MARGIN = 8;    // fence checks this many ticks before round end
constexpr int      START_WAIT_S = 60;   // ctrl: how long to wait for the root's START
}

// CAL_CTRL bits. Write-side bits pulse; read-side bits report
// current status.
namespace cal {
constexpr uint64_t TRIGGER     = 1ULL << 0;  // W: start a new calibration
constexpr uint64_t RETRAIN_CLR = 1ULL << 1;  // W: clear retrain_sticky
// Read-side (overrides written values):
constexpr int VALID_BIT        = 0;          // 1 = cal_d trustworthy
constexpr int RETRAIN_STICKY   = 1;          // 1 = GT re-trained since clear
constexpr int STATE_LSB        = 2;          // bits [3:2] = FSM state (0..3)
constexpr int TICK_REQ_BIT     = 4;          // 1 = probe emission pending
constexpr int STATE_MASK       = 0x3;
// Short timeout for the host-side cal wait: at 1 µs frame cadence the
// RTT is a few µs; 100 ms is a comfortable upper bound.
constexpr int CAL_TIMEOUT_MS   = 100;
}

constexpr uint64_t DEFAULT_ROUNDS   = 100000;
constexpr uint64_t DEFAULT_INTERVAL = 391;    // 391 tx_clk @ 390.625 MHz = 1 us
constexpr int      LINK_TIMEOUT_MS  = 5000;

constexpr uint32_t FRAME_BYTES      = 64;
constexpr uint64_t DEFAULT_ITERS    = 1000;
constexpr int      RTT_TIMEOUT_MS   = 100;

// qlink clock: generator emits one frame every INTERVAL+1 tx_clk cycles; count
// frames against the host clock to measure the actual GT user clock.
constexpr uint64_t CLOCK_INTERVAL = 10000;
constexpr int      CLOCK_SECONDS  = 3;

// Candidate frequencies for the clock check. At 12.5 Gbps the natural
// reference is 156.25 MHz x 80, giving 390.625 MHz. The 16.1133 point is left
// in because an Aurora bitstream nearby declares that reference and surprises
// have reached hardware before.
constexpr double TXCLK_IF_12500_MHZ = 390.625;    // refclk 156.25,       x80
constexpr double TXCLK_IF_16113_MHZ = 402.832;    // refclk 161.1328125,  x100

}  // namespace qlink
