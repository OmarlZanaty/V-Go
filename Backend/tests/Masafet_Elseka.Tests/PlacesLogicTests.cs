using Masafet_Elseka.Presentation.Places;
using Xunit;

namespace Masafet_Elseka.Tests
{
    internal sealed class FakeTimeProvider : TimeProvider
    {
        private DateTimeOffset _now;
        public FakeTimeProvider(DateTimeOffset start) => _now = start;
        public void Advance(TimeSpan by) => _now += by;
        public override DateTimeOffset GetUtcNow() => _now;
    }

    public class PlacesLogicTests
    {
        [Theory]
        [InlineData("  نادي   التجديف ", "نادي التجديف")]
        [InlineData("ROWING Club", "rowing club")]
        [InlineData(null, "")]
        [InlineData("   ", "")]
        public void Normalize(string? input, string expected)
            => Assert.Equal(expected, PlacesLogic.NormalizeQuery(input));

        [Fact]
        public void Short_and_long_queries()
        {
            Assert.True(PlacesLogic.IsTooShort(PlacesLogic.NormalizeQuery("a")));
            Assert.False(PlacesLogic.IsTooShort(PlacesLogic.NormalizeQuery("ab")));
            Assert.False(PlacesLogic.IsTooLong(new string('a', 100)));
            Assert.True(PlacesLogic.IsTooLong(new string('a', 101)));
        }

        [Theory]
        [InlineData("ChIJabc-123_x", true)]
        [InlineData("", false)]
        [InlineData(null, false)]
        [InlineData("abc/../x", false)]
        [InlineData("abc?x=1", false)]
        [InlineData("abc def", false)]
        public void PlaceId(string? id, bool ok) => Assert.Equal(ok, PlacesLogic.IsValidPlaceId(id));

        [Fact]
        public void PlaceId_max_length()
        {
            Assert.True(PlacesLogic.IsValidPlaceId(new string('a', 300)));
            Assert.False(PlacesLogic.IsValidPlaceId(new string('a', 301)));
        }

        [Fact]
        public void CacheKey_rounds_to_two_decimals_and_handles_no_origin()
        {
            var a = PlacesLogic.AutocompleteCacheKey("x", 29.9712, 32.5491);
            var b = PlacesLogic.AutocompleteCacheKey("x", 29.9749, 32.5451);
            Assert.Equal(a, b);
            Assert.NotEqual(a, PlacesLogic.AutocompleteCacheKey("x", 29.99, 32.55));
            Assert.Equal(PlacesLogic.AutocompleteCacheKey("x", null, null), PlacesLogic.AutocompleteCacheKey("x", 500, 500));
            Assert.NotEqual(a, PlacesLogic.AutocompleteCacheKey("y", 29.9712, 32.5491));
        }

        [Fact]
        public void Sort_closest_first_nulls_last_stable()
        {
            var r = PlacesLogic.SortByDistance(new[]
            {
                new PlaceSuggestionDto("n1", "n1", null),
                new PlaceSuggestionDto("far", "far", 900),
                new PlaceSuggestionDto("n2", "n2", null),
                new PlaceSuggestionDto("near", "near", 10),
            });
            Assert.Equal(new[] { "near", "far", "n1", "n2" }, r.Select(x => x.PlaceId).ToArray());
        }

        [Fact]
        public void User_limiter_60_per_hour_then_resets()
        {
            var time = new FakeTimeProvider(new DateTimeOffset(2026, 12, 9, 10, 0, 0, TimeSpan.Zero));
            var l = new UserHourlyLimiter(60, time);
            for (var i = 0; i < 60; i++) Assert.True(l.TryAcquire("u1"));
            Assert.False(l.TryAcquire("u1"));
            Assert.True(l.TryAcquire("u2"));
            time.Advance(TimeSpan.FromMinutes(61));
            Assert.True(l.TryAcquire("u1"));
        }

        [Fact]
        public void Daily_ceiling_blocks_then_resets_at_utc_midnight()
        {
            var time = new FakeTimeProvider(new DateTimeOffset(2026, 12, 9, 23, 0, 0, TimeSpan.Zero));
            var d = new DailyCeiling(3, time);
            Assert.True(d.TryAcquire()); Assert.True(d.TryAcquire()); Assert.True(d.TryAcquire());
            Assert.False(d.TryAcquire());
            time.Advance(TimeSpan.FromHours(2));
            Assert.True(d.TryAcquire());
        }

        [Fact]
        public void Quota_refunds_daily_when_user_limited()
        {
            var time = new FakeTimeProvider(new DateTimeOffset(2026, 12, 9, 10, 0, 0, TimeSpan.Zero));
            var q = new PlacesQuota(1000, time);
            for (var i = 0; i < PlacesQuota.UserHourlyMax; i++) Assert.Equal(PlacesQuota.Result.Ok, q.TryAcquire("u"));
            Assert.Equal(PlacesQuota.Result.UserExceeded, q.TryAcquire("u"));
            Assert.Equal(PlacesQuota.UserHourlyMax, q.Daily.Used);
            var small = new PlacesQuota(1, time);
            Assert.Equal(PlacesQuota.Result.Ok, small.TryAcquire("a"));
            Assert.Equal(PlacesQuota.Result.DailyExceeded, small.TryAcquire("b"));
        }
    }
}
