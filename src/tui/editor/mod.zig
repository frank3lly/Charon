pub const gap_buffer = @import("gap_buffer.zig");
pub const GapBuffer = gap_buffer.GapBuffer;

pub const document = @import("document.zig");
pub const Document = document.Document;
pub const LineRange = document.LineRange;

pub const editor = @import("editor.zig");
pub const Editor = editor.Editor;
pub const EditAction = editor.EditAction;
pub const ValidationMessage = editor.ValidationMessage;
pub const EligibilityError = editor.EligibilityError;
pub const checkEligibility = editor.checkEligibility;
pub const getEligibilityErrorMessage = editor.getEligibilityErrorMessage;
pub const isAllowedContentType = editor.isAllowedContentType;

test {
    _ = @import("gap_buffer_test.zig");
    _ = @import("editor_test.zig");
}
