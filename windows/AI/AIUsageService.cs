using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Lenotch.Services;

namespace Lenotch.AI;

/// One usage limit window, e.g. the 5-hour session or the week. `Amount` is a balance
/// shown instead of a percentage (e.g. "$12.34"); `Used` is then 0 while the account
/// can make requests and 1 when it can't. `Detail` adds a line in the hover bubble.
/// `IsHeadline` shows the window in the ring instead of the first one.
public sealed record UsageWindow(string Id, string Label, double Used, DateTime? ResetsAt,
                                 string? Amount = null, string? Detail = null, bool IsHeadline = false);

public abstract record ProviderUsage
{
    public sealed record Loading : ProviderUsage;
    public sealed record Ok(string? Plan, List<UsageWindow> Windows) : ProviderUsage;
    /// Signed in, but the reading failed or needs action (message says what).
    public sealed record Problem(string Message) : ProviderUsage;
    /// The tool isn't installed or signed in on this PC; hidden in the notch.
    public sealed record NotSetUp : ProviderUsage;

    public List<UsageWindow> WindowList => this is Ok ok ? ok.Windows : new List<UsageWindow>();
    public UsageWindow? Headline => WindowList.FirstOrDefault(window => window.IsHeadline) ?? WindowList.FirstOrDefault();
}

internal sealed class UsageException : Exception
{
    public enum Kind { NotSetUp, RateLimited, Problem }
    public Kind Reason { get; }
    public UsageException(Kind reason, string message = "") : base(message) { Reason = reason; }

    public static UsageException NotSetUp => new(Kind.NotSetUp);
    public static UsageException Problem(string message) => new(Kind.Problem, message);
}

/// Fetches usage for the enabled sources. Only polls while the widget is on screen.
public sealed class AIUsageService
{
    /// Keyed by `UsageSource.Id`.
    public Dictionary<string, ProviderUsage> Usage { get; } = new();
    private readonly Dictionary<string, DateTime> lastRefresh = new();
    /// Providers' usage endpoints are rate limited; don't ask more often than this.
    private static readonly TimeSpan MinimumInterval = TimeSpan.FromSeconds(60);

    public event Action? Changed;

    public ProviderUsage UsageOf(string id) => Usage.TryGetValue(id, out var usage) ? usage : new ProviderUsage.Loading();

    public async Task Refresh(IEnumerable<UsageSource> sources, bool force = false)
    {
        var tasks = new List<Task>();
        foreach (var source in sources)
        {
            if (!force && lastRefresh.TryGetValue(source.Id, out var last) && DateTime.UtcNow - last < MinimumInterval) continue;
            lastRefresh[source.Id] = DateTime.UtcNow;
            if (!Usage.ContainsKey(source.Id)) Usage[source.Id] = new ProviderUsage.Loading();
            tasks.Add(Load(source));
        }
        Changed?.Invoke();
        await Task.WhenAll(tasks);
    }

    private async Task Load(UsageSource source)
    {
        var result = await Fetch(source);
        // null means "keep the previous reading" (e.g. rate limited).
        if (result != null) Usage[source.Id] = result;
        Changed?.Invoke();
    }

    /// One reading, for the Test button in Settings.
    public static async Task<ProviderUsage> Test(CustomProvider provider) =>
        await Fetch(new UsageSource(provider)) ?? new ProviderUsage.Problem("Rate limited, try again shortly");

    private static async Task<ProviderUsage?> Fetch(UsageSource source)
    {
        try
        {
            if (source.Custom is { } custom) return await CustomUsage.Fetch(custom);
            return source.BuiltIn switch
            {
                AIProvider.Claude => await ClaudeUsage.Fetch(),
                AIProvider.Codex => await CodexUsage.Fetch(),
                AIProvider.Cursor => await CursorUsage.Fetch(),
                AIProvider.Copilot => await CopilotUsage.Fetch(),
                AIProvider.Grok => await GrokUsage.Fetch(),
                AIProvider.Kimi => await KimiUsage.Fetch(),
                AIProvider.Opencode => await OpenCodeUsage.Fetch(),
                AIProvider.Amp => await AmpUsage.Fetch(),
                AIProvider.DeepSeek => await DeepSeekUsage.Fetch(),
                AIProvider.Antigravity => await AntigravityUsage.Fetch(),
                _ => new ProviderUsage.NotSetUp(),
            };
        }
        catch (UsageException error) when (error.Reason == UsageException.Kind.NotSetUp) { return new ProviderUsage.NotSetUp(); }
        catch (UsageException error) when (error.Reason == UsageException.Kind.RateLimited) { return null; }
        catch (UsageException error) { return new ProviderUsage.Problem(error.Message); }
        catch (Exception) { return new ProviderUsage.Problem($"Couldn't reach {source.Title}"); }
    }
}

// MARK: - Shared helpers

internal static class UsageHttp
{
    public static readonly string Home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

    public static string HomePath(params string[] parts) => Path.Combine(new[] { Home }.Concat(parts).ToArray());

    public static async Task<string> Get(string url, Dictionary<string, string> headers, HttpMethod? method = null, string? body = null)
    {
        using var request = new HttpRequestMessage(method ?? HttpMethod.Get, url);
        if (!headers.Keys.Any(name => name.Equals("User-Agent", StringComparison.OrdinalIgnoreCase)))
            request.Headers.TryAddWithoutValidation("User-Agent", "Lenotch");
        foreach (var (name, value) in headers)
        {
            if (name.Equals("Content-Type", StringComparison.OrdinalIgnoreCase)) continue;
            request.Headers.TryAddWithoutValidation(name, value);
        }
        if (body != null) request.Content = new StringContent(body, Encoding.UTF8, "application/json");
        using var response = await Http.Client.SendAsync(request);
        var code = (int)response.StatusCode;
        if (code is >= 200 and < 300) return await response.Content.ReadAsStringAsync();
        throw response.StatusCode switch
        {
            HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => UsageException.Problem("Sign in again"),
            HttpStatusCode.TooManyRequests => new UsageException(UsageException.Kind.RateLimited),
            _ => UsageException.Problem("Usage unavailable right now"),
        };
    }

    /// Runs a command-line tool and returns its standard output. A tool that's still running
    /// after `timeout` is stopped and counts as failed.
    public static async Task<string?> Run(string file, string arguments, TimeSpan? timeout = null)
    {
        try
        {
            using var process = Process.Start(new ProcessStartInfo(file, arguments)
            {
                RedirectStandardOutput = true,
                // Not captured, so no pipe there can fill up or be held open by a child.
                RedirectStandardError = false,
                UseShellExecute = false,
                CreateNoWindow = true,
            });
            if (process == null) return null;
            // A tool on a deadline runs in a job with everything it starts, so the timeout can end
            // them all: a child that keeps a pipe open would otherwise keep a read blocked.
            using var job = timeout != null ? new ToolJob(process) : null;
            // Closed on return, which ends a read still pending.
            using var stdout = process.StandardOutput;
            var output = stdout.ReadToEndAsync();
            var work = Task.WhenAll(output, process.WaitForExitAsync());
            if (timeout is { } limit && await Task.WhenAny(work, Task.Delay(limit)) != work)
            {
                job?.Kill();
                try { process.Kill(entireProcessTree: true); } catch (Exception) { }
                return null;
            }
            await work;
            return process.ExitCode == 0 ? output.Result.Trim() : null;
        }
        catch (Exception)
        {
            return null;
        }
    }

    /// A Windows job holding a tool and the processes it starts (they join it unless they
    /// break away). Children started before the tool is added escape it; that window is tiny.
    private sealed class ToolJob : IDisposable
    {
        private readonly IntPtr handle;

        public ToolJob(Process process)
        {
            handle = CreateJobObject(IntPtr.Zero, null);
            if (handle != IntPtr.Zero) AssignProcessToJobObject(handle, process.Handle);
        }

        public void Kill()
        {
            if (handle != IntPtr.Zero) TerminateJobObject(handle, 1);
        }

        public void Dispose()
        {
            if (handle != IntPtr.Zero) CloseHandle(handle);
        }

        [DllImport("kernel32.dll", EntryPoint = "CreateJobObjectW", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateJobObject(IntPtr attributes, string? name);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool TerminateJobObject(IntPtr job, uint exitCode);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);
    }

