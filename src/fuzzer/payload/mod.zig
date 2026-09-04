const std = @import("std");

pub const source = @import("source.zig");
pub const numeric = @import("numeric.zig");
pub const charset = @import("charset.zig");
pub const wordlist = @import("wordlist.zig");

pub const max_payload_bytes = source.max_payload_bytes;
pub const max_payload_count = source.max_payload_count;
pub const max_wordlist_file_bytes = source.max_wordlist_file_bytes;
pub const wordlist_scan_buffer_bytes = source.wordlist_scan_buffer_bytes;

pub const PayloadError = source.PayloadError;
pub const PayloadScratch = source.PayloadScratch;
pub const PayloadLease = source.PayloadLease;
pub const NumericSource = numeric.NumericSource;
pub const CharsetSource = charset.CharsetSource;
pub const WordlistSource = wordlist.WordlistSource;
pub const IndexProgress = wordlist.IndexProgress;
pub const FileIdentity = wordlist.FileIdentity;
pub const WordlistIndexEntry = wordlist.WordlistIndexEntry;
pub const WordlistIndexHeader = wordlist.WordlistIndexHeader;
pub const MemorySource = source.MemorySource;
pub const PayloadSource = source.PayloadSource;
pub const PayloadKind = source.PayloadKind;
pub const WordlistConfig = source.WordlistConfig;
pub const PayloadConfig = source.PayloadConfig;

test {
    std.testing.refAllDecls(@This());
    _ = source;
    _ = numeric;
    _ = charset;
    _ = wordlist;
    _ = @import("tests.zig");
}
