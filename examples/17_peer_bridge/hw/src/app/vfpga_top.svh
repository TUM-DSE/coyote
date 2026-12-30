// The peer bridge service owns the host stream; the application region is
// idle and terminates every interface locally.

import lynxTypes::*;

always_comb begin
    axis_host_send[0].tie_off_m();
    axis_host_recv[0].tready = 1'b1;
end
assign axis_host_send[0].tid = '0;

always_comb notify.tie_off_m();
always_comb sq_rd.tie_off_m();
always_comb sq_wr.tie_off_m();
always_comb cq_rd.tie_off_s();
always_comb cq_wr.tie_off_s();
always_comb axi_ctrl.tie_off_s();
