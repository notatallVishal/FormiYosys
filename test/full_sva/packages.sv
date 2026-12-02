/** @file : test/full_sva/packages.sv
 *  @brief : Packages specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
package pkg_a;
    checker check(input bit clk);
        assert property (@(posedge clk) 1'b1);
    endchecker
endpackage

package pkg_b;
    checker check(input bit clk);
        assume property (@(posedge clk) 1'b1);
    endchecker
endpackage

module dut(input bit clk);
endmodule

module top(input bit clk);
    dut u0(.clk(clk)), u1(.clk(clk));
    dut array [0:1] (.clk(clk));
    bind $root.top.u0 pkg_a::check a_monitor(.clk(clk));
    bind dut : $root.top.u1, $root.top.array [ 1 ] pkg_b::check b_monitor(.clk(clk));
endmodule
