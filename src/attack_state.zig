pub const AttackState = enum {
    draft,
    preparing_baseline,
    running,
    paused,
    cancelling,
    completed,
    cancelled,
    failed,

    pub fn label(self: AttackState) []const u8 {
        return switch (self) {
            .draft => "Draft",
            .preparing_baseline => "Preparing",
            .running => "Running",
            .paused => "Paused",
            .cancelling => "Cancelling",
            .completed => "Completed",
            .cancelled => "Cancelled",
            .failed => "Failed",
        };
    }

    pub fn isActive(self: AttackState) bool {
        return switch (self) {
            .preparing_baseline, .running, .paused, .cancelling => true,
            else => false,
        };
    }

    pub fn isTerminal(self: AttackState) bool {
        return switch (self) {
            .completed, .cancelled, .failed => true,
            else => false,
        };
    }
};
