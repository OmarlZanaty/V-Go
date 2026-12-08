using System.Globalization;
using System.Text.RegularExpressions;

namespace Masafet_Elseka.Presentation.Places
{
    public record PlaceSuggestionDto(string PlaceId, string Description, int? DistanceMeters);

    /// <summary>Pure helpers for the Places proxy (kept separate so they are unit-testable).</summary>
    public static class PlacesLogic
    {
        public const int MinQueryLength = 2;
        public const int MaxQueryLength = 100;
        public const int MaxPlaceIdLength = 300;

        private static readonly Regex PlaceIdRegex = new("^[A-Za-z0-9_-]+$", RegexOptions.Compiled);
        private static readonly Regex Spaces = new(@"\s+", RegexOptions.Compiled);

        /// <summary>Trim + collapse whitespace + lower-case. Null/empty -> "".</summary>
        public static string NormalizeQuery(string? q)
            => string.IsNullOrWhiteSpace(q) ? "" : Spaces.Replace(q.Trim(), " ").ToLowerInvariant();

        public static bool IsTooShort(string normalized) => normalized.Length < MinQueryLength;

        public static bool IsTooLong(string? q) => q != null && q.Trim().Length > MaxQueryLength;

        public static bool IsValidPlaceId(string? id)
            => !string.IsNullOrEmpty(id) && id.Length <= MaxPlaceIdLength && PlaceIdRegex.IsMatch(id);

        public static bool IsValidCoordinate(double? lat, double? lng)
            => lat is >= -90 and <= 90 && lng is >= -180 and <= 180;

        public static string AutocompleteCacheKey(string normalizedQuery, double? lat, double? lng)
        {
            var loc = IsValidCoordinate(lat, lng)
                ? string.Create(CultureInfo.InvariantCulture, $"{Math.Round(lat!.Value, 2):F2},{Math.Round(lng!.Value, 2):F2}")
                : "-";
            return $"places:ac:{normalizedQuery}|{loc}";
        }

        public static string LocationCacheKey(string placeId) => $"places:loc:{placeId}";

        /// <summary>Closest first; entries without a distance last, keeping Google's order (stable).</summary>
        public static List<PlaceSuggestionDto> SortByDistance(IEnumerable<PlaceSuggestionDto> items)
            => items.Select((p, i) => (p, i))
                    .OrderBy(x => x.p.DistanceMeters.HasValue ? 0 : 1)
                    .ThenBy(x => x.p.DistanceMeters ?? 0)
                    .ThenBy(x => x.i)
                    .Select(x => x.p)
                    .ToList();
    }

    /// <summary>Max N calls per key per rolling hour (in memory).</summary>
    public class UserHourlyLimiter
    {
        private readonly int _max;
        private readonly TimeProvider _time;
        private readonly Dictionary<string, Queue<DateTimeOffset>> _hits = new();
        private readonly object _lock = new();
        private DateTimeOffset _lastSweep;

        public UserHourlyLimiter(int max, TimeProvider time)
        {
            _max = max;
            _time = time;
            _lastSweep = time.GetUtcNow();
        }

        public bool TryAcquire(string key)
        {
            var now = _time.GetUtcNow();
            var cutoff = now - TimeSpan.FromHours(1);
            lock (_lock)
            {
                if (now - _lastSweep > TimeSpan.FromMinutes(10))
                {
                    foreach (var k in _hits.Where(kv => kv.Value.Count == 0 || kv.Value.Peek() <= cutoff).Select(kv => kv.Key).ToList())
                        _hits.Remove(k);
                    _lastSweep = now;
                }
                if (!_hits.TryGetValue(key, out var q)) { q = new Queue<DateTimeOffset>(); _hits[key] = q; }
                while (q.Count > 0 && q.Peek() <= cutoff) q.Dequeue();
                if (q.Count >= _max) return false;
                q.Enqueue(now);
                return true;
            }
        }
    }

    /// <summary>Global ceiling per UTC day (in memory).</summary>
    public class DailyCeiling
    {
        private readonly int _limit;
        private readonly TimeProvider _time;
        private readonly object _lock = new();
        private DateOnly _day;
        private int _count;

        public DailyCeiling(int limit, TimeProvider time)
        {
            _limit = limit;
            _time = time;
            _day = DateOnly.FromDateTime(time.GetUtcNow().UtcDateTime);
        }

        private void Roll()
        {
            var today = DateOnly.FromDateTime(_time.GetUtcNow().UtcDateTime);
            if (today != _day) { _day = today; _count = 0; }
        }

        public bool TryAcquire()
        {
            lock (_lock)
            {
                Roll();
                if (_count >= _limit) return false;
                _count++;
                return true;
            }
        }

        public void Refund()
        {
            lock (_lock) { if (_count > 0) _count--; }
        }

        public int Used { get { lock (_lock) { Roll(); return _count; } } }
    }

    /// <summary>Both limiters, registered as one singleton.</summary>
    public class PlacesQuota
    {
        public const int UserHourlyMax = 60;
        public UserHourlyLimiter User { get; }
        public DailyCeiling Daily { get; }

        public PlacesQuota(int dailyLimit, TimeProvider time)
        {
            User = new UserHourlyLimiter(UserHourlyMax, time);
            Daily = new DailyCeiling(dailyLimit, time);
        }

        public enum Result { Ok, DailyExceeded, UserExceeded }

        public Result TryAcquire(string userKey)
        {
            if (!Daily.TryAcquire()) return Result.DailyExceeded;
            if (!User.TryAcquire(userKey)) { Daily.Refund(); return Result.UserExceeded; }
            return Result.Ok;
        }
    }
}
