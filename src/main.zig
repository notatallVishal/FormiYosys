//! @file : src/main.zig
//! @brief : Unified SVA -> Spectra -> inferred RTL -> optional Yosys netlist pipeline.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const converter = @import("spectra_to_sv.zig");
const ppa = @import("ppa.zig");
const controller_audit = @import("controller_audit.zig");
const symbolic = @import("symbolic_controller.zig");
const full_project = @import("full_sva_project.zig");
const full_contract = @import("full_sva_contract.zig");
const full_gr1 = @import("full_sva_gr1.zig");
const List = std.array_list.Managed;

const usage =
    \\Usage: formiyosys INPUT.sva --reset MODE [options]
    \\
    \\Synthesize with Java Spectra and infer datapaths by default.
    \\  -o, --output-dir DIR     Output and incremental cache (default: ./frys-out)
    \\  --yosys                 Also generate and lint a Yosys netlist
    \\  --yosys-no-fsm          Preserve binary encoding (requires --yosys)
    \\  --ppa                   Search inferred controllers and Yosys mappings
    \\  --ppa-candidates N      Mapping budget, 1 through 128 (default: 24)
    \\  --ppa-seed N            Initial unsigned 64-bit seed (default: 0)
    \\  --ppa-objective NAME    area|depth (default: area)
    \\  --no-infer-datapath     Disable datapath inference and state reduction
    \\  --reset MODE            sync-high|sync-low|async-high|async-low
    \\  --reset-name NAME       Override rst/rst_n
    \\  --jar PATH              Spectra CLI JAR (default: spectra-cli.jar)
    \\  --template-cache PATH   Share validated RTL templates between runs
    \\  --incremental-from DIR  Verify and reuse a previous strategy when valid
    \\  --timeout SECONDS       Deadline per external command (default: 60)
    \\  --symbolic-node-budget N  BDD nodes per symbolic operation manager (default: 500000)
    \\  --top MODULE            Top module for full-SVA project resolution
    \\  --instance PATH         Selected controller interface (default: top)
    \\  --source FILE           Additional full-SVA source (repeatable)
    \\  --include-dir DIR       Preprocessor include directory (repeatable)
    \\  --define NAME[=VALUE]    Preprocessor definition (repeatable)
    \\  -h, --help              Show this help
    \\
;

/// @type Options : Options representation used by main.
const Options = struct {
    input: []const u8,
    output: []const u8 = "frys-out",
    reset: []const u8,
    reset_name: ?[]const u8 = null,
    jar: []const u8 = "spectra-cli.jar",
    cache: ?[]const u8 = null,
    yosys: bool = false,
    no_fsm: bool = false,
    infer: bool = true,
    timeout: u32 = 60,
    symbolic_node_budget: usize = symbolic.default_node_budget,
    search: bool = false,
    candidates: usize = 24,
    seed: u64 = 0,
    objective: []const u8 = "area",
    prior: ?[]const u8 = null,
    top: ?[]const u8 = null,
    instance: ?[]const u8 = null,
    extra_sources: []const []const u8 = &.{},
    preprocessor_args: []const []const u8 = &.{},

    /// @brief : Parse the input and validate supported declarations and properties.
    /// @param[in] args : Arguments consumed by this operation.
    /// @return : The computed result on success; optional results may be null.
    /// @error : InvalidArguments, InvalidPpaBudget, InvalidPpaObjective, InvalidPpaSeed,
    /// InvalidResetMode, InvalidSymbolicNodeBudget, InvalidTimeout, MissingArgumentValue, MissingInput, MissingResetMode,
    /// PpaOptionsRequirePpa, PpaRequiresInference, PpaSearchesFsmMappings,
    /// TemplateCacheRequiresInference, UnexpectedArgument, YosysNoFsmRequiresYosys. Propagates
    /// allocation and called-operation failures.
    fn parse(args: []const []const u8) !?Options {
        var input: ?[]const u8 = null;
        var output: ?[]const u8 = null;
        var reset: ?[]const u8 = null;
        var options = Options{ .input = "", .output = "", .reset = "" };
        var ppa_options = false;
        var sources = List([]const u8).init(std.heap.page_allocator);
        var preprocessing = List([]const u8).init(std.heap.page_allocator);
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(arg, "--help") or eq(arg, "-h")) return null;
            if (eq(arg, "--yosys")) {
                options.yosys = true;
            } else if (eq(arg, "--ppa")) {
                options.search = true;
            } else if (eq(arg, "--yosys-no-fsm")) {
                options.no_fsm = true;
            } else if (eq(arg, "--no-infer-datapath")) {
                options.infer = false;
            } else if (eq(arg, "--infer-datapath")) {
                options.infer = true;
            } else if (std.mem.startsWith(u8, arg, "-")) {
                if (i + 1 == args.len) return error.MissingArgumentValue;
                i += 1;
                const value = args[i];
                if (eq(arg, "-o") or eq(arg, "--output-dir")) {
                    output = value;
                } else if (eq(arg, "--reset")) {
                    reset = value;
                } else if (eq(arg, "--reset-name")) {
                    options.reset_name = value;
                } else if (eq(arg, "--jar")) {
                    options.jar = value;
                } else if (eq(arg, "--template-cache")) {
                    options.cache = value;
                } else if (eq(arg, "--incremental-from")) {
                    options.prior = value;
                } else if (eq(arg, "--top")) {
                    options.top = value;
                } else if (eq(arg, "--instance")) {
                    options.instance = value;
                } else if (eq(arg, "--source")) {
                    try sources.append(value);
                } else if (eq(arg, "--include-dir") or eq(arg, "--define")) {
                    try preprocessing.append(try std.fmt.allocPrint(std.heap.page_allocator, "{s}{s}", .{ if (eq(arg, "--include-dir")) "-I" else "-D", value }));
                } else if (eq(arg, "--timeout")) {
                    options.timeout = std.fmt.parseInt(u32, value, 10) catch return error.InvalidTimeout;
                    if (options.timeout == 0) return error.InvalidTimeout;
                } else if (eq(arg, "--symbolic-node-budget")) {
                    options.symbolic_node_budget = std.fmt.parseInt(usize, value, 10) catch return error.InvalidSymbolicNodeBudget;
                    if (options.symbolic_node_budget == 0) return error.InvalidSymbolicNodeBudget;
                } else if (eq(arg, "--ppa-candidates")) {
                    options.candidates = std.fmt.parseInt(usize, value, 10) catch return error.InvalidPpaBudget;
                    ppa_options = true;
                } else if (eq(arg, "--ppa-seed")) {
                    options.seed = std.fmt.parseInt(u64, value, 10) catch return error.InvalidPpaSeed;
                    ppa_options = true;
                } else if (eq(arg, "--ppa-objective")) {
                    options.objective = value;
                    ppa_options = true;
                } else {
                    std.debug.print("Unknown option: {s}\n", .{arg});
                    return error.InvalidArguments;
                }
            } else {
                if (input != null) return error.UnexpectedArgument;
                input = arg;
            }
        }
        options.input = input orelse return error.MissingInput;
        options.output = output orelse "frys-out";
        options.reset = reset orelse return error.MissingResetMode;
        options.extra_sources = try sources.toOwnedSlice();
        options.preprocessor_args = try preprocessing.toOwnedSlice();
        if (!eq(options.reset, "sync-high") and !eq(options.reset, "sync-low") and
            !eq(options.reset, "async-high") and !eq(options.reset, "async-low")) return error.InvalidResetMode;
        if (options.no_fsm and !options.yosys) return error.YosysNoFsmRequiresYosys;
        if (options.cache != null and !options.infer) return error.TemplateCacheRequiresInference;
        if (options.search and !options.infer) return error.PpaRequiresInference;
        if (options.search and options.no_fsm) return error.PpaSearchesFsmMappings;
        if (ppa_options and !options.search) return error.PpaOptionsRequirePpa;
        if (options.candidates < 1 or options.candidates > 128) return error.InvalidPpaBudget;
        if (!eq(options.objective, "area") and !eq(options.objective, "depth")) return error.InvalidPpaObjective;
        return options;
    }
};