    public static JsonElement? ReadJson(string path)
    {
        try
        {
            if (!File.Exists(path)) return null;
            using var document = JsonDocument.Parse(File.ReadAllText(path));
            return document.RootElement.Clone();
        }
        catch (Exception)
        {
            return null;
        }
    }

    public static JsonElement ParseJson(string text)
    {
        try
        {
            using var document = JsonDocument.Parse(text);
            return document.RootElement.Clone();
        }
        catch (JsonException)
        {
            throw UsageException.Problem("Unexpected response");
        }
    }
}

internal static class Json
{
    public static JsonElement? Get(this JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object && element.TryGetProperty(name, out var value) && value.ValueKind != JsonValueKind.Null
            ? value : null;

    public static double? AsNumber(this JsonElement? element) => element switch
    {
        { ValueKind: JsonValueKind.Number } e => e.GetDouble(),
        { ValueKind: JsonValueKind.String } e when double.TryParse(e.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var n) => n,
        _ => null,
    };

    public static string? AsString(this JsonElement? element) =>
        element is { ValueKind: JsonValueKind.String } e ? e.GetString() : null;

    /// Reads a value by dot path, e.g. `data.limits.0.used`.
    public static JsonElement? At(this JsonElement root, string path)
    {
        JsonElement? current = root;
        foreach (var component in path.Split('.', StringSplitOptions.RemoveEmptyEntries))
        {
            if (current is not { } node) return null;
            if (node.ValueKind == JsonValueKind.Object) current = node.Get(component);
            else if (node.ValueKind == JsonValueKind.Array && int.TryParse(component, out var index) && index >= 0
                     && index < node.GetArrayLength()) current = node[index];
            else return null;
        }
        return current;
    }

    /// ISO 8601 text, or Unix seconds / milliseconds.
    public static DateTime? AsDate(this JsonElement? element)
    {
        if (element.AsString() is { } text)
        {
            if (DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var date))
                return date.UtcDateTime;
            if (double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out var number)) return FromEpoch(number);
            return null;
        }
        return element.AsNumber() is { } value ? FromEpoch(value) : null;
    }

    public static DateTime FromEpoch(double value) =>
        DateTimeOffset.FromUnixTimeMilliseconds((long)(value > 1e12 ? value : value * 1000)).UtcDateTime;
}

// MARK: - Claude Code

/// Claude Code keeps its sign-in in ~/.claude/.credentials.json on Windows.
/// Expired tokens aren't refreshed here, since that would sign Claude Code out.
internal static class ClaudeUsage
{
    public static async Task<ProviderUsage> Fetch()
    {
        var folder = Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR") ?? UsageHttp.HomePath(".claude");
        if (UsageHttp.ReadJson(Path.Combine(folder, ".credentials.json")) is not { } root
            || root.Get("claudeAiOauth") is not { } oauth
            || oauth.Get("accessToken").AsString() is not { Length: > 0 } token) throw UsageException.NotSetUp;
        if (oauth.Get("expiresAt").AsNumber() is { } expires && expires / 1000 < DateTimeOffset.UtcNow.ToUnixTimeSeconds())
            throw UsageException.Problem("Open Claude Code to refresh");

        var body = UsageHttp.ParseJson(await UsageHttp.Get("https://api.anthropic.com/api/oauth/usage", new()
        {
            ["Authorization"] = $"Bearer {token}",
            ["anthropic-beta"] = "oauth-2025-04-20",
        }));
        var windows = new[] { ("session", "Current session", "five_hour"), ("week", "All models", "seven_day"),
                ("opus", "Opus", "seven_day_opus"), ("sonnet", "Sonnet", "seven_day_sonnet") }
            .Select(w => body.Get(w.Item3) is { } window && window.Get("utilization").AsNumber() is { } used
                ? new UsageWindow(w.Item1, w.Item2, used / 100, window.Get("resets_at").AsDate())
                : null)
            .OfType<UsageWindow>().ToList();
        return new ProviderUsage.Ok(null, windows);
    }
}

// MARK: - Codex

/// Codex keeps its ChatGPT sign-in in ~/.codex/auth.json and refreshes it itself.
internal static class CodexUsage
{
    public static async Task<ProviderUsage> Fetch()
    {
        var folder = Environment.GetEnvironmentVariable("CODEX_HOME") ?? UsageHttp.HomePath(".codex");
        if (UsageHttp.ReadJson(Path.Combine(folder, "auth.json")) is not { } root
            || root.Get("tokens") is not { } tokens
            || tokens.Get("access_token").AsString() is not { Length: > 0 } token) throw UsageException.NotSetUp;

        var body = UsageHttp.ParseJson(await UsageHttp.Get("https://chatgpt.com/backend-api/wham/usage", new()
        {
            ["Authorization"] = $"Bearer {token}",
            ["ChatGPT-Account-Id"] = tokens.Get("account_id").AsString() ?? "",
        }));
        var limits = body.Get("rate_limit");
        var windows = new[] { "primary", "secondary" }
            .Select(id => limits?.Get(id + "_window") is { } window && window.Get("used_percent").AsNumber() is { } used
                ? new UsageWindow(id, Label(window.Get("limit_window_seconds").AsNumber(), id), used / 100,
                    window.Get("reset_at").AsNumber() is { } reset ? Json.FromEpoch(reset) : null)
                : null)
            .OfType<UsageWindow>().ToList();
        var plan = body.Get("plan_type").AsString();
        return new ProviderUsage.Ok(plan != null ? Capitalize(plan) : null, windows);
    }

    private static string Label(double? seconds, string fallback) => seconds switch
    {
        18_000 => "5h limit",
        604_800 => "Weekly limit",
        >= 86_400 => $"{(int)(seconds.Value / 86_400)}-day limit",
        { } s => $"{(int)(s / 3_600)}h limit",
        _ => fallback == "primary" ? "5h limit" : "Weekly limit",
    };

    public static string Capitalize(string text) =>
        CultureInfo.InvariantCulture.TextInfo.ToTitleCase(text.ToLowerInvariant());
}

// MARK: - GitHub Copilot

/// Copilot's quota, authenticated with the GitHub CLI's sign-in. gh can hold several
/// accounts (e.g. a personal one and a Copilot Business one); Settings picks which.
internal static class CopilotUsage
{
    /// An account signed in to gh, from `gh auth status`. `Active` is gh's current account for the host.
    public sealed record Account(string Host, string Login, bool Active)
    {
        public string Id => $"{Host}/{Login}";
        public string Title => Host == "github.com" ? Login : $"{Login} ({Host})";
    }

    /// The chosen account as "host/login"; null uses gh's active account. Mirrors `AppSettings.CopilotAccount`.
    public static string? ChosenAccount { get; set; }

    private static string Gh
    {
        get
        {
            var installed = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "GitHub CLI", "gh.exe");
            return File.Exists(installed) ? installed : "gh";
        }
    }

    /// Every account gh is signed in to, across hosts.
    public static async Task<List<Account>> Accounts()
    {
        var accounts = new List<Account>();
        if (await UsageHttp.Run(Gh, "auth status --json hosts") is not { Length: > 0 } output) return accounts;
        try
        {
            if (UsageHttp.ParseJson(output).Get("hosts") is not { ValueKind: JsonValueKind.Object } hosts) return accounts;
            foreach (var host in hosts.EnumerateObject().OrderBy(h => h.Name == "github.com" ? "" : h.Name))
            {
                if (host.Value.ValueKind != JsonValueKind.Array) continue;
                foreach (var entry in host.Value.EnumerateArray())
                    if (entry.Get("login").AsString() is { Length: > 0 } login)
                        accounts.Add(new Account(host.Name, login, entry.Get("active") is { ValueKind: JsonValueKind.True }));
            }
        }
        catch (Exception) { }
        return accounts;
    }

    public static Task<ProviderUsage> Fetch() => Fetch(ChosenAccount);

    public static async Task<ProviderUsage> Fetch(string? account)
    {
        var host = "github.com";
        var arguments = "auth token";
        if (account is { Length: > 0 } && account.LastIndexOf('/') is var slash and > 0)
        {
            host = account[..slash];
            arguments += $" --hostname {host} --user {account[(slash + 1)..]}";
        }
        else
        {
            account = null;
        }
        var token = await UsageHttp.Run(Gh, arguments);
        if (string.IsNullOrEmpty(token))
            // A chosen account that gh has since signed out of should say so rather than vanish.
            throw account != null ? UsageException.Problem("Sign in to gh again") : UsageException.NotSetUp;

        // GHE.com (data residency) has its API on api.<subdomain>.ghe.com.
        var api = host == "github.com" || host.EndsWith(".ghe.com") ? $"https://api.{host}" : $"https://{host}/api/v3";
        var body = UsageHttp.ParseJson(await UsageHttp.Get($"{api}/copilot_internal/user", new()
        {
            ["Authorization"] = $"token {token}",
            ["Accept"] = "application/json",
        }));
        if (body.Get("copilot_plan").AsString() is not { } plan)
            throw account != null ? UsageException.Problem("No Copilot plan on this account") : UsageException.NotSetUp;
        DateTime? resets = DateTime.TryParseExact(body.Get("quota_reset_date").AsString(), "yyyy-MM-dd",
            CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var date) ? date.ToUniversalTime() : null;
        var snapshots = body.Get("quota_snapshots");
        var windows = new[] { ("premium_interactions", "Premium requests"), ("chat", "Chat"), ("completions", "Completions") }
            .Select(q => snapshots?.Get(q.Item1) is { } quota
                         && quota.Get("unlimited") is not { ValueKind: JsonValueKind.True }
                         && quota.Get("percent_remaining").AsNumber() is { } remaining
                ? new UsageWindow(q.Item1, q.Item2, 1 - remaining / 100, resets)
                : null)
            .OfType<UsageWindow>().ToList();
        return new ProviderUsage.Ok(CodexUsage.Capitalize(plan), windows);
    }
}

