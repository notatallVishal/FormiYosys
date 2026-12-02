/** @file : test/full_sva/reduced_conditional.sv
 *  @brief : Reduced conditional specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
module top(input bit clk, req, output bit grant);
    assert property (@(posedge clk) req |-> if (req) nexttime grant else nexttime !grant);
endmodule
