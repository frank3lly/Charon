const std = @import("std");

pub const model = @import("model.zig");
pub const controller = @import("controller.zig");
pub const position = @import("position.zig");
pub const template = @import("template.zig");
pub const substitute = @import("substitute.zig");

pub const AttackId = model.AttackId;
pub const FuzzerPane = model.FuzzerPane;
pub const AttackType = model.AttackType;
pub const AttackState = model.AttackState;
pub const PayloadKind = model.PayloadKind;
pub const FuzzerWorkspaceError = model.FuzzerWorkspaceError;
pub const TemplateError = model.TemplateError;
pub const PayloadError = model.PayloadError;
pub const AttackError = model.AttackError;
pub const ResultError = model.ResultError;
pub const FuzzerModel = model.FuzzerModel;
pub const Position = position.Position;
pub const CompiledTemplate = template.CompiledTemplate;
pub const TemplateDiagnostic = template.TemplateDiagnostic;
pub const Replacement = substitute.Replacement;
pub const PayloadConfig = model.PayloadConfig;
pub const ResultViewState = model.ResultViewState;
pub const Confirmation = model.Confirmation;
pub const FuzzerController = controller.FuzzerController;
pub const ConfigField = controller.ConfigField;

test {
    std.testing.refAllDecls(@This());
    _ = model;
    _ = controller;
    _ = position;
    _ = template;
    _ = substitute;
    _ = @import("workspace_test.zig");
    _ = @import("position_test.zig");
}

