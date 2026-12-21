pub const model = @import("model.zig");
pub const Config = model.Config;
pub const ProxyConfig = model.ProxyConfig;
pub const TlsConfig = model.TlsConfig;
pub const InterceptConfig = model.InterceptConfig;
pub const InterceptRuleConfig = model.InterceptRuleConfig;
pub const HistoryConfig = model.HistoryConfig;
pub const RepeaterConfig = model.RepeaterConfig;
pub const UiConfig = model.UiConfig;
pub const UiColorsConfig = model.UiColorsConfig;
pub const ExportConfig = model.ExportConfig;
pub const ScopeConfig = model.ScopeConfig;
pub const CookiesConfig = model.CookiesConfig;
pub const KeybindingConfig = model.KeybindingConfig;
pub const PluginsConfig = model.PluginsConfig;

pub const toml = @import("toml.zig");
pub const parseToml = toml.parseToml;
pub const TomlError = toml.TomlError;
pub const ParseResult = toml.ParseResult;

pub const validate = @import("validate.zig");
pub const validateConfig = validate.validateConfig;
pub const validateColor = validate.validateColor;
pub const ValidationError = validate.ValidationError;

pub const load = @import("load.zig");
pub const CliFlags = load.CliFlags;
pub const parseCliArgs = load.parseCliArgs;
pub const loadConfiguration = load.loadConfiguration;
pub const resolveDefaultConfigPath = load.resolveDefaultConfigPath;
pub const LoadedConfig = load.LoadedConfig;

pub const reload = @import("reload.zig");
pub const installSignalHandler = reload.installSignalHandler;
pub const requestReload = reload.requestReload;
pub fn getAndClearReloadFlag() bool {
    return reload.sighup_flag.swap(false, .acq_rel);
}
pub const prepareReload = reload.prepareReload;
pub const ReloadContext = reload.ReloadContext;
pub const ReloadCandidate = reload.ReloadCandidate;
pub const ReloadResult = reload.ReloadResult;
