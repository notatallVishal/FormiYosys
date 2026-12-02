#!/usr/bin/env python3
# @file : test/test_programmable_sequence_detector.py
# @brief : Check symbolic extraction, reloads, and concurrent overlapping matches.
# @see examples/programmable_sequence_detector.sva
import json
from pathlib import Path
import tempfile

from test_sequence_detector import ROOT, run


# @brief : Exercise every pattern and every eight-bit input window in RTL and netlist.
def main():
    run("zig", "build")
    with tempfile.TemporaryDirectory(prefix="programmable-detector-") as directory:
        work = Path(directory)
        out = work / "synthesis"
        run(ROOT / "zig-out/bin/formiyosys", "examples/programmable_sequence_detector.sva",
            "-o", out, "--reset", "sync-high", "--yosys", "--timeout", "180")
        audit = json.loads((out / "ProgrammableSequenceDetector.audit.json").read_text())
        assert audit["symbolic"]["bits"] == 64
        assert audit["optimization"]["encoding"] == "symbolic_register_network"
        assert audit["optimization"]["enumeration_performed"] is False
        assert "Found FSM state register" not in (out / "mapping.log").read_text()
        tb = work / "tb.sv"
        tb.write_text('''module tb;
logic clk=0, rst=1, load=0, serial=0;
logic [7:0] pattern_in=0;
wire detected;
logic [7:0] expected_pattern=0, history=0;
integer filled=0, match_count=0, consecutive=0, max_consecutive=0, overlap_start=0;
ProgrammableSequenceDetector dut(.clk,.rst,.load,.serial,.pattern_in,.detected);

task automatic reset_detector;
    rst=1; #1; clk=1; #1; clk=0; rst=0;
    expected_pattern=0; history=0; filled=0; consecutive=0;
endtask

task automatic sample(input bit loading, input bit value, input bit [7:0] pattern_value);
    load=loading; serial=value; pattern_in=pattern_value; #1;
    if(detected !== (filled==8 && history==expected_pattern))
        $fatal(1,"pattern=%b history=%b filled=%0d detected=%b",expected_pattern,history,filled,detected);
    if(detected) begin
        match_count++; consecutive++;
        if(consecutive>max_consecutive) max_consecutive=consecutive;
    end else consecutive=0;
    clk=1; #1; clk=0;
    if(loading) begin expected_pattern=pattern_value; history=0; filled=0; end
    else begin history={history[6:0],value}; if(filled<8) filled++; end
endtask

initial begin
    reset_detector();
    for(integer pattern_value=0; pattern_value<256; pattern_value++) begin
        sample(1,1,8'(pattern_value));
        for(integer window_value=0; window_value<256; window_value++)
            for(integer position=7; position>=0; position--)
                // Change pattern_in continuously: only load may change the stored pattern.
                sample(0,1'((window_value>>position)&1),8'(window_value^pattern_value));
        sample(0,0,0);
    end
    // Maximal overlap: a match every cycle once an all-zero window is full.
    sample(1,1,0);
    repeat(24) sample(0,0,8'hff);
    if(max_consecutive<16) $fatal(1,"concurrent/overlapping checks were lost");
    sample(1,0,8'haa);
    overlap_start=match_count;
    for(integer cycle=0; cycle<24; cycle++) sample(0,cycle%2==0,0);
    sample(0,1,0);
    if(match_count-overlap_start!=9) $fatal(1,"expected nine overlapping 10101010 matches");
    // Reload during every proper prefix; old partial matches must be discarded.
    for(integer prefix=1; prefix<8; prefix++) begin
        sample(1,0,8'he2);
        for(integer position=7; position>=8-prefix; position--)
            sample(0,1'((32'he2>>position)&1),0);
        sample(1,1,8'hff);
        repeat(12) sample(0,1,0);
        reset_detector();
        repeat(12) sample(0,0,8'hff);
    end
    if(match_count<256) $fatal(1,"too few positive checks");
    $display("PASS: all 256 patterns x 256 windows; overlaps, consecutive matches, reload, reset (%0d matches)",match_count);
    $finish;
end
endmodule
''')
        for suffix in ("sv", "netlist.v"):
            obj = work / suffix
            run("verilator", "--binary", "--timing", "--top-module", "tb",
                "--Mdir", obj, "-o", "simulate", tb,
                out / ("ProgrammableSequenceDetector." + suffix))
            print(suffix + ": " + run(obj / "simulate").strip())
        mapped = json.loads((out / "ProgrammableSequenceDetector.netlist.json").read_text())
        cells = mapped["modules"]["ProgrammableSequenceDetector"]["cells"].values()
        flip_flops = sum("DFF" in cell["type"] for cell in cells)
        print(f"PASS: 64-bit symbolic model; {flip_flops} mapped flip-flops; no extracted FSM")


if __name__ == "__main__":
    main()
