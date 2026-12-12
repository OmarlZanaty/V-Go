using Masafet_Elseka.Application.DTOs.Client;
using Masafet_Elseka.Application.DTOs.Driver;
using Masafet_Elseka.Application.DTOs.Trip;
using Masafet_Elseka.Application.ExternalInterfaces.ICachService;
using Masafet_Elseka.Application.Helpers;
using Masafet_Elseka.Application.Interfaces.IDriverFinanceService;
using Masafet_Elseka.Application.Interfaces.IDriverService;
using Masafet_Elseka.Application.Interfaces.IEmergencyService;
using Masafet_Elseka.Application.Interfaces.ITripService;
using Masafet_Elseka.Domain.Const;
using Masafet_Elseka.Domain.Entities;
using Masafet_Elseka.Domain.Enums;
using Masafet_Elseka.Infrastructure.Services.DispatchSettings;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Identity;
using Microsoft.AspNetCore.SignalR;
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Security.Claims;
using System.Text;
using System.Threading.Tasks;

namespace Masafet_Elseka.Infrastructure.Hubs
{
    [Authorize(AuthenticationSchemes = JwtBearerDefaults.AuthenticationScheme)]
    public class DriverHub : Hub
    {
        private readonly IDriverService _driverService;
        private readonly ICacheService _cacheService;
        private static readonly ConcurrentDictionary<string, string> _driversIds = new();
        // Cache of driver -> active-trip client id, so we don't hit the DB on
        // every location tick. Cleared when the driver becomes available again.
        private static readonly ConcurrentDictionary<string, string> _driverActiveClient = new();
        // Cache of driver -> gender/photo for UpdateDriverStatus; short TTL so a
        // profile photo change shows up without a redeploy.
        private static readonly ConcurrentDictionary<string, (string? Gender, string? ProfilePhoto, DateTime CachedAt)> _driverProfiles = new();
        private static readonly TimeSpan DriverProfileTtl = TimeSpan.FromMinutes(10);
        /// <summary>Drop the cached profile (gender/photo) so the next status update re-reads the DB.</summary>
        public static void InvalidateDriverProfile(string driverId) => _driverProfiles.TryRemove(driverId, out _);
        private readonly ITripService _tripService;
        private readonly UserManager<ApplicationUser> _userManager;
        private readonly IHubContext<TripHub> _tripHubContext;
        private readonly IEmergencyService _emergencyService;
        private readonly IDriverFinanceService _finance;
        // Radius around the pickup for pending-trip offers (admin dashboard setting).
        private readonly IDispatchSettingsService _dispatch;

        public DriverHub(IDriverService driverService, ICacheService cacheService, ITripService tripService, UserManager<ApplicationUser> userManager, IHubContext<TripHub> tripHub, IEmergencyService emergencyService, IDriverFinanceService finance, IDispatchSettingsService dispatch)
        {
            _dispatch = dispatch;
            _finance = finance;
            _driverService = driverService;
            _cacheService = cacheService;
            _tripService = tripService;
            _userManager = userManager;
            _tripHubContext = tripHub;
            _emergencyService = emergencyService;
        }

        public override async Task OnConnectedAsync()
        {
            if (Context.User?.Identity?.IsAuthenticated != true)
            {
                Context.Abort();
                return;
            }

            var role = Context.User?.FindFirst(ClaimTypes.Role)?.Value;
            var userId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
            if (role == "Admin" || role == "Dispatcher")
            {
                await Groups.AddToGroupAsync(Context.ConnectionId, "Admin");
            }
            if (role == "Driver")
            {
                await Groups.AddToGroupAsync(Context.ConnectionId, HubGroups.Driver(userId));
                await Groups.AddToGroupAsync(Context.ConnectionId, HubGroups.Drivers);
            }

            await base.OnConnectedAsync();
        }


        private static readonly System.Collections.Concurrent.ConcurrentDictionary<string, DateTime> _lastDbLocationWrite = new();
        private static readonly TimeSpan DbLocationWriteInterval = TimeSpan.FromSeconds(10);

