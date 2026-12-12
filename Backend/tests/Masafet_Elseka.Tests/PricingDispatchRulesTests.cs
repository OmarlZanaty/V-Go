using Masafet_Elseka.Domain.Enums;
using Masafet_Elseka.Infrastructure.Services.DispatchSettings;
using Masafet_Elseka.Infrastructure.Services.DriverFinanceService;
using Masafet_Elseka.Infrastructure.Services.TripService;
using Xunit;

namespace Masafet_Elseka.Tests
{
    public class PricingDispatchRulesTests
    {
        // ---- A: minimum fare ----
        [Theory]
        [InlineData(1.0, 5.0, 15.0, 15.0)]    // 5 EGP < minimum
        [InlineData(2.0, 5.0, 15.0, 15.0)]    // 10 < 15
        [InlineData(4.0, 5.0, 15.0, 20.0)]    // above minimum untouched
        [InlineData(3.0, 5.0, 15.0, 15.0)]    // exactly the minimum
        [InlineData(3.333, 4.5, 15.0, 15.0)]  // 14.985 -> floor to 14.5 -> raised to 15
        [InlineData(5.55, 4.5, 15.0, 24.5)]   // 24.975 -> floor 24.5 (never rounds up)
        [InlineData(0.0, 5.0, 15.0, 0.0)]     // zero distance: no fare invented
        [InlineData(2.0, 5.0, 0.0, 10.0)]     // minimum disabled
        public void ComputePrice_AppliesMinimumAfterFloorRule(double km, double perKm, double min, double expected)
            => Assert.Equal((decimal)expected, FareRules.ComputePrice(km, (decimal)perKm, (decimal)min));

        // ---- B: radius ----
        [Theory]
        [InlineData(null, null, false)]
        [InlineData(0.0, 0.0, false)]
        [InlineData(30.0444, 31.2357, false)]  // app default placeholder
        [InlineData(29.9668, 32.5498, true)]   // Suez
        [InlineData(95.0, 10.0, false)]
        public void IsRealLocation(double? lat, double? lng, bool expected)
            => Assert.Equal(expected, DispatchRadiusRule.IsRealLocation(lat, lng));

        [Fact]
        public void Resolve_PrefersSentThenCachedThenNull()
        {
            Assert.Equal((29.97, 32.55), DispatchRadiusRule.Resolve(29.97, 32.55, 30.5, 31.0));
            Assert.Equal((30.5, 31.0), DispatchRadiusRule.Resolve(30.0444, 31.2357, 30.5, 31.0));
            Assert.Equal((30.5, 31.0), DispatchRadiusRule.Resolve(null, null, 30.5, 31.0));
            Assert.Null(DispatchRadiusRule.Resolve(0, 0, null, null));
            Assert.Null(DispatchRadiusRule.Resolve(null, null, 0, 0));
        }

        [Fact]
        public void ParseCoordinate_UsesInvariantCulture()
        {
            Assert.Equal(29.9668, DispatchRadiusRule.ParseCoordinate("29.9668"));
            Assert.Null(DispatchRadiusRule.ParseCoordinate(null));
            Assert.Null(DispatchRadiusRule.ParseCoordinate("abc"));
        }

        [Fact]
        public void OfferAndAcceptRadius()
        {
            Assert.True(DispatchRadiusRule.IsWithinOfferRadius(2.0, 2.0));
            Assert.False(DispatchRadiusRule.IsWithinOfferRadius(2.01, 2.0));
            Assert.True(DispatchRadiusRule.IsWithinAcceptRadius(3.0, 2.0));
            Assert.False(DispatchRadiusRule.IsWithinAcceptRadius(3.01, 2.0));
        }

