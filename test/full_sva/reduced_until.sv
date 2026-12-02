/** @file : test/full_sva/reduced_until.sv
 *  @brief : Reduced until specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
module top(input bit clk, req, output bit grant);
    assert property (@(posedge clk) 1'b1 until_with grant);
    assert property (@(posedge clk) 1'b1 s_until_with grant);
endmodule
