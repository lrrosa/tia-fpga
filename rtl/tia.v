// tia.v -- Television Interface Adaptor, top level.
//
// Copyright 2026 Leonardo Roman da Rosa
// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// A replacement for the Atari 2600's C010444 / C010444D.
//
// CLOCKING. The real chip is clocked directly by the 3.58 MHz colour clock on
// pin 11 and uses both of its edges: the horizontal counter runs off one,
// while MOTCK -- the clock for every movable object -- is the other. An FPGA
// design that used both edges would be awkward to time, so this core takes a
// faster system clock and treats the colour clock as a signal to be
// oversampled. Everything that happens on a colour clock edge in the original
// happens here on the first system clock after that edge, as a clock enable.
//
// That costs one system clock of latency against the die and buys a single
// clock domain, single edge, no gated clocks. On the board both come
// from the console's own 3.579545 MHz crystal -- a PLL multiplies it into
// `clk` and tia_board.v counts that back down into `clk0` -- so the core stays
// locked to the machine it is plugged into rather than free-running.
//
// PADS. Only D7 and D6 are ever driven by the chip; the other six data lines
// are inputs, which is why reads of the collision and input registers leave
// the low six bits at whatever the bus was last holding. The luminance,
// colour, sync and blank outputs are given here as their drive-low controls
// so they line up one for one with the wires Sim2600 exposes.
//
// Where this file makes a timing claim that is not in Towers' notes, it was
// measured against Sim2600. sim/README.md lists them, with the traces.