/// @brief : Compare text without allocating.
/// @param[in] a : Allocator owning newly created data.
/// @param[in] b : B used by this operation.
/// @return : True when the documented condition holds; false otherwise.
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// @type Candidate : Candidate representation used by main.
const Candidate = struct {
    id: []const u8,
    choice: []const u8,
    seed: u64,
    directory: []const u8,
    rtl: []const u8,
    audit: []const u8,
    status: []const u8 = "failed",
    @"error": ?[]const u8 = null,
    encoding: ?[]const u8 = null,
    original_state_count: ?i64 = null,
    optimized_state_count: ?i64 = null,
    rtl_sha256: ?[]const u8 = null,
    optimize: []const u8 = "counter",
    template_cache: ?std.json.Value = null,
};

/// @type Measurement : Measurement representation used by main.
const Measurement = struct {
    id: []const u8,
    choice: []const u8,
    seed: u64,
    inference_candidate: []const u8,
    inference_directory: []const u8,
    mapping: []const u8,
    directory: []const u8,
    status: []const u8 = "failed",
    @"error": ?[]const u8 = null,
    duplicate_of: ?[]const u8 = null,
    metrics: ?ppa.Metrics = null,
    rtl_sha256: ?[]const u8 = null,
    netlist_sha256: ?[]const u8 = null,
    encoding: ?[]const u8 = null,
    original_state_count: ?i64 = null,
    optimized_state_count: ?i64 = null,
};

/// @type Manifest : Manifest representation used by main.
const Manifest = struct {
    format_version: u32 = 1,
    module: []const u8,
    jar_sha256: []const u8,
    files: std.json.ArrayHashMap([]const u8),
};

/// @type IncrementalReport : Incremental report representation used by main.
const IncrementalReport = struct {
    format_version: u32 = 1,
    status: []const u8 = "fresh",
    source: ?[]const u8 = null,
    reason: []const u8 = "No previous synthesis requested",
    verification: ?std.json.Value = null,
    validation_seconds: ?f64 = null,
};