        //[Authorize(Roles = "Driver")]
        public async Task UpdateDriverStatus(DriverStatusDTO status)
        {
            var driverId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
            if (string.IsNullOrEmpty(driverId))
            {
                throw new HubException("Unauthorized driver");
            }

            status.DriverId = driverId;

            // Going (or staying) online is only allowed for verified captains under their
            // cash limit. Otherwise keep him offline and tell the app why — this holds even
            // for an old app build that doesn't know about the new rules.
            if (status.IsAvailable)
            {
                var eligibility = await _finance.CheckOnlineEligibilityAsync(driverId, useCache: true);
                if (!eligibility.CanGoOnline)
                {
                    status.IsAvailable = false;
                    await Clients.Caller.SendAsync(HubEvents.DriverOnlineBlocked, eligibility);
                }
            }

            {
                // Gender drives dispatch (female<->female, male<->male), so it always comes
                // from the server profile, never from what the app sends. The cache keeps
                // this from costing a user lookup on every location tick.
                if (!_driverProfiles.TryGetValue(driverId, out var profile)
                    || DateTime.UtcNow - profile.CachedAt > DriverProfileTtl)
                {
                    var driver = await _userManager.FindByIdAsync(driverId);
                    profile = (driver == null ? null : (GenderHelper.Normalize(driver.Gender) ?? GenderHelper.Male), driver?.ProfilePicture, DateTime.UtcNow);
                    _driverProfiles[driverId] = profile;
                }
                status.DriverGender = profile.Gender ?? GenderHelper.Normalize(status.DriverGender);
                if (string.IsNullOrEmpty(status.ProfilePhoto))
                    status.ProfilePhoto = profile.ProfilePhoto;
            }

            _driversIds[Context.ConnectionId] = driverId;
            await _driverService.SetDriverStatusToCache(status);
            await _driverService.UpdateAvailability(driverId, status.IsAvailable);
            if(status.Latitude.HasValue && status.Longitude.HasValue)
            {
                // The app now pushes every ~1.5 s during a trip for smooth rider
                // tracking; the live position lives in the cache, so only persist
                // it to the DB every few seconds.
                var nowUtc = DateTime.UtcNow;
                if (!_lastDbLocationWrite.TryGetValue(driverId, out var lastWrite)
                    || nowUtc - lastWrite > DbLocationWriteInterval)
                {
                    _lastDbLocationWrite[driverId] = nowUtc;
                    await _driverService.UpdateLocation(driverId, status.Latitude.Value, status.Longitude.Value);
                }

                // While serving a trip, forward the live location to that trip's
                // rider so the client map can track the captain in real time.
                if (!status.IsAvailable)
                {
                    if (!_driverActiveClient.TryGetValue(driverId, out var clientId)
                        || string.IsNullOrEmpty(clientId))
                    {
                        clientId = await _tripService.GetActiveTripClientIdAsync(driverId);
                        if (!string.IsNullOrEmpty(clientId))
                            _driverActiveClient[driverId] = clientId;
                    }
                    if (!string.IsNullOrEmpty(clientId))
                    {
                        await _tripHubContext.Clients.Group(HubGroups.User(clientId))
                            .SendAsync(HubEvents.ReceiveDriverLocation, new
                            {
                                DriverId = driverId,
                                Lat = status.Latitude.Value,
                                Lng = status.Longitude.Value
                            });
                    }
                }
                else
                {
                    _driverActiveClient.TryRemove(driverId, out _);
                }
            }

            if (status.IsAvailable)
            {
                await Groups.AddToGroupAsync(Context.ConnectionId, "Drivers");
                await Groups.AddToGroupAsync(Context.ConnectionId, $"Driver_{driverId}");
                await NotifyPendingTripsToDriver(driverId, status.Latitude, status.Longitude, status.DriverGender);
            }
            else
            {
                await Groups.RemoveFromGroupAsync(Context.ConnectionId, "Drivers");
                await Groups.RemoveFromGroupAsync(Context.ConnectionId, $"Driver_{driverId}");
            }

            await Clients.Group("Admin").SendAsync("ReceiveAvailabilityUpdate", status);
        }

        #region UpdateLocation
        //public async Task UpdateLocation(double latitude, double longitude)
        //{
        //    var driverId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
        //    if (string.IsNullOrEmpty(driverId))
        //    {
        //        throw new HubException("Unauthorized driver");
        //    }
        //    await _driverService.UpdateLocation(driverId, latitude, longitude);
        //    var status = _cacheService.GetData<DriverStatusDTO>($"DriverStatus_{driverId}");
        //    if (status != null)
        //    {
        //        status.Latitude = latitude;
        //        status.Longitude = longitude;
        //        await _driverService.SetDriverStatusToCache(status);
        //        await Clients.Group("Admin").SendAsync("ReceiveLocationUpdate", status);
        //    }
        //} 
        #endregion

        //[Authorize(Roles = "Admin,Dispatcher")]
        public async Task GetAvailableDrivers()
        {
            var response = await _driverService.GetAvailableDriversFromCache();
            if (!response.IsSuccess)
            {
                await Clients.Caller.SendAsync("ReceiveAvailableDrivers", new List<DriverStatusDTO>());
                return;
            }

            await Clients.Group("Admin").SendAsync("ReceiveAvailableDrivers", response.Data);
        }

