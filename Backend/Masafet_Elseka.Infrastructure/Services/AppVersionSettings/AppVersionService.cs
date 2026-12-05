using System.Text.Json;
using System.Text.RegularExpressions;
using Masafet_Elseka.Application.DTOs.AppVersion;
using Masafet_Elseka.Application.Interfaces.IChatService;
using Masafet_Elseka.Application.Response;
using Masafet_Elseka.Domain.Entities;
using Masafet_Elseka.Infrastructure.Data;
using Microsoft.EntityFrameworkCore;

namespace Masafet_Elseka.Infrastructure.Services.AppVersionSettings
{
    // Forced-update policy, one AppSettings row per app/platform ("AppVersion.rider.android"
    // ...) holding the 4 fields as JSON, so the admin dashboard edits it without a deploy.
    public class AppVersionService : IAppVersionService
    {
        public static readonly string[] Apps = { "rider", "captain" };
        public static readonly string[] Platforms = { "android", "ios" };
        public const string DefaultMessage = "يوجد تحديث جديد للتطبيق، من فضلك حدّث التطبيق للاستمرار";
        private static readonly Regex VersionFormat = new(@"^[0-9]+(\.[0-9]+){0,3}$", RegexOptions.Compiled);

        private static readonly Dictionary<string, string> DefaultUrls = new()
        {
            ["rider/android"] = "https://play.google.com/store/apps/details?id=com.scooterapp.vgo",
            ["rider/ios"] = "https://apps.apple.com/app/id6820955516",
            ["captain/ios"] = "https://apps.apple.com/app/id6820956040",
            ["captain/android"] = "https://vgo-eg.com",
        };

        private readonly Context _db;
        public AppVersionService(Context db) => _db = db;

        public static string KeyFor(string app, string platform) => $"AppVersion.{app}.{platform}";
        public static bool IsValidVersion(string? v) => string.IsNullOrEmpty(v) || VersionFormat.IsMatch(v);

        public static AppVersionDTO Defaults(string app, string platform) => new()
        {
            MinVersion = "0.0.0",
            LatestVersion = string.Empty,
            UpdateUrl = DefaultUrls[$"{app}/{platform}"],
            Message = DefaultMessage,
        };

        private static bool Known(string? app, string? platform) =>
            app != null && platform != null && Apps.Contains(app) && Platforms.Contains(platform);

        private static AppVersionDTO Parse(string? json, string app, string platform)
        {
            var d = Defaults(app, platform);
            if (string.IsNullOrWhiteSpace(json)) return d;
            try
            {
                var s = JsonSerializer.Deserialize<AppVersionDTO>(json, new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
                if (s == null) return d;
                return new AppVersionDTO
                {
                    MinVersion = string.IsNullOrWhiteSpace(s.MinVersion) ? d.MinVersion : s.MinVersion,
                    LatestVersion = s.LatestVersion ?? string.Empty,
                    UpdateUrl = string.IsNullOrWhiteSpace(s.UpdateUrl) ? d.UpdateUrl : s.UpdateUrl,
                    Message = string.IsNullOrWhiteSpace(s.Message) ? d.Message : s.Message,
                };
            }
            catch (JsonException) { return d; }
        }

        public async Task<Response<AppVersionDTO>> GetAsync(string? app, string? platform, CancellationToken ct = default)
        {
            app = app?.Trim().ToLowerInvariant();
            platform = platform?.Trim().ToLowerInvariant();
            if (!Known(app, platform)) return Response<AppVersionDTO>.Failure("app أو platform غير صحيح", 400);
            var row = await _db.AppSettings.AsNoTracking().FirstOrDefaultAsync(s => s.Key == KeyFor(app!, platform!), ct);
            return Response<AppVersionDTO>.Success(Parse(row?.Value, app!, platform!), "", 200);
        }

        public async Task<List<AppVersionAdminDTO>> GetAllAsync(CancellationToken ct = default)
        {
            var rows = await _db.AppSettings.AsNoTracking().Where(s => s.Key.StartsWith("AppVersion.")).ToListAsync(ct);
            var list = new List<AppVersionAdminDTO>();
            foreach (var app in Apps)
                foreach (var platform in Platforms)
                {
                    var row = rows.FirstOrDefault(r => r.Key == KeyFor(app, platform));
                    var p = Parse(row?.Value, app, platform);
                    list.Add(new AppVersionAdminDTO
                    {
                        App = app, Platform = platform,
                        MinVersion = p.MinVersion, LatestVersion = p.LatestVersion, UpdateUrl = p.UpdateUrl, Message = p.Message,
                        UpdatedAt = row == null ? null : DateTime.SpecifyKind(row.UpdatedAt, DateTimeKind.Utc),
                    });
                }
            return list;
        }

        public async Task<Response<AppVersionAdminDTO>> SetAsync(AppVersionUpdateDTO dto, CancellationToken ct = default)
        {
            var app = dto.App?.Trim().ToLowerInvariant();
            var platform = dto.Platform?.Trim().ToLowerInvariant();
            if (!Known(app, platform)) return Response<AppVersionAdminDTO>.Failure("app أو platform غير صحيح", 400);

            var min = (dto.MinVersion ?? string.Empty).Trim();
            var latest = (dto.LatestVersion ?? string.Empty).Trim();
            if (!IsValidVersion(min) || !IsValidVersion(latest))
                return Response<AppVersionAdminDTO>.Failure("صيغة الإصدار غير صحيحة (مثال 1.0.12)", 400);

            var url = (dto.UpdateUrl ?? string.Empty).Trim();
            if (url.Length > 0 && !(Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme == Uri.UriSchemeHttps))
                return Response<AppVersionAdminDTO>.Failure("رابط التحديث لازم يبدأ بـ https", 400);

            var json = JsonSerializer.Serialize(new AppVersionDTO
            {
                MinVersion = min, LatestVersion = latest, UpdateUrl = url, Message = (dto.Message ?? string.Empty).Trim(),
            });
            var key = KeyFor(app!, platform!);
            var row = await _db.AppSettings.FindAsync(new object[] { key }, ct);
            if (row == null)
            {
                row = new AppSetting { Key = key };
                _db.AppSettings.Add(row);
            }
            row.Value = json;
            row.UpdatedAt = DateTime.UtcNow;
            await _db.SaveChangesAsync(ct);

            var p = Parse(json, app!, platform!);
            return Response<AppVersionAdminDTO>.Success(new AppVersionAdminDTO
            {
                App = app!, Platform = platform!,
                MinVersion = p.MinVersion, LatestVersion = p.LatestVersion, UpdateUrl = p.UpdateUrl, Message = p.Message,
                UpdatedAt = DateTime.SpecifyKind(row.UpdatedAt, DateTimeKind.Utc),
            }, "", 200);
        }
    }
}