// MARK: - Cursor

/// The Cursor editor keeps its session in its SQLite state database.
internal static class CursorUsage
{
    public static async Task<ProviderUsage> Fetch()
    {
        var path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            "Cursor", "User", "globalStorage", "state.vscdb");
        if (!File.Exists(path) || SqliteReader.Value("cursorAuth/accessToken", path) is not { Length: > 0 } token)
            throw UsageException.NotSetUp;
        var account = SqliteReader.Value("cursorAuth/stripeMembershipAuthId", path) is { Length: > 0 } id
            ? id
            : Jwt.Claims(token)?.Get("sub").AsString();
        if (account == null) throw UsageException.NotSetUp;

        var root = UsageHttp.ParseJson(await UsageHttp.Get("https://cursor.com/api/usage-summary", new()
        {
            ["Cookie"] = $"WorkosCursorSessionToken={account}::{token}",
            ["Accept"] = "application/json",
        }));
        var resets = root.Get("billingCycleEnd").AsDate();
        var plan = root.Get("individualUsage")?.Get("plan");
        var windows = new List<UsageWindow>();
        if (plan?.Get("autoPercentUsed").AsNumber() is { } auto)
            windows.Add(new UsageWindow("auto", "Auto usage", auto / 100, resets));
        if (plan?.Get("apiPercentUsed").AsNumber() is { } api && api > 0)
            windows.Add(new UsageWindow("api", "API usage", api / 100, resets));
        if (windows.Count == 0 && plan?.Get("totalPercentUsed").AsNumber() is { } total)
            windows.Add(new UsageWindow("total", "Included usage", total / 100, resets));
        if (windows.Count == 0) throw UsageException.Problem("Nothing metered on this plan");
        var membership = root.Get("membershipType").AsString();
        return new ProviderUsage.Ok(membership != null ? CodexUsage.Capitalize(membership) : null, windows);
    }
}

// MARK: - Grok

/// The Grok CLI keeps its xAI session in ~/.grok/auth.json.
internal static class GrokUsage
{
    public static async Task<ProviderUsage> Fetch()
    {
        if (UsageHttp.ReadJson(UsageHttp.HomePath(".grok", "auth.json")) is not { ValueKind: JsonValueKind.Object } root)
            throw UsageException.NotSetUp;
        // Only sessions issued by xAI's own sign-in; prefer one that hasn't expired.
        var entries = root.EnumerateObject()
            .Where(p => p.Value.ValueKind == JsonValueKind.Object
                        && (p.Name.Split("::")[0] == "https://auth.x.ai" || p.Value.Get("oidc_issuer").AsString() == "https://auth.x.ai"))
            .Select(p => p.Value).ToList();
        var entry = entries.FirstOrDefault(e => (e.Get("expires_at").AsDate() ?? DateTime.MaxValue) > DateTime.UtcNow);
        if (entry.ValueKind == JsonValueKind.Undefined && entries.Count > 0) entry = entries[0];
        if (entry.ValueKind != JsonValueKind.Object || entry.Get("key").AsString() is not { Length: > 0 } token)
            throw UsageException.NotSetUp;

        var body = UsageHttp.ParseJson(await UsageHttp.Get("https://cli-chat-proxy.grok.com/v1/billing?format=credits", new()
        {
            ["Authorization"] = $"Bearer {token}",
            ["X-XAI-Token-Auth"] = "xai-grok-cli",
            ["Accept"] = "application/json",
        }));
        if (body.Get("config") is not { } config) throw UsageException.Problem("Unexpected response");
        var resets = config.Get("currentPeriod")?.Get("end").AsDate() ?? config.Get("billingPeriodEnd").AsDate();
        var windows = new List<UsageWindow>();
        if (config.Get("creditUsagePercent").AsNumber() is { } percent)
        {
            windows.Add(new UsageWindow("credits", "Credits", percent / 100, resets));
        }
        else if (config.Get("productUsage") is { ValueKind: JsonValueKind.Array } products)
        {
            foreach (var product in products.EnumerateArray())
            {
                if (product.Get("usagePercent").AsNumber() is not { } used) continue;
                var name = product.Get("product").AsString() ?? "Usage";
                windows.Add(new UsageWindow(name, name, used / 100, resets));
            }
        }
        if (windows.Count == 0) throw UsageException.Problem("Nothing metered yet");
        return new ProviderUsage.Ok(null, windows);
    }
}

// MARK: - Kimi Code

/// The Kimi Code CLI keeps its session in ~/.kimi-code/credentials/kimi-code.json.
internal static class KimiUsage
{
    public static async Task<ProviderUsage> Fetch()
    {
        var home = Environment.GetEnvironmentVariable("KIMI_CODE_HOME") ?? UsageHttp.HomePath(".kimi-code");
        if (UsageHttp.ReadJson(Path.Combine(home, "credentials", "kimi-code.json")) is not { } root
            || root.Get("access_token").AsString() is not { Length: > 0 } token) throw UsageException.NotSetUp;
        if (root.Get("expires_at").AsNumber() is { } expires && expires < DateTimeOffset.UtcNow.ToUnixTimeSeconds())
            throw UsageException.Problem("Open Kimi Code to refresh");

        var response = UsageHttp.ParseJson(await UsageHttp.Get("https://api.kimi.com/coding/v1/usages", new()
        {
            ["Authorization"] = $"Bearer {token}",
            ["Accept"] = "application/json",
        }));
        var windows = new List<UsageWindow>();
        if (response.Get("limits") is { ValueKind: JsonValueKind.Array } limits)
            foreach (var entry in limits.EnumerateArray())
                if (entry.Get("detail") is { } detail && Row(detail, "rolling", "5h limit") is { } window) windows.Add(window);
        if (response.Get("usage") is { } summary && Row(summary, "weekly", "Weekly limit") is { } week) windows.Add(week);
        if (windows.Count == 0) throw UsageException.Problem("No usage limits on this account");
        var plan = response.Get("user")?.Get("membership")?.Get("level").AsString();
        return new ProviderUsage.Ok(plan != null ? CodexUsage.Capitalize(plan.Replace("LEVEL_", "")) : null, windows);
    }

    private static UsageWindow? Row(JsonElement detail, string id, string label)
    {
        if (detail.Get("limit").AsNumber() is not { } limit || limit <= 0) return null;
        var used = detail.Get("used").AsNumber() ?? (detail.Get("remaining").AsNumber() is { } remaining ? limit - remaining : null);
        return used is { } u ? new UsageWindow(id, label, u / limit, detail.Get("resetTime").AsDate()) : null;
    }
}

// MARK: - OpenCode

