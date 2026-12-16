const std = @import("std");
const template_mod = @import("template.zig");
pub const CompiledTemplate = template_mod.CompiledTemplate;
pub const TemplateError = template_mod.TemplateError;
pub const Position = template_mod.Position;
const editable_request = @import("../http/editable_request.zig");
const request_serializer = @import("../http/request_serializer.zig");
pub const SourceTarget = editable_request.SourceTarget;
pub const PreparedRequest = editable_request.PreparedRequest;

pub const Replacement = struct {
    position_index: u8,
    bytes: []const u8,
};

pub fn substitute(
    allocator: std.mem.Allocator,
    compiled: *const CompiledTemplate,
    replacements: []const Replacement,
    max_output_bytes: usize,
) TemplateError![]u8 {
    // 1. Validate replacements order, indices, and check for NUL
    var prev_idx: ?u8 = null;
    for (replacements) |rep| {
        if (rep.position_index >= compiled.positions.len) {
            return error.InvalidPositionIndex;
        }
        if (prev_idx) |p| {
            if (rep.position_index <= p) {
                return error.InvalidReplacementOrder;
            }
        }
        prev_idx = rep.position_index;

        if (std.mem.indexOfScalar(u8, rep.bytes, 0) != null) {
            return error.PayloadContainsNul;
        }
    }

    // 2. Compute final length with checked arithmetic
    var final_size: usize = compiled.base_request.len;
    for (replacements) |rep| {
        const pos = compiled.positions[rep.position_index];
        const orig_len: usize = pos.end - pos.start;
        final_size -= orig_len;

        const add_res = @addWithOverflow(final_size, rep.bytes.len);
        if (add_res[1] != 0) return error.SizeOverflow;
        final_size = add_res[0];
    }

    const limit = @min(max_output_bytes, 1024 * 1024);
    if (final_size > limit) {
        return error.GeneratedRequestTooLarge;
    }

    // 3. Allocate exact output size
    const out = try allocator.alloc(u8, final_size);
    errdefer allocator.free(out);

    // 4. Copy segments and replacements in ascending order
    var cur_out_idx: usize = 0;
    var last_base_end: usize = 0;
    var rep_it: usize = 0;

    for (compiled.positions) |pos| {
        // Copy base segment leading up to this position
        if (pos.start > last_base_end) {
            const seg = compiled.base_request[last_base_end..pos.start];
            @memcpy(out[cur_out_idx .. cur_out_idx + seg.len], seg);
            cur_out_idx += seg.len;
        }

        // Apply replacement or retain original
        if (rep_it < replacements.len and replacements[rep_it].position_index == pos.index) {
            const rep = replacements[rep_it];
            if (rep.bytes.len > 0) {
                @memcpy(out[cur_out_idx .. cur_out_idx + rep.bytes.len], rep.bytes);
                cur_out_idx += rep.bytes.len;
            }
            rep_it += 1;
        } else {
            if (pos.original.len > 0) {
                @memcpy(out[cur_out_idx .. cur_out_idx + pos.original.len], pos.original);
                cur_out_idx += pos.original.len;
            }
        }

        last_base_end = pos.end;
    }

    // Copy remaining base segment after the last position
    if (last_base_end < compiled.base_request.len) {
        const seg = compiled.base_request[last_base_end..compiled.base_request.len];
        @memcpy(out[cur_out_idx .. cur_out_idx + seg.len], seg);
        cur_out_idx += seg.len;
    }

    std.debug.assert(cur_out_idx == final_size);
    return out;
}

pub fn substituteAndPrepare(
    allocator: std.mem.Allocator,
    compiled: *const CompiledTemplate,
    replacements: []const Replacement,
    source_target: SourceTarget,
    max_output_bytes: usize,
) !PreparedRequest {
    const raw_sub = try substitute(allocator, compiled, replacements, max_output_bytes);
    defer allocator.free(raw_sub);

    const prep_res = request_serializer.prepareRequest(allocator, raw_sub, source_target);
    return switch (prep_res) {
        .ok => |prep| prep,
        .err => error.InvalidHttp,
    };
}
