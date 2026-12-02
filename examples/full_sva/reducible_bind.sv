/** @file : examples/full_sva/reducible_bind.sv
 *  @brief : Reducible bind specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
module device(input bit clk, req, output bit grant);
endmodule
checker device_contract(input bit clk, req, grant);
    property delayed(int cycles = 1);
        @(posedge clk) req |-> nexttime[cycles] grant;
    endproperty
    assert property(delayed(1));
    assert property(@(posedge clk) !req |=> !grant);
    assume property(@(posedge clk) always s_eventually !req);
endchecker
module system_top(input bit clk, req);
    wire grant;
    device u_device(.clk(clk), .req(req), .grant(grant));
    bind device device_contract contract(.clk(clk), .req(req), .grant(grant));
endmodule