        // ---- C: pending timeout ----
        [Fact]
        public void PendingTimeout_ResolvesConfigWithDefault()
        {
            Assert.Equal(TimeSpan.FromMinutes(10), PendingTimeoutRule.Resolve(null));
            Assert.Equal(TimeSpan.FromMinutes(10), PendingTimeoutRule.Resolve("0"));
            Assert.Equal(TimeSpan.FromMinutes(10), PendingTimeoutRule.Resolve("x"));
            Assert.Equal(TimeSpan.FromMinutes(2.5), PendingTimeoutRule.Resolve("2.5"));
        }

        [Fact]
        public void PendingTimeout_UsesPendingSinceThenCreatedAt_AndOnlyPending()
        {
            var now = new DateTime(2026, 12, 12, 12, 0, 0);
            var t = TimeSpan.FromMinutes(10);
            // re-pended 2 min ago (created long ago): still alive
            Assert.False(PendingTimeoutRule.IsExpired(TripStatus.Pending, now.AddMinutes(-2), now.AddHours(-1), now, t));
            Assert.True(PendingTimeoutRule.IsExpired(TripStatus.Pending, now.AddMinutes(-11), now.AddMinutes(-11), now, t));
            // legacy row without PendingSince falls back to CreatedAt
            Assert.True(PendingTimeoutRule.IsExpired(TripStatus.Pending, null, now.AddMinutes(-30), now, t));
            Assert.False(PendingTimeoutRule.IsExpired(TripStatus.Pending, null, now.AddMinutes(-3), now, t));
            Assert.False(PendingTimeoutRule.IsExpired(TripStatus.Accepted, null, now.AddHours(-5), now, t));
        }

        // ---- D: payout re-auth ----
        [Fact]
        public void PayoutAuth_Decisions()
        {
            Assert.Equal(PayoutAuthMode.Password, PayoutAuthRule.Decide(true, "pw", "g", null));
            Assert.Equal(PayoutAuthMode.None, PayoutAuthRule.Decide(true, "", "g", "a")); // a token never replaces a set password
            Assert.Equal(PayoutAuthMode.Google, PayoutAuthRule.Decide(false, "", "gtoken", null));
            Assert.Equal(PayoutAuthMode.Apple, PayoutAuthRule.Decide(false, null, null, "atoken"));
            Assert.Equal(PayoutAuthMode.None, PayoutAuthRule.Decide(false, "pw", null, null));
        }

        [Fact]
        public void PayoutAuth_EmailMatchAndProvider()
        {
            Assert.True(PayoutAuthRule.EmailMatches("Omar@Gmail.com", "omar@gmail.com "));
            Assert.False(PayoutAuthRule.EmailMatches("a@b.com", "c@b.com"));
            Assert.False(PayoutAuthRule.EmailMatches(null, "a@b.com"));
            Assert.Equal("google", PayoutAuthRule.InferProvider(new[] { "Google" }, "x@y.com"));
            Assert.Equal("apple", PayoutAuthRule.InferProvider(Array.Empty<string>(), "q@privaterelay.appleid.com"));
            Assert.Null(PayoutAuthRule.InferProvider(Array.Empty<string>(), "x@y.com"));
        }

        // ---- E: FCM trip offer config ----
        [Fact]
        public void TripOfferPush_GetsSoundConfig_OthersDont()
        {
            var offer = new Dictionary<string, string> { ["type"] = "trip_offer" };
            var android = Masafet_Elseka.Infrastructure.ExternalService.FirebaseNotificationService.FirebaseNotificationService.BuildAndroidConfig(offer);
            Assert.NotNull(android);
            Assert.Equal("trip_offers_v2", android!.Notification.ChannelId);
            Assert.Equal("trip_ring", android.Notification.Sound);
            Assert.Null(Masafet_Elseka.Infrastructure.ExternalService.FirebaseNotificationService.FirebaseNotificationService.BuildAndroidConfig(null));
            Assert.Null(Masafet_Elseka.Infrastructure.ExternalService.FirebaseNotificationService.FirebaseNotificationService.BuildApnsConfig(new Dictionary<string, string> { ["type"] = "chat" }));
        }
    }
}
