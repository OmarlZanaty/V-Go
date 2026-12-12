using Masafet_Elseka.Application.DTOs.Client;
using Masafet_Elseka.Application.DTOs.Driver;
using Masafet_Elseka.Application.DTOs.Trip;
using Masafet_Elseka.Application.DTOs.User;
using Masafet_Elseka.Application.DTOs.UserTripDTO;
using Masafet_Elseka.Application.ExternalInterfaces.ICachService;
using Masafet_Elseka.Application.Helpers;
using Masafet_Elseka.Application.Interfaces.IDriverFinanceService;
using Masafet_Elseka.Application.Interfaces.IDriverService;
using Masafet_Elseka.Application.Interfaces.INotificationService;
using Masafet_Elseka.Application.Interfaces.IPaymentService;
using Masafet_Elseka.Application.Interfaces.IRatingService;
using Masafet_Elseka.Application.Interfaces.ITripService;
using Masafet_Elseka.Application.Interfaces.IUserTripService;
using Masafet_Elseka.Application.Interfaces.User;
using Masafet_Elseka.Application.Response;
using Masafet_Elseka.Domain.Const;
using Masafet_Elseka.Domain.Entities;
using Masafet_Elseka.Domain.Enums;
using Masafet_Elseka.Infrastructure.Data;
using Masafet_Elseka.Infrastructure.Hubs.HubHelper;
using Masafet_Elseka.Infrastructure.Services.DispatchSettings;
using Masafet_Elseka.Infrastructure.UOW;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Identity;
using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Serilog;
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
    public class TripHub : Hub
    {
        private readonly ITripService _tripService;
        private readonly IUserTripService _userTripService;
        private readonly IUnitOfWork _unitOfWork;
        private readonly UserManager<ApplicationUser> _userManager;
        private readonly IDriverService _driverService;
        private readonly Context _context;
        private readonly IUserService _userService;
        private readonly IRatingService _ratingService;
        // Radius around the pickup for new-trip offers (admin dashboard setting).
        private readonly IDispatchSettingsService _dispatch;
        private readonly ILogger<TripHub> _logger;
        private readonly IServiceScopeFactory _scopeFactory;
        private readonly INotificationService _notificationService;
        private readonly IPaymentService _paymentService;
        private readonly IDriverFinanceService _finance;

        public TripHub(ITripService tripService, IUserTripService userTripService, IUnitOfWork unitOfWork, UserManager<ApplicationUser> userManage,
            IDriverService driverService, Context context, IUserService userService, IRatingService ratingService, ILogger<TripHub> logger,
            IServiceScopeFactory scopeFactory, INotificationService notificationService, IPaymentService paymentService,
            IDriverFinanceService finance, IDispatchSettingsService dispatch)
        {
            _dispatch = dispatch;
            _finance = finance;
            _tripService = tripService;
            _userTripService = userTripService;
            _unitOfWork = unitOfWork;
            _userManager = userManage;
            _driverService = driverService;
            _context = context;
            _userService = userService;
            _ratingService = ratingService;
            _logger = logger;
            _scopeFactory = scopeFactory;
            _notificationService = notificationService;
            _paymentService = paymentService;
        }
        public override async Task OnConnectedAsync()
        {
            var userId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
            var roleString = Context.User?.FindFirst(ClaimTypes.Role)?.Value;

            if (!string.IsNullOrEmpty(userId))
            {
                await Groups.AddToGroupAsync(Context.ConnectionId, HubGroups.User(userId));

                if (roleString == "Driver")
                {
                    await Groups.AddToGroupAsync(Context.ConnectionId, HubGroups.Driver(userId));
                    await Groups.AddToGroupAsync(Context.ConnectionId, HubGroups.Drivers);
                }

                if (roleString == "Admin")
                {
                    await Groups.AddToGroupAsync(Context.ConnectionId, HubGroups.Admin);
                }

                if (Enum.TryParse<UserTripRole>(roleString, out var role))
                {
                    await SendCurrentTrip(userId, role);
                }
            }
            await base.OnConnectedAsync();
        }

        public override async Task OnDisconnectedAsync(Exception? exception)
        {
            var userId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
            var role = Context.User?.FindFirst(ClaimTypes.Role)?.Value;

            if (!string.IsNullOrEmpty(userId))
            { 
                await Groups.RemoveFromGroupAsync(Context.ConnectionId, HubGroups.User(userId));

                if (role == "Driver")
                {
                    await Groups.RemoveFromGroupAsync(Context.ConnectionId, HubGroups.Driver(userId));
                    await Groups.RemoveFromGroupAsync(Context.ConnectionId, HubGroups.Drivers);
                }

                if (role == "Admin")
                {
                    await Groups.RemoveFromGroupAsync(Context.ConnectionId, HubGroups.Admin);
                }
            }

            _logger.LogError("\nSignalR disconnected: " + exception?.Message+"\n");
            await base.OnDisconnectedAsync(exception);
        }

        // Client -> pickup-trip driver id, so a location tick doesn't hit the DB.
        // Short TTL: once the trip starts/ends the relay stops on its own.
        private static readonly ConcurrentDictionary<string, (string DriverId, DateTime CachedAt)> _clientPickupDriver = new();
        private static readonly TimeSpan ClientPickupDriverTtl = TimeSpan.FromSeconds(30);

        /// <summary>
        /// Rider's live GPS while waiting for the captain (Accepted/Arrived).
        /// Relayed to that trip's captain so they can find the rider even when
        /// the pickup pin isn't where the rider is standing.
        /// </summary>
        public async Task UpdateClientLocation(double latitude, double longitude)
        {
            var clientId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
            if (string.IsNullOrEmpty(clientId)) return;

            if (!_clientPickupDriver.TryGetValue(clientId, out var cached)
                || DateTime.UtcNow - cached.CachedAt > ClientPickupDriverTtl)
            {
                cached = (await _tripService.GetPickupTripDriverIdAsync(clientId), DateTime.UtcNow);
                _clientPickupDriver[clientId] = cached;
            }
            if (string.IsNullOrEmpty(cached.DriverId)) return;

            await Clients.Group(HubGroups.Driver(cached.DriverId))
                .SendAsync(HubEvents.ReceiveClientLocation, new
                {
                    ClientId = clientId,
                    Lat = latitude,
                    Lng = longitude
                });
        }


        // RequestTrip's status code when the rider has an unpaid refused trip; the
        // app then calls GetOutstandingDebt to offer paying it.
        private const int OutstandingDebtStatusCode = 402;

        public async Task<Response<OutstandingDebtDTO>> GetOutstandingDebt()
        {
            var userId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
            if (string.IsNullOrEmpty(userId))
                return Response<OutstandingDebtDTO>.Failure("غير مصرح", 401);
            var debt = await _tripService.GetOutstandingDebt(userId);
            return debt == null
                ? Response<OutstandingDebtDTO>.Failure("لا توجد مديونية", 404)
                : Response<OutstandingDebtDTO>.Success(debt, "", 200);
        }

        public async Task<Response<TripResponseDTO>> RequestTrip(TripRequest request)
        {
            try
            {
                if (request == null)
                {
                    return Response<TripResponseDTO>.Failure("هذا الطلب غير صالح", 400);
                }

                // The rider is the signed-in caller, never a client-supplied id (otherwise anyone
                // could book as another user and bypass gender matching). Staff keep the old behavior.
                var callerId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
                var callerIsStaff = Context.User?.FindAll(ClaimTypes.Role)
                    .Any(c => c.Value == "Admin" || c.Value == "Dispatcher") == true;
                if (!callerIsStaff && !string.IsNullOrEmpty(callerId))
                    request.UserId = callerId;

                var userResult = await _userService.GetByIdAsync(request.UserId);
                if (!userResult.IsSuccess)
                {
                    return Response<TripResponseDTO>.Failure("المستخدم غير موجود", 404);
                }
                if (userResult.Data?.IsBlocked == true)
                {
                    return Response<TripResponseDTO>.Failure("حسابك موقوف، تواصل مع الدعم", 403);
                }

                bool hasActiveTrip = await _unitOfWork.Trips.AnyAsync(t =>
                    t.UserTrips.Any(ut => ut.UserId == request.UserId &&
                        (t.Status == TripStatus.Pending || t.Status == TripStatus.InProgress)));

                // A rider who refused to pay an earlier trip must settle it first.
                var debt = await _tripService.GetOutstandingDebt(request.UserId);
                if (debt != null)
                {
                    return Response<TripResponseDTO>.Failure(
                        $"عليك مبلغ {Math.Ceiling(debt.Amount)} ج.م من رحلة سابقة لم يتم دفعها. ادفعه أولاً لتتمكن من طلب رحلة جديدة.",
                        OutstandingDebtStatusCode);
                }

                if (hasActiveTrip)
                {
                    var roles = await _userManager.GetRolesAsync(new ApplicationUser { Id = request.UserId });
                    if(!roles.Contains("Admin") && !roles.Contains("Dispatcher"))
                    {
                        return Response<TripResponseDTO>.Failure("المستخدم لديه رحلة جارية بالفعل", 400);
                    }
                }

                var createTrip = await _tripService.AddTrip(request);
                if (!createTrip.IsSuccess)
                {
                    return Response<TripResponseDTO>.Failure(createTrip.Message, createTrip.StatusCode, createTrip.Errors);
                }

                var trip = createTrip.Data;
                trip.ClientId = userResult.Data.Id;
                trip.ClientName = userResult.Data.Name;
                trip.ClientGender = GenderHelper.Normalize(userResult.Data.Gender) ?? GenderHelper.Male;
                trip.ClientPhone = userResult.Data.PhoneNumber;
                trip.ClientProfilePicture = userResult.Data.ProfilePicture;
                await _tripService.SetTripToCache(trip);

                var assignClient = await _userTripService.AssignUserToTrip(new UserTripDTO
                {
                    TripId = trip.Id,
                    UserId = request.UserId,
                    Role = UserTripRole.Client
                });

                if (!assignClient.IsSuccess)
                {
                    return Response<TripResponseDTO>.Failure(assignClient.Message, assignClient.StatusCode, assignClient.Errors);
                }

                try
                {
                    //  Notify available drivers
                    await NotifyAvailableDrivers(request, trip, userResult.Data);
                }
                catch (Exception ex)
                {
                    _logger.LogError(ex, "Error notifying available drivers for trip {TripId}", trip.Id);
                }
                try
                {
                    // Await so failures are actually observed/logged. With the previous
                    // fire-and-forget (_ = ...), exceptions thrown after the first await were
                    // discarded and the surrounding catch never ran.
                    await SendCurrentTripInScope(trip.ClientId ?? request.UserId, UserTripRole.Client);
                }
                catch (Exception ex)
                {
                    _logger.LogError(ex, "Error sending current trip for user {UserId}", trip.ClientId ?? request.UserId);
                }

                return Response<TripResponseDTO>.Success(trip, "تم طلب الرحلة بنجاح", 201);
            }
            catch (Exception ex)
            {
                return Response<TripResponseDTO>.Failure(new TripResponseDTO(), "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        public async Task<Response<string>> ApproveAndAssignDriverToTrip(string tripId, string driverId,string latitude, string longitude)
        {
            using var transaction = await _context.Database.BeginTransactionAsync();
            try
            {
                var trip = await _unitOfWork.Trips.GetByIdAsync(tripId);

                if (trip == null || trip.Status != TripStatus.Pending)
                    return Response<string>.Failure("الرحلة غير موجودة أو ليست في حالة انتظار", 404);

                // A captain can only assign a trip to himself: ignore a client-sent driverId
                // unless the caller is staff (admin/dispatcher assigning on someone's behalf).
                var assignCallerId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
                var assignCallerIsStaff = Context.User?.IsInRole("Admin") == true || Context.User?.IsInRole("Dispatcher") == true;
                if (!assignCallerIsStaff)
                {
                    if (string.IsNullOrEmpty(assignCallerId))
                        return Response<string>.Failure("غير مصرح", 401);
                    driverId = assignCallerId;
                }

                var driver = await _context.Users.Include(u => u.Scooter)
                    .FirstOrDefaultAsync(u => u.Id == driverId);
                if (driver == null || !await _userManager.IsInRoleAsync(driver, "Driver"))
                    return Response<string>.Failure("السائق غير موجود", 404);

                // Cash limit / verification / suspension: the server is the gate, not the app.
                // Checked first so a blocked captain sees why, not just "unavailable".
                var eligibility = await _finance.CheckOnlineEligibilityAsync(driverId);
                if (!eligibility.CanGoOnline)
                    return Response<string>.Failure(eligibility.Message ?? "لا يمكنك قبول رحلات حالياً", 403);

                if (driver.IsAvailable==false)
                    return Response<string>.Failure("السائق غير متاح حالياً", 400);

                // Defense in depth: even if an offer leaked (stale app/cache), a captain can never
                // accept a trip of the other gender. Legacy/unknown = "Male".
                var tripClientGender = await _context.UserTrips
                    .Where(ut => ut.TripId == tripId && ut.Role == UserTripRole.Client)
                    .Select(ut => ut.User.Gender)
                    .FirstOrDefaultAsync();
                if (!GenderHelper.IsCompatible(tripClientGender, driver.Gender))
                    return Response<string>.Failure("هذه الرحلة غير متاحة لك", 403);

                // Radius: a captain can only take a trip near him, on every path (offer push,
                // pending list, and here). Sent coordinates win when real, else the cached GPS.
                var isStaffCaller = Context.User?.IsInRole("Admin") == true || Context.User?.IsInRole("Dispatcher") == true;
                if (!isStaffCaller)
                {
                    var cachedStatus = _driverService.GetCachedDriverStatus(driverId);
                    var here = DispatchRadiusRule.Resolve(
                        DispatchRadiusRule.ParseCoordinate(latitude), DispatchRadiusRule.ParseCoordinate(longitude),
                        cachedStatus?.Latitude, cachedStatus?.Longitude);
                    if (here == null)
                        return Response<string>.Failure(DispatchRadiusRule.NoLocationMessage, 400);
                    var radiusKm = await _dispatch.GetRadiusKmAsync();
                    var pickupKm = DispatchRadiusRule.DistanceKm(trip.StartLat, trip.StartLng, here.Value.Lat, here.Value.Lng);
                    if (!DispatchRadiusRule.IsWithinAcceptRadius(pickupKm, radiusKm))
                        return Response<string>.Failure(DispatchRadiusRule.TooFarMessage, 403);
                }

                trip.Status = TripStatus.Accepted;

                var clientInTrip = await _context.UserTrips
                    .Include(u => u.User)
                    .FirstOrDefaultAsync(ut => ut.TripId == tripId && ut.Role == UserTripRole.Client);

                if (clientInTrip == null)
                    return Response<string>.Failure("لم يتم العثور على العميل في الرحلة", 404);

                var assignDriverToTrip = await _userTripService.AssignUserToTrip(new UserTripDTO
                {
                    TripId = trip.Id,
                    UserId = driverId,
                    Role = UserTripRole.Driver,
                });

                if (!assignDriverToTrip.IsSuccess)
                    return Response<string>.Failure(assignDriverToTrip.Message, assignDriverToTrip.StatusCode, assignDriverToTrip.Errors);

                var userTrip = await _context.UserTrips.Where(t => t.TripId == tripId).ToListAsync();
                userTrip.ForEach(ut => ut.IsApproved = true);

                await _driverService.UpdateAvailability(driverId, false);

                try
                {
                    await _unitOfWork.SaveAsync();
                   await transaction.CommitAsync();
                }
                catch (DbUpdateConcurrencyException)
                {
                   await transaction.RollbackAsync();
                    // Lost the race (another captain, the rider, or the pending-timeout sweep).
                    return Response<string>.Failure("تم قبول الرحلة من قبل سائق آخر بالفعل", 409);
                }

                // Only after the commit: marking the captain busy in the cache before it would
                // leave a captain who lost the race "unavailable" (no offers) until his next push.
                await _driverService.SetDriverStatusToCache(new DriverStatusDTO
                {
                    DriverId = driver.Id,
                    IsAvailable = false,
                });

                await NotifyClientTripApproved(clientInTrip.UserId, trip, driver,latitude?? "30.0444", longitude?? "31.2357");
                await NotifyAdminTripApproved(clientInTrip, trip, driver);
                await SendCurrentTrip(clientInTrip.UserId, UserTripRole.Client);
                await NotifyOtherDriversTripTaken(tripId, driverId, clientInTrip.User.Gender);
                await _tripService.UpdateTripStateInCache(trip.Id, TripStatus.Accepted);
                return Response<string>.Success("تم قبول الرحلة وتعيين السائق بنجاح", "تم قبول الرحلة وتعيين السائق بنجاح", 200);
            }
            catch (Exception ex)
            {
             await transaction.RollbackAsync();
                return Response<string>.Failure("حدث خطأ أثناء محاولة قبول الرحلة", "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }
        public async Task SendCurrentTrip(string userId, UserTripRole role)
        {
            var response = await _tripService.GetCurrentTrip(userId, role);

            if (!response.IsSuccess || response.Data == null)
            {
                await Clients.Caller.SendAsync(HubEvents.ReceiveCurrentTripError, response.Message);
                return;
            }

            var trip = response.Data;
          
            if (!string.IsNullOrEmpty(trip.UserId))
            {
                await  Clients.Group(HubGroups.User(trip.UserId))
                         .SendAsync(HubEvents.ReceiveCurrentTrip, trip);
            }
            if (!string.IsNullOrEmpty(trip.DriverId) && trip.DriverName != "لم يتم تحديد سائق حتى الان")
            {
                await Clients.Group(HubGroups.Driver(trip.DriverId))
                        .SendAsync(HubEvents.ReceiveCurrentTrip, trip);
            }

        }

        private async Task SendCurrentTripInScope(string userId, UserTripRole role)
        {
            try
            {
                using var scope = _scopeFactory.CreateScope();
                // Resolve services from the new scope (avoid using Hub instance members here)
                var tripServiceObj = scope.ServiceProvider.GetService(typeof(ITripService));
                var hubContextObj = scope.ServiceProvider.GetService(typeof(IHubContext<TripHub>));

                var tripService = tripServiceObj as ITripService;
                var hubContext = hubContextObj as IHubContext<TripHub>;

                if (tripService == null || hubContext == null)
                {
                    _logger?.LogError("Unable to resolve ITripService or IHubContext<TripHub> in SendCurrentTripInScope.");
                    return;
                }

                var response = await tripService.GetCurrentTrip(userId, role);
                if (!response.IsSuccess || response.Data == null)
                {
                    return;
                }

                var trip = response.Data;

                if (!string.IsNullOrEmpty(trip.UserId))
                {
                    await hubContext.Clients.Group(HubGroups.User(trip.UserId))
                        .SendAsync(HubEvents.ReceiveCurrentTrip, trip);
                }

                if (!string.IsNullOrEmpty(trip.DriverId) && trip.DriverName != "لم يتم تحديد سائق حتى الان")
                {
                    await hubContext.Clients.Group(HubGroups.Driver(trip.DriverId))
                        .SendAsync(HubEvents.ReceiveCurrentTrip, trip);
                }
            }
            catch (Exception ex)
            {
                _logger?.LogError(ex, "SendCurrentTripInScope failed for user {UserId}", userId);
            }
        }

        public async Task<Response<object>> Arrived(string tripId, string driverId)
        {
            try
            {
                //var driverId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;

                var existingDriverInTrip = await _unitOfWork.UserTrips
                    .GetByExpressionAsync(us => us.UserId == driverId && us.TripId == tripId && us.Role == UserTripRole.Driver);

                if (existingDriverInTrip == null)
                {
                    return Response<object>.Failure("السائق غير معين لهذه الرحلة", 404);
                }

                var result = await _tripService.ArrivedToTrip(tripId);
                if (!result.IsSuccess)
                {
                    return Response<object>.Failure(result.Message, result.StatusCode, result.Errors);
                }
                var clientId= result.Data.CLientId;
                await NotifyClientTripArrived(result.Data.CLientId, tripId, result.Data);
                await NotifyDriverTripArrived(driverId, tripId, result.Data);
                await _tripService.UpdateTripStateInCache(tripId, TripStatus.Arrived);
                return Response<object>.Success(result.Data, result.Message, result.StatusCode);
            }
            catch (Exception ex)
            {
                return Response<object>.Failure("حدث خطأ أثناء محاولة بدء الرحلة", "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        public async Task<Response<object>> StartTrip(string tripId, string driverId)
        {
            try
            {
                var existingDriverInTrip = await _unitOfWork.UserTrips
                    .GetByExpressionAsync(us => us.UserId == driverId && us.TripId == tripId && us.Role == UserTripRole.Driver);

                if (existingDriverInTrip == null)
                {
                    return Response<object>.Failure("السائق غير معين لهذه الرحلة", 404);
                }

                var result = await _tripService.StartTrip(tripId);
                if (!result.IsSuccess)
                {
                    return Response<object>.Failure(result.Message, result.StatusCode, result.Errors);
                }

                await NotifyClientTripStarted(result.Data.CLientId, tripId, result.Data);
                await NotifyDriverTripStarted(driverId, tripId, result.Data);
                await _tripService.UpdateTripStateInCache(tripId, TripStatus.InProgress);

                // Visa trips: the client pays online once the ride starts. Prompt
                // the client to pay and tell the captain payment is pending.
                if (string.Equals(result.Data.PaymentMethod, "Visa", StringComparison.OrdinalIgnoreCase))
                {
                    var data = new Dictionary<string, string>
                    {
                        { "type", "visa_payment_due" },
                        { "tripId", tripId },
                    };
                    await _notificationService.SendNotificationToUserAsync(
                        result.Data.CLientId,
                        "إتمام الدفع",
                        "بدأت رحلتك — يرجى إتمام الدفع عبر فيزا.",
                        data);
                    await _notificationService.SendNotificationToUserAsync(
                        driverId,
                        "بانتظار دفع العميل",
                        "دفع العميل عبر فيزا قيد الانتظار، يرجى تذكيره بإتمام الدفع.",
                        new Dictionary<string, string>
                        {
                            { "type", "visa_payment_pending" },
                            { "tripId", tripId },
                        });
                }
                return Response<object>.Success(result.Data, result.Message, result.StatusCode);
            }
            catch (Exception ex)
            {
                return Response<object>.Failure("حدث خطأ أثناء محاولة بدء الرحلة", "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        public async Task<Response<object>> EndTrip(string tripId, string driverId)
        {
            try
            {
                var existingDriverInTrip = await _unitOfWork.UserTrips
                    .GetByExpressionAsync(us => us.UserId == driverId && us.TripId == tripId && us.Role == UserTripRole.Driver);

                if (existingDriverInTrip == null)
                {
                    return Response<object>.Failure("السائق غير معين لهذه الرحلة", 404);
                }

                var result = await _tripService.EndTrip(tripId);
                if (!result.IsSuccess)
                {
                    return Response<object>.Failure(result.Message, result.StatusCode, result.Errors);
                }

                await NotifyClientTripEnded(result.Data.CLientId, tripId, result.Data);
                await NotifyDriverTripEnded(driverId, tripId, result.Data);
                await _tripService.UpdateTripStateInCache(tripId, TripStatus.Completed);

                // Visa pre-auth: capture the held amount now the ride is complete.
                // No-op for cash / non-pre-auth trips (returns without charging).
                try { await _paymentService.CaptureRidePaymentAsync(tripId); }
                catch (Exception capEx) { Log.Error(capEx, "Capture after EndTrip failed for trip {TripId}", tripId); }

                // Post the trip to the captain's account (cash commission now; card share
                // once paid), then stop him going back online if that crossed his limit.
                await _finance.SyncTripLedgerAsync(tripId);
                await _finance.EnforceEligibilityAsync(driverId);

                return Response<object>.Success(result.Data, result.Message, result.StatusCode);
            }
            catch (Exception ex)
            {
                return Response<object>.Failure("حدث خطأ أثناء محاولة إنهاء الرحلة", "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        public async Task<Response<string>> DriverCancelTrip(string tripId)
        {
            try
            {
                var driverId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
                if (string.IsNullOrEmpty(driverId))
                    return Response<string>.Failure("غير مصرح", 401);

                var trip = await _context.Trips.Include(t => t.UserTrips)
                    .FirstOrDefaultAsync(t => t.Id == tripId);
                if (trip == null)
                    return Response<string>.Failure("الرحلة غير موجودة", 404);

                var driverInTrip = trip.UserTrips.FirstOrDefault(ut =>
                    ut.Role == UserTripRole.Driver && ut.UserId == driverId);
                if (driverInTrip == null)
                    return Response<string>.Failure("أنت لست السائق المعين لهذه الرحلة", 403);
                if (trip.Status != TripStatus.Accepted && trip.Status != TripStatus.Arrived)
                    return Response<string>.Failure("يمكن الانسحاب فقط من رحلة مقبولة أو تم الوصول إليها", 400);

                var clientInTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Client);
                if (clientInTrip == null)
                    return Response<string>.Failure("لم يتم العثور على العميل في الرحلة", 404);
                var userResult = await _userService.GetByIdAsync(clientInTrip.UserId);
                if (!userResult.IsSuccess || userResult.Data == null)
                    return Response<string>.Failure("المستخدم غير موجود", 404);
                var client = userResult.Data;
                client.Rate ??= 0;

                _context.UserTrips.Remove(driverInTrip);
                trip.Status = TripStatus.Pending;
                trip.PendingSince = DateTime.Now.ToEgyptTime();
                clientInTrip.IsApproved = false;
                // One atomic save checks Trip.RowVersion and removes the old assignment.
                await _context.SaveChangesAsync();
                _clientPickupDriver.TryRemove(clientInTrip.UserId, out _);

                var request = new TripRequest
                {
                    UserId = clientInTrip.UserId,
                    StartLat = trip.StartLat,
                    StartLng = trip.StartLng,
                    EndLat = trip.EndLat,
                    EndLng = trip.EndLng,
                    StartAddress = trip.StartAddress,
                    EndAddress = trip.EndAddress,
                    Distance = trip.DistanceInKm,
                    PaymentMethod = trip.PaymentMethod
                };
                var tripResponse = new TripResponseDTO
                {
                    Id = trip.Id,
                    Price = trip.Price,
                    StartLat = trip.StartLat,
                    StartLng = trip.StartLng,
                    EndLat = trip.EndLat,
                    EndLng = trip.EndLng,
                    StartAddress = trip.StartAddress,
                    EndAddress = trip.EndAddress,
                    DistanceInKm = trip.DistanceInKm,
                    CreatedAt = trip.CreatedAt,
                    Status = TripStatus.Pending,
                    PaymentMethod = trip.PaymentMethod,
                    IsFreeRide = trip.IsFreeRide,
                    DiscountAmount = trip.DiscountAmount,
                    RiderPrice = trip.Price - trip.DiscountAmount,
                    ClientId = client.Id,
                    ClientName = client.Name,
                    ClientGender = GenderHelper.Normalize(client.Gender) ?? GenderHelper.Male,
                    ClientPhone = client.PhoneNumber,
                    ClientProfilePicture = client.ProfilePicture,
                    ClientRating = (double)(client.Rate ?? 0)
                };

                var availability = await _driverService.UpdateAvailability(driverId, true);
                if (!availability.IsSuccess)
                    _logger.LogWarning("Unable to restore availability for driver {DriverId}: {Message}", driverId, availability.Message);
                else
                    await _driverService.SetDriverStatusToCache(new DriverStatusDTO
                    {
                        DriverId = driverId,
                        IsAvailable = true
                    });
                await _tripService.SetTripToCache(tripResponse);

                // Tell the rider the captain pulled out (own event + push), best effort.
                try
                {
                    const string msg = "الكابتن ألغى الرحلة، بندورلك على كابتن تاني";
                    await Clients.Group(HubGroups.User(clientInTrip.UserId))
                        .SendAsync(HubEvents.DriverCancelledTrip, new { TripId = tripId, Message = msg });
                    await _notificationService.SendNotificationToUserAsync(clientInTrip.UserId,
                        "الكابتن ألغى الرحلة", msg,
                        new Dictionary<string, string> { ["type"] = "driver_cancelled", ["tripId"] = tripId });
                }
                catch (Exception ex)
                {
                    _logger.LogError(ex, "Error notifying rider about driver cancellation for trip {TripId}", tripId);
                }
                try
                {
                    await SendCurrentTripInScope(clientInTrip.UserId, UserTripRole.Client);
                }
                catch (Exception ex)
                {
                    _logger.LogError(ex, "Error sending current trip after driver cancellation for trip {TripId}", tripId);
                }
                try
                {
                    await NotifyAvailableDrivers(request, tripResponse, client, driverId);
                }
                catch (Exception ex)
                {
                    _logger.LogError(ex, "Error redispatching trip {TripId} after driver cancellation", tripId);
                }

                _logger.LogInformation("Driver {DriverId} cancelled assignment for trip {TripId}; trip returned to Pending", driverId, tripId);
                return Response<string>.Success("تم الانسحاب من الرحلة وإعادة البحث عن سائق", "تم الانسحاب من الرحلة وإعادة البحث عن سائق", 200);
            }
            catch (DbUpdateConcurrencyException ex)
            {
                _logger.LogWarning(ex, "Trip {TripId} changed during driver cancellation", tripId);
                return Response<string>.Failure("تغيرت حالة الرحلة، يرجى المحاولة مرة أخرى", 409);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Error in DriverCancelTrip for trip {TripId}", tripId);
                return Response<string>.Failure("حدث خطأ أثناء الانسحاب من الرحلة", 500);
            }
        }

        public async Task<Response<string>> RejectTrip(string tripId)
        {
            try
            {
                var trip = await _unitOfWork.Trips.GetByIdAsync(tripId);
                if (trip == null || trip.Status != TripStatus.Pending)
                    return Response<string>.Failure("الرحلة غير موجودة أو ليست في حالة انتظار", 404);

                _logger.LogInformation("Driver {DriverId} declined pending trip {TripId}",
                    Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value, tripId);
                return Response<string>.Success("تم رفض الرحلة بنجاح", "تم رفض الرحلة بنجاح", 200);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Error in RejectTrip for trip {TripId}", tripId);
                return Response<string>.Failure("حدث خطأ أثناء محاولة رفض الرحلة", "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        public async Task<Response<object>> CancelTripRequest(string tripId, string userId, string? reason = null)
        {
            try
            {
                if (string.IsNullOrEmpty(tripId) || string.IsNullOrEmpty(userId))
                    return Response<object>.Failure("معرف الرحلة أو معرف المستخدم غير صالح", 400);

                var isAcceptedTrip = await IsAcceptedTrip(tripId);
                var result = await _tripService.CancelTrip(tripId, userId, reason);
                if (!result.IsSuccess)
                    return Response<object>.Failure(result.Message, result.StatusCode, result.Errors);

                // The trip is cancelled in the DB now; a failed push or socket
                // send must not tell the rider the cancel failed.
                try
                {
                    if (isAcceptedTrip)
                        await NotifyDriverTripCancelled(tripId, userId);
                    else
                        await NotifyAvailableDriversTripCancelled(tripId, userId, result.Data);

                    await NotifyAdminTripCancelled(tripId, userId);
                    await NotifyClientTripCancelled(tripId, userId);
                }
                catch (Exception notifyEx) { Log.Error(notifyEx, "Cancel notifications failed for trip {TripId}", tripId); }
                await _tripService.UpdateTripStateInCache(tripId, TripStatus.Canceled);

                // Visa pre-auth: release the hold on cancellation (no-op otherwise).
                try { await _paymentService.VoidRidePaymentAsync(tripId); }
                catch (Exception voidEx) { Log.Error(voidEx, "Void after CancelTrip failed for trip {TripId}", tripId); }

                return Response<object>.Success(result.Message, result.Message, 200);
            }
            catch (Exception ex)
            {
                return Response<object>.Failure("حدث خطأ أثناء محاولة إلغاء طلب الرحلة", "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        public async Task PayTripInCash(string tripId, string driverId)
        {
            try
            {
                var userId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;

                var result = await _paymentService.PayTripInCashAsync(tripId, userId!);
                if (!result.IsSuccess)
                {
                    return;
                }
                await NotifyPaymentForDriverAndClient(userId!, driverId);
                await SendCurrentTripInScope(userId!, UserTripRole.Client);
                return;
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Error in PayTripInCash for trip {TripId}", tripId);
            }
        }

        // Driver presses "payment received" for a cash trip. Marks the trip paid
        // and notifies both the rider (so its locked completion screen unlocks)
        // and the driver.
        public async Task<Response<object>> ConfirmCashPayment(string tripId)
        {
            try
            {
                var driverId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
                if (string.IsNullOrEmpty(tripId))
                    return Response<object>.Failure("معرف الرحلة غير صالح", 400);

                var result = await _paymentService.ConfirmCashPaymentByDriverAsync(tripId);
                if (!result.IsSuccess)
                    return Response<object>.Failure(result.Message, result.StatusCode, result.Errors);

                var clientId = result.Data; // returned by the service
                await NotifyPaymentForDriverAndClient(clientId!, driverId!);
                await SendCurrentTripInScope(clientId!, UserTripRole.Client);
                return Response<object>.Success(result.Message, result.Message, 200);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Error in ConfirmCashPayment for trip {TripId}", tripId);
                return Response<object>.Failure("حدث خطأ أثناء تأكيد الدفع", "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        // Driver reports the rider refused to pay a completed Visa trip. Records
        // the refusal so the trip stops being the rider's current trip, and tells
        // the rider's app to leave the (otherwise locked) payment screen.
        public async Task<Response<object>> ReportPaymentRefused(string tripId)
        {
            try
            {
                var driverId = Context.User?.FindFirst(ClaimTypes.NameIdentifier)?.Value;
                if (string.IsNullOrEmpty(tripId) || string.IsNullOrEmpty(driverId))
                    return Response<object>.Failure("معرف الرحلة غير صالح", 400);

                var result = await _paymentService.MarkPaymentRefusedByDriverAsync(tripId, driverId);
                if (!result.IsSuccess)
                    return Response<object>.Failure(result.Message, result.StatusCode, result.Errors);

                var clientId = result.Data!;
                await Clients.Group(HubGroups.User(clientId))
                    .SendAsync(HubEvents.TripPaymentRefused, new
                    {
                        TripId = tripId,
                        Message = "أبلغ الكابتن أنك رفضت دفع الرحلة"
                    });
                try
                {
                    await _notificationService.SendNotificationToUserAsync(clientId,
                        "لم يتم دفع الرحلة", "أبلغ الكابتن أنك رفضت دفع الرحلة.");
                }
                catch (Exception ex)
                {
                    _logger.LogWarning(ex, "Push failed for refused payment on trip {TripId}", tripId);
                }
                return Response<object>.Success(result.Message, result.Message, 200);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Error in ReportPaymentRefused for trip {TripId}", tripId);
                return Response<object>.Failure("حدث خطأ أثناء تسجيل رفض الدفع", "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        // Private Helper Functions "Events"
        #region Helpers

        #region Notify Avilable Drivers Event
        private async Task NotifyAvailableDrivers(TripRequest request, TripResponseDTO trip, UserDTO client, string? excludeDriverId = null)
        {
            // Gender rule (owner, 2026-11-23): female riders <-> female captains, male <-> male,
            // never crossed. Legacy/unknown genders count as "Male" (the old default).
            var drivers = await _driverService.GetAvailableDriversFromCache(
                GenderHelper.Normalize(client.Gender) ?? GenderHelper.Male);
            var availableDrivers = new List<DriverStatusDTO>();

            if (!drivers.IsSuccess || drivers.Data == null || !drivers.Data.Any())
                return;

            _logger?.LogInformation("Drivers fetched from cache: {Count}", drivers.Data?.Count ?? 0);
            var radiusKm = await _dispatch.GetRadiusKmAsync();
            foreach (var d in drivers.Data)
            {
                if (d.DriverId == excludeDriverId)
                    continue;

                // No cached GPS fix => no offer (they get pending trips as soon as a fix arrives).
                if (!DispatchRadiusRule.IsRealLocation(d.Latitude, d.Longitude))
                    continue;
                var distance = GeoHelper.CalculateDistance(
                    request.StartLat, request.StartLng, d.Latitude.Value, d.Longitude.Value);
                if (DispatchRadiusRule.IsWithinOfferRadius(distance, radiusKm))
                {
                    availableDrivers.Add(d);
                }
            }
            _logger?.LogInformation("Drivers after distance filter: {Count}", availableDrivers.Count);

            var avgRate = client.Rate;

            //var rateCount = client.Rates?.Count ?? 0;
            var tripOffer = new TripOfferDTO
            {
                TripId = trip.Id,
                StartLocation = new LocationDTO
                {
                    Lat = request.StartLat,
                    Lng = request.StartLng,
                    Address = request.StartAddress
                },
                EndLocation = new LocationDTO
                {
                    Lat = request.EndLat,
                    Lng = request.EndLng,
                    Address = request.EndAddress
                },
                Price = trip.Price,
                CreatedAt = trip.CreatedAt,
                PaymentMethod = trip.PaymentMethod,
                IsFreeRide = trip.IsFreeRide,
                DiscountAmount = trip.DiscountAmount,
                RiderPrice = trip.Price - trip.DiscountAmount,
                Client = new ClientTripDataDTO
                {
                    ClientId = client.Id,
                    FullName = client.Name,
                    PhoneNumber = client.PhoneNumber,
                    ProfileImageUrl = client.ProfilePicture,
                    Rating= (double)client.Rate,
                }
            };
            var sendTasks = new List<Task>();
            foreach (var driver in availableDrivers)
            {
                var groupName = HubGroups.Driver(driver.DriverId);
                try
                {
                    var t = Clients.Group(groupName)
                        .SendAsync(HubEvents.ReceiveNewTrip, tripOffer);

                    sendTasks.Add(t);
                }
                catch (Exception ex)
                {
                    _logger.LogError(ex,
                        "Error sending trip offer to driver {DriverId}",
                        driver.DriverId);
                }
                await _notificationService.SendNotificationToUserAsync(driver.DriverId,
                    "طلب رحلة جديد", $"يوجد طلب رحلة جديد بمبلغ {tripOffer.Price}.",
                    new Dictionary<string, string> { ["type"] = "trip_offer", ["tripId"] = trip.Id ?? "" });
            }
            try
            {
                await Task.WhenAll(sendTasks);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Error sending one or more trip offers");
            }

        }

        #endregion

        #region Approved Events

        private async Task NotifyClientTripApproved(string clientId, Trip trip, ApplicationUser driver, string latitude, string longitude)
        {
            await _notificationService.SendNotificationToUserAsync(clientId,
                "تم قبول الرحلة", $"تم قبول رحلتك بواسطة السائق {driver.FullName}.");

            // Awaited (was blocking .Result) so the hub thread isn't stalled.
            var driverRate = await _ratingService.GetAverageRate(driver.Id);

            await Clients.Group(HubGroups.User(clientId))
                .SendAsync(HubEvents.TripApprovedForClient, new
                {
                    TripId = trip.Id,
                    DriverId = driver.Id,
                    DriverName = driver.FullName,
                    DriverPhoto = driver.ProfilePicture,
                    DriverPhone = driver.PhoneNumber,
                    Status = trip.Status.ToString(),
                    UpdatedAt = DateTime.Now.ToEgyptTime(),
                    DriverRate = driverRate,
                    DriverRateCount = driver.RatingsReceived.Count,
                    ScooterType = driver.Scooter?.Type.ToString() ?? "",
                    ScooterLicense = driver.Scooter?.License ?? "",
                    IsFreeRide = trip.IsFreeRide,
                    DiscountAmount = trip.DiscountAmount,
                    RiderPrice = trip.Price - trip.DiscountAmount,
                    DriverLocation = new
                    {
                        Lat = latitude,
                        Lng = longitude
                    }
                });
        }

        private async Task NotifyAdminTripApproved(UserTrip clientInTrip, Trip trip, ApplicationUser driver)
        {
            await Clients.Group(HubGroups.Admin)
                .SendAsync(HubEvents.TripApprovedForAdmin, new
                {
                    TripId = trip.Id,
                    DriverId = driver.Id,
                    DriverName = driver.FullName,
                    DriverPhoto = driver.ProfilePicture,
                    DriverPhone = driver.PhoneNumber,
                    Status = trip.Status.ToString(),
                    ClientId = clientInTrip.UserId,
                    ClientName = clientInTrip.User.FullName,
                    ClientPhone = clientInTrip.User.PhoneNumber,
                    ClientPhoto = clientInTrip.User.ProfilePicture,
                    IsFreeRide = trip.IsFreeRide,
                    DiscountAmount = trip.DiscountAmount,
                    RiderPrice = trip.Price - trip.DiscountAmount,
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                });
        } 

        private async Task NotifyOtherDriversTripTaken(string tripId, string assignedDriverId, string clientGender)
        {
            var availableDrivers = await _driverService.GetAvailableDriversFromCache(
                GenderHelper.Normalize(clientGender) ?? GenderHelper.Male);
            if (availableDrivers.IsSuccess && availableDrivers.Data != null)
            {
                foreach (var driver in availableDrivers.Data)
                {
                    if (driver.DriverId != assignedDriverId)
                    {
                        await Clients.Group(HubGroups.Driver(driver.DriverId))
                            .SendAsync(HubEvents.TripTakenByAnotherDriver, new
                            {
                                TripId = tripId,
                                Message = "تم قبول الرحلة من قبل سائق آخر",
                                UpdatedAt = DateTime.Now.ToEgyptTime()
                            });
                    }
                }
            }
        }
        #endregion

        #region Arrived Events
        private async Task NotifyClientTripArrived(string clientId, string tripId, TripProgressDTO progress)
        {
            await _notificationService.SendNotificationToUserAsync(clientId,
                "وصل الكابتن", "وصل الكابتن إلى نقطة الانطلاق، يرجى الاستعداد.");

            await Clients.Group(HubGroups.User(clientId))
                .SendAsync(HubEvents.ClientArrivedTrip, new
                {
                    TripId = tripId,
                    Status = TripStatus.Arrived.ToString(),
                    IsFreeRide = progress.IsFreeRide,
                    DiscountAmount = progress.DiscountAmount,
                    RiderPrice = progress.RiderPrice,
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                });
        }

        private async Task NotifyDriverTripArrived(string driverId, string tripId, TripProgressDTO progress)
        {
            await Clients.Group(HubGroups.Driver(driverId))
                .SendAsync(HubEvents.DriverArrivedTrip, new
                {
                    TripId = tripId,
                    Status = TripStatus.Arrived.ToString(),
                    IsFreeRide = progress.IsFreeRide,
                    DiscountAmount = progress.DiscountAmount,
                    RiderPrice = progress.RiderPrice,
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                });
        }
        #endregion

        #region Start Trip Events
        private async Task NotifyClientTripStarted(string clientId, string tripId, TripProgressDTO progress)
        {
            await _notificationService.SendNotificationToUserAsync(clientId,
                "بدأت رحلتك", "انطلقت رحلتك إلى وجهتك. رحلة سعيدة!");

            await Clients.Group(HubGroups.User(clientId))
                .SendAsync(HubEvents.TripStartedForClient, new
                {
                    TripId = tripId,
                    Status = TripStatus.InProgress.ToString(),
                    IsFreeRide = progress.IsFreeRide,
                    DiscountAmount = progress.DiscountAmount,
                    RiderPrice = progress.RiderPrice,
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                });
        }

        private async Task NotifyDriverTripStarted(string driverId, string tripId, TripProgressDTO progress)
        {
            await Clients.Group(HubGroups.Driver(driverId))
                .SendAsync(HubEvents.TripStartedForDriver, new
                {
                    TripId = tripId,
                    Status = TripStatus.InProgress.ToString(),
                    IsFreeRide = progress.IsFreeRide,
                    DiscountAmount = progress.DiscountAmount,
                    RiderPrice = progress.RiderPrice,
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                });
        }
        #endregion

        #region End Trip Events
        private async Task NotifyClientTripEnded(string clientId, string tripId, TripProgressDTO progress)
        {
            await _notificationService.SendNotificationToUserAsync(clientId,
                "انتهت رحلتك", "وصلت إلى وجهتك بأمان. شكرًا لاختيارك V-Go! 🎉");

            await Clients.Group(HubGroups.User(clientId))
                .SendAsync(HubEvents.TripEndedForClient, new
                {
                    TripId = tripId,
                    Status = TripStatus.Completed.ToString(),
                    IsFreeRide = progress.IsFreeRide,
                    DiscountAmount = progress.DiscountAmount,
                    RiderPrice = progress.RiderPrice,
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                });
        }

        private async Task NotifyDriverTripEnded(string driverId, string tripId, TripProgressDTO progress)
        {
            await Clients.Group(HubGroups.Driver(driverId))
                .SendAsync(HubEvents.TripEndedForDriver, new
                {
                    TripId = tripId,
                    Status = TripStatus.Completed.ToString(),
                    IsFreeRide = progress.IsFreeRide,
                    DiscountAmount = progress.DiscountAmount,
                    RiderPrice = progress.RiderPrice,
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                });
        }
        #endregion

        #region Cancelled Trip Events
        private async Task NotifyAdminTripCancelled(string tripId, string userId)
        {
            await Clients.Group(HubGroups.Admin)
                .SendAsync(HubEvents.TripCancelledForAdmin, new
                {
                    TripId = tripId,
                    UserId = userId,
                    Message = "تم إلغاء الرحلة من قبل العميل",
                    Status =TripStatus.Canceled.ToString(),
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                });
        }

        private async Task NotifyClientTripCancelled(string tripId, string userId)
        {
            await Clients.Group(HubGroups.User(userId))
                .SendAsync(HubEvents.TripCancelledForClient, new
                {
                    TripId = tripId,
                    UserId = userId,
                    Message = "تم إلغاء الرحلة من قبلك بنجاح",
                    Status = TripStatus.Canceled.ToString(),
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                });
        }

        private async Task NotifyAvailableDriversTripCancelled(string tripId, string userId, string Gender)
        {
            var availableDrivers = await _driverService.GetAvailableDriversFromCache(
                GenderHelper.Normalize(Gender) ?? GenderHelper.Male);

            if (availableDrivers.IsSuccess && availableDrivers.Data != null)
            {
                var cancellationData = new
                {
                    TripId = tripId,
                    UserId = userId,
                    Message = "تم إلغاء طلب الرحلة من قبل العميل",
                    Status = TripStatus.Canceled.ToString(),
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                };

                foreach (var driver in availableDrivers.Data)
                {
                    await Clients.Group(HubGroups.Driver(driver.DriverId))
                        .SendAsync(HubEvents.TripCancelledByClient, cancellationData);
                }
            }
        }

        private async Task<bool> IsAcceptedTrip(string tripId)
        {
            var trip = await _unitOfWork.Trips.GetByIdAsync(tripId);
            if (trip == null)
                return false;
            // A driver is assigned from Accepted until the ride starts — including
            // Arrived, otherwise a cancel after "arrived" never reaches the captain.
            return trip.Status == TripStatus.Accepted || trip.Status == TripStatus.Arrived;
        }

        private async Task NotifyDriverTripCancelled(string tripId, string userId)
        {
            var userTrip = await _context.UserTrips
                .FirstOrDefaultAsync(ut => ut.TripId == tripId && ut.Role == UserTripRole.Driver);
            if (userTrip == null)
                return;

            await _notificationService.SendNotificationToUserAsync(userTrip.UserId,
                "تم إلغاء الرحلة", "تم إلغاء الرحلة من قِبل العميل.");

            await Clients.Group(HubGroups.Driver(userTrip.UserId))
                .SendAsync(HubEvents.TripCancelledForTripDriver, new
                {
                    TripId = tripId,
                    UserId = userId,
                    Message = "تم إلغاء الرحلة من قِبل العميل",
                    Status = TripStatus.Canceled.ToString(),
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                });
        }
        #endregion

        #region Payment Events
        private async Task NotifyPaymentForDriverAndClient(string userId, string driverId)
        {
            var response = new
            {
                Status = PaymentStatus.Paid.ToString(),
                Message = ".سيتم دفع الرحلة نقدًا"
            };

            await Clients.Group(HubGroups.User(userId))
                .SendAsync(HubEvents.TripPaymentUpdated, response);
            await Clients.Group(HubGroups.Driver(driverId))
                .SendAsync(HubEvents.TripPaymentUpdated, response);
        } 
        #endregion

        #endregion
    }
}
