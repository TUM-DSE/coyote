/**
 * QLink port — the time-triggered core every node carries (paper §5.2-§5.5)
 *
 * A round counter, a window counter (tick within the round), and a timetable
 * that says what leaves and what lands at each tick. Nothing here reads a
 * record to decide where it goes: the slot is the address. The header is an
 * audit, and a record whose header disagrees with its slot is dropped and
 * counted.
 *
 * TIME. `tick` counts 0..round_cycles-1 in the transmit clock; `round`
 * increments on each wrap. The master (root) free-runs. A follower loads its
 * counters from the master's START record, shifted by its TICK-measured
 * one-way delay, and then keeps them locked: every accepted FRM lands some
 * cycles off its expected arrival, and the average error over LOCK_N records
 * holds the tick for a cycle (follower ahead) or skips one (behind). This is
 * a digital lock on the counter standing in for the paper's recovered clock
 * and DPLL, which the two-U280 rig does not have.
 *
 * LAUNCH. Rows are sorted by tick. A launch row is due when tick >= row tick;
 * a burst of 1-4 records goes out back to back. CTL (TICK, START) is
 * gap-fill: `ctl_ok` is high only when no launch row is due within
 * CTL_GUARD cycles.
 *
 * LATCH. A latch row expects record k of its burst at
 *     row tick + cal_d + k*T_REC
 * and accepts it within +-win cycles, if its TYPE/SRC/DST match the row and
 * its PHASE is the phase in force for the ROUND it carries. Arrivals outside
 * every window are counted as unscheduled. A window that closes empty is a
 * row miss. With no valid calibration nothing is latched: records on a lane
 * whose delay is unknown are erasures until TICK re-measures it.
 *
 * PHASES. The node holds up to N_TBL tables and a phase program (table,
 * rounds). Only the round r0 at which a phase starts is bound at run time:
 * the root announces (next phase, r0) ann_lead rounds ahead in a CTL_ANN
 * record once per round, every node switches at the start of r0, and a node
 * that missed the announcement resyncs from the current-phase report the
 * CTL_ANN carries otherwise. ann_tx_req asks the integrator to send this
 * port's (ann_phase, ann_r0) once per round in a gap -- the root always, a hub
 * to its children -- and only while the copy still lands ANN_MARGIN cycles
 * before the wrap. A follower's request is simply never acked. FRM payload is never read for phase, so a hub can relay
 * any FRM; FRM arrival times still drive the follower lock.
 * Announcing PHASE_NONE stops the schedule, so a finite program ends cleanly.
 *
 * Constraint the host must keep (the compiler's fit check): every latch
 * window ends inside the round (row tick + cal_d + burst*T_REC + win <
 * round_cycles), and row ticks are >= 8 so the walkers have fetched them.
 *
 * Portable: plain logic ports, one clock (the transmit clock).
 */