`include "tia_defs.vh"

module tia (
    input  wire       clk,           // system clock, oversamples the colour clock
    input  wire       rst_n,

    // ------------------------------------------------------------ clock pins
    input  wire       clk0,          // pin 11, 3.579545 MHz colour clock
    input  wire       clk2,          // pin 26, phase 2 from the 6507
    output wire       ph0,           // pin 27, phase 0 to the 6507

    // -------------------------------------------------------------- bus pins
    input  wire [5:0] ab,            // A0..A5
    input  wire [7:0] db_in,
    output wire [7:0] db_out,        // only bits 7 and 6 are meaningful
    output wire       db_oe,
    input  wire       cs0_n,
    input  wire       cs1,
    input  wire       cs2_n,
    input  wire       cs3_n,
    input  wire       rw,            // 1 = the 6507 is reading
    output wire       rdy_low,       // 1 = pull the 6507's RDY to ground

    // ------------------------------------------------------------ input pins
    input  wire [5:0] inpt,          // I0..I5

    // ------------------------------------------------------- video and audio
    output wire       sync_low,      // 1 = pull the SYNC pad low
    output wire [2:0] lum,           // luminance, 1 = pad driven high
    output wire [3:0] col,           // colour index selecting the chroma phase
    output wire       blank,         // 1 = blanked (HBLANK or VBLANK)
    output wire       cburst,        // colour burst window
    output wire [3:0] au0,           // weighted taps of the AUD0 pad
    output wire [3:0] au1
);

    // ===================================================== colour clock edges
    reg clk0_d;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) clk0_d <= 1'b0;
        else        clk0_d <= clk0;
    end

    wire ce_rise =  clk0 & ~clk0_d;
    wire ce_fall = ~clk0 &  clk0_d;

    // ======================================================== phase 0 to CPU
    // The colour clock divided by three, counted on BOTH edges: the die's PH0
    // is high for three half colour clocks and low for three, a clean 50 per
    // cent duty cycle that a divider clocked on one edge alone cannot make.
    //
    // Towers mentions "some auto-synchronisation between the two-phase clock
    // and the div-by-3 counter for the CPU clock" without pinning it down.
    // The traces do: PH0 rises on exactly the half clock where HBLANK starts,
    // every line without exception. So the horizontal counter reloads the
    // divider, and the CPU phase cannot drift against the picture.
    //
    // RSYNC is the one exception. Its restart comes seven half clocks after
    // the last half clock its strobe shares with PH0 low (tia_hcount.v), and
    // the divider is cleared one colour clock before that, then reloaded at
    // the restart as at any line start. With Sim2600's wiring of CLK2 that
    // cuts both halves of PH0 to two half clocks; with the console's the
    // restart falls where PH0 was due to rise anyway and nothing is cut.
    wire      shb, rsync_pre;              // from the horizontal counter
    reg [2:0] div6;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)                   div6 <= 3'd3;
        else if (shb)                 div6 <= 3'd3;
        else if (rsync_pre)           div6 <= 3'd0;
        else if (ce_rise || ce_fall)  div6 <= (div6 == 3'd5) ? 3'd0 : div6 + 3'd1;
    end
    assign ph0 = (div6 >= 3'd3);

    // ============================================================= bus cycle
    wire cs = ~cs0_n & cs1 & ~cs2_n & ~cs3_n;

    reg clk2_d;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) clk2_d <= 1'b0;
        else        clk2_d <= clk2;
    end
    wire clk2_fall = ~clk2 &  clk2_d;
    wire ce_any    = ce_rise | ce_fall;

    // The 6507 holds address and data valid through phase 2; the TIA takes
    // them on its falling edge.
    wire wr = cs & ~rw & clk2_fall;

    // ====================================================== write registers
    reg        vsync_r, vblank_r;
    reg  [2:0] nusiz0, nusiz1;
    reg  [1:0] msize0, msize1;
    reg  [7:0] colup0, colup1, colupf, colubk;
    reg  [7:0] ctrlpf;
    reg        refp0, refp1;
    reg  [7:0] pf0, pf1, pf2;
    reg  [3:0] audc0, audc1;
    reg  [4:0] audf0, audf1;
    reg  [3:0] audv0, audv1;
    reg  [7:0] grp0_new, grp0_old, grp1_new, grp1_old;
    reg        enam0, enam1;
    reg        enabl_new, enabl_old;
    reg  [3:0] hmp0, hmp1, hmm0, hmm1, hmbl;
    reg        vdelp0, vdelp1, vdelbl;
    reg        resmp0, resmp1;
    reg        inpt_latch;            // VBLANK D6
    reg        inpt_dump;             // VBLANK D7

    // Strobes, one system clock wide.
    wire wsync_s  = wr & (ab == `TIA_WSYNC);
    wire rsync_s  = wr & (ab == `TIA_RSYNC);
    wire resp0_s  = wr & (ab == `TIA_RESP0);
    wire resp1_s  = wr & (ab == `TIA_RESP1);
    wire resm0_s  = wr & (ab == `TIA_RESM0);
    wire resm1_s  = wr & (ab == `TIA_RESM1);
    wire resbl_s  = wr & (ab == `TIA_RESBL);
    wire hmove_s  = wr & (ab == `TIA_HMOVE);
    wire hmclr_s  = wr & (ab == `TIA_HMCLR);
    wire cxclr_s  = wr & (ab == `TIA_CXCLR);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            vsync_r <= 1'b0;  vblank_r <= 1'b0;
            nusiz0  <= 3'd0;  nusiz1   <= 3'd0;
            msize0  <= 2'd0;  msize1   <= 2'd0;
            colup0  <= 8'd0;  colup1   <= 8'd0;
            colupf  <= 8'd0;  colubk   <= 8'd0;
            ctrlpf  <= 8'd0;
            refp0   <= 1'b0;  refp1    <= 1'b0;
            pf0     <= 8'd0;  pf1      <= 8'd0;  pf2 <= 8'd0;
            audc0   <= 4'd0;  audc1    <= 4'd0;
            audf0   <= 5'd0;  audf1    <= 5'd0;
            audv0   <= 4'd0;  audv1    <= 4'd0;
            grp0_new <= 8'd0; grp0_old <= 8'd0;
            grp1_new <= 8'd0; grp1_old <= 8'd0;
            enam0   <= 1'b0;  enam1    <= 1'b0;
            enabl_new <= 1'b0; enabl_old <= 1'b0;
            hmp0    <= 4'd0;  hmp1     <= 4'd0;
            hmm0    <= 4'd0;  hmm1     <= 4'd0;  hmbl <= 4'd0;
            vdelp0  <= 1'b0;  vdelp1   <= 1'b0;  vdelbl <= 1'b0;
            resmp0  <= 1'b0;  resmp1   <= 1'b0;
            inpt_latch <= 1'b0; inpt_dump <= 1'b0;
        end else begin
            if (hmclr_s) begin
                hmp0 <= 4'd0; hmp1 <= 4'd0;
                hmm0 <= 4'd0; hmm1 <= 4'd0; hmbl <= 4'd0;
            end

            if (wr) begin
                case (ab)
                `TIA_VSYNC:  vsync_r  <= db_in[1];
                `TIA_VBLANK: begin
                                vblank_r   <= db_in[1];
                                inpt_latch <= db_in[6];
                                inpt_dump  <= db_in[7];
                             end
                `TIA_NUSIZ0: begin nusiz0 <= db_in[2:0]; msize0 <= db_in[5:4]; end
                `TIA_NUSIZ1: begin nusiz1 <= db_in[2:0]; msize1 <= db_in[5:4]; end
                `TIA_COLUP0: colup0 <= db_in;
                `TIA_COLUP1: colup1 <= db_in;
                `TIA_COLUPF: colupf <= db_in;
                `TIA_COLUBK: colubk <= db_in;
                `TIA_CTRLPF: ctrlpf <= db_in;
                `TIA_REFP0:  refp0  <= db_in[3];
                `TIA_REFP1:  refp1  <= db_in[3];
                `TIA_PF0:    pf0    <= db_in;
                `TIA_PF1:    pf1    <= db_in;
                `TIA_PF2:    pf2    <= db_in;
                `TIA_AUDC0:  audc0  <= db_in[3:0];
                `TIA_AUDC1:  audc1  <= db_in[3:0];
                `TIA_AUDF0:  audf0  <= db_in[4:0];
                `TIA_AUDF1:  audf1  <= db_in[4:0];
                `TIA_AUDV0:  audv0  <= db_in[3:0];
                `TIA_AUDV1:  audv1  <= db_in[3:0];
                // The vertical delay registers are a shift chain: writing one
                // player's graphics latches the other player's, and the ball.
                `TIA_GRP0:   begin grp0_new <= db_in; grp1_old <= grp1_new; end
                `TIA_GRP1:   begin grp1_new <= db_in; grp0_old <= grp0_new;
                                   enabl_old <= enabl_new; end
                `TIA_ENAM0:  enam0 <= db_in[1];
                `TIA_ENAM1:  enam1 <= db_in[1];
                `TIA_ENABL:  enabl_new <= db_in[1];
                `TIA_HMP0:   hmp0 <= db_in[7:4];
                `TIA_HMP1:   hmp1 <= db_in[7:4];
                `TIA_HMM0:   hmm0 <= db_in[7:4];
                `TIA_HMM1:   hmm1 <= db_in[7:4];
                `TIA_HMBL:   hmbl <= db_in[7:4];
                `TIA_VDELP0: vdelp0 <= db_in[0];
                `TIA_VDELP1: vdelp1 <= db_in[0];
                `TIA_VDELBL: vdelbl <= db_in[0];
                `TIA_RESMP0: resmp0 <= db_in[1];
                `TIA_RESMP1: resmp1 <= db_in[1];
                default: ;
                endcase
            end
        end
    end

    // ================================================== horizontal counter
    wire        hblank, hsync, hc_cburst;
    wire        hc_p1, hc_p2, rhb, cntd, cnt_early, aud_a, aud_b, rdy_rel;
    wire        rhb_next, cnt_next, shb_next;
    wire        hmove_latch;
    wire [5:0]  hc_q;

    tia_hcount u_hcount (
        .clk         (clk),
        .rst_n       (rst_n),
        .ce_rise     (ce_rise),
        .ce_fall     (ce_fall),
        .rsync       (rsync_s),
        .ph0         (ph0),
        .hmove_latch (hmove_latch),
        .q           (hc_q),
        .p1          (hc_p1),
        .p2          (hc_p2),
        .hsync       (hsync),
        .hblank      (hblank),
        .cburst      (hc_cburst),
        .shb         (shb),
        .rdy_rel     (rdy_rel),
        .rsync_pre   (rsync_pre),
        .rhb         (rhb),
        .cntd        (cntd),
        .cnt_early   (cnt_early),
        .rhb_next    (rhb_next),
        .shb_next    (shb_next),
        .cnt_next    (cnt_next),
        .aud_a       (aud_a),
        .aud_b       (aud_b)
    );

    // RDY. WSYNC's strobe -- high for the three half clocks CLK2 is low
    // after the write -- sets a latch that pulls RDY low. What lets go of it
    // is a pulse the horizontal counter makes, eight half clocks long from
    // three before HBLANK starts: it clears the latch in whichever of those
    // half clocks the colour clock is low, the first of them one colour clock
    // before HBLANK. The same pulse is an input to WSYNC's own decode, so a
    // strobe overlapping it only takes once the pulse ends, and a strobe
    // entirely inside it is lost. Sim2600 names neither wire; the pulse is
    // N232.
    reg       rdy_low_r;
    reg [2:0] rel_cnt;
    reg [1:0] ws_cnt;
    wire      rel_now = rdy_rel | (rel_cnt != 3'd0);
    wire      ws_now  = wsync_s | (ws_cnt != 2'd0);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rel_cnt   <= 3'd0;
            ws_cnt    <= 2'd0;
            rdy_low_r <= 1'b0;
        end else begin
            if (rdy_rel)                         rel_cnt <= 3'd7;
            else if (ce_any && rel_cnt != 3'd0)  rel_cnt <= rel_cnt - 3'd1;
            if (wsync_s)                         ws_cnt  <= 2'd2;
            else if (ce_any && ws_cnt != 2'd0)   ws_cnt  <= ws_cnt - 2'd1;
            if (ce_any) begin
                if (rel_now && ce_fall)          rdy_low_r <= 1'b0;
                else if (ws_now && !rel_now)     rdy_low_r <= 1'b1;
            end
        end
    end
    assign rdy_low = rdy_low_r;

    // ========================================================== motion clock
    // MOTCK only runs while the picture is live. During HBLANK the object
    // counters keep whatever quarter-count they had, which is where sprite
    // wrap-around comes from, and it is also what lets HMOVE stuff extra
    // pulses down the same lines without fighting anything.
    //
    // Those pulses count while HBLANK is on, the HMOVE latch's extension to
    // LRHB included. Past it they merge into MOTCK (see tia_hmove.v): no
    // count, but the object steps on the falling edge the pads take it on,
    // half a colour clock ahead of its next MOTCK, and that MOTCK is
    // absorbed. An HMOVE in the middle of the visible line moves nothing, yet
    // at every one of its pulses the pads see the object a step ahead.
    wire       motck = ce_rise & ~hblank;
    wire [4:0] stuff, merge;

    // HBLANK as it stands after this half clock. HMOVE's grid only asks on an
    // H@2 of the horizontal counter, where HBLANK changes, so the counter's
    // own decodes answer it without waiting for the H@2 pulse -- which keeps
    // the phase divider out of every object's clock enable. An RSYNC restart
    // can land on the grid anywhere, so shb_next includes it. For the twelve
    // half clocks after one, the grid still falls where the old H@2s were,
    // but the counter has only just restarted and none of its decodes match.
    wire       hblank_next = shb_next ? 1'b1 : rhb_next ? 1'b0 : hblank;

    tia_hmove u_hmove (
        .clk         (clk),
        .rst_n       (rst_n),
        .ce_edge     (ce_rise | ce_fall),
        .p1          (hc_p1),
        .p2          (hc_p2),
        .shb         (shb),
        .hblank_next (hblank_next),
        .hmove       (hmove_s),
        .hmp0        (hmp0),
        .hmp1        (hmp1),
        .hmm0        (hmm0),
        .hmm1        (hmm1),
        .hmbl        (hmbl),
        .hmove_latch (hmove_latch),
        .stuff       (stuff),
        .merge       (merge)
    );

    // Each object's own MOTCK: a merged pulse steps it early, and the MOTCK
    // after it is absorbed.
    reg  [4:0] merged;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)  merged <= 5'd0;
        else         merged <= merge | (motck ? 5'd0 : merged);
    end
    wire [4:0] mot_obj = ({5{motck}} & ~merged) | merge;

    wire ce_p0 = mot_obj[4] | stuff[4];
    wire ce_p1 = mot_obj[3] | stuff[3];
    wire ce_m0 = mot_obj[2] | stuff[2];
    wire ce_m1 = mot_obj[1] | stuff[1];
    wire ce_bl = mot_obj[0] | stuff[0];

    // ============================================================== objects
    wire p0_p1, p0_p2, p1_p1, p1_p2;
    wire p0_pa, p1_pa, m0_pa, m1_pa;
    wire [1:0] m0_ph, m1_ph, bl_ph;
    wire p0_phase_a, p0_phase_b, p1_phase_a, p1_phase_b;
    wire m0_p2, m1_p2, bl_p2;
    wire p0_close, p0_med, p0_far, p0_main;
    wire p1_close, p1_med, p1_far, p1_main;
    wire m0_close, m0_med, m0_far, m0_main;
    wire m1_close, m1_med, m1_far, m1_main;
    wire bl_clear_now;
    wire [2:0] p0_scan, p1_scan;
    wire p0_fstob, p1_fstob;

    // RESMP parks a missile in the middle of its player's main copy. The die
    // decodes the lock at scan position 1 of that copy.
    wire m0_lock = resmp0 & (p0_scan == 3'd1) & ~p0_fstob;
    wire m1_lock = resmp1 & (p1_scan == 3'd1) & ~p1_fstob;

    tia_objcnt u_p0_cnt (
        .clk (clk), .rst_n (rst_n), .ce (ce_p0), .ce_free (ce_rise), .ce_any (ce_any), .reset (resp0_s), .lock (1'b0),
        .q (), .p1 (p0_p1), .p2 (p0_p2), .pa (p0_pa), .ph (),
        .dec_close (p0_close), .dec_med (p0_med),
        .dec_far (p0_far), .dec_main (p0_main), .clear_now (), .phase_a (p0_phase_a), .phase_b (p0_phase_b));

    tia_objcnt u_p1_cnt (
        .clk (clk), .rst_n (rst_n), .ce (ce_p1), .ce_free (ce_rise), .ce_any (ce_any), .reset (resp1_s), .lock (1'b0),
        .q (), .p1 (p1_p1), .p2 (p1_p2), .pa (p1_pa), .ph (),
        .dec_close (p1_close), .dec_med (p1_med),
        .dec_far (p1_far), .dec_main (p1_main), .clear_now (), .phase_a (p1_phase_a), .phase_b (p1_phase_b));

    tia_objcnt u_m0_cnt (
        .clk (clk), .rst_n (rst_n), .ce (ce_m0), .ce_free (ce_rise), .ce_any (ce_any), .reset (resm0_s), .lock (m0_lock),
        .q (), .p1 (), .p2 (m0_p2), .pa (m0_pa), .ph (m0_ph),
        .dec_close (m0_close), .dec_med (m0_med),
        .dec_far (m0_far), .dec_main (m0_main), .clear_now (), .phase_a (), .phase_b ());

    tia_objcnt u_m1_cnt (
        .clk (clk), .rst_n (rst_n), .ce (ce_m1), .ce_free (ce_rise), .ce_any (ce_any), .reset (resm1_s), .lock (m1_lock),
        .q (), .p1 (), .p2 (m1_p2), .pa (m1_pa), .ph (m1_ph),
        .dec_close (m1_close), .dec_med (m1_med),
        .dec_far (m1_far), .dec_main (m1_main), .clear_now (), .phase_a (), .phase_b ());

    tia_objcnt u_bl_cnt (
        .clk (clk), .rst_n (rst_n), .ce (ce_bl), .ce_free (ce_rise), .ce_any (ce_any), .reset (resbl_s), .lock (1'b0),
        .q (), .p1 (), .p2 (bl_p2), .pa (), .ph (bl_ph),
        .dec_close (), .dec_med (), .dec_far (), .dec_main (),
        .clear_now (bl_clear_now), .phase_a (), .phase_b ());

    wire px_p0, px_p1, px_m0, px_m1, px_bl, px_pf;

    tia_player u_p0 (
        .clk (clk), .rst_n (rst_n), .ce (ce_p0), .p1 (p0_p1), .p2 (p0_p2), .pa (p0_pa), .motck (mot_obj[4]), .ce_any (ce_any), .phase_a (p0_phase_a), .phase_b (p0_phase_b),
        .dec_close (p0_close), .dec_med (p0_med),
        .dec_far (p0_far), .dec_main (p0_main),
        .nusiz (nusiz0), .reflect (refp0), .vdel (vdelp0),
        .grp_new (grp0_new), .grp_old (grp0_old),
        .pixel (px_p0), .scan_pos (p0_scan), .fstob (p0_fstob));

    tia_player u_p1 (
        .clk (clk), .rst_n (rst_n), .ce (ce_p1), .p1 (p1_p1), .p2 (p1_p2), .pa (p1_pa), .motck (mot_obj[3]), .ce_any (ce_any), .phase_a (p1_phase_a), .phase_b (p1_phase_b),
        .dec_close (p1_close), .dec_med (p1_med),
        .dec_far (p1_far), .dec_main (p1_main),
        .nusiz (nusiz1), .reflect (refp1), .vdel (vdelp1),
        .grp_new (grp1_new), .grp_old (grp1_old),
        .pixel (px_p1), .scan_pos (p1_scan), .fstob (p1_fstob));

    tia_missile u_m0 (
        .clk (clk), .rst_n (rst_n), .p2 (m0_p2), .pa (m0_pa), .ph (m0_ph),
        .dec_close (m0_close), .dec_med (m0_med),
        .dec_far (m0_far), .dec_main (m0_main),
        .nusiz (nusiz0), .size (msize0), .enam (enam0), .resmp (resmp0),
        .pixel (px_m0));

    tia_missile u_m1 (
        .clk (clk), .rst_n (rst_n), .p2 (m1_p2), .pa (m1_pa), .ph (m1_ph),
        .dec_close (m1_close), .dec_med (m1_med),
        .dec_far (m1_far), .dec_main (m1_main),
        .nusiz (nusiz1), .size (msize1), .enam (enam1), .resmp (resmp1),
        .pixel (px_m1));

    tia_ball u_bl (
        .clk (clk), .rst_n (rst_n), .p2 (bl_p2), .ph (bl_ph),
        .clear_now (bl_clear_now), .size (ctrlpf[5:4]),
        .enabl_new (enabl_new), .enabl_old (enabl_old), .vdel (vdelbl),
        .pixel (px_bl));

    tia_playfield u_pf (
        .clk (clk), .rst_n (rst_n), .p1 (hc_p1), .p2 (hc_p2),
        .rhb (rhb), .cntd (cntd), .rhb_next (rhb_next), .cnt_next (cnt_next),
        .hblank (hblank),
        .pf0 (pf0), .pf1 (pf1), .pf2 (pf2), .reflect (ctrlpf[0]),
        .pixel (px_pf), .right_half ());

    // ============================================================ collisions
    wire [14:0] cx;

    tia_collide u_cx (
        .clk (clk), .rst_n (rst_n), .enable (ce_rise & ~hblank), .cxclr (cxclr_s),
        .p0 (px_p0), .p1 (px_p1), .m0 (px_m0), .m1 (px_m1),
        .bl (px_bl), .pf (px_pf), .cx (cx));

    localparam CX_M0P1 = 0,  CX_M0P0 = 1,  CX_M1P0 = 2,  CX_M1P1 = 3,
               CX_P0PF = 4,  CX_P0BL = 5,  CX_P1PF = 6,  CX_P1BL = 7,
               CX_M0PF = 8,  CX_M0BL = 9,  CX_M1PF = 10, CX_M1BL = 11,
               CX_BLPF = 12, CX_P0P1 = 13, CX_M0M1 = 14;

    // ================================================================ audio
    // The two channels are not wired quite alike on the die: channel 1 takes
    // the enable its phase-A latches follow through one more latch. See
    // tia_audio.v.
    tia_audio #(.ENABLE_LATCHED(0)) u_au0 (
        .clk (clk), .rst_n (rst_n), .ph_a (aud_a), .ph_b (aud_b),
        .audc (audc0), .audf (audf0), .audv (audv0), .out (au0));

    tia_audio #(.ENABLE_LATCHED(1)) u_au1 (
        .clk (clk), .rst_n (rst_n), .ph_a (aud_a), .ph_b (aud_b),
        .audc (audc1), .audf (audf1), .audv (audv1), .out (au1));

    // ========================================================= colour output
    // VBLANK does not blank where it is written. Its bit settles a half clock
    // after the write strobe takes it, and blanking latches it on the falling
    // colour clock edge -- the same edge the horizontal counter's HBLANK runs
    // on, which is the tell that the two arrive at one latch. A mid-line
    // VBLANK write therefore shows at the SECOND falling edge at or after the
    // write, counting the write's own half clock if it falls on one: two half
    // clocks later with the console's wiring of CLK2, three with Sim2600's.
    // That difference is what tells the rule apart from a fixed delay, and it
    // is what the `vertical` trace was written to catch -- the core blanked
    // where the write landed and was early on both wirings.
    //
    // VSYNC is not like this. Its bit reaches the sync pad from the same half
    // clock the strobe begins, with no latch in between (see sync_low below),
    // so the two vertical controls are not symmetrical on the die.
    reg vbl_d, vblank_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            vbl_d    <= 1'b0;
            vblank_q <= 1'b0;
        end else begin
            if (ce_any)  vbl_d    <= vblank_r;
            if (ce_fall) vblank_q <= vbl_d;
        end
    end

    wire blanked = hblank | vblank_q;
    assign blank = blanked;

    // The colour pad carries the burst on every line except those VBLANK
    // blanks: in the probed die it toggles through the burst window on all
    // the visible lines and on none of the vertically blanked ones. No pin
    // shows the burst, so where in the line VBLANK stops it cannot be scored;
    // it takes the same latched bit blanking does, one bit feeding one latch.
    assign cburst = hc_cburst & ~vblank_q;

    // Objects and the colour registers reach the pads through a latch on the
    // falling colour clock edge. The playfield and blanking do not: both are
    // updated on that falling edge by the horizontal counter, and the die
    // shows them on the same half clock. Latching those too puts the
    // playfield one colour clock right of the die and lets the last pixel of
    // every line leak one colour clock into HBLANK.
    //
    // An object that takes a merged HMOVE pulse steps on that same falling
    // edge, and the die's pads already show the step; its pixel is taken one
    // system clock later, once the step has happened.
    reg        p0_q, p1_q, m0_q, m1_q, bl_q;
    reg  [7:0] colup0_q, colup1_q, colupf_q, colubk_q;
    reg        score_q, pfp_q;
    reg  [4:0] merge_d;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p0_q <= 1'b0; p1_q <= 1'b0; m0_q <= 1'b0; m1_q <= 1'b0; bl_q <= 1'b0;
            colup0_q <= 8'h00; colup1_q <= 8'h00; colupf_q <= 8'h00; colubk_q <= 8'h00;
            score_q <= 1'b0; pfp_q <= 1'b0;
            merge_d <= 5'd0;
        end else begin
            merge_d <= merge;
            if (ce_fall) begin
                colup0_q <= colup0; colup1_q <= colup1; colupf_q <= colupf; colubk_q <= colubk;
                score_q <= ctrlpf[1]; pfp_q <= ctrlpf[2];
            end
            if (ce_fall ? !merge[4] : merge_d[4]) p0_q <= px_p0;
            if (ce_fall ? !merge[3] : merge_d[3]) p1_q <= px_p1;
            if (ce_fall ? !merge[2] : merge_d[2]) m0_q <= px_m0;
            if (ce_fall ? !merge[1] : merge_d[1]) m1_q <= px_m1;
            if (ce_fall ? !merge[0] : merge_d[0]) bl_q <= px_bl;
        end
    end

    // SCORE paints the playfield's halves in the player colours. The die
    // switches to the right-hand colour one colour clock before the second
    // half starts, and not at all while the priority bit is set: with PFP the
    // playfield keeps COLUPF whatever SCORE says.
    reg score_right;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)          score_right <= 1'b0;
        else if (shb)        score_right <= 1'b0;
        else if (cnt_early)  score_right <= 1'b1;
    end

    wire       pf_bl     = px_pf | bl_q;
    wire [7:0] pf_colour = (score_q & ~pfp_q) ? (score_right ? colup1_q : colup0_q)
                                              : colupf_q;

    reg [7:0] colour;
    always @(*) begin
        if (blanked)
            colour = 8'h00;
        else if (pfp_q) begin
            if      (pf_bl)        colour = pf_colour;
            else if (p0_q | m0_q)  colour = colup0_q;
            else if (p1_q | m1_q)  colour = colup1_q;
            else                   colour = colubk_q;
        end else begin
            if      (p0_q | m0_q)  colour = colup0_q;
            else if (p1_q | m1_q)  colour = colup1_q;
            else if (pf_bl)        colour = pf_colour;
            else                   colour = colubk_q;
        end
    end

    assign col = colour[7:4];
    assign lum = colour[3:1];

    // Composite sync: VSYNC inverts the horizontal sync pulse train, which is
    // what produces the serrations during vertical retrace. Straight off the
    // register, with no latch: written in mid line, the pad inverts on that
    // half clock and the `vertical` trace matches on both wirings. Compare
    // VBLANK above, which waits for the blanking latch.
    assign sync_low = hsync ^ vsync_r;

    // ================================================================= reads
    // VBLANK D7 grounds the four paddle inputs. VBLANK D6 makes the two
    // trigger inputs latch: once one goes low it reads low until D6 is
    // cleared. Sim2600 holds every input pad high, so only the dump has been
    // checked against the die.
    reg [1:0] trig_l;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)           trig_l <= 2'b11;
        else if (!inpt_latch) trig_l <= 2'b11;
        else                  trig_l <= trig_l & inpt[5:4];
    end
    wire [3:0] paddle = inpt[3:0] & {4{~inpt_dump}};
    wire [1:0] trig   = inpt_latch ? (trig_l & inpt[5:4]) : inpt[5:4];

    reg [1:0] rdata;
    always @(*) begin
        case (ab[3:0])
        `TIA_CXM0P:  rdata = { cx[CX_M0P1], cx[CX_M0P0] };
        `TIA_CXM1P:  rdata = { cx[CX_M1P0], cx[CX_M1P1] };
        `TIA_CXP0FB: rdata = { cx[CX_P0PF], cx[CX_P0BL] };
        `TIA_CXP1FB: rdata = { cx[CX_P1PF], cx[CX_P1BL] };
        `TIA_CXM0FB: rdata = { cx[CX_M0PF], cx[CX_M0BL] };
        `TIA_CXM1FB: rdata = { cx[CX_M1PF], cx[CX_M1BL] };
        `TIA_CXBLPF: rdata = { cx[CX_BLPF], 1'b0 };
        `TIA_CXPPMM: rdata = { cx[CX_P0P1], cx[CX_M0M1] };
        `TIA_INPT0:  rdata = { paddle[0], 1'b0 };
        `TIA_INPT1:  rdata = { paddle[1], 1'b0 };
        `TIA_INPT2:  rdata = { paddle[2], 1'b0 };
        `TIA_INPT3:  rdata = { paddle[3], 1'b0 };
        `TIA_INPT4:  rdata = { trig[0], 1'b0 };
        `TIA_INPT5:  rdata = { trig[1], 1'b0 };
        default:     rdata = 2'b00;
        endcase
    end

    // The die holds D7/D6 for the three half clocks of phase 2 on every
    // selected read, including the two read addresses with no register behind
    // them, which read back as zeros rather than leaving the bus floating.
    assign db_out = { rdata, 6'b000000 };
    assign db_oe  = cs & rw & clk2;

endmodule
