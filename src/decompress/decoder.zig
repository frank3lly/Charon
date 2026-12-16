const std = @import("std");
const encoding_mod = @import("encoding.zig");
pub const ContentCoding = encoding_mod.ContentCoding;

const c = @cImport({
    @cInclude("brotli/decode.h");
});

pub const DecodeError = error{
    InvalidContentEncoding,
    UnsupportedContentEncoding,
    TooManyEncodings,
    CorruptStream,
    TrailingData,
    OutputLimitExceeded,
    ExpansionRatioExceeded,
    Cancelled,
    StaleRequest,
    QueueFull,
} || std.mem.Allocator.Error;

pub const DecodeLimits = struct {
    max_input_bytes: usize = 10485760,
    max_output_bytes: usize = 20971520,
    max_expansion_ratio: usize = 100,
};

pub const DecodedBody = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    codings_removed: []ContentCoding,

    pub fn deinit(self: *DecodedBody) void {
        self.allocator.free(self.bytes);
        self.allocator.free(self.codings_removed);
        self.* = undefined;
    }
};

pub const CancelFn = *const fn (ctx: ?*const anyopaque) bool;

pub fn checkLimits(compressed_input_length: usize, total_output: usize, limits: DecodeLimits) DecodeError!void {
    if (total_output > limits.max_output_bytes) {
        return error.OutputLimitExceeded;
    }

    const in_u128: u128 = @as(u128, compressed_input_length);
    const ratio_u128: u128 = @as(u128, limits.max_expansion_ratio);
    const product = in_u128 * ratio_u128;
    const allowed_ratio_limit = @max(@as(u128, 4096), product);

    if (@as(u128, total_output) > allowed_ratio_limit) {
        return error.ExpansionRatioExceeded;
    }
}

fn decodeBrotli(
    input: []const u8,
    builder: *std.ArrayList(u8),
    limits: DecodeLimits,
    cancel_check: ?CancelFn,
    cancel_ctx: ?*const anyopaque,
) DecodeError!void {
    if (input.len == 0) return error.CorruptStream;

    const state = c.BrotliDecoderCreateInstance(null, null, null) orelse return error.OutOfMemory;
    defer c.BrotliDecoderDestroyInstance(state);

    var available_in: usize = input.len;
    var next_in: ?[*]const u8 = input.ptr;

    var chunk: [32 * 1024]u8 = undefined;

    while (true) {
        if (cancel_check) |chk| {
            if (chk(cancel_ctx)) return error.Cancelled;
        }

        var available_out: usize = chunk.len;
        var next_out: ?[*]u8 = &chunk;

        const res = c.BrotliDecoderDecompressStream(
            state,
            &available_in,
            &next_in,
            &available_out,
            &next_out,
            null,
        );

        const chunk_out = chunk.len - available_out;
        if (chunk_out > 0) {
            try builder.appendSlice(chunk[0..chunk_out]);
            try checkLimits(input.len, builder.items.len, limits);
        }

        if (cancel_check) |chk| {
            if (chk(cancel_ctx)) return error.Cancelled;
        }

        switch (res) {
            c.BROTLI_DECODER_RESULT_NEEDS_MORE_OUTPUT => {
                // supplies another bounded chunk
            },
            c.BROTLI_DECODER_RESULT_NEEDS_MORE_INPUT => {
                return error.CorruptStream;
            },
            c.BROTLI_DECODER_RESULT_SUCCESS => {
                if (available_in > 0) {
                    return error.TrailingData;
                }
                return;
            },
            c.BROTLI_DECODER_RESULT_ERROR => {
                return error.CorruptStream;
            },
            else => {
                return error.CorruptStream;
            },
        }
    }
}

fn decodeGzip(
    input: []const u8,
    builder: *std.ArrayList(u8),
    limits: DecodeLimits,
    cancel_check: ?CancelFn,
    cancel_ctx: ?*const anyopaque,
) DecodeError!void {
    if (input.len == 0) return error.CorruptStream;

    var in_pos: usize = 0;
    var member_count: usize = 0;

    while (in_pos < input.len) {
        if (cancel_check) |chk| {
            if (chk(cancel_ctx)) return error.Cancelled;
        }

        const remaining = input[in_pos..];
        var fbs = std.io.fixedBufferStream(remaining);
        var decompressor = std.compress.flate.inflate.decompressor(.gzip, fbs.reader());

        var chunk: [32 * 1024]u8 = undefined;
        var r = decompressor.reader();

        var member_output: usize = 0;
        var read_failed: bool = false;

        while (true) {
            if (cancel_check) |chk| {
                if (chk(cancel_ctx)) return error.Cancelled;
            }

            const n = r.read(&chunk) catch {
                read_failed = true;
                break;
            };

            if (n > 0) {
                member_output += n;
                try builder.appendSlice(chunk[0..n]);
                try checkLimits(input.len, builder.items.len, limits);
            } else {
                // End of this gzip member
                break;
            }
        }

        if (read_failed) {
            if (member_count > 0 and member_output == 0) {
                return error.TrailingData;
            }
            return error.CorruptStream;
        }

        const unread = decompressor.unreadBytes();
        if (fbs.pos < unread) {
            return error.CorruptStream;
        }
        const consumed = fbs.pos - unread;
        if (consumed == 0) {
            if (member_count > 0) return error.TrailingData;
            return error.CorruptStream;
        }

        in_pos += consumed;
        member_count += 1;
    }

    if (member_count == 0) {
        return error.CorruptStream;
    }
}