/// @type Pipeline : Pipeline representation used by main.
const Pipeline = struct {
    a: std.mem.Allocator,
    io: std.Io,
    timeout: u32,
    symbolic_node_budget: usize,
    log: List(u8),

    /// @brief : Join a directory and relative artifact name.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] dir : Dir used by this operation.
    /// @param[in] name : Identifier to look up or render.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn path(self: *Pipeline, dir: []const u8, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.a, &.{ dir, name });
    }

    /// @brief : Write the complete artifact contents.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] path_name : Artifact path.
    /// @param[in] data : Serialized bytes or current register values.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn write(self: *Pipeline, path_name: []const u8, data: []const u8) !void {
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path_name, .data = data });
    }

    /// @brief : Serialize a structured artifact as indented JSON.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] path_name : Artifact path.
    /// @param[in] value : Value to validate, transform, or store.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn json(self: *Pipeline, path_name: []const u8, value: anytype) !void {
        try self.write(path_name, try std.json.Stringify.valueAlloc(self.a, value, .{ .whitespace = .indent_2 }));
    }

    /// @brief : Read an artifact with the configured resource bound.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] path_name : Artifact path.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn read(self: *Pipeline, path_name: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, path_name, self.a, .limited(64 * 1024 * 1024));
    }

    /// @brief : Compute a lowercase SHA-256 digest of artifact bytes.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] bytes : Serialized input bytes.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn hash(self: *Pipeline, bytes: []const u8) ![]const u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return self.a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
    }

    /// @brief : Copy a complete artifact to its destination.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] from : From used by this operation.
    /// @param[in] to : To used by this operation.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn copy(self: *Pipeline, from: []const u8, to: []const u8) !void {
        try std.Io.Dir.cwd().copyFile(from, std.Io.Dir.cwd(), to, self.io, .{});
    }

    /// @brief : List the exact files covered by a controller manifest.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] module : Generated SystemVerilog module name.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn artifactNames(self: *Pipeline, module: []const u8) ![]const []const u8 {
        var names = List([]const u8).init(self.a);
        for ([_][]const u8{ ".spectra", ".sva.json" }) |suffix|
            try names.append(try std.mem.concat(self.a, u8, &.{ module, suffix }));
        for ([_][]const u8{ ".vars.doms", ".controller.init.bdd", ".controller.trans.bdd" }) |suffix|
            try names.append(try std.fmt.allocPrint(self.a, "controller/static/{s}{s}", .{ module, suffix }));
        return names.toOwnedSlice();
    }

    /// @brief : Hash the engine and controller artifacts for validated reuse.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] stage : Private working directory for this synthesis run.
    /// @param[in] module : Generated SystemVerilog module name.
    /// @param[in] jar : Spectra engine JAR path.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn manifest(self: *Pipeline, stage: []const u8, module: []const u8, jar: []const u8) !Manifest {
        var files: std.json.ArrayHashMap([]const u8) = .{};
        for (try self.artifactNames(module)) |name|
            try files.map.put(self.a, name, try self.hash(try self.read(try self.path(stage, name))));
        return .{ .module = module, .jar_sha256 = try self.hash(try self.read(jar)), .files = files };
    }

    /// @brief : Snapshot and model-check a previous strategy against this contract.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] prior : Prior used by this operation.
    /// @param[in] stage : Private working directory for this synthesis run.
    /// @param[in] spec : Spec used by this operation.
    /// @param[in] module : Generated SystemVerilog module name.
    /// @param[in] jar : Spectra engine JAR path.
    /// @param[in,out] report : Resolved project inventory or incremental-verification report.
    /// @return : The computed result on success.
    /// @error : InvalidManifestArtifactList, InvalidVerificationVerdict,
    /// MissingVerificationVerdict, PreviousArtifactIntegrityMismatch,
    /// PreviousControllerNotVerified, PreviousManifestVersionOrModuleDiffers, SpectraEngineChanged.
    /// Propagates allocation and called-operation failures.
    fn verifyPrevious(self: *Pipeline, prior: []const u8, stage: []const u8, spec: []const u8, module: []const u8, jar: []const u8, report: *IncrementalReport) !std.json.Value {
        const cwd = std.Io.Dir.cwd();
        const document = try std.json.parseFromSlice(Manifest, self.a, try self.read(try self.path(prior, "controller_manifest.json")), .{});
        const old = document.value;
        if (old.format_version != 1 or !eq(old.module, module)) return error.PreviousManifestVersionOrModuleDiffers;
        if (!eq(old.jar_sha256, try self.hash(try self.read(jar)))) return error.SpectraEngineChanged;
        const names = try self.artifactNames(module);
        if (old.files.map.count() != names.len) return error.InvalidManifestArtifactList;
        const snapshot = try self.path(stage, "previous");
        defer cwd.deleteTree(self.io, snapshot) catch {};
        for (names) |name| {
            const expected = old.files.map.get(name) orelse return error.InvalidManifestArtifactList;
            const dest = try self.path(snapshot, name);
            try cwd.createDirPath(self.io, std.fs.path.dirname(dest).?);
            try self.copy(try self.path(prior, name), dest);
            if (!eq(expected, try self.hash(try self.read(dest)))) return error.PreviousArtifactIntegrityMismatch;
        }
        const helper = try self.path(stage, "verifier");
        defer cwd.deleteTree(self.io, helper) catch {};
        const classes = try self.path(helper, "classes");
        const deps = try self.path(helper, "deps");
        try cwd.createDirPath(self.io, classes);
        try cwd.createDirPath(self.io, deps);
        var archive = try cwd.openFile(self.io, jar, .{});
        defer archive.close(self.io);
        var buffer: [8192]u8 = undefined;
        var reader = archive.reader(self.io, &buffer);
        var entries = try std.zip.Iterator.init(&reader);
        var filename: [4096]u8 = undefined;
        while (try entries.next()) |entry| {
            const name = try entry.getFilename(&reader, &filename, .{});
            if (!std.mem.endsWith(u8, name, ".jar")) continue;
            var file = try cwd.createFile(self.io, try self.path(deps, std.fs.path.basename(name)), .{ .exclusive = true });
            defer file.close(self.io);
            var out_buffer: [8192]u8 = undefined;
            var writer = file.writer(self.io, &out_buffer);
            try entry.extractTo(&reader, &writer.interface);
            try writer.flush();
        }
        const verifier = try self.path(helper, "ControllerVerifier.java");
        try self.write(verifier, @embedFile("ControllerVerifier.java"));
        const classpath = try std.fmt.allocPrint(self.a, "{s}{c}{s}{c}{s}/*", .{ jar, std.fs.path.delimiter, classes, std.fs.path.delimiter, deps });
        _ = try self.run(&.{ "javac", "-cp", classpath, "-d", classes, verifier }, null);
        const output = try self.runCode(&.{ "java", "-cp", classpath, "ControllerVerifier", spec, try self.path(snapshot, try std.fmt.allocPrint(self.a, "controller/static/{s}", .{module})) }, null, true);
        var lines = std.mem.tokenizeAny(u8, output, "\r\n");
        var last: ?[]const u8 = null;
        while (lines.next()) |line| last = line;
        const verdict = (try std.json.parseFromSlice(std.json.Value, self.a, last orelse return error.MissingVerificationVerdict, .{})).value;
        if (verdict != .object) return error.InvalidVerificationVerdict;
        const status = verdict.object.get("status") orelse return error.InvalidVerificationVerdict;
        report.verification = verdict;
        if (status != .string or !eq(status.string, "verified")) return error.PreviousControllerNotVerified;
        try cwd.rename(try self.path(snapshot, "controller"), cwd, try self.path(stage, "controller"), self.io);
        return verdict;
    }

    /// @brief : Reuse a verified strategy or conservatively request fresh synthesis.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] options : Validated command-line or execution settings.
    /// @param[in] stage : Private working directory for this synthesis run.
    /// @param[in] spec : Spec used by this operation.
    /// @param[in] module : Generated SystemVerilog module name.
    /// @param[in] jar : Spectra engine JAR path.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn tryReuse(self: *Pipeline, options: Options, stage: []const u8, spec: []const u8, module: []const u8, jar: []const u8) !IncrementalReport {
        var report = IncrementalReport{};
        if (options.prior) |prior| {
            report.source = try std.fs.path.resolve(self.a, &.{ try std.Io.Dir.cwd().realPathFileAlloc(self.io, ".", self.a), prior });
            const started = std.Io.Clock.awake.now(self.io);
            if (self.verifyPrevious(report.source.?, stage, spec, module, jar, &report)) |verdict| {
                report.status = "reused";
                report.reason = "Previous strategy satisfies the new GR(1) contract";
                report.verification = verdict;
            } else |err| {
                const detail = if (report.verification) |v| blk: {
                    const reason = v.object.get("reason") orelse break :blk @errorName(err);
                    break :blk if (reason == .string) reason.string else @errorName(err);
                } else @errorName(err);
                report.reason = try std.fmt.allocPrint(self.a, "Fresh synthesis required: {s}", .{detail});
                try std.Io.Dir.cwd().deleteTree(self.io, try self.path(stage, "controller"));
            }
            report.validation_seconds = @as(f64, @floatFromInt(started.durationTo(std.Io.Clock.awake.now(self.io)).nanoseconds)) / 1e9;
        }
        return report;
    }

    /// @brief : Run Yosys mapping and lint the resulting gate-level netlist.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] directory : Working directory for this candidate.
    /// @param[in] module : Generated SystemVerilog module name.
    /// @param[in] no_fsm : No fsm used by this operation.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn map(self: *Pipeline, directory: []const u8, module: []const u8, no_fsm: bool) !void {
        const script = try self.path(directory, "synthesis.ys");
        const log_start = self.log.items.len;
        try self.write(script, try std.fmt.allocPrint(self.a, "read_verilog -sv {s}.sv\nhierarchy -check -top {s}\nsynth {s}-top {s}\ncheck -assert\nstat\nwrite_verilog -noattr {s}.netlist.v\nwrite_json {s}.netlist.json\n", .{ module, module, if (no_fsm) "-nofsm " else "", module, module, module }));
        _ = try self.run(&.{ "yosys", "-Q", "-T", "-s", script }, directory);
        _ = try self.run(&.{ "verilator", "--lint-only", "--top-module", module, try self.path(directory, try std.fmt.allocPrint(self.a, "{s}.netlist.v", .{module})) }, null);
        try self.write(try self.path(directory, "mapping.log"), self.log.items[log_start..]);
    }

    /// @brief : Check the supplied representation without changing its semantics.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] audit_path : Audit path used by this operation.
    /// @param[in] args : Arguments consumed by this operation.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn validate(self: *Pipeline, audit_path: []const u8, args: []const []const u8) !void {
        var names = List([]const u8).init(self.a);
        for (args, 0..) |arg, i| {
            if (!eq(arg, "--outputs") and !eq(arg, "--internals")) continue;
            var parts = std.mem.tokenizeScalar(u8, args[i + 1], ',');
            while (parts.next()) |name| try names.append(name);
        }
        try controller_audit.validateWithSymbolicBudget(self.a, try self.read(audit_path), names.items, self.symbolic_node_budget);
    }

    /// @brief : Generate, independently validate, and lint one inferred controller.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] stage : Private working directory for this synthesis run.
    /// @param[in] module : Generated SystemVerilog module name.
    /// @param[in] common : Shared controller-conversion arguments.
    /// @param[in,out] candidate : Candidate record updated after successful validation.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn inferCandidate(self: *Pipeline, stage: []const u8, module: []const u8, common: []const []const u8, candidate: *Candidate) !void {
        const directory = try self.path(stage, candidate.directory);
        try std.Io.Dir.cwd().createDirPath(self.io, directory);
        var args = List([]const u8).init(self.a);
        try args.appendSlice(common);
        args.items[2] = try self.path(stage, candidate.rtl);
        // The common arguments end with --audit PATH.
        for (args.items, 0..) |arg, i| {
            if (eq(arg, "--audit")) args.items[i + 1] = try self.path(stage, candidate.audit);
        }
        try args.appendSlice(&.{ "--choice", candidate.choice, "--seed", try std.fmt.allocPrint(self.a, "{d}", .{candidate.seed}) });
        try self.log.appendSlice(try std.fmt.allocPrint(self.a, "$ {s}\n", .{try std.mem.join(self.a, " ", args.items)}));
        try converter.convertWithSymbolicBudget(self.io, args.items, self.symbolic_node_budget);
        for (args.items, 0..) |arg, i| if (eq(arg, "--audit")) {
            try self.validate(args.items[i + 1], args.items);
        };
        _ = try self.run(&.{ "verilator", "--lint-only", "--top-module", module, args.items[2] }, null);
        const document = try std.json.parseFromSlice(std.json.Value, self.a, try self.read(try self.path(stage, candidate.audit)), .{});
        const optimization = document.value.object.get("optimization").?.object;
        candidate.template_cache = document.value.object.get("template_cache");
        candidate.encoding = optimization.get("encoding").?.string;
        const original = optimization.get("original_state_count").?;
        const optimized = optimization.get("optimized_state_count").?;
        candidate.original_state_count = if (original == .null) null else original.integer;
        candidate.optimized_state_count = if (optimized == .null) null else optimized.integer;
        candidate.rtl_sha256 = try self.hash(try self.read(args.items[2]));
        candidate.status = "ok";
    }

    /// @brief : Map or deduplicate a validated candidate and record its metrics.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] stage : Private working directory for this synthesis run.
    /// @param[in] module : Generated SystemVerilog module name.
    /// @param[in] source : Input source text or syntax representation.
    /// @param[in,out] record : Measurement record updated after successful mapping.
    /// @param[in] previous : Already measured candidates available for deduplication.
    /// @param[in,out] cache : Reusable structural templates; every binding remains validated.
    /// @return : Completes the operation on success.
    /// @error : InferenceCandidateFailed, InferredRtlChanged. Propagates allocation and
    /// called-operation failures.
    fn measureCandidate(self: *Pipeline, stage: []const u8, module: []const u8, source: Candidate, record: *Measurement, previous: []const Measurement, cache: *std.StringHashMap(usize)) !void {
        if (!eq(source.status, "ok")) return error.InferenceCandidateFailed;
        const directory = try self.path(stage, record.directory);
        try std.Io.Dir.cwd().createDirPath(self.io, directory);
        const source_rtl = try self.path(stage, source.rtl);
        const bytes = try self.read(source_rtl);
        if (!eq(try self.hash(bytes), source.rtl_sha256.?)) return error.InferredRtlChanged;
        const rtl = try self.path(directory, try std.fmt.allocPrint(self.a, "{s}.sv", .{module}));
        try self.copy(source_rtl, rtl);
        try self.copy(try self.path(stage, source.audit), try self.path(directory, try std.fmt.allocPrint(self.a, "{s}.audit.json", .{module})));
        var normalized = List([]const u8).init(self.a);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, std.mem.trim(u8, line, " \r\t"), "//")) try normalized.append(line);
        }
        const key = try std.fmt.allocPrint(self.a, "{s}:{s}", .{ try self.hash(try std.mem.join(self.a, "\n", normalized.items)), record.mapping });
        if (cache.get(key)) |index| {
            const prior = previous[index];
            const from = try self.path(stage, prior.directory);
            for ([_][]const u8{ ".netlist.v", ".netlist.json" }) |suffix| {
                const name = try std.mem.concat(self.a, u8, &.{ module, suffix });
                try self.copy(try self.path(from, name), try self.path(directory, name));
            }
            for ([_][]const u8{ "synthesis.ys", "mapping.log" }) |name|
                try self.copy(try self.path(from, name), try self.path(directory, name));
            record.duplicate_of = prior.id;
        } else try self.map(directory, module, eq(record.mapping, "binary"));
        record.metrics = try ppa.measure(self.a, try self.read(try self.path(directory, try std.fmt.allocPrint(self.a, "{s}.netlist.json", .{module}))), module);
        record.netlist_sha256 = try self.hash(try self.read(try self.path(directory, try std.fmt.allocPrint(self.a, "{s}.netlist.v", .{module}))));
        record.rtl_sha256 = source.rtl_sha256;
        record.encoding = source.encoding;
        record.original_state_count = source.original_state_count;
        record.optimized_state_count = source.optimized_state_count;
        record.status = "ok";
        if (!cache.contains(key)) try cache.put(key, previous.len);
    }

    /// @brief : Rank mapped candidates and publish the deterministic best candidate.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] stage : Private working directory for this synthesis run.
    /// @param[in] module : Generated SystemVerilog module name.
    /// @param[in] common : Shared controller-conversion arguments.
    /// @param[in] options : Validated command-line or execution settings.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn selectPpa(self: *Pipeline, stage: []const u8, module: []const u8, common: []const []const u8, options: Options) !void {
        var inferred = List(Candidate).init(self.a);
        const choices = [_][]const u8{ "low", "high", "min-toggle" };
        for (0..(options.candidates + 1) / 2) |i| {
            const choice = if (i < choices.len) choices[i] else "seeded";
            const seed = if (i < choices.len) 0 else options.seed +% (i - choices.len);
            const id = try std.fmt.allocPrint(self.a, "{d:0>3}-{s}-{d}", .{ i, choice, seed });
            const directory = try self.path("inference", id);
            var candidate = Candidate{ .id = id, .choice = choice, .seed = seed, .directory = directory, .rtl = try self.path(directory, try std.fmt.allocPrint(self.a, "{s}.sv", .{module})), .audit = try self.path(directory, try std.fmt.allocPrint(self.a, "{s}.audit.json", .{module})) };
            self.inferCandidate(stage, module, common, &candidate) catch |err| {
                if (i == 0) return err;
                candidate.@"error" = @errorName(err);
            };
            try inferred.append(candidate);
        }
        try self.json(try self.path(stage, "inference_report.json"), .{ .format_version = 1, .stage = "datapath_inference", .measurement_performed = false, .candidates = inferred.items });
        var records = List(Measurement).init(self.a);
        var cache = std.StringHashMap(usize).init(self.a);
        for (0..options.candidates) |i| {
            const source = inferred.items[i / 2];
            const mapping: []const u8 = if (i % 2 == 0) "auto" else "binary";
            const id = try std.fmt.allocPrint(self.a, "{d:0>3}-{s}-{s}", .{ i, source.id, mapping });
            var record = Measurement{ .id = id, .choice = source.choice, .seed = source.seed, .inference_candidate = source.id, .inference_directory = source.directory, .mapping = mapping, .directory = try self.path("ppa_candidates", id) };
            self.measureCandidate(stage, module, source, &record, records.items, &cache) catch |err| {
                if (i == 0) return err;
                record.@"error" = @errorName(err);
                std.debug.print("PPA candidate {s}: {s}\n", .{ id, @errorName(err) });
            };
            try records.append(record);
        }
        var winner = records.items[0];
        var frontier = List([]const u8).init(self.a);
        for (records.items) |record| if (record.metrics) |metrics| {
            if (!eq(record.status, "ok")) continue;
            const score = metrics.score(options.objective);
            const best = winner.metrics.?.score(options.objective);
            const order = std.mem.order(usize, &score, &best);
            if (order == .lt or (order == .eq and std.mem.order(u8, record.id, winner.id) == .lt)) winner = record;
            var dominated = false;
            for (records.items) |other| if (eq(other.status, "ok") and other.metrics.?.dominates(metrics)) {
                dominated = true;
            };
            if (!dominated) try frontier.append(record.id);
        };
        const order: [3][]const u8 = if (eq(options.objective, "area"))
            .{ "generic_cells", "logic_depth", "flip_flops" }
        else
            .{ "logic_depth", "generic_cells", "flip_flops" };
        try self.json(try self.path(stage, "ppa_report.json"), .{
            .format_version = 1,
            .stage = "ppa_selection",
            .input_stage = "datapath_inference",
            .inference_report = "inference_report.json",
            .engine = "Spectra CLI/JTLV static controller",
            .measurement_scope = "Generic cell count and combinational gate-depth proxies; physical PPA is not measured.",
            .objective = .{ .name = options.objective, .order = order },
            .baseline = .{ .id = records.items[0].id, .inference_candidate = records.items[0].inference_candidate, .metrics = records.items[0].metrics },
            .selected = .{ .id = winner.id, .inference_candidate = winner.inference_candidate, .metrics = winner.metrics },
            .pareto_frontier = frontier.items,
            .candidates = records.items,
            .limits = .{ .candidates = options.candidates },
        });
        const chosen = try self.path(stage, winner.directory);
        for ([_][]const u8{ ".sv", ".audit.json", ".netlist.v", ".netlist.json" }) |suffix| {
            const name = try std.mem.concat(self.a, u8, &.{ module, suffix });
            try self.copy(try self.path(chosen, name), try self.path(stage, name));
        }
        for ([_][]const u8{ "synthesis.ys", "mapping.log" }) |name|
            try self.copy(try self.path(chosen, name), try self.path(stage, name));
        std.debug.print("Selected {s}: {d} generic cells, depth {d}\n", .{ winner.id, winner.metrics.?.generic_cells, winner.metrics.?.logic_depth });
    }

    /// @brief : Run an external command under the configured deadline.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] args : Arguments consumed by this operation.
    /// @param[in] cwd : Cwd used by this operation.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn run(self: *Pipeline, args: []const []const u8, cwd: ?[]const u8) ![]const u8 {
        return self.runCode(args, cwd, false);
    }

    /// @brief : Capture command output and optionally accept a nonzero verdict.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] args : Arguments consumed by this operation.
    /// @param[in] cwd : Cwd used by this operation.
    /// @param[in] allow_nonzero : Allow nonzero used by this operation.
    /// @return : The computed result on success.
    /// @error : CommandFailed. Propagates allocation and called-operation failures.
    fn runCode(self: *Pipeline, args: []const []const u8, cwd: ?[]const u8, allow_nonzero: bool) ![]const u8 {
        const command = try std.mem.join(self.a, " ", args);
        std.debug.print("$ {s}\n", .{command});
        try self.log.appendSlice(try std.fmt.allocPrint(self.a, "$ {s}\n", .{command}));
        const result = std.process.run(self.a, self.io, .{
            .argv = args,
            .cwd = if (cwd) |dir| .{ .path = dir } else .inherit,
            .stdout_limit = .limited(64 * 1024 * 1024),
            .stderr_limit = .limited(64 * 1024 * 1024),
            .timeout = (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(self.timeout), .clock = .awake } }).toDeadline(self.io),
        }) catch |err| {
            std.debug.print("{s}: {s}\n", .{ args[0], @errorName(err) });
            return err;
        };
        try self.log.appendSlice(result.stdout);
        try self.log.appendSlice(result.stderr);
        try self.log.append('\n');
        if (result.term != .exited or (result.term.exited != 0 and !allow_nonzero)) {
            std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
            return error.CommandFailed;
        }
        return result.stdout;
    }

    /// @brief : Resolve a full-SVA project and lower its selected contract to GR(1).
    /// @param[in,out] self : Pipeline allocator, I/O, logging, and command deadlines.
    /// @param[in] options : Full-frontend source, hierarchy, and preprocessing settings.
    /// @param[in] input : Absolute path to the primary source file.
    /// @param[in] stage : Private output directory for frontend provenance artifacts.
    /// @return : Spectra text and the typed expression graph used by inference.
    /// @error : MissingTopModule, AmbiguousTopModule, and project/reduction failures.
    fn compileFull(self: *Pipeline, options: Options, input: []const u8, stage: []const u8) !full_gr1.Detailed {
        var files = List([]const u8).init(self.a);
        try files.append(input);
        for (options.extra_sources) |file|
            try files.append(try std.Io.Dir.cwd().realPathFileAlloc(self.io, file, self.a));
        var project = full_project.Project{};
        var sources = List([]const u8).init(self.a);
        var preprocess = options.preprocessor_args.len != 0;
        for (files.items) |file| {
            const source = try self.read(file);
            try sources.append(source);
            preprocess = preprocess or std.mem.indexOfScalar(u8, source, '`') != null;
        }
        var direct_source: ?[]const u8 = if (sources.items.len == 1) sources.items[0] else null;
        if (preprocess) {
            var command = List([]const u8).init(self.a);
            try command.appendSlice(&.{ "verilator", "-E", "--language", "1800-2017", "--relative-includes" });
            try command.appendSlice(options.preprocessor_args);
            try command.appendSlice(files.items);
            const source = try self.run(command.items, null);
            try self.write(try self.path(stage, "preprocessed.sv"), source);
            try project.addSource("<preprocessed>", source);
            direct_source = source;
        } else for (files.items, sources.items) |file, source|
            try project.addSource(file, source);
        try project.parse();
        var top = options.top;
        if (top == null) {
            for (project.definitions.items) |definition| {
                if (!eq(definition.kind, "module")) continue;
                if (top != null) return error.AmbiguousTopModule;
                top = definition.name;
            }
        }
        const top_name = top orelse return error.MissingTopModule;
        const selected = options.instance orelse top_name;
        const report = try project.resolve(top_name);
        try self.json(try self.path(stage, "frontend_report.json"), .{
            .frontend = "full",
            .top = top_name,
            .selected_instance = selected,
            .project = report,
        });
        // Single-module contracts can use the verified reducer directly. This
        // also preserves explicitly initialized deterministic history helpers.
        if (direct_source != null and project.definitions.items.len == 1 and
            project.binds.items.len == 0 and eq(selected, top_name) and
            project.definitions.items[0].instances.len == 0 and report.global_declarations.len == 0)
        {
            if (full_gr1.probeDetailed(direct_source.?)) |detailed| {
                try self.write(try self.path(stage, "projected.sva"), direct_source.?);
                return detailed;
            } else |_| {
                // Declaration expansion and syntax normalization may establish
                // a representation that direct lowering could not find.
            }
        }
        const projected = try full_contract.projectContract(&project, report, selected);
        var module_name: ?[]const u8 = null;
        for (report.instances) |instance| {
            if (eq(instance.path, selected)) module_name = instance.definition;
        }
        const name = module_name orelse return error.UnresolvedInstance;
        const prefix = "module SvaContract(";
        if (!std.mem.startsWith(u8, projected, prefix)) return error.InvalidProjectedContract;
        const contract = try std.fmt.allocPrint(self.a, "module {s}({s}", .{ name, projected[prefix.len..] });
        try self.write(try self.path(stage, "projected.sva"), contract);
        return full_gr1.compileDetailed(contract);
    }

    /// @brief : Stage the full synthesis pipeline and publish only successful output.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] requested : Requested pipeline settings.
    /// @return : Completes the operation on success.
    /// @error : FileNotFound, InvalidOutputDirectory, InvalidVectorMetadata, MissingModuleName,
    /// OutputDirectoryNotSynthesisOutput, SynthesisFailed. Propagates allocation and
    /// called-operation failures.
    fn synthesize(self: *Pipeline, requested: Options) !void {
        var options = requested;
        const cwd = std.Io.Dir.cwd();
        // Resolve external paths before any subprocess changes its directory.
        const input = try cwd.realPathFileAlloc(self.io, options.input, self.a);
        const jar = try cwd.realPathFileAlloc(self.io, options.jar, self.a);
        const output = try std.fs.path.resolve(self.a, &.{ try cwd.realPathFileAlloc(self.io, ".", self.a), options.output });
        var replace = false;
        if (cwd.openDir(self.io, output, .{ .iterate = true })) |dir_value| {
            var dir = dir_value;
            defer dir.close(self.io);
            var iterator = dir.iterate();
            if (try iterator.next(self.io) != null) {
                // Only replace directories previously published by this tool.
                var marker = dir.openFile(self.io, "controller_manifest.json", .{}) catch return error.OutputDirectoryNotSynthesisOutput;
                marker.close(self.io);
                replace = true;
                if (options.prior == null) options.prior = output;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        const parent = std.fs.path.dirname(output) orelse return error.InvalidOutputDirectory;
        try cwd.createDirPath(self.io, parent);
        var random: [8]u8 = undefined;
        self.io.random(&random);
        const stage = try self.path(parent, try std.fmt.allocPrint(self.a, ".formiyosys-{x}", .{std.mem.readInt(u64, &random, .little)}));
        try cwd.createDir(self.io, stage, .default_dir);
        defer cwd.deleteTree(self.io, stage) catch {};

        const detailed = try self.compileFull(options, input, stage);
        var lines = std.mem.tokenizeScalar(u8, detailed.spectra, '\n');
        const first = lines.next() orelse return error.MissingModuleName;
        if (!std.mem.startsWith(u8, first, "module ")) return error.MissingModuleName;
        const module = first["module ".len..];
        const spec = try self.path(stage, try std.fmt.allocPrint(self.a, "{s}.spectra", .{module}));
        const metadata = try self.path(stage, try std.fmt.allocPrint(self.a, "{s}.sva.json", .{module}));
        try self.write(spec, detailed.spectra);
        try self.json(metadata, detailed.semantics);
        const controller = try self.path(stage, "controller");
        const incremental = try self.tryReuse(options, stage, spec, module, jar);
        if (!eq(incremental.status, "reused")) {
            const result = try self.run(&.{ "java", "-jar", jar, "-i", spec, "-s", "--static", "--jtlv", "-o", controller }, null);
            if (std.mem.indexOf(u8, result, "Result: Successfully synthesized a static controller in output folder") == null) {
                std.debug.print("Spectra did not synthesize a controller:\n{s}\n", .{result});
                return error.SynthesisFailed;
            }
        }
        const prefix = try self.path(controller, try std.fmt.allocPrint(self.a, "static/{s}", .{module}));
        for ([_][]const u8{ ".vars.doms", ".controller.init.bdd", ".controller.trans.bdd" }) |suffix| {
            var file = try cwd.openFile(self.io, try std.mem.concat(self.a, u8, &.{ prefix, suffix }), .{});
            file.close(self.io);
        }

        var outputs = List([]const u8).init(self.a);
        var internals = List([]const u8).init(self.a);
        var vectors = List([]const u8).init(self.a);
        // The frontend already emits normalized interface annotations.
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "// sva-internal "))
                try internals.append(line["// sva-internal ".len..]);
            if (std.mem.startsWith(u8, line, "// sva-vector ")) {
                var words = std.mem.tokenizeScalar(u8, line["// sva-vector ".len..], ' ');
                _ = words.next() orelse return error.InvalidVectorMetadata;
                const name = words.next() orelse return error.InvalidVectorMetadata;
                const width = words.next() orelse return error.InvalidVectorMetadata;
                try vectors.append(try std.fmt.allocPrint(self.a, "{s}:{s}", .{ name, width }));
            }
        }
        lines.reset();
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "sys boolean ") and std.mem.endsWith(u8, line, ";")) {
                const name = line["sys boolean ".len .. line.len - 1];
                var internal = false;
                for (internals.items) |private| if (eq(name, private)) {
                    internal = true;
                };
                if (!internal) try outputs.append(name);
            }
        }
        const rtl = try self.path(stage, try std.fmt.allocPrint(self.a, "{s}.sv", .{module}));
        const audit = try self.path(stage, try std.fmt.allocPrint(self.a, "{s}.audit.json", .{module}));
        const cache = try self.path(stage, "rtl_templates.json");
        const cache_source = if (!options.infer) null else options.cache orelse if (options.prior) |prior| try self.path(prior, "rtl_templates.json") else null;
        if (cache_source) |shared| {
            cwd.copyFile(shared, cwd, cache, self.io, .{}) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
        var args = List([]const u8).init(self.a);
        try args.appendSlice(&.{ "spectra_to_sv", prefix, rtl, module, "--reset", options.reset, "--outputs", try std.mem.join(self.a, ",", outputs.items), "--sva-metadata", metadata, "--internals", try std.mem.join(self.a, ",", internals.items), "--optimize", if (options.infer) "counter" else "none", "--audit", audit });
        if (vectors.items.len != 0) try args.appendSlice(&.{ "--vectors", try std.mem.join(self.a, ",", vectors.items) });
        if (options.reset_name) |name| try args.appendSlice(&.{ "--reset-name", name });
        if (options.infer) try args.appendSlice(&.{ "--template-cache", cache });
        if (options.search) {
            try self.selectPpa(stage, module, args.items, options);
        } else {
            try self.log.appendSlice(try std.fmt.allocPrint(self.a, "$ {s}\n", .{try std.mem.join(self.a, " ", args.items)}));
            try converter.convertWithSymbolicBudget(self.io, args.items, self.symbolic_node_budget);
            try self.validate(audit, args.items);
            _ = try self.run(&.{ "verilator", "--lint-only", "--top-module", module, rtl }, null);
        }

        if (options.infer and !options.search) {
            const document = try std.json.parseFromSlice(std.json.Value, self.a, try cwd.readFileAlloc(self.io, audit, self.a, .limited(64 * 1024 * 1024)), .{});
            const optimization = document.value.object.get("optimization").?.object;
            try self.json(try self.path(stage, "inference_report.json"), .{
                .format_version = 1,
                .stage = "datapath_inference",
                .measurement_performed = false,
                .candidates = .{.{
                    .id = "000-low-0",
                    .choice = "low",
                    .seed = @as(u64, 0),
                    .status = "ok",
                    .rtl = std.fs.path.basename(rtl),
                    .audit = std.fs.path.basename(audit),
                    .template_cache = document.value.object.get("template_cache"),
                    .rtl_sha256 = try self.hash(try self.read(rtl)),
                    .optimize = "counter",
                    .encoding = optimization.get("encoding").?,
                    .original_state_count = optimization.get("original_state_count").?,
                    .optimized_state_count = optimization.get("optimized_state_count").?,
                }},
            });
        }
        if (options.yosys and !options.search) try self.map(stage, module, options.no_fsm);
        try self.json(try self.path(stage, "controller_manifest.json"), try self.manifest(stage, module, jar));
        try self.json(try self.path(stage, "incremental_report.json"), incremental);
        try self.write(try self.path(stage, "synthesis.log"), self.log.items);
        if (options.cache) |shared| {
            const bytes = try cwd.readFileAlloc(self.io, cache, self.a, .limited(4 * 1024 * 1024));
            var atomic = try cwd.createFileAtomic(self.io, shared, .{ .replace = true, .make_path = true });
            defer atomic.deinit(self.io);
            var buffer: [4096]u8 = undefined;
            var writer = atomic.file.writer(self.io, &buffer);
            try writer.interface.writeAll(bytes);
            try writer.flush();
            try atomic.replace(self.io);
        }
        // Stage beside the destination so publishing the completed run is one rename.
        if (replace) {
            const backup = try std.mem.concat(self.a, u8, &.{ stage, ".previous" });
            try cwd.rename(output, cwd, backup, self.io);
            cwd.rename(stage, cwd, output, self.io) catch |err| {
                try cwd.rename(backup, cwd, output, self.io);
                return err;
            };
            cwd.deleteTree(self.io, backup) catch |err| {
                std.debug.print("Previous output retained at {s}: {s}\n", .{ backup, @errorName(err) });
            };
        } else try cwd.rename(stage, cwd, output, self.io);
        std.debug.print("Synthesis complete: {s}/{s}.sv\n", .{ output, module });
    }
};

