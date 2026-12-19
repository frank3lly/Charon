const std = @import("std");

pub const model = @import("model.zig");
pub const manager = @import("manager.zig");
pub const resolver = @import("resolver.zig");
pub const client = @import("client.zig");
pub const response_parser = @import("response_parser.zig");
pub const diff_mod = @import("diff.zig");
pub const diffLines = diff_mod.diffLines;
pub const splitLines = diff_mod.splitLines;
pub const EditOp = diff_mod.EditOp;
pub const DiffError = diff_mod.DiffError;

pub const RepeaterTabId = model.RepeaterTabId;
pub const max_tabs = model.max_tabs;
pub const default_max_tabs = model.default_max_tabs;
pub const max_history_per_tab = model.max_history_per_tab;
pub const max_response_bytes = model.max_response_bytes;
pub const send_timeout_ns = model.send_timeout_ns;
pub const SendState = model.SendState;
pub const ResponseRecord = model.ResponseRecord;
pub const SendRecord = model.SendRecord;
pub const RepeaterTab = model.RepeaterTab;

pub const RepeaterManager = manager.RepeaterManager;
pub const RepeaterManagerError = manager.RepeaterManagerError;

pub const AsyncResolver = resolver.AsyncResolver;
pub const ResolveRequest = resolver.ResolveRequest;
pub const ResolveResult = resolver.ResolveResult;

pub const RepeaterClient = client.RepeaterClient;
pub const TabOperation = client.TabOperation;

pub const IncrementalResponseParser = response_parser.IncrementalResponseParser;
pub const FramingMode = response_parser.FramingMode;
pub const ParseStatus = response_parser.ParseStatus;
pub const ResponseParserError = response_parser.ResponseParserError;

test {
    std.testing.refAllDecls(@This());
    _ = model;
    _ = manager;
    _ = resolver;
    _ = client;
    _ = response_parser;
    _ = diff_mod;
    _ = @import("tests.zig");
}
