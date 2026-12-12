using Masafet_Elseka.Application.DTOs.Driver;
using Masafet_Elseka.Application.ExternalInterfaces.ICachService;
using Masafet_Elseka.Infrastructure.Services.DriverService;
using Xunit;

namespace Masafet_Elseka.Tests
{
    // Store captain apps push GPS only on movement, so a parked online captain must keep his
    // cached location far longer than the cache's 5-minute default (else: no offers, can't accept).
    public class DriverStatusCacheTtlTests
    {
        private sealed class TtlCache : ICacheService
        {
            public Dictionary<string, object> Data { get; } = new();
            public Dictionary<string, TimeSpan?> Ttl { get; } = new();
            public T? GetData<T>(string key) => Data.TryGetValue(key, out var v) ? (T)v : default;
            public void SetData<T>(string key, T value, TimeSpan? expiration = null) { Data[key] = value!; Ttl[key] = expiration; }
            public Task SetKeyToList(string keysList, string key) => Task.CompletedTask;
            public Task RemoveDataAsync(string key) { Data.Remove(key); return Task.CompletedTask; }
            public Task RemoveKeyFromList(string keysList, string key) => Task.CompletedTask;
        }

        private static DriverService NewService(TtlCache cache) =>
            new DriverService(null!, null!, cache, BetaServiceTests.NewDb(), null!, null!);

        [Fact]
        public async Task Status_and_location_are_cached_for_hours_not_minutes()
        {
            var cache = new TtlCache();
            var svc = NewService(cache);
            await svc.SetDriverStatusToCache(new DriverStatusDTO { DriverId = "d1", IsAvailable = true, Latitude = 29.97, Longitude = 32.55 });
            Assert.True(cache.Ttl["DriverStatus_d1"] >= TimeSpan.FromHours(2));

            svc.UpdateCachedLocation("d1", 29.98, 32.56);
            Assert.True(cache.Ttl["DriverStatus_d1"] >= TimeSpan.FromHours(2));
            Assert.Equal(29.98, svc.GetCachedDriverStatus("d1")!.Latitude);
        }

        [Fact]
        public async Task Status_update_without_gps_keeps_last_known_location()
        {
            var cache = new TtlCache();
            var svc = NewService(cache);
            await svc.SetDriverStatusToCache(new DriverStatusDTO { DriverId = "d1", IsAvailable = true, Latitude = 29.97, Longitude = 32.55 });
            // e.g. accept marks him busy, end-trip marks him available: no coordinates sent
            await svc.SetDriverStatusToCache(new DriverStatusDTO { DriverId = "d1", IsAvailable = true });
            var s = svc.GetCachedDriverStatus("d1")!;
            Assert.Equal(29.97, s.Latitude);
            Assert.Equal(32.55, s.Longitude);
        }
    }
}