/// OpenCode stores its Go plan key in ~/.local/share/opencode/auth.json.
internal static class OpenCodeUsage
{
    public static async Task<ProviderUsage> Fetch()
    {
        if (UsageHttp.ReadJson(UsageHttp.HomePath(".local", "share", "opencode", "auth.json")) is not { } root
            || root.Get("opencode-go") is not { } entry) throw UsageException.NotSetUp;
        var token = entry.ValueKind == JsonValueKind.String
            ? entry.GetString()
            : new[] { "key", "apiKey", "api_key", "token", "accessToken" }.Select(k => entry.Get(k).AsString()).FirstOrDefault(s => s != null);
        if (string.IsNullOrEmpty(token)) throw UsageException.NotSetUp;

        var body = UsageHttp.ParseJson(await UsageHttp.Get("https://opencode.ai/zen/go/v1/usage", new()
        {
            ["Authorization"] = $"Bearer {token}",
            ["Accept"] = "application/json",
        }));
        if (body.Get("usage") is not { } usage) throw UsageException.Problem("Unexpected response");
        var windows = new[] { ("rolling", "5h limit"), ("weekly", "Weekly limit"), ("monthly", "Monthly limit") }
            .Select(w => usage.Get(w.Item1) is { } window && window.Get("percent").AsNumber() is { } percent
                ? new UsageWindow(w.Item1, w.Item2, percent / 100, window.Get("resetsAt").AsDate())
                : null)
            .OfType<UsageWindow>().ToList();
        if (windows.Count == 0) throw UsageException.Problem("Unexpected response");
        return new ProviderUsage.Ok("Go", windows);
    }
}

// MARK: - Amp

/// The Amp CLI keeps its API key in ~/.local/share/amp/secrets.json; usage comes back as display text.
internal static class AmpUsage
{
    public static async Task<ProviderUsage> Fetch()
    {
        var candidates = new[]
        {
            UsageHttp.HomePath(".local", "share", "amp", "secrets.json"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "amp", "secrets.json"),
        };
        var root = candidates.Select(UsageHttp.ReadJson).FirstOrDefault(r => r != null);
        var token = root is { } r
            ? new[] { "apiKey@https://ampcode.com/", "apiKey@https://ampcode.com" }.Select(k => r.Get(k).AsString()).FirstOrDefault(s => s != null)
            : null;
        if (string.IsNullOrEmpty(token)) throw UsageException.NotSetUp;

        var response = UsageHttp.ParseJson(await UsageHttp.Get("https://ampcode.com/api/internal", new()
        {
            ["Authorization"] = $"Bearer {token}",
            ["Accept"] = "application/json",
        }, HttpMethod.Post, """{"jsonrpc":"2.0","method":"userDisplayBalanceInfo","params":{},"id":1}"""));
        var text = (response.Get("result") ?? response).Get("displayText").AsString()
                   ?? throw UsageException.Problem("Unexpected response");
        var clean = text.Replace("**", "");

        // "Amp Pro Subscription: 72% agent usage and 90% orb usage remaining"
        var tier = Regex.Match(clean, @"Amp\s+(.+?)\s+(?:Subscription|Tier):.*?([0-9.]+)%.*?([0-9.]+)%", RegexOptions.IgnoreCase);
        if (tier.Success && double.TryParse(tier.Groups[2].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var agent)
            && double.TryParse(tier.Groups[3].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var orb))
        {
            return new ProviderUsage.Ok(tier.Groups[1].Value, new List<UsageWindow>
            {
                new("agent", "Agent usage", (100 - agent) / 100, null),
                new("orb", "Orb usage", (100 - orb) / 100, null),
            });
        }
        // "Amp Free: $4.20/$10 remaining (replenishes +$0.42/hour)"
        var free = Regex.Match(clean, @"Amp Free:\s*\$([0-9.]+)/\$([0-9.]+)\s+remaining", RegexOptions.IgnoreCase);
        if (free.Success && double.TryParse(free.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var left)
            && double.TryParse(free.Groups[2].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var total) && total > 0)
        {
            return new ProviderUsage.Ok("Free", new List<UsageWindow> { new("free", "Free allowance", 1 - left / total, null) });
        }
        throw UsageException.Problem("Couldn't read Amp's balance");
    }
}

// MARK: - DeepSeek

/// DeepSeek has no local sign-in to read. Either the user signs in to the DeepSeek
/// Platform in Lenotch's own window (the session token is kept encrypted for this
/// Windows user), which shows the whole account the way platform.deepseek.com does,
/// or enters an API key (also encrypted, or taken from DEEPSEEK_API_KEY), which only
/// reports the balance.
public static class DeepSeekUsage
{
    public const string Platform = "https://platform.deepseek.com/";
    private static string KeyFile => Path.Combine(Core.AppSettings.Folder, "Keys", "deepseek.bin");
    private static string SessionFile => Path.Combine(Core.AppSettings.Folder, "Keys", "deepseek-session.bin");

    /// Whether a key is saved in Lenotch (not counting the environment variable).
    public static bool HasSavedKey => File.Exists(KeyFile);

    public static string? ApiKey
    {
        get
        {
            if (ReadSecret(KeyFile) is { } key) return key;
            var env = Environment.GetEnvironmentVariable("DEEPSEEK_API_KEY");
            return string.IsNullOrWhiteSpace(env) ? null : env.Trim();
        }
    }

    /// Saves the key; an empty one removes it.
    public static void SaveApiKey(string key) => WriteSecret(KeyFile, key);

    /// The DeepSeek Platform session from signing in to the account in Lenotch.
    public static string? SessionToken => ReadSecret(SessionFile);
    public static bool IsSignedIn => File.Exists(SessionFile);

    /// Saves the session from the sign-in window; an empty one signs out.
    public static void SaveSessionToken(string token) => WriteSecret(SessionFile, token);

    private static string? ReadSecret(string file)
    {
        try
        {
            if (File.Exists(file))
                return Encoding.UTF8.GetString(System.Security.Cryptography.ProtectedData.Unprotect(
                    File.ReadAllBytes(file), null, System.Security.Cryptography.DataProtectionScope.CurrentUser));
        }
        catch (Exception) { }
        return null;
    }

    private static void WriteSecret(string file, string value)
    {
        try
        {
            var trimmed = value.Trim();
            if (trimmed.Length == 0) { File.Delete(file); return; }
            Directory.CreateDirectory(Path.GetDirectoryName(file)!);
            File.WriteAllBytes(file, System.Security.Cryptography.ProtectedData.Protect(
                Encoding.UTF8.GetBytes(trimmed), null, System.Security.Cryptography.DataProtectionScope.CurrentUser));
        }
        catch (Exception) { }
    }

    public static async Task<ProviderUsage> Fetch()
    {
        if (SessionToken is { } token) return await FetchAccount(token);
        if (ApiKey is not { } key) throw UsageException.NotSetUp;
        string text;
        try
        {
            text = await UsageHttp.Get("https://api.deepseek.com/user/balance", new()
            {
                ["Authorization"] = $"Bearer {key}",
                ["Accept"] = "application/json",
            });
        }
        catch (UsageException error) when (error.Message == "Sign in again")
        {
            throw UsageException.Problem("Check your DeepSeek API key");
        }
        var root = UsageHttp.ParseJson(text);
        if (root.Get("balance_infos") is not { ValueKind: JsonValueKind.Array } infos || infos.GetArrayLength() == 0)
            throw UsageException.Problem("Unexpected response");
        var list = infos.EnumerateArray().ToList();
        var info = list.FirstOrDefault(i => i.Get("currency").AsString() == "USD");
        if (info.ValueKind != JsonValueKind.Object) info = list[0];
        var currency = info.Get("currency").AsString() ?? "USD";
        var total = info.Get("total_balance").AsNumber() ?? 0;
        var granted = info.Get("granted_balance").AsNumber() ?? 0;
        var available = root.Get("is_available") is { } flag ? flag.ValueKind == JsonValueKind.True : total > 0;
        return new ProviderUsage.Ok(null, new List<UsageWindow>
        {
            new("balance", "Balance", available ? 0 : 1, null, Format(total, currency),
                granted > 0 ? $"{Format(granted, currency)} granted" : null),
        });
    }