/// @brief : Run the command-line entry point and report failures.
/// @param[in] init : Process I/O, argument access, and arena lifetime.
/// @return : Completes the operation on success.
pub fn main(init: std.process.Init) void {
    const a = init.arena.allocator();
    const args = init.minimal.args.toSlice(a) catch |err| {
        std.debug.print("formiyosys: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    const options = Options.parse(args) catch |err| {
        std.debug.print("formiyosys: {s}\n\n{s}", .{ @errorName(err), usage });
        std.process.exit(2);
    };
    if (options) |opts| {
        var pipeline = Pipeline{ .a = a, .io = init.io, .timeout = opts.timeout, .symbolic_node_budget = opts.symbolic_node_budget, .log = List(u8).init(a) };
        pipeline.synthesize(opts) catch |err| {
            std.debug.print("formiyosys: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else std.debug.print("{s}", .{usage});
}

test "default inference, output cache, and PPA options" {
    const defaults = (try Options.parse(&.{ "formiyosys", "input.sva", "--reset", "sync-high" })).?;
    try std.testing.expect(defaults.infer);
    try std.testing.expect(!defaults.yosys and !defaults.search);
    try std.testing.expectEqualStrings("frys-out", defaults.output);
    try std.testing.expectEqual(symbolic.default_node_budget, defaults.symbolic_node_budget);
    const larger = (try Options.parse(&.{ "formiyosys", "input.sva", "--reset", "sync-high", "--symbolic-node-budget", "4000000" })).?;
    try std.testing.expectEqual(@as(usize, 4_000_000), larger.symbolic_node_budget);
    try std.testing.expectError(error.InvalidSymbolicNodeBudget, Options.parse(&.{ "formiyosys", "input.sva", "--reset", "sync-high", "--symbolic-node-budget", "0" }));
    const search = (try Options.parse(&.{ "formiyosys", "input.sva", "--reset", "sync-high", "--ppa", "--ppa-candidates", "128", "--ppa-seed", "18446744073709551615", "--ppa-objective", "depth" })).?;
    try std.testing.expectEqual(@as(usize, 128), search.candidates);
    try std.testing.expectEqual(std.math.maxInt(u64), search.seed);
    try std.testing.expectError(error.InvalidPpaBudget, Options.parse(&.{ "formiyosys", "input.sva", "--reset", "sync-high", "--ppa", "--ppa-candidates", "0" }));
    try std.testing.expectError(error.PpaRequiresInference, Options.parse(&.{ "formiyosys", "input.sva", "--reset", "sync-high", "--ppa", "--no-infer-datapath" }));
    try std.testing.expectError(error.YosysNoFsmRequiresYosys, Options.parse(&.{ "formiyosys", "input.sva", "--reset", "sync-high", "--yosys-no-fsm" }));
}
