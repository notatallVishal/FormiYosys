/** @file : test/full_sva/reduced_boolean.sv
 *  @brief : Reduced boolean specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
module top(input bit clk, req, output bit grant);
    assert property (@(posedge clk) req iff req);
    assert property (@(posedge clk) 1'b1);
endmodule
