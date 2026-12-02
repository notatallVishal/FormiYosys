/** @file : test/full_sva/include/included.svh
 *  @brief : Included specification fixture.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @see README.md
 */
`define CHECK_REQ(N) assert property (@(posedge clk) req |-> ##N req);
assert property (@(posedge clk) req);