fn decodeDeflate(
    input: []const u8,
    builder: *std.ArrayList(u8),
    limits: DecodeLimits,
    cancel_check: ?CancelFn,
    cancel_ctx: ?*const anyopaque,
) DecodeError!void {
    if (input.len == 0) return error.CorruptStream;

    var fbs = std.io.fixedBufferStream(input);
    var decompressor = std.compress.flate.inflate.decompressor(.zlib, fbs.reader());
    var r = decompressor.reader();

    var chunk: [32 * 1024]u8 = undefined;
    var output_before_error: usize = 0;
    var can_retry_raw = true;
    var fallback_raw = false;

    while (true) {
        if (cancel_check) |chk| {
            if (chk(cancel_ctx)) return error.Cancelled;
        }

        const read_res = r.read(&chunk);
        if (read_res) |n| {
            if (n > 0) {
                can_retry_raw = false;
                output_before_error += n;
                try builder.appendSlice(chunk[0..n]);
                try checkLimits(input.len, builder.items.len, limits);
            } else {
                // End of stream
                const unread = decompressor.unreadBytes();
                const consumed = fbs.pos - unread;
                if (consumed < input.len) {
                    return error.TrailingData;
                }
                return;
            }
        } else |err| {
            switch (err) {
                error.BadZlibHeader => {
                    if (can_retry_raw and output_before_error == 0) {
                        fallback_raw = true;
                        break;
                    }
                    return error.CorruptStream;
                },
                error.WrongZlibChecksum => {
                    return error.CorruptStream;
                },
                else => {
                    return error.CorruptStream;
                },
            }
        }
    }

    if (!fallback_raw) return;

    // Retry once with raw RFC 1951 from byte zero
    builder.clearRetainingCapacity();

    var raw_fbs = std.io.fixedBufferStream(input);
    var raw_decompressor = std.compress.flate.inflate.decompressor(.raw, raw_fbs.reader());
    var raw_r = raw_decompressor.reader();

    while (true) {
        if (cancel_check) |chk| {
            if (chk(cancel_ctx)) return error.Cancelled;
        }

        const n = raw_r.read(&chunk) catch {
            return error.CorruptStream;
        };

        if (n > 0) {
            try builder.appendSlice(chunk[0..n]);
            try checkLimits(input.len, builder.items.len, limits);
        } else {
            // End of stream
            const unread = raw_decompressor.unreadBytes();
            const consumed = raw_fbs.pos - unread;
            if (consumed < input.len) {
                return error.TrailingData;
            }
            return;
        }
    }
}

pub fn decodeSingleStage(
    coding: ContentCoding,
    input: []const u8,
    builder: *std.ArrayList(u8),
    limits: DecodeLimits,
    cancel_check: ?CancelFn,
    cancel_ctx: ?*const anyopaque,
) DecodeError!void {
    switch (coding) {
        .gzip => try decodeGzip(input, builder, limits, cancel_check, cancel_ctx),
        .deflate => try decodeDeflate(input, builder, limits, cancel_check, cancel_ctx),
        .br => try decodeBrotli(input, builder, limits, cancel_check, cancel_ctx),
        .identity => {
            try builder.appendSlice(input);
            try checkLimits(input.len, builder.items.len, limits);
        },
    }
}

/// Decodes an input body through non-identity codings applied in the provided sequence.
/// For HTTP Content-Encoding, `reverse_codings` should be the non-identity codings in reverse order.
pub fn decodePipeline(
    allocator: std.mem.Allocator,
    input_body: []const u8,
    reverse_codings: []const ContentCoding,
    limits: DecodeLimits,
    cancel_check: ?CancelFn,
    cancel_ctx: ?*const anyopaque,
) DecodeError!DecodedBody {
    if (reverse_codings.len == 0) {
        const copy = try allocator.dupe(u8, input_body);
        const codings_copy = try allocator.alloc(ContentCoding, 0);
        return DecodedBody{
            .allocator = allocator,
            .bytes = copy,
            .codings_removed = codings_copy,
        };
    }

    var current_input: []const u8 = input_body;
    var owned_intermediate: ?[]u8 = null;
    errdefer {
        if (owned_intermediate) |m| allocator.free(m);
    }

    var codings_done = std.ArrayList(ContentCoding).init(allocator);
    errdefer codings_done.deinit();

    for (reverse_codings) |coding| {
        if (cancel_check) |chk| {
            if (chk(cancel_ctx)) return error.Cancelled;
        }

        var stage_builder = std.ArrayList(u8).init(allocator);
        errdefer stage_builder.deinit();

        try decodeSingleStage(coding, current_input, &stage_builder, limits, cancel_check, cancel_ctx);

        const stage_output = try stage_builder.toOwnedSlice();

        if (owned_intermediate) |prev| {
            allocator.free(prev);
        }
        owned_intermediate = stage_output;
        current_input = stage_output;
        try codings_done.append(coding);
    }

    const final_bytes = owned_intermediate.?;
    const final_codings = try codings_done.toOwnedSlice();

    return DecodedBody{
        .allocator = allocator,
        .bytes = final_bytes,
        .codings_removed = final_codings,
    };
}