        public async Task SendAlertToAdmin(double latitude, double longitude)
        {
            var driverId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
            if (string.IsNullOrEmpty(driverId))
            {
                throw new HubException("Unauthorized driver");
            }

            var response = await _emergencyService.SendAlert(new AlertDTO
            {
                DriverId = driverId,
                Latitude = latitude,
                Longitude = longitude,
            });

            await Clients.Group("Admin").SendAsync("ReceiveDriverAlert", new
            {
                DriverId = driverId,
                DriverName = response.Data.Name ?? "",
                DriverPhone = response.Data.PhoneNumber ?? "",
                DriverProfilePicture = response.Data.ProfilePicture ?? "",
                Latitude = latitude,
                Longitude = longitude,
                Alerttime = DateTime.Now.ToEgyptTime()
            });

        }

        public override async Task OnDisconnectedAsync(Exception? exception)
        {
            if (_driversIds.TryRemove(Context.ConnectionId, out var driverId))
            {
                // A reconnect opens the NEW connection (and pushes status) before the server
                // notices the old one died. Only drop the cached status/location when this
                // was the captain's last live connection, else he silently stops getting offers.
                var stillConnected = _driversIds.Values.Any(id => id == driverId);
                if (!stillConnected)
                {
                    await _cacheService.RemoveDataAsync($"DriverStatus_{driverId}");
                    //await _driverService.UpdateAvailability(driverId, false);
                    await _cacheService.RemoveKeyFromList("DriversStatusKeys", $"DriverStatus_{driverId}");
                }
            }

            await Groups.RemoveFromGroupAsync(Context.ConnectionId, "Admin");
            await base.OnDisconnectedAsync(exception);
        }
        private async Task NotifyPendingTripsToDriver(string driverId, double? latitude, double? longitude, string? driverGender)
        {
            var allTrips = await _tripService.GetAllTripsFromCache();

            if (allTrips == null || !allTrips.Any())
                return;

            var pendingTrips = allTrips.Where(t => t.Status == TripStatus.Pending).ToList();
            if (!pendingTrips.Any())
                return;

            // Position: the one sent now, else the cached one. No position at all => no trips
            // (never "everything", a captain far away must not see the whole city's trips).
            var cached = _driverService.GetCachedDriverStatus(driverId);
            var here = DispatchRadiusRule.Resolve(latitude, longitude, cached?.Latitude, cached?.Longitude);
            if (here == null)
                return;

            var radiusKm = await _dispatch.GetRadiusKmAsync();
            var driverG = GenderHelper.Normalize(driverGender) ?? GenderHelper.Male;
            foreach (var trip in pendingTrips)
            {
                // Never cross genders: a captain only sees trips from riders of his own gender.
                if (!GenderHelper.IsCompatible(trip.ClientGender, driverG))
                    continue;
                // Proximity = distance from the driver to the trip's PICKUP point.
                var distance = GeoHelper.CalculateDistance(trip.StartLat, trip.StartLng, here.Value.Lat, here.Value.Lng);
                if (!DispatchRadiusRule.IsWithinOfferRadius(distance, radiusKm))
                    continue;
                var tripOffer = new TripOfferDTO
                {
                    TripId = trip.Id,
                    StartLocation = new LocationDTO
                    {
                        Lat = trip.StartLat,
                        Lng = trip.StartLng,
                        Address = trip.StartAddress
                    },
                    EndLocation = new LocationDTO
                    {
                        Lat = trip.EndLat,
                        Lng = trip.EndLng,
                        Address = trip.EndAddress
                    },
                    Price = trip.Price,
                    CreatedAt = trip.CreatedAt,
                    PaymentMethod = trip.PaymentMethod,
                    IsFreeRide = trip.IsFreeRide,
                    DiscountAmount = trip.DiscountAmount,
                    RiderPrice = trip.Price - trip.DiscountAmount,
                    Client = new ClientTripDataDTO
                    {
                        ClientId = trip.ClientId,
                        FullName = trip.ClientName,
                        PhoneNumber = trip.ClientPhone,
                        ProfileImageUrl = trip.ClientProfilePicture,
                        Rating = trip.ClientRating,
                    }
                };
                await _tripHubContext.Clients.Group(HubGroups.Driver(driverId))
                             .SendAsync(HubEvents.RecievePendingTrips, tripOffer);
            }
        }
    }
}
