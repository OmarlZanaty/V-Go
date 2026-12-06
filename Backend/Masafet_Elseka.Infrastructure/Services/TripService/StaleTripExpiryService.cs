using Masafet_Elseka.Application.DTOs.Driver;
using Masafet_Elseka.Application.Helpers;
using Masafet_Elseka.Application.Interfaces.IDriverService;
using Masafet_Elseka.Application.Interfaces.IPaymentService;
using Masafet_Elseka.Application.Interfaces.ITripService;
using Masafet_Elseka.Domain.Const;
using Masafet_Elseka.Domain.Enums;
using Masafet_Elseka.Infrastructure.Data;
using Masafet_Elseka.Infrastructure.Hubs;
using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;

namespace Masafet_Elseka.Infrastructure.Services.TripService
{
    // The decision rule, kept pure so it can be unit tested.
    public static class StaleTripRule
    {
        public const string CancelReason = "إلغاء تلقائي: الرحلة لم تبدأ خلال 3 ساعات";
        public static readonly TimeSpan DefaultMaxAge = TimeSpan.FromHours(3);

        // Trip.CreatedAt is stored in Egypt time, so "now" must be Egypt time too.
        public static DateTime Cutoff(DateTime nowEgypt, TimeSpan maxAge) => nowEgypt - maxAge;

        // Only trips that have a captain but never started: Accepted or Arrived,
        // requested before the cutoff. Pending / InProgress / finished trips are never touched.
        public static bool IsStale(TripStatus status, DateTime createdAt, DateTime nowEgypt, TimeSpan maxAge)
            => (status == TripStatus.Accepted || status == TripStatus.Arrived)
               && createdAt < Cutoff(nowEgypt, maxAge);
    }

    // Auto-cancels trips that were accepted but never started (a captain accepted and
    // the ride just sat there). No ledger / commission entry is written: the trip never
    // ran, so there is nothing to charge. Runs every 10 minutes.
    public class StaleTripExpiryService : BackgroundService
    {
        private static readonly TimeSpan Interval = TimeSpan.FromMinutes(10);

        private readonly IServiceProvider _serviceProvider;
        private readonly IConfiguration _config;
        private readonly ILogger<StaleTripExpiryService> _logger;

        public StaleTripExpiryService(IServiceProvider serviceProvider, IConfiguration config, ILogger<StaleTripExpiryService> logger)
        {
            _serviceProvider = serviceProvider;
            _config = config;
            _logger = logger;
        }

        protected override async Task ExecuteAsync(CancellationToken stoppingToken)
        {
            using var timer = new PeriodicTimer(Interval);
            do
            {
                try
                {
                    var cancelled = await SweepAsync(ResolveMaxAge(), stoppingToken);
                    if (cancelled > 0)
                        _logger.LogWarning("StaleTripExpiryService auto-cancelled {Count} stale trip(s).", cancelled);
                }
                catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested) { }
                catch (Exception ex)
                {
                    _logger.LogError(ex, "StaleTripExpiryService sweep failed.");
                }
            }
            while (await timer.WaitForNextTickAsync(stoppingToken));
        }

        public async Task<int> SweepAsync(TimeSpan maxAge, CancellationToken ct)
        {
            using var scope = _serviceProvider.CreateScope();
            var context = scope.ServiceProvider.GetRequiredService<Context>();

            var cutoff = StaleTripRule.Cutoff(DateTime.Now.ToEgyptTime(), maxAge);
            var ids = await context.Trips
                .Where(t => (t.Status == TripStatus.Accepted || t.Status == TripStatus.Arrived) && t.CreatedAt < cutoff)
                .Select(t => t.Id)
                .ToListAsync(ct);

            var count = 0;
            foreach (var id in ids)
            {
                ct.ThrowIfCancellationRequested();
                try
                {
                    if (await CancelOneAsync(scope.ServiceProvider, id, ct)) count++;
                }
                catch (Exception ex)
                {
                    _logger.LogError(ex, "Stale trip {TripId} auto-cancel failed.", id);
                }
            }
            return count;
        }