`timescale 1ns/1ps

module qlink_port
    import qlink_pkg::*;
    import qlink_round_pkg::*;
#(
    parameter int T_REC     = 17,   // cycles between back-to-back records
    parameter int CTL_GUARD = 24,   // a CTL record needs this much free wire
    parameter int LOCK_N    = 4,    // FRM arrivals averaged per lock decision
    parameter int LOCK_TH   = 2,    // |sum of errors| that triggers a correction
    parameter logic [31:0] LANE_EN = 32'h0000_0001, // lanes this port serves; default: lane 0 only
    parameter int ANN_MARGIN = 8    // CTL_ANN must land this many cycles before the wrap
) (
    input  logic        clk,
    input  logic        rstn,
    input  logic        clr,

    // ---- configuration (static while sched_en is set)
    input  logic        sched_en,
    input  logic        master,
    input  logic [15:0] round_cycles,
    input  logic [7:0]  win,
    input  logic [7:0]  prog_len,
    input  logic [7:0]  start_lead,
    input  logic [7:0]  ann_lead,
    input  logic [15:0] fault_syn_n,     // drop every Nth SYN launch (0 = off)
    input  logic [15:0] fault_frm_n,     // drop every Nth FRM launch (0 = off)
    input  logic        cal_valid,
    input  logic [15:0] cal_d,
    input  logic        start_req,       // master: begin the program

    // ---- table RAM, three read ports, data two cycles after the address
    output logic [7:0]  tx_ra,
    input  logic [63:0] tx_rd,
    output logic [7:0]  rx_ra,
    input  logic [63:0] rx_rd,
    output logic [7:0]  cf_ra,
    input  logic [63:0] cf_rd,

    // ---- time and phase
    output logic [31:0] round,
    output logic [15:0] tick,
    output logic        new_round,       // pulse: tick wrapped this cycle
    output logic        running,
    output logic [7:0]  cur_phase,
    output logic [7:0]  prev_phase,
    output logic [31:0] phase_start,
    output logic        pend_v,
    output logic [7:0]  pend_phase,
    output logic [31:0] pend_r0,
    output logic        phase_sw,        // pulse: a phase was applied
    output logic        barrier,         // pulse: close this round's barrier
    output logic [31:0] exp_mask,

    // ---- scheduled launch (to the TX arbiter)
    output logic        launch_req,
    output logic [1:0]  l_rtype,
    output logic [7:0]  l_src,
    output logic [7:0]  l_dst,
    output logic [9:0]  l_line,
    output logic [4:0]  l_lane,
    output logic [3:0]  l_seq,
    output logic [3:0]  l_count,
    input  logic        launch_ack,
    output logic        ctl_ok,
    output logic        start_tx_req,
    input  logic        start_tx_ack,
    output logic        ann_tx_req,      // once per round while running
    input  logic        ann_tx_ack,
    output logic [7:0]  ann_phase,       // pending (phase, r0), else current
    output logic [31:0] ann_r0,

    // ---- arrivals: CRC-good records, already in this clock
    input  logic        arr_valid,
    input  logic [3:0]  arr_type,
    input  logic [3:0]  arr_flags,
    input  logic [7:0]  arr_src,
    input  logic [7:0]  arr_dst,
    input  logic [7:0]  arr_phase,
    input  logic [31:0] arr_round,
    input  logic [PAYLOAD_BITS-1:0] arr_payload,

    // ---- latch: combinational, valid in the arr_valid cycle
    output logic        lat_valid,
    output logic [1:0]  lat_rtype,
    output logic [9:0]  lat_line,
    output logic [4:0]  lat_lane,
    output logic        lat_fwd,
    output logic [4:0]  rx_lane,

    // ---- counters
    output logic [31:0] c_launch, c_late, c_latch, c_unsched, c_hdr_bad,
    output logic [31:0] c_row_miss, c_cal_stale, c_dropped, c_phase_sw,
    output logic [31:0] c_start_rx, c_slip, c_skip, c_lock_err, c_resync,
    output logic [31:0] c_phase_late
);

    // =====================================================================
    // Active table state (loaded at each phase switch)
    // =====================================================================
    logic [1:0]  cur_tbl;
    logic [31:0] cur_nrounds;
    logic [15:0] barrier_tick;
    logic [7:0]  n_rows;

    // =====================================================================
    // START (follower side): reload time from the master's record
    // =====================================================================
    wire        arr_start = arr_valid && arr_type == TYPE_CTL && arr_flags == CTL_START;
    wire        start_rx  = arr_start && sched_en && !master;
    wire        start_load = start_rx && cal_valid;
    wire [31:0] st_r_start = arr_payload[31:0];
    wire [31:0] st_lround  = arr_payload[63:32];
    wire [15:0] st_ltick   = arr_payload[79:64];
    // START reload, pipelined one cycle.  st_round = st_lround + carry is a
    // 32-bit add fed by the st_t >= round_cycles compare, and in the arrival
    // cycle that whole cone (arr_payload -> st_t -> compare -> round add ->
    // round_reg) was the worst setup path at the GT clock.  Split it: cycle N
    // forms st_t from the record and registers it; cycle N+1 does the compare,
    // the round add and the load.  The load now lands one cycle later than
    // before, so the follower's tick must track one extra master cycle: the
    // old "+1 because the write is seen one cycle later" becomes +2.
    logic        start_load_q;
    logic [16:0] st_t_q;
    logic [31:0] st_lround_q, st_r_start_q;

    always_ff @(posedge clk) begin
        if (!rstn || !sched_en) begin
            start_load_q <= 1'b0;
            st_t_q       <= '0;
            st_lround_q  <= '0;
            st_r_start_q <= '0;
        end else begin
            start_load_q <= start_load;
            st_t_q       <= {1'b0, st_ltick} + {1'b0, cal_d} + 17'd2;
            st_lround_q  <= st_lround;
            st_r_start_q <= st_r_start;
        end
    end

    wire        st_carry_q = st_t_q >= {1'b0, round_cycles};
    wire [15:0] st_tick_q  = st_carry_q ? 16'(st_t_q - {1'b0, round_cycles}) : st_t_q[15:0];
    wire [31:0] st_round_q = st_carry_q ? st_lround_q + 32'd1 : st_lround_q;

    // =====================================================================
    // Timebase
    // =====================================================================
    logic hold_pend, skip_pend;
    wire  do_hold = hold_pend;
    // Suppress wrap/skip in the load cycle of the pipelined START reload;
    // otherwise a tick sitting at the wrap boundary would pulse new_round and
    // restart the walkers just as the counters are overwritten. (A wrap or
    // skip in the arrival cycle is harmless: the load overwrites it next
    // cycle -- and keeping the arrival out of this cone keeps the record's
    // arrival off new_round's fanout.) The round-length bounds are static,
    // so they are registered rather than subtracted on every compare.
    logic [15:0] rc_m1, rc_m2;
    always_ff @(posedge clk) begin
        rc_m1 <= round_cycles - 16'd1;
        rc_m2 <= round_cycles - 16'd2;
    end
    wire  do_wrap = !start_load_q && !do_hold && (tick >= rc_m1);
    wire  do_skip = !start_load_q && !do_hold && !do_wrap && skip_pend && (tick < rc_m2);
    assign new_round = sched_en && do_wrap;

    always_ff @(posedge clk) begin
        if (!rstn || !sched_en) begin
            tick  <= '0;
            round <= '0;
        end else if (start_load_q) begin
            tick  <= st_tick_q;
            round <= st_round_q;
        end else if (do_hold) begin
            tick  <= tick;
        end else if (do_wrap) begin
            tick  <= '0;
            round <= round + 32'd1;
        end else if (do_skip) begin
            tick  <= tick + 16'd2;
        end else begin
            tick  <= tick + 16'd1;
        end
    end

    // =====================================================================
    // Phase-program prefetch: (table, rounds) of pend_phase, then that
    // table's header. Restarts if pend_phase changes underneath it.
    // =====================================================================
    typedef enum logic [2:0] { CF_IDLE, CF_PW, CF_PR, CF_HW, CF_HR, CF_READY } cf_e;
    cf_e         cf_state;
    logic [7:0]  nx_for;
    logic [1:0]  nx_tbl;
    logic [31:0] nx_nrounds, nx_exp;
    logic [15:0] nx_barrier;
    logic [7:0]  nx_nrows;
    logic        cf_restart;   // set by the phase block when pend changes

    always_ff @(posedge clk) begin
        if (!rstn || !sched_en || cf_restart) begin
            cf_state <= CF_IDLE;
            cf_ra    <= '0;
        end else begin
            case (cf_state)
                CF_IDLE: if (pend_v) begin
                    nx_for <= pend_phase;
                    if (pend_phase == PHASE_NONE) cf_state <= CF_READY;
                    else begin
                        cf_ra    <= 8'(PROG_BASE) + {4'd0, pend_phase[3:0]};
                        cf_state <= CF_PW;
                    end
                end
                CF_PW: cf_state <= CF_PR;
                CF_PR: begin
                    nx_tbl     <= cf_rd[1:0];
                    nx_nrounds <= cf_rd[63:32];
                    cf_ra      <= 8'(HDR_BASE) + {6'd0, cf_rd[1:0]};
                    cf_state   <= CF_HW;
                end
                CF_HW: cf_state <= CF_HR;
                CF_HR: begin
                    nx_barrier <= cf_rd[15:0];
                    nx_nrows   <= (cf_rd[23:16] > 8'(TBL_ROWS)) ? 8'(TBL_ROWS) : cf_rd[23:16];
                    nx_exp     <= cf_rd[63:32];
                    cf_state   <= CF_READY;
                end
                default: ;
            endcase
        end
    end

    // =====================================================================
    // Phase state: START, announcements, switching
    // =====================================================================
    // CTL_ANN fields (received), and the FRM arrivals the lock averages.
    wire        ann_rx   = arr_valid && arr_type == TYPE_CTL && arr_flags == CTL_ANN &&
                           !master && running;
    wire [7:0]  an_phase = arr_payload[7:0];
    wire [31:0] an_r0    = arr_payload[39:8];
    wire        an_next  = round_lt(round, an_r0);
    wire        frm_lat  = lat_valid && lat_rtype == RT_FRM;

    assign ann_phase = pend_v ? pend_phase : cur_phase;
    assign ann_r0    = pend_v ? pend_r0    : phase_start;

    // A CTL_ANN must arrive (tick + cal_d + T_REC) inside the round it was
    // sent in, with ANN_MARGIN left for the receiver's prefetch; otherwise a
    // next-phase copy would land in r0 and read as a report. Registered (one
    // cycle stale, hence the +1) to keep the add off the launch path.
    logic ann_pend, ann_fits;
    always_ff @(posedge clk)
        ann_fits <= {1'b0, tick} + {1'b0, cal_d} + 17'(T_REC + ANN_MARGIN + 1) <
                    {1'b0, round_cycles};
    assign ann_tx_req = ann_pend && ann_fits;

    wire        due_apply = pend_v && do_wrap && round_geq(round + 32'd1, pend_r0);
    wire        can_apply = cf_state == CF_READY && nx_for == pend_phase;
    wire [31:0] next_r0   = phase_start + cur_nrounds;
    wire [7:0]  next_ph   = ({1'b0, cur_phase} + 9'd1 < {1'b0, prog_len}) ?
                            cur_phase + 8'd1 : PHASE_NONE;

    always_ff @(posedge clk) begin
        cf_restart <= 1'b0;
        phase_sw   <= 1'b0;
        if (!rstn || !sched_en) begin
            running      <= 1'b0;
            cur_phase    <= PHASE_NONE;
            prev_phase   <= PHASE_NONE;
            phase_start  <= '0;
            pend_v       <= 1'b0;
            pend_phase   <= PHASE_NONE;
            pend_r0      <= '0;
            cur_tbl      <= '0;
            cur_nrounds  <= '0;
            barrier_tick <= '0;
            n_rows       <= '0;
            exp_mask     <= '0;
            start_tx_req <= 1'b0;
            ann_pend     <= 1'b0;
        end else begin
            if (start_tx_ack) start_tx_req <= 1'b0;
            // Once per running round, including the round running rises in.
            if (new_round && (running || (due_apply && can_apply && pend_phase != PHASE_NONE)))
                ann_pend <= 1'b1;
            else if (ann_tx_ack) ann_pend <= 1'b0;

            // Master: START names the first phase's r0 start_lead rounds out.
            if (master && start_req && !running && !pend_v) begin
                pend_v       <= 1'b1;
                pend_phase   <= 8'd0;
                pend_r0      <= round + {24'd0, start_lead};
                start_tx_req <= 1'b1;
                cf_restart   <= 1'b1;
            end

            // Master: announce the next phase ann_lead rounds before it.
            if (master && running && !pend_v && cur_nrounds != 0 &&
                round_geq(round + {24'd0, ann_lead}, next_r0)) begin
                pend_v     <= 1'b1;
                pend_phase <= next_ph;
                pend_r0    <= next_r0;
                cf_restart <= 1'b1;
            end

            // Follower: START reloads time (timebase above) and arms phase 0.
            // Keyed on the pipelined strobe so the phase arm lands the same
            // cycle as the counter reload. start_tx_req offers the integrator
            // a relay of START (with this node's own time) to its children.
            if (start_load_q) begin
                running    <= 1'b0;
                start_tx_req <= 1'b1;
                pend_v     <= 1'b1;
                pend_phase <= 8'd0;
                pend_r0    <= st_r_start_q;
                cf_restart <= 1'b1;
            end

            // Follower: a CTL_ANN carries either (next phase, r0) or a
            // report of the current phase; the latter resyncs a node that
            // missed an announcement.
            if (ann_rx) begin
                if (an_next) begin
                    if (!pend_v || pend_phase != an_phase || pend_r0 != an_r0) begin
                        pend_v     <= 1'b1;
                        pend_phase <= an_phase;
                        pend_r0    <= an_r0;
                        cf_restart <= 1'b1;
                    end
                end else if (an_phase != cur_phase && !pend_v) begin
                    pend_v     <= 1'b1;
                    pend_phase <= an_phase;
                    pend_r0    <= round + 32'd2;
                    cf_restart <= 1'b1;
                end
            end

            // Switch at the start of r0, if the prefetch is done; otherwise
            // slip the switch a round and count it.
            if (due_apply) begin
                if (can_apply) begin
                    prev_phase   <= running ? cur_phase : PHASE_NONE;
                    cur_phase    <= pend_phase;
                    phase_start  <= round + 32'd1;
                    running      <= pend_phase != PHASE_NONE;
                    cur_tbl      <= nx_tbl;
                    cur_nrounds  <= nx_nrounds;
                    barrier_tick <= nx_barrier;
                    n_rows       <= nx_nrows;
                    exp_mask     <= nx_exp;
                    pend_v       <= 1'b0;
                    cf_restart   <= 1'b1;
                    phase_sw     <= 1'b1;
                end else begin
                    pend_r0 <= round + 32'd2;
                end
            end
        end
    end

    // Barrier: once per round at barrier_tick (>= so a skipped tick cannot
    // lose it).
    logic b_done;
    assign barrier = running && !b_done && !new_round && tick >= barrier_tick &&
                     barrier_tick != 0;
    always_ff @(posedge clk) begin
        if (!rstn || !sched_en || new_round) b_done <= 1'b0;
        else if (barrier)                    b_done <= 1'b1;
    end

    // =====================================================================
    // TX walker: next launch row of the active table
    // =====================================================================
    typedef enum logic [2:0] { W_DONE, W_ADDR, W_WAIT, W_EVAL, W_HAVE } w_e;
    w_e          tw;
    logic [7:0]  tw_ptr;
    logic [63:0] tw_row;
    logic [3:0]  tw_seq;
    logic [15:0] drop_cnt_syn, drop_cnt_frm;

    wire        tw_due   = running && tw == W_HAVE && tick >= row_tick(tw_row);
    wire        tw_syn   = row_type(tw_row) == RT_SYN;
    wire [15:0] fault_n  = tw_syn ? fault_syn_n : fault_frm_n;
    wire [15:0] drop_cnt = tw_syn ? drop_cnt_syn : drop_cnt_frm;
    // drop_arm (registered): the current row's next launch is the Nth, to be
    // dropped. Set where the row is loaded (W_EVAL) and after every step, so it
    // is current whenever tw_due can be high; keeps the counter compare off
    // the launch path. fsyn_m1/ffrm_m1: the static N-1.
    logic       drop_arm;
    logic [15:0] fsyn_m1, ffrm_m1;
    always_ff @(posedge clk) begin
        fsyn_m1 <= fault_syn_n - 16'd1;
        ffrm_m1 <= fault_frm_n - 16'd1;
    end
    wire        drop_now = tw_due && drop_arm;
    wire        tw_step  = launch_ack || drop_now;

    assign launch_req = tw_due && !drop_now;
    assign l_rtype    = row_type(tw_row);
    assign l_src      = row_src(tw_row);
    assign l_dst      = row_dst(tw_row);
    assign l_line     = row_line(tw_row);
    assign l_lane     = row_lane(tw_row);
    assign l_seq      = tw_seq;
    assign l_count    = {2'd0, row_burst(tw_row)} + 4'd1;

    always_ff @(posedge clk) begin
        if (!rstn || !sched_en) begin
            tw           <= W_DONE;
            tw_ptr       <= '0;
            tw_row       <= '0;
            tw_seq       <= '0;
            tx_ra        <= '0;
            drop_cnt_syn <= '0;
            drop_cnt_frm <= '0;
            drop_arm     <= 1'b0;
        end else if (new_round) begin
            tw     <= W_ADDR;
            tw_ptr <= '0;
            tw_seq <= '0;
        end else begin
            case (tw)
                W_ADDR: if (!running || tw_ptr >= n_rows) tw <= W_DONE;
                        else begin
                            tx_ra <= {1'b0, cur_tbl, 5'd0} + tw_ptr;
                            tw    <= W_WAIT;
                        end
                W_WAIT: tw <= W_EVAL;
                W_EVAL: begin
                    tw_row   <= tx_rd;
                    tw_seq   <= '0;
                    drop_arm <= (row_type(tx_rd) == RT_SYN)
                              ? fault_syn_n != 0 && drop_cnt_syn == fsyn_m1
                              : fault_frm_n != 0 && drop_cnt_frm == ffrm_m1;
                    if (!row_rx(tx_rd) && LANE_EN[row_lane(tx_rd)] &&
                        row_type(tx_rd) != RT_CTL && row_type(tx_rd) != 2'd3)
                        tw <= W_HAVE;
                    else begin
                        tw_ptr <= tw_ptr + 8'd1;
                        tw     <= W_ADDR;
                    end
                end
                W_HAVE: if (tw_step) begin
                    if (fault_n != 0) begin
                        if (tw_syn) drop_cnt_syn <= drop_now ? '0 : drop_cnt_syn + 16'd1;
                        else        drop_cnt_frm <= drop_now ? '0 : drop_cnt_frm + 16'd1;
                    end
                    // the next record of a burst: armed if the new count is N-1
                    drop_arm <= fault_n != 0 &&
                                (drop_now ? 16'd0 : drop_cnt + 16'd1) == (tw_syn ? fsyn_m1 : ffrm_m1);
                    if (tw_seq == {2'd0, row_burst(tw_row)}) begin
                        tw_ptr <= tw_ptr + 8'd1;
                        tw     <= W_ADDR;
                    end else begin
                        tw_seq <= tw_seq + 4'd1;
                    end
                end
                default: ;
            endcase
        end
    end

    // CTL may launch only into free wire: no launch row due within
    // CTL_GUARD cycles and, past the last row, room before the round ends.
    assign ctl_ok = !running ||
                    (tw == W_HAVE && row_tick(tw_row) >= tick + 16'(CTL_GUARD)) ||
                    (tw == W_DONE && tick + 16'(CTL_GUARD) < round_cycles);

    // =====================================================================
    // RX walker: next latch row and its arrival window
    // =====================================================================
    w_e          rw;
    logic [7:0]  rw_ptr;
    logic [63:0] rw_row;
    logic [3:0]  rw_seq;

    // Expected arrival of record rw_seq of the current latch row,
    //     ek = row tick + cal_d + rw_seq*T_REC,
    // held in a register (ek_r) instead of recomputed every cycle: it only
    // changes when the walker loads a new row (W_EVAL) or steps the burst
    // (W_HAVE), so the row-tick + cal_d adder and the burst multiply leave the
    // combinational cone that used to run row -> subtract -> lock -> skip_pend.
    // The burst term is an accumulator (+T_REC per record), not a multiply.
    logic [15:0] ek_r;
    wire [16:0] ekp    = {1'b0, ek_r};
    wire [16:0] tkp    = {1'b0, tick};
    wire        in_win = running && rw == W_HAVE &&
                         tkp + {9'd0, win} >= ekp && tkp <= ekp + {9'd0, win};
    wire        closed = running && rw == W_HAVE && tkp > ekp + {9'd0, win};

    wire        arr_data  = arr_valid && (arr_type == TYPE_SYN || arr_type == TYPE_FRM);
    wire        rw_is_syn = row_type(rw_row) == RT_SYN;
    wire        phase_ok  = round_geq(arr_round, phase_start) ? arr_phase == cur_phase
                                                               : arr_phase == prev_phase;
    wire        hdr_ok    = arr_type == (rw_is_syn ? TYPE_SYN : TYPE_FRM) &&
                            arr_src == row_src(rw_row) && arr_dst == row_dst(rw_row) &&
                            phase_ok &&
                            (!rw_is_syn || syn_seq(arr_payload) == rw_seq);

    assign lat_valid = arr_data && cal_valid && in_win && hdr_ok;
    assign lat_rtype = row_type(rw_row);
    assign lat_line  = row_line(rw_row) + {6'd0, rw_seq};
    assign lat_lane  = row_lane(rw_row);
    assign lat_fwd   = row_fwd(rw_row);
    assign rx_lane   = row_lane(rw_row);

    wire rw_take = (arr_data && cal_valid && in_win) || (!(arr_data && in_win) && closed);

    always_ff @(posedge clk) begin
        if (!rstn || !sched_en) begin
            rw     <= W_DONE;
            rw_ptr <= '0;
            rw_row <= '0;
            rw_seq <= '0;
            rx_ra  <= '0;
            ek_r   <= '0;
        end else if (new_round) begin
            rw     <= W_ADDR;
            rw_ptr <= '0;
            rw_seq <= '0;
        end else begin
            case (rw)
                W_ADDR: if (!running || rw_ptr >= n_rows) rw <= W_DONE;
                        else begin
                            rx_ra <= {1'b0, cur_tbl, 5'd0} + rw_ptr;
                            rw    <= W_WAIT;
                        end
                W_WAIT: rw <= W_EVAL;
                W_EVAL: begin
                    rw_row <= rx_rd;
                    rw_seq <= '0;
                    ek_r   <= row_tick(rx_rd) + cal_d;   // seq 0: + 0*T_REC
                    if (row_rx(rx_rd) && LANE_EN[row_lane(rx_rd)] &&
                        (row_type(rx_rd) == RT_SYN || row_type(rx_rd) == RT_FRM))
                        rw <= W_HAVE;
                    else begin
                        rw_ptr <= rw_ptr + 8'd1;
                        rw     <= W_ADDR;
                    end
                end
                W_HAVE: if (rw_take) begin
                    if (rw_seq == {2'd0, row_burst(rw_row)}) begin
                        rw_ptr <= rw_ptr + 8'd1;
                        rw     <= W_ADDR;
                    end else begin
                        rw_seq <= rw_seq + 4'd1;
                        ek_r   <= ek_r + 16'(T_REC);     // next record of the burst
                    end
                end
                default: ;
            endcase
        end
    end

    // =====================================================================
    // Follower lock: average FRM arrival error, correct by one cycle
    // =====================================================================
    wire signed [18:0] err_full = $signed({3'b0, tick}) - $signed({3'b0, ek_r});
    wire signed [7:0]  err      = (err_full > 19'sd127)  ? 8'sd127  :
                                  (err_full < -19'sd128) ? -8'sd128 : 8'(err_full);
    logic signed [11:0] lock_acc;
    logic [3:0]         lock_n;
    localparam logic signed [11:0] TH = 12'(LOCK_TH);
    // The measured error is registered and accumulated a cycle later (keeps the
    // tick - ek subtract, the saturation and the accumulate in separate cycles);
    // a correction lands one cycle later, immaterial at one per LOCK_N FRMs.
    logic               lk_v;
    logic signed [7:0]  lk_err;
    always_ff @(posedge clk) begin
        lk_v   <= rstn && sched_en && !start_load_q && !master && frm_lat;
        lk_err <= err;
    end
    wire signed [11:0]  lock_sum = lock_acc + 12'(lk_err);   // lk_err sign-extends

    always_ff @(posedge clk) begin
        if (!rstn || !sched_en || start_load_q) begin
            lock_acc  <= '0;
            lock_n    <= '0;
            hold_pend <= 1'b0;
            skip_pend <= 1'b0;
        end else begin
            if (do_hold) hold_pend <= 1'b0;
            if (do_skip) skip_pend <= 1'b0;
            if (lk_v) begin
                if (lock_n == 4'(LOCK_N - 1)) begin
                    if (lock_sum >= TH)       hold_pend <= 1'b1;
                    else if (lock_sum <= -TH) skip_pend <= 1'b1;
                    lock_acc <= '0;
                    lock_n   <= '0;
                end else begin
                    lock_acc <= lock_sum;
                    lock_n   <= lock_n + 4'd1;
                end
            end
        end
    end

    // =====================================================================
    // Counters
    // =====================================================================
    always_ff @(posedge clk) begin
        if (!rstn || clr) begin
            c_launch <= '0; c_late <= '0; c_latch <= '0; c_unsched <= '0;
            c_hdr_bad <= '0; c_row_miss <= '0; c_cal_stale <= '0; c_dropped <= '0;
            c_phase_sw <= '0; c_start_rx <= '0; c_slip <= '0; c_skip <= '0;
            c_lock_err <= '0; c_resync <= '0; c_phase_late <= '0;
        end else begin
            if (launch_ack) c_launch <= c_launch + 32'd1;
            // Two late causes can coincide (a burst acked past its tick, and a
            // wrap with a launch row still pending); count both, not one.
            c_late <= c_late +
                32'((launch_ack && tw_seq == 0 && tick > row_tick(tw_row)) ? 1 : 0) +
                32'((new_round && tw == W_HAVE) ? 1 : 0);
            if (drop_now) c_dropped <= c_dropped + 32'd1;

            if (arr_data && sched_en && running) begin
                if (!cal_valid)  c_cal_stale <= c_cal_stale + 32'd1;
                else if (in_win) begin
                    if (hdr_ok) c_latch   <= c_latch + 32'd1;
                    else        c_hdr_bad <= c_hdr_bad + 32'd1;
                end
                else             c_unsched <= c_unsched + 32'd1;
            end
            if ((!(arr_data && in_win) && closed) || (new_round && rw == W_HAVE))
                c_row_miss <= c_row_miss + 32'd1;

            if (start_rx) begin
                if (cal_valid) c_start_rx  <= c_start_rx + 32'd1;
                else           c_cal_stale <= c_cal_stale + 32'd1;
            end
            if (phase_sw) c_phase_sw <= c_phase_sw + 32'd1;
            if (due_apply && !can_apply) c_phase_late <= c_phase_late + 32'd1;
            if (ann_rx && !an_next && an_phase != cur_phase && !pend_v)
                c_resync <= c_resync + 32'd1;
            if (do_hold && running) c_slip <= c_slip + 32'd1;
            if (do_skip && running) c_skip <= c_skip + 32'd1;
            if (!master && frm_lat) c_lock_err <= 32'(err);
        end
    end

endmodule
