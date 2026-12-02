/** @file : examples/full_sva/binds.sv
 *  @brief : Binds specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
module dut(input logic clk, rst, req, output logic grant);
endmodule

checker protocol(input logic clk, rst, req, grant);
    sequence transaction(int n = 2);
        req ##[1:n] grant;
    endsequence
    property respond(int n = 2);
        @(posedge clk) disable iff (rst)
        req |-> first_match(transaction(n));
    endproperty
    response: assert property (respond(2)) else $error("late grant");
    fairness: assume property (@(posedge clk) s_eventually !req);
    observe: cover property (@(posedge clk) req ##[1:$] grant);
endchecker

module top(input logic clk, rst, req);
    wire grant0, grant1;
    dut u0(.clk(clk), .rst(rst), .req(req), .grant(grant0));
    dut u1(.clk(clk), .rst(rst), .req(req), .grant(grant1));
    bind dut protocol type_monitor(.clk(clk), .rst(rst), .req(req), .grant(grant));
    bind top.u0 protocol instance_monitor(.clk(clk), .rst(rst), .req(req), .grant(grant));
endmodule