        private async Task<bool> CancelOneAsync(IServiceProvider sp, string tripId, CancellationToken ct)
        {
            var context = sp.GetRequiredService<Context>();

            // Fresh load per trip (and a cleared tracker) so the RowVersion check applies
            // to what is really in the database right now.
            context.ChangeTracker.Clear();
            var trip = await context.Trips
                .Include(t => t.UserTrips)
                .FirstOrDefaultAsync(t => t.Id == tripId, ct);
            if (trip == null) return false;

            // Re-check: the trip may have started or been cancelled since the id list was read.
            var cutoff = StaleTripRule.Cutoff(DateTime.Now.ToEgyptTime(), ResolveMaxAge());
            if (!(trip.Status == TripStatus.Accepted || trip.Status == TripStatus.Arrived) || trip.CreatedAt >= cutoff)
                return false;

            trip.Status = TripStatus.Canceled;
            trip.CancelReason = StaleTripRule.CancelReason;
            try
            {
                await context.SaveChangesAsync(ct); // RowVersion: loses to a concurrent start/cancel
            }
            catch (DbUpdateConcurrencyException)
            {
                _logger.LogInformation("Stale trip {TripId} changed while being cancelled; skipped.", tripId);
                return false;
            }

            var clientId = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Client)?.UserId;
            var driverId = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Driver)?.UserId;

            // The captain was marked busy when he accepted: free him, unless he has since
            // taken another live trip.
            if (!string.IsNullOrEmpty(driverId))
            {
                try
                {
                    var stillBusy = await context.UserTrips.AnyAsync(ut =>
                        ut.UserId == driverId && ut.Role == UserTripRole.Driver && ut.TripId != tripId &&
                        (ut.Trip.Status == TripStatus.Accepted || ut.Trip.Status == TripStatus.Arrived ||
                         ut.Trip.Status == TripStatus.InProgress), ct);
                    if (!stillBusy)
                    {
                        var driverService = sp.GetRequiredService<IDriverService>();
                        var res = await driverService.UpdateAvailability(driverId, true);
                        if (res.IsSuccess)
                            await driverService.SetDriverStatusToCache(new DriverStatusDTO { DriverId = driverId, IsAvailable = true });
                    }
                }
                catch (Exception ex) { _logger.LogError(ex, "Releasing driver {DriverId} after stale trip {TripId} failed.", driverId, tripId); }
            }

            // Visa pre-auth hold: release it (no-op when the trip has none).
            try { await sp.GetRequiredService<IPaymentService>().VoidRidePaymentAsync(tripId); }
            catch (Exception ex) { _logger.LogError(ex, "Void after stale trip {TripId} failed.", tripId); }

            try { await sp.GetRequiredService<ITripService>().UpdateTripStateInCache(tripId, TripStatus.Canceled); }
            catch (Exception ex) { _logger.LogError(ex, "Cache update after stale trip {TripId} failed.", tripId); }

            // Same events the admin force-cancel sends, so open apps drop the trip.
            try
            {
                var hub = sp.GetRequiredService<IHubContext<TripHub>>();
                var payload = new
                {
                    TripId = tripId,
                    UserId = clientId,
                    Message = StaleTripRule.CancelReason,
                    Status = TripStatus.Canceled.ToString(),
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                };
                if (!string.IsNullOrEmpty(clientId))
                    await hub.Clients.Group(HubGroups.User(clientId)).SendAsync(HubEvents.TripCancelledForClient, payload, ct);
                if (!string.IsNullOrEmpty(driverId))
                    await hub.Clients.Group(HubGroups.Driver(driverId)).SendAsync(HubEvents.TripCancelledForTripDriver, payload, ct);
                await hub.Clients.Group(HubGroups.Admin).SendAsync(HubEvents.TripCancelledForAdmin, payload, ct);
            }
            catch (Exception ex) { _logger.LogError(ex, "Notify after stale trip {TripId} failed.", tripId); }

            return true;
        }

        private TimeSpan ResolveMaxAge()
        {
            // Optional appsettings / env override "Trips:StaleAfterHours"; default 3 h.
            return double.TryParse(_config["Trips:StaleAfterHours"], System.Globalization.NumberStyles.Float,
                       System.Globalization.CultureInfo.InvariantCulture, out var hours) && hours > 0
                ? TimeSpan.FromHours(hours)
                : StaleTripRule.DefaultMaxAge;
        }
    }
}