    /// Reads the endpoints platform.deepseek.com's own usage page uses (as codenotch
    /// does): the account summary (wallets and total spend) and the last 30 days of
    /// tokens, requests and cost per API key and model.
    public static async Task<ProviderUsage> FetchAccount(string token)
    {
        // Days at one fixed offset (whole hours), the way the Platform's own page asks: the
        // range must start and end at midnight for `tz`, so it's counted in plain 24-hour
        // days. Calendar days broke it once daylight saving time changed within the range.
        var tz = (long)Math.Floor(TimeZoneInfo.Local.GetUtcOffset(DateTime.Now).TotalSeconds / 3600) * 3600;
        var local = DateTimeOffset.UtcNow.ToUnixTimeSeconds() + tz;
        var today = local - local % 86400 - tz;
        var query = $"start={today - 29 * 86400}&end={today + 86400}&tz={tz}";
        var summaryTask = PlatformData("api/v0/users/get_user_summary", token);
        var amountTask = PlatformData($"api/v0/usage/by_api_key/amount?{query}", token);
        var costTask = PlatformData($"api/v0/usage/by_api_key/cost?{query}", token);
        await Task.WhenAll(summaryTask, amountTask, costTask);
        var (summary, amount, cost) = (summaryTask.Result, amountTask.Result, costTask.Result);

        // One wallet per currency; the one actually funded or used is the account's.
        var costs = Items(summary.Get("total_costs"));
        var wallets = Items(summary.Get("normal_wallets"))
            .Select(w => (Currency: w.Get("currency").AsString(), Balance: w.Get("balance").AsNumber()))
            .Where(w => w.Currency != null && w.Balance != null)
            .Select(w => (Currency: w.Currency!, Balance: w.Balance!.Value,
                          Spent: costs.FirstOrDefault(c => c.Get("currency").AsString() == w.Currency)
                              is { ValueKind: JsonValueKind.Object } c ? c.Get("amount").AsNumber() ?? 0 : 0))
            .ToList();
        if (wallets.Count == 0) throw UsageException.Problem("Unexpected response");
        var wallet = wallets.MaxBy(w => w.Balance + w.Spent);

        // Last 30 days: tokens and requests from `amount`, cost from `cost`.
        double tokens = 0, requests = 0;
        foreach (var series in Items(amount.Get("series")))
            foreach (var bucket in Items(series.Get("buckets")))
            {
                var usage = bucket.Get("usage");
                if (usage is not { ValueKind: JsonValueKind.Object } values) continue;
                foreach (var name in new[] { "PROMPT_CACHE_HIT_TOKEN", "PROMPT_CACHE_MISS_TOKEN", "RESPONSE_TOKEN" })
                    tokens += values.Get(name).AsNumber() ?? 0;
                requests += values.Get("REQUEST").AsNumber() ?? 0;
            }
        var currencies = Items(cost.Get("data"));
        var spending = currencies.FirstOrDefault(c => c.Get("currency").AsString() == wallet.Currency);
        if (spending.ValueKind != JsonValueKind.Object && currencies.Count > 0) spending = currencies[0];
        double spent = 0;
        if (spending.ValueKind == JsonValueKind.Object)
            foreach (var series in Items(spending.Get("series")))
                foreach (var bucket in Items(series.Get("buckets")))
                    spent += bucket.Get("cost").AsNumber() ?? 0;
        var spendingCurrency = spending.ValueKind == JsonValueKind.Object ? spending.Get("currency").AsString() : null;

        return new ProviderUsage.Ok(null, new List<UsageWindow>
        {
            new("balance", "Balance", wallet.Balance > 0 ? 0 : 1, null, Format(wallet.Balance, wallet.Currency),
                $"{Format(wallet.Spent, wallet.Currency)} spent in total"),
            new("month", "Last 30 days", 0, null, Format(spent, spendingCurrency ?? wallet.Currency),
                $"{Compact(tokens)} tokens · {Compact(requests)} requests"),
        });
    }

    private static List<JsonElement> Items(JsonElement? element) =>
        element is { ValueKind: JsonValueKind.Array } array ? array.EnumerateArray().ToList() : new List<JsonElement>();

    /// One Platform call; returns its `data.biz_data`. The Platform answers HTTP 200
    /// even when the session has ended, with an error `code` in the body.
    private static async Task<JsonElement> PlatformData(string path, string token)
    {
        string text;
        try
        {
            text = await UsageHttp.Get(Platform + path, new()
            {
                ["Authorization"] = $"Bearer {token}",
                ["Accept"] = "application/json",
                ["x-client-platform"] = "web",
            });
        }
        catch (UsageException error) when (error.Message == "Sign in again")
        {
            throw UsageException.Problem("Sign in to DeepSeek again");
        }
        var root = UsageHttp.ParseJson(text);
        if (root.Get("code").AsNumber() is { } code && code != 0)
            throw UsageException.Problem(code is >= 40000 and < 41000 ? "Sign in to DeepSeek again" : "Usage unavailable right now");
        // A rejected request (e.g. INVALID_PARAM) has `code` 0 but a `biz_code` and no data.
        if (root.At("data.biz_code").AsNumber() is { } bizCode && bizCode != 0)
            throw UsageException.Problem("Usage unavailable right now");
        if (root.At("data.biz_data") is not { ValueKind: JsonValueKind.Object } biz)
            throw UsageException.Problem("Unexpected response");
        return biz;
    }

    public static string Format(double value, string currency) =>
        (currency switch { "USD" => "$", "CNY" => "¥", _ => currency + " " }) + value.ToString("0.00", CultureInfo.InvariantCulture);

    /// 1234 → "1.2K", 3400000 → "3.4M".
    public static string Compact(double value) => value switch
    {
        >= 1e9 => (value / 1e9).ToString("0.0", CultureInfo.InvariantCulture) + "B",
        >= 1e6 => (value / 1e6).ToString("0.0", CultureInfo.InvariantCulture) + "M",
        >= 1e3 => (value / 1e3).ToString("0.0", CultureInfo.InvariantCulture) + "K",
        _ => ((long)value).ToString(CultureInfo.InvariantCulture),
    };
}

// MARK: - Antigravity

/// Google Antigravity: models share a 5-hour and a weekly limit per group (Gemini models,
/// Claude and GPT models). `agy usage` reports them with the CLI's own sign-in; without agy,
/// the app's local language server does (its port and CSRF token come from the running
/// process), and otherwise Google's Cloud Code API with the sign-in agy or the app keeps.
/// Lenotch refreshes that token itself, so signing in once is enough. Otherwise the last
/// reading stays.
internal static class AntigravityUsage
{
    private static ProviderUsage? lastReading;

    /// Accepts the language server's self-signed certificate, and only on 127.0.0.1.
    private static readonly HttpClient Local = new(new HttpClientHandler
    {
        ServerCertificateCustomValidationCallback = (request, _, _, _) => request.RequestUri?.Host == "127.0.0.1",
    }) { Timeout = TimeSpan.FromSeconds(5) };

    public static async Task<ProviderUsage> Fetch()
    {
        if (await AgyUsage() is { } agyReading)
        {
            lastReading = agyReading;
            return agyReading;
        }
        var servers = await RunningServers();
        var ports = servers.Count > 0 ? await ListeningPorts() : new Dictionary<int, List<int>>();
        // Unresponsive ports mustn't hold up the cloud fallback for long.
        var deadline = DateTime.UtcNow.AddSeconds(15);
        foreach (var (pid, token) in servers)
        {
            if (!ports.TryGetValue(pid, out var list)) continue;
            foreach (var port in list)
            {
                if (await QuotaSummary(port, token, deadline) is not { } reading) continue;
                lastReading = reading;
                return reading;
            }
        }
        try
        {
            if (await CliUsage() is { } reading)
            {
                lastReading = reading;
                return reading;
            }
        }
        catch (Exception) when (lastReading != null)
        {
            return lastReading;
        }
        if (lastReading != null) return lastReading;
        if (!IsInstalled && servers.Count == 0) throw UsageException.NotSetUp;
        throw UsageException.Problem(servers.Count == 0 ? "No Antigravity sign-in found: sign in to agy or Antigravity"
                                                        : "Antigravity is open but didn't share its usage");
    }

    private static string AgyPath => UsageHttp.HomePath(".local", "bin", "agy.exe");

    /// `agy usage --json`; null when agy isn't installed, signed out or didn't answer.
    private static async Task<ProviderUsage?> AgyUsage()
    {
        if (!File.Exists(AgyPath) || await UsageHttp.Run(AgyPath, "usage --json", TimeSpan.FromSeconds(20)) is not { } output)
            return null;
        try
        {
            var root = UsageHttp.ParseJson(output);
            return root.Get("status").AsString() == "SUCCESS" ? SummaryReading(root) : null;
        }
        catch (Exception)
        {
            return null;
        }
    }

