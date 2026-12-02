//! @file : src/root.zig
//! @brief : Public module index for Formiyosys API documentation.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

///! Root header file
pub const CLI = @import("main.zig");
pub const SVA_SEMANTICS = @import("sva_semantics.zig");
pub const SPECTRA_TO_SV = @import("spectra_to_sv.zig");
pub const CONTROLLER_AUDIT = @import("controller_audit.zig");
pub const SYMBOLIC_CONTROLLER = @import("symbolic_controller.zig");
pub const PPA = @import("ppa.zig");
pub const RTL_INFERENCE = @import("rtl_inference.zig");
pub const REGISTER_INFERENCE = @import("register_inference.zig");
pub const SPATIAL_INFERENCE = @import("spatial_inference.zig");
pub const INFERENCE_LIBRARY = @import("inference_library.zig");
pub const WORD_IR = @import("word_ir.zig");
pub const SV_NAMES = @import("sv_names.zig");
pub const FULL_SVA_SYNTAX = @import("full_sva_syntax.zig");
pub const FULL_SVA_PROJECT = @import("full_sva_project.zig");
pub const FULL_SVA_CONTRACT = @import("full_sva_contract.zig");
pub const FULL_SVA_GR1 = @import("full_sva_gr1.zig");
pub const FULL_SVA_PARSER = @import("full_sva_parser.zig");
pub const FULL_SVA_TO_SPECTRA = @import("full_sva_to_spectra.zig");
