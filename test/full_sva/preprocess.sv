/** @file : test/full_sva/preprocess.sv
 *  @brief : Preprocess specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
module top(input logic clk, req);
    `include "included.svh"
    `CHECK_REQ(WIDTH)
endmodule