    private static bool IsInstalled =>
        File.Exists(AgyPath)
        || Directory.Exists(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "Antigravity"))
        || Directory.Exists(UsageHttp.HomePath(".gemini", "antigravity"))
        || Directory.Exists(UsageHttp.HomePath(".gemini", "antigravity-cli"));

    /// Antigravity's language servers: their PIDs and the CSRF token from their command lines.
    private static async Task<List<(int Pid, string Token)>> RunningServers()
    {
        var output = await UsageHttp.Run("powershell.exe",
            "-NoProfile -NonInteractive -Command \"Get-CimInstance Win32_Process -Filter \\\"Name LIKE 'language_server%'\\\" | "
            + "ForEach-Object { [string]$_.ProcessId + ' ' + $_.CommandLine }\"");
        var servers = new List<(int, string)>();
        foreach (var line in (output ?? "").Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            var space = line.IndexOf(' ');
            if (space < 0 || !int.TryParse(line[..space], out var pid)
                || !line.Contains("antigravity", StringComparison.OrdinalIgnoreCase)) continue;
            // Go flags: -csrf_token=X, --csrf_token=X or either with the value as the next argument.
            var match = Regex.Match(line, @"(?:^|\s)--?csrf_token(?:=|\s+)""?([^\s""]+)");
            if (match.Success) servers.Add((pid, match.Groups[1].Value));
        }
        return servers;
    }

    /// Listening TCP ports by process, from netstat.
    private static async Task<Dictionary<int, List<int>>> ListeningPorts()
    {
        var ports = new Dictionary<int, List<int>>();
        var output = await UsageHttp.Run("netstat.exe", "-ano -p tcp") ?? "";
        foreach (var line in output.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            var fields = line.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            if (fields.Length < 5 || !fields[0].Equals("TCP", StringComparison.OrdinalIgnoreCase)
                || !fields[3].Equals("LISTENING", StringComparison.OrdinalIgnoreCase)
                || !int.TryParse(fields[4], out var pid)) continue;
            var colon = fields[1].LastIndexOf(':');
            if (colon < 0 || !int.TryParse(fields[1][(colon + 1)..], out var port)) continue;
            if (!ports.TryGetValue(pid, out var list)) ports[pid] = list = new List<int>();
            if (!list.Contains(port)) list.Add(port);
        }
        return ports;
    }

    /// The server speaks Connect over HTTPS with a self-signed certificate (plain HTTP on some ports).
    private static async Task<ProviderUsage?> QuotaSummary(int port, string token, DateTime deadline)
    {
        foreach (var scheme in new[] { "https", "http" })
        foreach (var method in new[] { "GetUserQuotaSummary", "RetrieveUserQuotaSummary" })
        {
            var left = deadline - DateTime.UtcNow;
            if (left <= TimeSpan.Zero) return null;
            try
            {
                using var timeout = new CancellationTokenSource(left < TimeSpan.FromSeconds(5) ? left : TimeSpan.FromSeconds(5));
                using var request = new HttpRequestMessage(HttpMethod.Post,
                    $"{scheme}://127.0.0.1:{port}/exa.language_server_pb.LanguageServerService/{method}");
                request.Headers.TryAddWithoutValidation("Connect-Protocol-Version", "1");
                request.Headers.TryAddWithoutValidation("X-Codeium-Csrf-Token", token);
                request.Content = new StringContent("{}", Encoding.UTF8, "application/json");
                using var response = await Local.SendAsync(request, timeout.Token);
                if (!response.IsSuccessStatusCode) continue;
                using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(timeout.Token));
                return SummaryReading(document.RootElement);
            }
            catch (Exception) { }
        }
        return null;
    }

    /// One row per group and window, e.g. "Gemini Models · 5-hour", in the order the groups
    /// come, the 5-hour limit before the weekly one. agy writes snake_case, the servers
    /// protobuf JSON; the groups can sit a few levels down ("command.data", "summary.response").
    private static ProviderUsage SummaryReading(JsonElement root)
    {
        if (QuotaGroups(root) is not { } groups) throw UsageException.Problem("No quotas reported");
        var windows = new List<UsageWindow>();
        foreach (var group in groups.EnumerateArray())
        {
            var name = (group.Get("displayName") ?? group.Get("display_name") ?? group.Get("name")).AsString() ?? "Models";
            if (group.Get("buckets") is not { ValueKind: JsonValueKind.Array } buckets) continue;
            var rows = buckets.EnumerateArray()
                .Where(bucket => bucket.Get("disabled") is not { ValueKind: JsonValueKind.True })
                .Select(bucket => (Bucket: bucket, Window: WindowLabel(bucket)))
                .OrderBy(row => Order(row.Window));
            foreach (var (bucket, window) in rows)
            {
                var bucketId = (bucket.Get("bucketId") ?? bucket.Get("bucket_id") ?? bucket.Get("id")).AsString();
                // Not a quota bucket: it names neither itself nor its window.
                if (bucketId == null && bucket.Get("window").AsString() == null) continue;
                // A limit that can't be read would leave a lower one in the ring; try another source.
                if (RemainingFraction(bucket) is not { } remaining) throw UsageException.Problem("Unreadable quota");
                // An untouched window's reset time moves with every reading; it means nothing yet.
                DateTime? resetsAt = null;
                try { if (remaining < 1) resetsAt = (bucket.Get("resetTime") ?? bucket.Get("reset_time")).AsDate(); }
                catch (ArgumentOutOfRangeException) { }
                windows.Add(new UsageWindow(bucketId ?? $"{name}-{window}", $"{name} · {window}", 1 - remaining, resetsAt));
            }
        }
        if (windows.Count == 0) throw UsageException.Problem("No quotas reported");
        // The ring shows the limit closest to running out, whichever group or window it is.
        var most = 0;
        for (var index = 1; index < windows.Count; index++)
            if (windows[index].Used > windows[most].Used) most = index;
        windows[most] = windows[most] with { IsHeadline = true };
        return new ProviderUsage.Ok(null, windows);
    }

    /// 0...1, or null when the bucket can't be read as a share. Protobuf JSON leaves out zero
    /// values, and agy's JSON omits them too, so a missing fraction means nothing is left,
    /// unless the bucket counts an amount instead.
    private static double? RemainingFraction(JsonElement bucket)
    {
        if ((bucket.Get("remainingFraction") ?? bucket.Get("remaining_fraction")) is not { } value)
            return (bucket.Get("remainingAmount") ?? bucket.Get("remaining_amount")) == null ? 0 : null;
        return ((JsonElement?)value).AsNumber() is { } fraction && double.IsFinite(fraction) ? Math.Clamp(fraction, 0, 1) : null;
    }

    /// The first "groups" list that holds quota buckets.
    private static JsonElement? QuotaGroups(JsonElement element, int depth = 0)
    {
        if (depth >= 5 || element.ValueKind != JsonValueKind.Object) return null;
        if (element.Get("groups") is { ValueKind: JsonValueKind.Array } groups
            && groups.EnumerateArray().Any(group => group.Get("buckets") != null)) return groups;
        foreach (var property in element.EnumerateObject())
            if (QuotaGroups(property.Value, depth + 1) is { } found) return found;
        return null;
    }

    /// "5h" → "5-hour", "weekly" → "Weekly"; the bucket's own name otherwise.
    private static string WindowLabel(JsonElement bucket)
    {
        var window = ((bucket.Get("window") ?? bucket.Get("bucketId") ?? bucket.Get("bucket_id") ?? bucket.Get("id")).AsString() ?? "")
            .ToLowerInvariant();
        if (window.EndsWith("5h") || window.Contains("five")) return "5-hour";
        if (window.EndsWith("weekly") || window.EndsWith("week")) return "Weekly";
        if (window.EndsWith("daily") || window.EndsWith("day")) return "Daily";
        var name = (bucket.Get("displayName") ?? bucket.Get("display_name") ?? bucket.Get("name")).AsString() ?? "Limit";
        return name.Replace(" Limit Remaining", "");
    }

    private static int Order(string window) => window switch { "5-hour" => 0, "Daily" => 1, "Weekly" => 2, _ => 3 };

    // MARK: CLI sign-in

    private const string CloudCode = "https://daily-cloudcode-pa.googleapis.com/v1internal:";

    /// Antigravity's OAuth client (the one its sign-ins are issued to).
    private const string ClientId = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com";
    /// An access token Lenotch refreshed itself, so one sign-in keeps working without agy.
    private static (string Token, DateTime Expiry, string RefreshToken)? refreshed;
    private static string? clientSecret;

    /// Null when there's no Antigravity sign-in on this PC.
    private static async Task<ProviderUsage?> CliUsage()
    {
        if (await AccessToken() is not { } token) return null;
        // Cloud Code only answers Antigravity's own clients.
        var headers = new Dictionary<string, string> { ["User-Agent"] = "antigravity", ["Authorization"] = $"Bearer {token}" };
        using var assist = JsonDocument.Parse(await UsageHttp.Get(CloudCode + "loadCodeAssist", headers, HttpMethod.Post,
            "{\"metadata\":{\"ideType\":\"ANTIGRAVITY\"}}"));
        var account = assist.RootElement;
        var project = account.Get("cloudaicompanionProject").AsString() ?? account.At("cloudaicompanionProject.id").AsString();
        var body = project == null ? "{}" : JsonSerializer.Serialize(new Dictionary<string, string> { ["project"] = project });
        return SummaryReading(UsageHttp.ParseJson(await UsageHttp.Get(CloudCode + "retrieveUserQuotaSummary", headers, HttpMethod.Post, body)));
    }

    /// A fresh access token: agy's or the app's when still valid, otherwise refreshed here
    /// from their refresh token (which stays valid until that sign-in is revoked).
    private static async Task<string?> AccessToken()
    {
        var signIns = StoredSignIns();
        if (signIns.Count == 0) return null;

        var soon = DateTime.UtcNow.AddSeconds(60);
        var best = signIns.MaxBy(signIn => signIn.Expiry);
        if (best.Expiry > soon && best.Token.Length > 0) return best.Token;
        var refreshTokens = signIns.Select(signIn => signIn.RefreshToken).OfType<string>().Where(token => token.Length > 0).ToList();
        if (refreshed is { } cached && cached.Expiry > soon && refreshTokens.Contains(cached.RefreshToken)) return cached.Token;

        var problem = "Sign in to Antigravity again";
        foreach (var refreshToken in refreshTokens)
        {
            try
            {
                var (token, lifetime) = await Refresh(refreshToken);
                refreshed = (token, DateTime.UtcNow.AddSeconds(lifetime), refreshToken);
                return token;
            }
            catch (UsageException error) when (error.Message.Length > 0) { problem = error.Message; }
        }
        throw UsageException.Problem(problem);
    }

    /// Every Antigravity sign-in saved on this PC. Where it's kept depends on the version of agy
    /// and the app: Credential Manager ("gemini:antigravity", or one per user in newer versions),
    /// the app's sign-in file, or a file store when Credential Manager isn't usable.
    private static List<(string Token, DateTime Expiry, string? RefreshToken)> StoredSignIns()
    {
        var texts = new List<string>();
        texts.AddRange(Credentials.ReadAll("gemini:*"));
        texts.AddRange(Credentials.ReadAll("*antigravity*"));
        var folders = new[]
        {
            UsageHttp.HomePath(".gemini"), UsageHttp.HomePath(".gemini", "antigravity-cli"),
            UsageHttp.HomePath(".gemini", "antigravity-ide"), UsageHttp.HomePath(".gemini", "antigravity"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Antigravity"),
        };
        foreach (var folder in folders)
        {
            try
            {
                foreach (var file in Directory.EnumerateFiles(folder))
                {
                    var name = Path.GetFileName(file).ToLowerInvariant();
                    if (!new[] { "token", "auth", "cred", "secret", "oauth" }.Any(name.Contains)
                        || new FileInfo(file).Length > 512 * 1024) continue;
                    try { texts.Add(File.ReadAllText(file)); } catch (Exception) { }
                }
            }
            catch (Exception) { }
        }
        var signIns = new List<(string, DateTime, string?)>();
        foreach (var text in texts) CollectSignIns(text, signIns, 0);
        return signIns.Distinct().ToList();
    }

    /// Finds tokens in a saved value: JSON (any nesting), go-keyring's base64 form, or base64 JSON.
    private static void CollectSignIns(string text, List<(string, DateTime, string?)> signIns, int depth)
    {
        if (depth > 6) return;
        text = text.Trim();
        if (text.StartsWith("go-keyring-base64:", StringComparison.Ordinal)) text = text["go-keyring-base64:".Length..];
        try
        {
            using var document = JsonDocument.Parse(text);
            CollectSignIns(document.RootElement, signIns, depth + 1);
            return;
        }
        catch (JsonException) { }
        if (text.Length <= 16) return;
        try { CollectSignIns(Encoding.UTF8.GetString(Convert.FromBase64String(text)), signIns, depth + 1); }
        catch (FormatException) { }
    }

    private static void CollectSignIns(JsonElement element, List<(string, DateTime, string?)> signIns, int depth)
    {
        if (depth > 8) return;
        switch (element.ValueKind)
        {
            case JsonValueKind.Object:
                var access = (element.Get("access_token") ?? element.Get("accessToken")).AsString();
                var refresh = (element.Get("refresh_token") ?? element.Get("refreshToken")).AsString();
                if (!string.IsNullOrEmpty(access) || !string.IsNullOrEmpty(refresh))
                {
                    var expiry = ParseExpiry(element.Get("expiry") ?? element.Get("expiry_date") ?? element.Get("expiresAt"));
                    // A refresh token alone still works: it's exchanged for an access token.
                    signIns.Add((access ?? "", string.IsNullOrEmpty(access) ? DateTime.MinValue : expiry ?? DateTime.MaxValue, refresh));
                }
                foreach (var property in element.EnumerateObject()) CollectSignIns(property.Value, signIns, depth + 1);
                break;
            case JsonValueKind.Array:
                foreach (var item in element.EnumerateArray()) CollectSignIns(item, signIns, depth + 1);
                break;
            case JsonValueKind.String when element.GetString() is { Length: > 20 } value
                                           && (value.StartsWith('{') || value.StartsWith("go-keyring") || !value.Contains(' ')):
                CollectSignIns(value, signIns, depth + 1);
                break;
        }
    }

    /// RFC 3339 (Go writes nanoseconds, which DateTime handles) or milliseconds since 1970.
    private static DateTime? ParseExpiry(JsonElement? value)
    {
        if (value is null) return null;
        if (value.AsNumber() is { } number)
            return DateTimeOffset.FromUnixTimeMilliseconds((long)(number > 1e11 ? number : number * 1000)).UtcDateTime;
        if (value.AsString() is not { } text) return null;
        var dot = text.IndexOf('.');
        if (dot > 0)
        {
            var end = dot + 1;
            while (end < text.Length && char.IsDigit(text[end])) end++;
            text = text[..dot] + text[end..];
        }
        return DateTimeOffset.TryParse(text, System.Globalization.CultureInfo.InvariantCulture,
            System.Globalization.DateTimeStyles.AssumeUniversal, out var date) ? date.UtcDateTime : null;
    }

    private static async Task<(string, double)> Refresh(string refreshToken)
    {
        if (await Secret() is not { } secret) throw UsageException.Problem("Run agy to refresh");
        using var response = await Http.Client.PostAsync("https://oauth2.googleapis.com/token", new FormUrlEncodedContent(
            new Dictionary<string, string>
            {
                ["client_id"] = ClientId, ["client_secret"] = secret,
                ["refresh_token"] = refreshToken, ["grant_type"] = "refresh_token",
            }));
        if (response.StatusCode == HttpStatusCode.TooManyRequests) throw new UsageException(UsageException.Kind.RateLimited);
        using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
        if (!response.IsSuccessStatusCode || document.RootElement.Get("access_token").AsString() is not { } token)
            throw UsageException.Problem("Sign in to Antigravity again");
        return (token, document.RootElement.Get("expires_in").AsNumber() ?? 3600);
    }

    /// Antigravity's OAuth client secret (an installed-app secret, so not confidential) isn't
    /// copied into Lenotch: it's read from the installed agy or Antigravity, once per launch.
    /// Candidates are tried against the token endpoint; the binaries hold several.
    private static async Task<string?> Secret()
    {
        if (clientSecret != null) return clientSecret;
        var binaries = new List<string> { UsageHttp.HomePath(".local", "bin", "agy.exe") };
        var app = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "Antigravity");
        try
        {
            if (Directory.Exists(app))
                binaries.AddRange(Directory.EnumerateFiles(app, "language_server*.exe", SearchOption.AllDirectories));
        }
        catch (Exception) { }
        foreach (var path in binaries)
            foreach (var candidate in SecretCandidates(path))
                if (await IsValidSecret(candidate)) return clientSecret = candidate;
        return null;
    }

    /// "GOCSPX-" plus 28 URL-safe characters.
    private static List<string> SecretCandidates(string path)
    {
        var found = new List<string>();
        try
        {
            var data = File.ReadAllBytes(path);
            var marker = Encoding.ASCII.GetBytes("GOCSPX-");
            var span = data.AsSpan();
            for (var start = 0; start < data.Length;)
            {
                var index = span[start..].IndexOf(marker);
                if (index < 0) break;
                index += start;
                var end = index + marker.Length + 28;
                if (end <= data.Length)
                {
                    var text = Encoding.ASCII.GetString(data, index, end - index);
                    if (text[marker.Length..].All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_') && !found.Contains(text))
                        found.Add(text);
                }
                start = index + marker.Length;
            }
        }
        catch (Exception) { }
        return found;
    }

    /// A wrong secret is "invalid_client"; a right one gets past that to the (bogus) grant.
    private static async Task<bool> IsValidSecret(string secret)
    {
        try
        {
            using var response = await Http.Client.PostAsync("https://oauth2.googleapis.com/token", new FormUrlEncodedContent(
                new Dictionary<string, string>
                {
                    ["client_id"] = ClientId, ["client_secret"] = secret,
                    ["refresh_token"] = "x", ["grant_type"] = "refresh_token",
                }));
            using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
            return document.RootElement.Get("error").AsString() is { } error && error != "invalid_client";
        }
        catch (Exception) { return false; }
    }

    /// Generic credentials from Windows Credential Manager (what go-keyring writes).
    private static class Credentials
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct Credential
        {
            public uint Flags, Type;
            public string TargetName, Comment;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
            public uint CredentialBlobSize;
            public IntPtr CredentialBlob;
            public uint Persist, AttributeCount;
            public IntPtr Attributes;
            public string TargetAlias, UserName;
        }

        [DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CredRead(string target, uint type, uint flags, out IntPtr credential);

        [DllImport("advapi32.dll")]
        private static extern void CredFree(IntPtr buffer);

        [DllImport("advapi32.dll", EntryPoint = "CredEnumerateW", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CredEnumerate(string filter, uint flags, out uint count, out IntPtr credentials);

        /// The secrets of every generic credential whose target matches `filter` (e.g. "gemini:*").
        public static List<string> ReadAll(string filter)
        {
            var found = new List<string>();
            if (!OperatingSystem.IsWindows() || !CredEnumerate(filter, 0, out var count, out var list)) return found;
            try
            {
                for (var i = 0; i < count; i++)
                {
                    var credential = Marshal.PtrToStructure<Credential>(Marshal.ReadIntPtr(list, i * IntPtr.Size));
                    if (credential.Type != 1 || credential.CredentialBlob == IntPtr.Zero || credential.CredentialBlobSize == 0) continue;
                    var bytes = new byte[credential.CredentialBlobSize];
                    Marshal.Copy(credential.CredentialBlob, bytes, 0, bytes.Length);
                    found.Add(Encoding.UTF8.GetString(bytes));
                }
            }
            finally { CredFree(list); }
            return found;
        }

        public static string? Read(string target)
        {
            if (!OperatingSystem.IsWindows() || !CredRead(target, 1 /* CRED_TYPE_GENERIC */, 0, out var pointer)) return null;
            try
            {
                var credential = Marshal.PtrToStructure<Credential>(pointer);
                if (credential.CredentialBlob == IntPtr.Zero || credential.CredentialBlobSize == 0) return null;
                var bytes = new byte[credential.CredentialBlobSize];
                Marshal.Copy(credential.CredentialBlob, bytes, 0, bytes.Length);
                return Encoding.UTF8.GetString(bytes);
            }
            finally { CredFree(pointer); }
        }
    }
}

// MARK: - Custom

internal static class CustomUsage
{
    public static async Task<ProviderUsage> Fetch(CustomProvider provider)
    {
        var url = provider.Url.Trim();
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || !uri.Scheme.StartsWith("http"))
            throw UsageException.Problem("Set a valid URL");
        var headers = new Dictionary<string, string> { ["Accept"] = "application/json" };
        if (provider.ApiKey is { } key && provider.AuthHeader.Length > 0) headers[provider.AuthHeader] = provider.AuthPrefix + key;
        JsonElement root;
        try { root = JsonDocument.Parse(await UsageHttp.Get(url, headers)).RootElement.Clone(); }
        catch (JsonException) { throw UsageException.Problem("Not JSON"); }

        double? Number(string path) => root.At(path).AsNumber();
        var used = provider.Mode switch
        {
            CustomMode.Percent => Number(provider.ValuePath) / 100,
            CustomMode.UsedAndLimit => Number(provider.ValuePath) / Number(provider.LimitPath),
            _ => 1 - Number(provider.ValuePath) / Number(provider.LimitPath),
        };
        if (used is not { } value || !double.IsFinite(value)) throw UsageException.Problem("Value not found at that path");
        var resets = provider.ResetPath.Length == 0 ? null : root.At(provider.ResetPath).AsDate();
        return new ProviderUsage.Ok(null, new List<UsageWindow> { new("custom", provider.Label, value, resets) });
    }
}

// MARK: - Small readers

internal static class Jwt
{
    public static JsonElement? Claims(string token)
    {
        var parts = token.Split('.');
        if (parts.Length < 2) return null;
        var payload = parts[1].Replace('-', '+').Replace('_', '/');
        payload += new string('=', (4 - payload.Length % 4) % 4);
        try
        {
            using var document = JsonDocument.Parse(Convert.FromBase64String(payload));
            return document.RootElement.Clone();
        }
        catch (Exception) { return null; }
    }
}

/// Reads one value from a VS Code-style state database with Windows' own SQLite (winsqlite3.dll).
internal static class SqliteReader
{
    private const int SQLITE_OK = 0, SQLITE_ROW = 100, SQLITE_OPEN_READONLY = 1;

    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_open_v2", CharSet = CharSet.Ansi)]
    private static extern int Open([MarshalAs(UnmanagedType.LPUTF8Str)] string path, out IntPtr db, int flags, IntPtr vfs);

    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_close_v2")]
    private static extern int Close(IntPtr db);

    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_prepare_v2")]
    private static extern int Prepare(IntPtr db, [MarshalAs(UnmanagedType.LPUTF8Str)] string sql, int length, out IntPtr statement, IntPtr tail);

    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_bind_text")]
    private static extern int BindText(IntPtr statement, int index, byte[] text, int length, IntPtr destructor);

    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_step")]
    private static extern int Step(IntPtr statement);

    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_column_blob")]
    private static extern IntPtr ColumnBlob(IntPtr statement, int column);

    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_column_bytes")]
    private static extern int ColumnBytes(IntPtr statement, int column);

    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_finalize")]
    private static extern int Finalize(IntPtr statement);

    public static string? Value(string key, string databasePath)
    {
        try
        {
            if (Open(databasePath, out var db, SQLITE_OPEN_READONLY, IntPtr.Zero) != SQLITE_OK) { Close(db); return null; }
            try
            {
                if (Prepare(db, "SELECT value FROM ItemTable WHERE key = ?", -1, out var statement, IntPtr.Zero) != SQLITE_OK)
                    return null;
                try
                {
                    var bytes = Encoding.UTF8.GetBytes(key);
                    // SQLITE_TRANSIENT (-1): SQLite copies the text.
                    BindText(statement, 1, bytes, bytes.Length, new IntPtr(-1));
                    if (Step(statement) != SQLITE_ROW) return null;
                    var length = ColumnBytes(statement, 0);
                    var pointer = ColumnBlob(statement, 0);
                    if (pointer == IntPtr.Zero || length <= 0) return null;
                    var data = new byte[length];
                    Marshal.Copy(pointer, data, 0, length);
                    return Encoding.UTF8.GetString(data).Trim('"');
                }
                finally { Finalize(statement); }
            }
            finally { Close(db); }
        }
        catch (Exception)
        {
            return null;
        }
    }
}
