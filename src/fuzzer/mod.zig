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

pub const payload = @import("payload/mod.zig");
pub const plan = @import("plan.zig");
pub const job_queue = @import("job_queue.zig");
pub const rate_limiter = @import("rate_limiter.zig");
pub const result_ring = @import("result_ring.zig");
pub const worker = @import("worker.zig");
pub const dispatcher = @import("dispatcher.zig");
pub const attack_runtime = @import("attack_runtime.zig");

pub const AttackPlan = plan.AttackPlan;
pub const createPlan = plan.createPlan;
pub const PreparedTarget = plan.PreparedTarget;
pub const WorkerErrorCode = plan.WorkerErrorCode;
pub const Job = job_queue.Job;
pub const JobQueue = job_queue.JobQueue;
pub const RateLimiter = rate_limiter.RateLimiter;
pub const ControlState = rate_limiter.ControlState;
pub const Phase = rate_limiter.Phase;
pub const WakePipe = result_ring.WakePipe;
pub const ResultRing = result_ring.ResultRing;
pub const ResultOutcome = result_ring.ResultOutcome;
pub const ResultEnvelope = result_ring.ResultEnvelope;
pub const BaselineHttp = result_ring.BaselineHttp;
pub const BaselineEnvelope = result_ring.BaselineEnvelope;
pub const WorkerFatal = result_ring.WorkerFatal;
pub const WorkerMessage = result_ring.WorkerMessage;
pub const Worker = worker.Worker;
pub const ResultSpool = dispatcher.ResultSpool;
pub const AttackRuntime = attack_runtime.AttackRuntime;
pub const Counters = attack_runtime.Counters;

pub const result = @import("result.zig");
pub const result_spool = @import("result_spool.zig");
pub const result_sort = @import("result_sort.zig");
pub const result_service = @import("result_service.zig");

pub const DiffKind = result.DiffKind;
pub const Record = result.Record;
pub const DisplayResult = result.DisplayResult;
pub const OwnedPage = result.OwnedPage;
pub const PageRequest = result.PageRequest;
pub const SortKey = result_sort.SortKey;
pub const SortDirection = result_sort.SortDirection;
pub const ResultService = result_service.ResultService;
pub const ResultRequest = result_service.ResultRequest;
pub const ResultReply = result_service.ResultReply;
pub const RequestChannel = result_service.RequestChannel;
pub const ReplyChannel = result_service.ReplyChannel;

test {
    std.testing.refAllDecls(@This());
    _ = model;
    _ = controller;
    _ = position;
    _ = template;
    _ = substitute;
    _ = payload;
    _ = plan;
    _ = job_queue;
    _ = rate_limiter;
    _ = result_ring;
    _ = worker;
    _ = dispatcher;
    _ = attack_runtime;
    _ = result;
    _ = result_spool;
    _ = result_sort;
    _ = result_service;
    _ = @import("workspace_test.zig");
    _ = @import("position_test.zig");
    _ = @import("attack_test.zig");
    _ = @import("result_test.zig");
}

