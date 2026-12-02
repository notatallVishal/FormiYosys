/** @file : test/full_sva/grammar.sv
 *  @brief : Grammar specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
module leaf(input logic clk, req, output logic grant);
endmodule

checker rich_checker(input logic clk, rst, req, grant);
    let active = req && !rst;
    sequence request(int count = 2);
        active[*count] ##1 grant;
    endsequence
    property response(int count = 2);
        @(posedge clk) disable iff (rst)
            first_match(request(count)) |=> $stable(grant);
    endproperty
    assert property (response(3)) else $error("response");
    assume property (@(posedge clk) req |-> ##[1:3] grant);
    cover property (@(posedge clk) req ##1 grant);
    restrict property (@(posedge clk) !rst);
    initial assert (grant == 0);
    always_ff @(posedge clk) if (req) grant <= 1'b1;
    final assert (grant inside {0, 1});
endchecker

module top(input logic clk, rst, req);
    logic grant;
    leaf u0(.clk(clk), .req(req), .grant(grant));
    bind leaf rich_checker monitor(.clk(clk), .rst(rst), .req(req), .grant(grant));
endmodule
