/** @file : test/full_sva/reduced_recurrence.sv
 *  @brief : Reduced recurrence specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
module top(input bit clk, req, output bit grant);
    assert property (@(posedge clk) always always grant);
    assert property (@(posedge clk) s_eventually s_eventually grant);
    assume property (@(posedge clk) not (always req));
    assert property (@(posedge clk) 1'b1);
endmodule
