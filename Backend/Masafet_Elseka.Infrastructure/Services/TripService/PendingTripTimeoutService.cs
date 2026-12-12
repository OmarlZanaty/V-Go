using Masafet_Elseka.Application.Helpers;
using Masafet_Elseka.Application.Interfaces.INotificationService;
using Masafet_Elseka.Application.Interfaces.IPaymentService;
using Masafet_Elseka.Application.Interfaces.ITripService;
using Masafet_Elseka.Domain.Const;
using Masafet_Elseka.Domain.Enums;
using Masafet_Elseka.Infrastructure.Data;
using Masafet_Elseka.Infrastructure.Hubs;
using Masafet_Elseka.Infrastructure.Services.DispatchSettings;
using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Masafet_Elseka.Infrastructure.Services.TripService
{
    // A Pending trip nobody takes must not sit forever (the rider's app would search
    // endlessly). After Trips:PendingTimeoutMinutes (default 10) it is cancelled and the
    // rider / offered captains / admin get the same events a rider-cancel sends, so the
    // existing apps leave the searching screen and drop the offer. Runs every minute.
    public class PendingTripTimeoutService : BackgroundService
    {
        private static readonly TimeSpan Interval = TimeSpan.FromMinutes(1);

        private readonly IServiceProvider _serviceProvider;
        private readonly IConfiguration _config;
        private readonly ILogger<PendingTripTimeoutService> _logger;

        public PendingTripTimeoutService(IServiceProvider serviceProvider, IConfiguration config, ILogger<PendingTripTimeoutService> logger)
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
                    var cancelled = await SweepAsync(PendingTimeoutRule.Resolve(_config["Trips:PendingTimeoutMinutes"]), stoppingToken);
                    if (cancelled > 0)
                        _logger.LogWarning("PendingTripTimeoutService cancelled {Count} unanswered trip(s).", cancelled);
                }
                catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested) { }
                catch (Exception ex)
                {
                    _logger.LogError(ex, "PendingTripTimeoutService sweep failed.");
                }
            }
            while (await timer.WaitForNextTickAsync(stoppingToken));
        }

        public async Task<int> SweepAsync(TimeSpan timeout, CancellationToken ct)
        {
            using var scope = _serviceProvider.CreateScope();
            var context = scope.ServiceProvider.GetRequiredService<Context>();

            var cutoff = DateTime.Now.ToEgyptTime() - timeout;
            var ids = await context.Trips
                .Where(t => t.Status == TripStatus.Pending && (t.PendingSince ?? t.CreatedAt) < cutoff)
                .Select(t => t.Id)
                .ToListAsync(ct);

            var count = 0;
            foreach (var id in ids)
            {
                ct.ThrowIfCancellationRequested();
                try
                {
                    if (await CancelOneAsync(scope.ServiceProvider, id, timeout, ct)) count++;
                }
                catch (Exception ex)
                {
                    _logger.LogError(ex, "Pending trip {TripId} timeout-cancel failed.", id);
                }
            }
            return count;
        }

        private async Task<bool> CancelOneAsync(IServiceProvider sp, string tripId, TimeSpan timeout, CancellationToken ct)
        {
            var context = sp.GetRequiredService<Context>();
            context.ChangeTracker.Clear();
            var trip = await context.Trips.Include(t => t.UserTrips).FirstOrDefaultAsync(t => t.Id == tripId, ct);
            if (trip == null) return false;

            // Re-check: a captain may have accepted or the rider cancelled since the id list was read.
            if (!PendingTimeoutRule.IsExpired(trip.Status, trip.PendingSince, trip.CreatedAt, DateTime.Now.ToEgyptTime(), timeout))
                return false;

            trip.Status = TripStatus.Canceled;
            trip.CancelReason = PendingTimeoutRule.CancelReason;
            try
            {
                await context.SaveChangesAsync(ct); // RowVersion: loses to a concurrent accept/cancel
            }
            catch (DbUpdateConcurrencyException)
            {
                _logger.LogInformation("Pending trip {TripId} changed while being cancelled; skipped.", tripId);
                return false;
            }

            var clientId = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Client)?.UserId;

            try { await sp.GetRequiredService<IPaymentService>().VoidRidePaymentAsync(tripId); }
            catch (Exception ex) { _logger.LogError(ex, "Void after pending-timeout of trip {TripId} failed.", tripId); }

            try { await sp.GetRequiredService<ITripService>().UpdateTripStateInCache(tripId, TripStatus.Canceled); }
            catch (Exception ex) { _logger.LogError(ex, "Cache update after pending-timeout of trip {TripId} failed.", tripId); }

            // Same events the rider-cancel flow sends: rider leaves the searching screen,
            // every captain drops the offer (TripCancelledByClient), admin list updates.
            try
            {
                var hub = sp.GetRequiredService<IHubContext<TripHub>>();
                var payload = new
                {
                    TripId = tripId,
                    UserId = clientId,
                    Message = PendingTimeoutRule.CancelReason,
                    Status = TripStatus.Canceled.ToString(),
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                };
                if (!string.IsNullOrEmpty(clientId))
                    await hub.Clients.Group(HubGroups.User(clientId)).SendAsync(HubEvents.TripCancelledForClient, payload, ct);
                await hub.Clients.Group(HubGroups.Drivers).SendAsync(HubEvents.TripCancelledByClient, payload, ct);
                await hub.Clients.Group(HubGroups.Admin).SendAsync(HubEvents.TripCancelledForAdmin, payload, ct);
            }
            catch (Exception ex) { _logger.LogError(ex, "Notify after pending-timeout of trip {TripId} failed.", tripId); }

            if (!string.IsNullOrEmpty(clientId))
            {
                try
                {
                    await sp.GetRequiredService<INotificationService>().SendNotificationToUserAsync(clientId,
                        "لم نجد كابتن متاح", "لم يتم العثور على كابتن متاح الآن، حاول مرة أخرى.",
                        new Dictionary<string, string> { ["type"] = "trip_timeout", ["tripId"] = tripId }, ct);
                }
                catch (Exception ex) { _logger.LogError(ex, "Push after pending-timeout of trip {TripId} failed.", tripId); }
            }

            return true;
        }
    }
}
