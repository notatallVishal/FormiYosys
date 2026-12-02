/** @file : test/full_sva/unresolved.sv
 *  @brief : Unresolved specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
checker protocol(input bit clk);
    assert property (@(posedge clk) 1'b1);
endchecker

module top(input bit clk);
    bind missing_checker protocol nowhere(.clk(clk));
endmodule
