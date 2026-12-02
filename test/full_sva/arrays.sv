/** @file : test/full_sva/arrays.sv
 *  @brief : Arrays specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
module dut(input bit clk);
endmodule

checker observer(input bit clk);
    assert property (@(posedge clk) 1'b1);
endchecker

module top(input bit clk);
    dut u0(.clk(clk)), u1(.clk(clk));
    dut array [0:1] (.clk(clk));
    bind dut observer monitor(.clk(clk));
endmodule
