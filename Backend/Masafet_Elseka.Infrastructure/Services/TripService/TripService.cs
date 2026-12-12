
using Masafet_Elseka.Application.Common.Pagination;
using Masafet_Elseka.Application.DTOs.Driver;
using Masafet_Elseka.Application.DTOs.RateDTOs;
using Masafet_Elseka.Application.DTOs.Rating;
using Masafet_Elseka.Application.DTOs.Trip;
using Masafet_Elseka.Application.ExternalInterfaces.ICachService;
using Masafet_Elseka.Application.Helpers;
using Masafet_Elseka.Application.Interfaces.IDriverService;
using Masafet_Elseka.Application.Interfaces.IPromotionService;
using Masafet_Elseka.Application.Interfaces.IRatingService;
using Masafet_Elseka.Application.Interfaces.ITripService;
using Masafet_Elseka.Application.Interfaces.User;
using Masafet_Elseka.Application.Response;
using Masafet_Elseka.Domain.Entities;
using Masafet_Elseka.Domain.Enums;
using Masafet_Elseka.Domain.Const;
using Masafet_Elseka.Infrastructure.Data;
using Masafet_Elseka.Infrastructure.Services.DispatchSettings;
using Masafet_Elseka.Infrastructure.ExtensionMethods;
using Masafet_Elseka.Infrastructure.Hubs;
using Masafet_Elseka.Infrastructure.UOW;
using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;

namespace Masafet_Elseka.Infrastructure.Services.TripService
{
    public class TripService : ITripService
    {
        private readonly IUnitOfWork _unitOfWork;
        private readonly Context _context;
        private readonly ICacheService _cacheService;
        private readonly IRatingService _ratingService;
        private readonly IDriverService _driverService;
        private readonly IHubContext<TripHub> _tripHubContext;
        private readonly IFareService _fareService;
        private readonly IPromotionService _promotionService;
        private readonly IDispatchSettingsService _dispatch;

        public TripService(IUnitOfWork unitOfWork, Context context, ICacheService cacheService, IRatingService ratingService, IDriverService driverService, IHubContext<TripHub> tripHubContext, IFareService fareService, IPromotionService promotionService, IDispatchSettingsService dispatch)
        {
            _unitOfWork = unitOfWork;
            _context = context;
            _cacheService = cacheService;
            _ratingService = ratingService;
            _driverService = driverService;
            _tripHubContext = tripHubContext;
            _fareService = fareService;
            _promotionService = promotionService;
            _dispatch = dispatch;
        }

        public async Task<Response<TripResponseDTO>> AddTrip(TripRequest request)
        {
            if (request == null)
            {
                return Response<TripResponseDTO>.Failure("الرحلة غير صالحة", 400);
            }

            // The server measures the route itself; the distance the app sends is
            // ignored. Done before the transaction — it may wait on the router.
            var quote = await _fareService.QuoteAsync(request.StartLat, request.StartLng, request.EndLat, request.EndLng);
            if (quote == null)
            {
                return Response<TripResponseDTO>.Failure("لم يتم تحديد سعر الكيلو", 400);
            }

            using var transaction = await _context.Database.BeginTransactionAsync();
            try
            {
                // The best running offer for this rider; the company pays the discount.
                var offer = await _promotionService.ApplyToNewTripAsync(request.UserId, quote.Price);
                var discount = offer?.Discount ?? 0m;
                var isFreeRide = offer != null && discount >= quote.Price;
                var trip = new Trip
                {
                    Price = quote.Price,
                    StartLat = request.StartLat,
                    StartLng = request.StartLng,
                    EndLat = request.EndLat,
                    EndLng = request.EndLng,
                    DistanceInKm = quote.DistanceKm,
                    StartAddress = request.StartAddress,
                    EndAddress= request.EndAddress,
                    CreatedAt = DateTime.Now.ToEgyptTime(),
                    PendingSince = DateTime.Now.ToEgyptTime(),
                    Status = TripStatus.Pending,
                    IsFreeRide = isFreeRide,
                    PromotionId = offer?.PromotionId,
                    DiscountAmount = discount,
                    PaymentMethod = isFreeRide
                        ? "Cash"
                        : string.Equals(request.PaymentMethod, "Visa", StringComparison.OrdinalIgnoreCase)
                            ? "Visa"
                            : "Cash",
                };

                var validate = new TripValidator().Validate(trip);
                if (!validate.IsValid)
                {
                    var errorMessages = string.Join(", ", validate.Errors.Select(e => e.ErrorMessage));
                    return Response<TripResponseDTO>.Failure($"Invalid Data Model: {errorMessages}", 400);
                }

                await _context.Trips.AddAsync(trip);
                await _context.SaveChangesAsync();

                await transaction.CommitAsync();

                var result = new TripResponseDTO
                {
                    Id = trip.Id,
                    Price = trip.Price,
                    StartLat = trip.StartLat,
                    StartLng = trip.StartLng,
                    EndLat = trip.EndLat,
                    EndLng = trip.EndLng,
                    DistanceInKm = trip.DistanceInKm,
                    StartAddress = trip.StartAddress,
                    EndAddress= trip.EndAddress,
                    CreatedAt = trip.CreatedAt,
                    Status = trip.Status,
                    PaymentMethod = trip.PaymentMethod,
                    IsFreeRide = trip.IsFreeRide,
                    DiscountAmount = trip.DiscountAmount,
                    RiderPrice = trip.Price - trip.DiscountAmount,
                    PromotionTitle = offer?.Title
                };

                return Response<TripResponseDTO>.Success(result, "تم إضافة الرحلة بنجاح", 201);
            }
            catch (Exception ex)
            {
                await transaction.RollbackAsync();
                return Response<TripResponseDTO>.Failure(new TripResponseDTO(), "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        public async Task<Response<string>> CancelTrip(string tripId, string userId, string? reason = null)
        {
            using var transaction = await _context.Database.BeginTransactionAsync();
            try
            {
                var trip = await _context.Trips
                    .Include(t => t.UserTrips).ThenInclude(ut=>ut.User)
                    .FirstOrDefaultAsync(t => t.Id == tripId);
                if (trip == null)
                {
                    return Response<string>.Failure("الرحلة غير موجودة", 404);
                }
                var userTrip = trip.UserTrips.FirstOrDefault(ut => ut.UserId == userId && ut.Role == UserTripRole.Client && ut.TripId==tripId);
                if (userTrip == null)
                {
                    return Response<string>.Failure("المستخدم غير مرتبط بهذه الرحلة", 403);
                }
                if (trip.Status == TripStatus.InProgress || trip.Status == TripStatus.Completed)
                {
                    return Response<string>.Failure("لا يمكن إلغاء الرحلة لأنها في حالة جارية أو مكتملة", 400);
                }
                trip.Status = TripStatus.Canceled;
                trip.CancelReason = string.IsNullOrWhiteSpace(reason) ? null : reason.Trim();
                await _context.SaveChangesAsync();
                await transaction.CommitAsync();
                return Response<string>.Success(userTrip.User.Gender, "تم إلغاء الرحلة بنجاح", 200);

            }
            catch(Exception ex)
            {
                await transaction.RollbackAsync();
                return Response<string>.Failure("حدث خطأ أثناء إلغاء الرحلة", "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }

        }
        // Admin force-cancel: cancels any trip that isn't already completed,
        // bypassing the client-ownership check used by the rider-facing CancelTrip.
        public async Task<Response<string>> AdminForceCancel(string tripId, string? reason = null)
        {
            try
            {
                var trip = await _context.Trips
                    .Include(t => t.UserTrips)
                    .FirstOrDefaultAsync(t => t.Id == tripId);
                if (trip == null)
                {
                    return Response<string>.Failure("الرحلة غير موجودة", 404);
                }
                if (trip.Status == TripStatus.Completed)
                {
                    return Response<string>.Failure("لا يمكن إلغاء رحلة مكتملة", 400);
                }
                if (trip.Status == TripStatus.Canceled)
                {
                    return Response<string>.Success("already", "الرحلة ملغاة بالفعل", 200);
                }
                trip.Status = TripStatus.Canceled;
                trip.CancelReason = string.IsNullOrWhiteSpace(reason) ? "ألغيت من قبل الإدارة" : reason.Trim();
                await _context.SaveChangesAsync();

                // Push the cancellation to both apps so the active trip disappears
                // immediately (same events the rider-cancel flow uses).
                var clientId = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Client)?.UserId;
                var driverId = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Driver)?.UserId;
                var payload = new
                {
                    TripId = tripId,
                    UserId = clientId,
                    Message = "تم إلغاء الرحلة من قبل الإدارة",
                    Status = TripStatus.Canceled.ToString(),
                    UpdatedAt = DateTime.Now.ToEgyptTime()
                };
                try
                {
                    if (!string.IsNullOrEmpty(clientId))
                        await _tripHubContext.Clients.Group(HubGroups.User(clientId))
                            .SendAsync(HubEvents.TripCancelledForClient, payload);
                    if (!string.IsNullOrEmpty(driverId))
                        await _tripHubContext.Clients.Group(HubGroups.Driver(driverId))
                            .SendAsync(HubEvents.TripCancelledForTripDriver, payload);
                    await _tripHubContext.Clients.Group(HubGroups.Admin)
                        .SendAsync(HubEvents.TripCancelledForAdmin, payload);
                    // A still-pending trip was offered to captains: drop it from their screens.
                    if (string.IsNullOrEmpty(driverId))
                        await _tripHubContext.Clients.Group(HubGroups.Drivers)
                            .SendAsync(HubEvents.TripCancelledByClient, payload);
                    await UpdateTripStateInCache(tripId, TripStatus.Canceled);
                }
                catch { /* DB cancel already committed; notification best-effort */ }

                return Response<string>.Success("cancelled", "تم إلغاء الرحلة بنجاح", 200);
            }
            catch (Exception ex)
            {
                return Response<string>.Failure("حدث خطأ أثناء إلغاء الرحلة", 500);
            }
        }

        public async Task<Response<PaginationPagedResponse<TripDetailsDTO>>> GetAll( PaginationRequest pagination,TripStatus? status = null, CancellationToken ct = default)
        {
            try
            {
                var tripsQuery = _context.Trips
                    .Include(t => t.UserTrips)
                        .ThenInclude(ut => ut.User)
                    .AsQueryable();

                if (status.HasValue)
                    tripsQuery = tripsQuery.Where(t => t.Status == status.Value);

                tripsQuery = tripsQuery.OrderByDescending(t => t.CreatedAt);

                var totalCount = await tripsQuery.CountAsync(ct);

                var trips = await tripsQuery
                    .Skip((pagination.PageNumber - 1) * pagination.PageSize)
                    .Take(pagination.PageSize)
                    .ToListAsync(ct);
                var rates = await _ratingService.GetAverageRatesFor(
                    trips.SelectMany(t => t.UserTrips).Select(ut => ut.UserId));
                var tripDtos = trips.Select(trip =>
                {
                    var passengerTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Client);
                    var driverTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Driver);

                    return new TripDetailsDTO
                    {
                        TripId = trip.Id,
                        Price = trip.Price,
                        From = new LocationDTO { Lat = trip.StartLat, Lng = trip.StartLng, Address = trip.StartAddress },
                        To = new LocationDTO { Lat = trip.EndLat, Lng = trip.EndLng, Address = trip.EndAddress },
                        CreatedAt = trip.CreatedAt,
                        StartTime = trip.StartTime,
                        EndTime = trip.EndTime,
                        CancelReason = trip.CancelReason,
                        UserId = passengerTrip?.User.Id,
                        UserName = passengerTrip?.User.FullName,
                        UserPhone = passengerTrip?.User.PhoneNumber,
                        UserProfileImage = passengerTrip?.User.ProfilePicture,
                        Userrating = passengerTrip != null ? rates.GetValueOrDefault(passengerTrip.UserId) : 0,
                        DriverId = driverTrip != null ? driverTrip.User.Id : null,
                        DriverName = driverTrip != null ? driverTrip.User.FullName : "لم يتم تحديد سائق حتى الان",
                        DriverPhone = driverTrip?.User?.PhoneNumber ?? "",
                        DriverProfileImage = driverTrip?.User.ProfilePicture,
                        DriverRating = driverTrip != null ? rates.GetValueOrDefault(driverTrip.UserId) : 0,
                        Status = trip.Status.ToString(),
                        DistanceKm = trip.DistanceInKm,
                        PaymentMethod = trip.PaymentMethod,
                        IsFreeRide = trip.IsFreeRide,
                        DiscountAmount = trip.DiscountAmount,
                        RiderPrice = trip.Price - trip.DiscountAmount,
                    };
                }).ToList();

                var pagedResponse = new PaginationPagedResponse<TripDetailsDTO>(
                    tripDtos,
                    totalCount,
                    pagination.PageNumber,
                    pagination.PageSize
                );
                if (!tripDtos.Any())
                {
                    pagedResponse.Data= new List<TripDetailsDTO>();
                    return Response<PaginationPagedResponse<TripDetailsDTO>>.Success(pagedResponse, "لا توجد رحلات متاحة", 200);
                }

                return Response<PaginationPagedResponse<TripDetailsDTO>>.Success(pagedResponse, "تم استرجاع الرحلات بنجاح", 200);
            }
            catch (Exception ex)
            {
                return Response<PaginationPagedResponse<TripDetailsDTO>>.Failure(null, $"حدث خطأ", 500);
            }
        }
        public async Task<Response<TripDetailsDTO>> GetCurrentTrip(string userId, UserTripRole role)
        {
            try
            {
                IQueryable<Trip> query = _context.Trips
                    .Include(t => t.UserTrips)
                        .ThenInclude(ut => ut.User).ThenInclude(u => u.Scooter)
                        .Include(t => t.UserRates)
                        .Include(t => t.Payment);

                if (role == UserTripRole.Client)
                {
                    // A just-finished trip the rider hasn't rated yet still counts as
                    // "current": a rider who missed the live TripEnded event (dead
                    // socket, app backgrounded) recovers straight to the payment /
                    // rating screen instead of being stuck on "captain on the way".
                    var recentlyEnded = DateTime.Now.ToEgyptTime().AddHours(-1);
                    query = query.Where(t =>
                        (t.Status == TripStatus.Pending ||
                         t.Status == TripStatus.Accepted ||
                         t.Status == TripStatus.InProgress ||
                         t.Status == TripStatus.Arrived ||
                         (t.Status == TripStatus.Completed &&
                          t.EndTime >= recentlyEnded &&
                          !t.UserRates.Any(r => r.FromUserId == userId) &&
                          // Captain reported "client refused to pay" — settled.
                          !t.Payment.Any(p => p.FailureReason == Payment.ClientRefusedReason))) &&
                        t.UserTrips.Any(ut => ut.UserId == userId && ut.Role == UserTripRole.Client));
                }
                else if (role == UserTripRole.Driver)
                {
                    query = query.Where(t =>
                        (t.Status == TripStatus.Accepted ||
                         t.Status == TripStatus.InProgress ||
                         t.Status == TripStatus.Arrived) &&
                        t.UserTrips.Any(ut => ut.UserId == userId && ut.Role == UserTripRole.Driver));
                }

                // Newest first — an unrated completed trip must never shadow a newer
                // active one.
                var trip = await query.OrderByDescending(t => t.CreatedAt).FirstOrDefaultAsync();

                if (trip == null)
                {
                    return Response<TripDetailsDTO>.Failure(null, "لا توجد رحلة حالية", 404);
                }

                var passengerTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Client);
                var driverTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Driver);

                var tripDto = new TripDetailsDTO
                {
                    TripId = trip.Id,
                    Price = trip.Price,
                    From = new LocationDTO { Lat = trip.StartLat, Lng = trip.StartLng, Address = trip.StartAddress },
                    To = new LocationDTO { Lat = trip.EndLat, Lng = trip.EndLng, Address = trip.EndAddress },
                    CreatedAt = trip.CreatedAt,
                    StartTime = trip.StartTime,
                    EndTime = trip.EndTime,
                    CancelReason = trip.CancelReason,
                    IsPaid = trip.IsFreeRide || trip.Payment.Any(p => p.Status == PaymentStatus.Paid || p.Status == PaymentStatus.Captured),
                    PaymentMethod = trip.PaymentMethod,
                    IsFreeRide = trip.IsFreeRide,
                    DiscountAmount = trip.DiscountAmount,
                    RiderPrice = trip.Price - trip.DiscountAmount,

                    UserId = passengerTrip?.User?.Id,
                    UserName = passengerTrip?.User?.FullName,
                    UserProfileImage = passengerTrip?.User?.ProfilePicture,
                    UserPhone = passengerTrip?.User?.PhoneNumber,
                    Userrating = passengerTrip != null ? await _ratingService.GetAverageRate(passengerTrip.UserId) : 0,

                    DriverId = driverTrip?.User?.Id ?? string.Empty,
                    DriverName = driverTrip?.User?.FullName ?? "لم يتم تحديد سائق حتى الان",
                    DriverPhone = driverTrip?.User?.PhoneNumber ?? "",
                    DriverProfileImage = driverTrip?.User?.ProfilePicture,
                    DriverRating = driverTrip != null ? await _ratingService.GetAverageRate(driverTrip.UserId): 0,
                    ScooterType = driverTrip?.User?.Scooter?.Type.ToString(),
                    ScooterLicense = driverTrip?.User?.Scooter?.License ?? "",

                    Status = trip.Status.ToString(),
                    DistanceKm = trip.DistanceInKm,
                };


                return Response<TripDetailsDTO>.Success(tripDto, "تم استرجاع الرحلة الحالية بنجاح", 200);
            }
            catch (Exception ex)
            {
                return Response<TripDetailsDTO>.Failure(null, "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        public async Task<OutstandingDebtDTO?> GetOutstandingDebt(string userId)
        {
            return await _context.Trips
                .Where(t => t.Status == TripStatus.Completed &&
                    t.UserTrips.Any(ut => ut.UserId == userId && ut.Role == UserTripRole.Client) &&
                    !t.IsFreeRide &&
                    t.Payment.Any(p => p.FailureReason == Payment.ClientRefusedReason) &&
                    !t.Payment.Any(p => p.Status == PaymentStatus.Paid || p.Status == PaymentStatus.Captured))
                .OrderBy(t => t.EndTime)
                .Select(t => new OutstandingDebtDTO { TripId = t.Id, Amount = t.Price, EndTime = t.EndTime })
                .FirstOrDefaultAsync();
        }

        public async Task<Response<List<TripDetailsDTO>>> GetCurrentTrips(string userId)
        {
            try
            {
                IQueryable<Trip> query = _context.Trips
                    .Include(t => t.UserTrips)
                        .ThenInclude(ut => ut.User).ThenInclude(u => u.Scooter)
                        .Include(t => t.UserRates)
                        .Where(t=>
                            (t.Status == TripStatus.Pending ||
                             t.Status == TripStatus.Accepted ||
                             t.Status == TripStatus.InProgress ||
                             t.Status == TripStatus.Arrived) &&
                            t.UserTrips.Any(ut => ut.UserId == userId && ut.Role==UserTripRole.Client));
                if (query == null)
                {
                    return Response<List<TripDetailsDTO>>.Failure(new List<TripDetailsDTO>(), "لا توجد رحلات حالية", 404);
                }

                var trips = await query.ToListAsync();
                if(trips.Count == 0)
                {
                    return Response<List<TripDetailsDTO>>.Success(new List<TripDetailsDTO>(), "لا توجد رحلات حالية", 200);
                }

                var rates = await _ratingService.GetAverageRatesFor(
                    trips.SelectMany(t => t.UserTrips).Select(ut => ut.UserId));
                var tripDtos = trips.Select(trip =>
                {
                    var passengerTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Client);
                    var driverTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Driver);
                    return new TripDetailsDTO
                    {
                        TripId = trip.Id,
                        Price = trip.Price,
                        From = new LocationDTO { Lat = trip.StartLat, Lng = trip.StartLng, Address = trip.StartAddress },
                        To = new LocationDTO { Lat = trip.EndLat, Lng = trip.EndLng, Address = trip.EndAddress },
                        CreatedAt = trip.CreatedAt,
                        StartTime = trip.StartTime,
                        EndTime = trip.EndTime,
                        CancelReason = trip.CancelReason,
                        UserId = passengerTrip?.User?.Id,
                        UserName = passengerTrip?.User?.FullName,
                        UserProfileImage = passengerTrip?.User?.ProfilePicture,
                        UserPhone = passengerTrip?.User?.PhoneNumber,
                        Userrating = passengerTrip != null ? rates.GetValueOrDefault(passengerTrip.UserId) : 0,
                        DriverId = driverTrip?.User?.Id ?? string.Empty,
                        DriverName = driverTrip?.User?.FullName ?? "لم يتم تحديد سائق حتى الان",
                        DriverPhone = driverTrip?.User?.PhoneNumber ?? "",
                        DriverProfileImage = driverTrip?.User?.ProfilePicture,
                        DriverRating = driverTrip != null ? rates.GetValueOrDefault(driverTrip.UserId) : 0,
                        ScooterType = driverTrip?.User?.Scooter?.Type.ToString(),
                        ScooterLicense = driverTrip?.User?.Scooter?.License ?? "",
                        Status = trip.Status.ToString(),
                        DistanceKm = trip.DistanceInKm,
                        PaymentMethod = trip.PaymentMethod,
                        IsFreeRide = trip.IsFreeRide,
                        DiscountAmount = trip.DiscountAmount,
                        RiderPrice = trip.Price - trip.DiscountAmount,
                    };
                }).ToList();
                return Response<List<TripDetailsDTO>>.Success(tripDtos, "تم استرجاع الرحلات الحالية بنجاح", 200);
            }
            catch (Exception ex)
            {
                return Response<List<TripDetailsDTO>>.Failure(new List<TripDetailsDTO>(), "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        public async Task<Response<TripProgressDTO>> StartTrip(string tripId)
        {
            using var transaction = await _context.Database.BeginTransactionAsync();
            try
            {
                var trip = await _unitOfWork.Trips
                    .GetByExpressionAsync(t => t.Id == tripId && t.Status == TripStatus.Arrived);

                var clientId = await _context.UserTrips
                    .Where(ut => ut.TripId == tripId && ut.Role == UserTripRole.Client)
                    .Select(ut => ut.UserId)
                    .FirstOrDefaultAsync();
                var driverId = await _context.UserTrips
                  .Where(ut => ut.TripId == tripId && ut.Role == UserTripRole.Driver)
                  .Select(ut => ut.UserId)
                  .FirstOrDefaultAsync();


                if (trip == null)
                {
                    return Response<TripProgressDTO>.Failure("الرحلة غير موجودة أو ليست في حالة معلقة", 404);
                }
                if (trip.Status == TripStatus.InProgress)
                {
                    return Response<TripProgressDTO>.Failure("الرحلة قد بدأت بالفعل", 400);
                }
                trip.Status = TripStatus.InProgress;
                trip.StartTime = DateTime.Now.ToEgyptTime();
                await _context.SaveChangesAsync();
                await transaction.CommitAsync();
                return Response<TripProgressDTO>.Success(new TripProgressDTO { CLientId= clientId! , DriverId=driverId!, PaymentMethod = trip.PaymentMethod, IsFreeRide = trip.IsFreeRide, DiscountAmount = trip.DiscountAmount, RiderPrice = trip.Price - trip.DiscountAmount }, "تم بدء الرحلة بنجاح", 200);
            }
            catch (Exception ex)
            {
                await transaction.RollbackAsync();
                return Response<TripProgressDTO>.Failure( $"حدث خطأ أثناء بدء هذه الرحلة", 500);
            }
        }

        public async Task<Response<TripProgressDTO>> ArrivedToTrip(string tripId)
        {
            using var transaction = await _context.Database.BeginTransactionAsync();
            try
            {
                var trip = await _unitOfWork.Trips
                         .GetByExpressionAsync(t => t.Id == tripId && t.Status == TripStatus.Accepted);
                if (trip == null) {
                    return Response<TripProgressDTO>.Failure("الرحلة غير موجودة أو ليست في حالة جارية", 404);
                }
                var usertrip = await _unitOfWork.UserTrips.GetByExpressionAsync(ut => ut.TripId == tripId);

                var Client = await _unitOfWork.UserTrips.GetByExpressionAsync(ut => ut.TripId == tripId && ut.Role == UserTripRole.Client);
                var Driver = await _unitOfWork.UserTrips.GetByExpressionAsync(ut => ut.TripId == tripId && ut.Role == UserTripRole.Driver);
                if (usertrip == null) {
                    return Response<TripProgressDTO>.Failure("لم يتم العثور على سجل موجود لهذه الرحلة حتى الان", 404);
                }
                if (Client == null)
                {
                    return Response<TripProgressDTO>.Failure("لم يتم اسناد هذه الرحلة لهذا المستخدم", 404);
                }
                if (Driver == null)
                {
                    return Response<TripProgressDTO>.Failure("لم يتم اسناد هذه الرحلة لهذا السواق", 404);
                }
               
                trip.Status = TripStatus.Arrived;
                await _unitOfWork.SaveAsync();
                await transaction.CommitAsync();
               
                return Response<TripProgressDTO>.Success(new TripProgressDTO { CLientId = Client.UserId!, DriverId = Driver.UserId!, PaymentMethod = trip.PaymentMethod, IsFreeRide = trip.IsFreeRide, DiscountAmount = trip.DiscountAmount, RiderPrice = trip.Price - trip.DiscountAmount }, "تم الوصول الى الرحلة بنجاح", 200);

            }
            catch (Exception ex)
            { 
                await transaction.RollbackAsync();
                return Response<TripProgressDTO>.Failure($"حدث خطأ أثناء بدء هذه الرحلة", 500);
            }
        }
        public async Task<Response<TripProgressDTO>> EndTrip(string tripId)
        {
            using var transaction = await _context.Database.BeginTransactionAsync();
            try
            {
                var trip = await _context.Trips.Include(t => t.Payment)
                    .FirstOrDefaultAsync(t => t.Id == tripId && (t.Status == TripStatus.InProgress || t.Status == TripStatus.Pending));

                var clientId = await _context.UserTrips
                 .Where(ut => ut.TripId == tripId && ut.Role == UserTripRole.Client)
                 .Select(ut => ut.UserId)
                 .FirstOrDefaultAsync();
                var driver = await _context.UserTrips
                    .Include(u=>u.User)
                  .Where(ut => ut.TripId == tripId && ut.Role == UserTripRole.Driver)
                  //.Select(ut => ut.UserId)
                  .FirstOrDefaultAsync();

                if (trip == null)
                {
                    return Response<TripProgressDTO>.Failure("الرحلة غير موجودة أو ليست في حالة جارية", 404);
                }
                //if (!trip.Payment.Any(p => p.Status == PaymentStatus.Paid)) // handle if client not paid yet and try to end the trip
                //{
                //    return Response<TripProgressDTO>.Failure("يرجى دفع ثمن الرحلة حتى يتم الانهاء", 400);
                //}
                if (trip.Status == TripStatus.Completed)
                {
                    return Response<TripProgressDTO>.Failure("الرحلة قد انتهت بالفعل", 400);
                }
                trip.Status = TripStatus.Completed;
                trip.EndTime = DateTime.Now.ToEgyptTime();
                driver!.User.IsAvailable = true;
                await _driverService.UpdateLocation(driver.UserId, trip.EndLat, trip.EndLng);
                await _driverService.SetDriverStatusToCache(new DriverStatusDTO
                {
                    DriverId = driver.UserId!,
                    IsAvailable = true,
                    Latitude = trip.EndLat,
                    Longitude = trip.EndLng,
                    DriverName = driver.User.FullName,
                    ProfilePhoto = driver.User.ProfilePicture ?? "",
                });
                await _context.SaveChangesAsync();
                await transaction.CommitAsync();
                return Response<TripProgressDTO>.Success(new TripProgressDTO { CLientId = clientId!, DriverId = driver.Id!, PaymentMethod = trip.PaymentMethod, IsFreeRide = trip.IsFreeRide, DiscountAmount = trip.DiscountAmount, RiderPrice = trip.Price - trip.DiscountAmount }, "تم إنهاء الرحلة بنجاح", 200);
            }
            catch (Exception ex)
            {
                await transaction.RollbackAsync();
                return Response<TripProgressDTO>.Failure( $"حدث خطأ أثناء إنهاء هذه الرحلة", 500);
            }
        }
        public async Task<Response<List<TripDetailsDTO>>> GetPendingTrips(string? forDriverId = null, double? lat = null, double? lng = null)
        {
            try
            {
                var trips = await _context.Trips
                    .Include(ut => ut.UserTrips)
                        .ThenInclude(us => us.User)
                        .Where(t => t.Status ==TripStatus.Pending)
                    .ToListAsync();

                // A captain only sees trips of riders of his own gender (legacy/unknown = Male).
                if (!string.IsNullOrEmpty(forDriverId))
                {
                    var driverGender = await _context.Users.AsNoTracking()
                        .Where(u => u.Id == forDriverId).Select(u => u.Gender).FirstOrDefaultAsync();
                    trips = trips.Where(t => GenderHelper.IsCompatible(
                        t.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Client)?.User?.Gender,
                        driverGender)).ToList();

                    // Radius: only trips whose pickup is near the captain. A real position sent
                    // by the app wins (and refreshes the cache); else the cached GPS; none => empty.
                    var cached = _driverService.GetCachedDriverStatus(forDriverId);
                    var here = DispatchRadiusRule.Resolve(lat, lng, cached?.Latitude, cached?.Longitude);
                    if (here == null)
                    {
                        trips = new List<Trip>();
                    }
                    else
                    {
                        if (DispatchRadiusRule.IsRealLocation(lat, lng))
                            _driverService.UpdateCachedLocation(forDriverId, lat!.Value, lng!.Value);
                        var radiusKm = await _dispatch.GetRadiusKmAsync();
                        trips = trips.Where(t => DispatchRadiusRule.IsWithinOfferRadius(
                            DispatchRadiusRule.DistanceKm(t.StartLat, t.StartLng, here.Value.Lat, here.Value.Lng), radiusKm)).ToList();
                    }
                }

                var rates = await _ratingService.GetAverageRatesFor(
                    trips.SelectMany(t => t.UserTrips).Select(ut => ut.UserId));
                var tripDtos = trips.Select(trip =>
                {
                    var passengerTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Client);
                    var driverTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Driver);

                    return new TripDetailsDTO
                    {
                        TripId = trip.Id,
                        Price = trip.Price,
                        From = new LocationDTO { Lat = trip.StartLat, Lng = trip.StartLng, Address = trip.StartAddress },
                        To = new LocationDTO { Lat = trip.EndLat, Lng = trip.EndLng, Address = trip.EndAddress },
                        CreatedAt = trip.CreatedAt,
                        StartTime = trip.StartTime,
                        EndTime = trip.EndTime,
                        CancelReason = trip.CancelReason,
                        UserId = passengerTrip?.User.Id,
                        UserName = passengerTrip?.User.FullName,
                        UserPhone = passengerTrip?.User.PhoneNumber,
                        DriverId = driverTrip != null ? driverTrip.User.Id : "لم يتم تحديد سائق حتى الان",
                        DriverName = driverTrip != null ? driverTrip.User.FullName : "لم يتم تحديد سائق حتى الان",
                        DriverPhone = driverTrip?.User?.PhoneNumber ?? "",
                        UserProfileImage = passengerTrip?.User?.ProfilePicture,
                        DriverProfileImage = driverTrip?.User?.ProfilePicture,
                        Status = trip.Status.ToString(),
                        DistanceKm = trip.DistanceInKm,
                        PaymentMethod = trip.PaymentMethod,
                        IsFreeRide = trip.IsFreeRide,
                        DiscountAmount = trip.DiscountAmount,
                        RiderPrice = trip.Price - trip.DiscountAmount,
                        DriverRating= driverTrip != null ? rates.GetValueOrDefault(driverTrip.UserId) : 0,
                        Userrating= passengerTrip != null ? rates.GetValueOrDefault(passengerTrip.UserId) : 0,
                    };
                }).ToList();
                if (!tripDtos.Any())
                {
                    return Response<List<TripDetailsDTO>>.Success(new List<TripDetailsDTO>(), "لا توجد رحلات متاحة", 200);
                }

                return Response<List<TripDetailsDTO>>.Success(tripDtos, "تم استرجاع الرحلات بنجاح", 200);
            }
            catch (Exception ex)
            {
                return Response<List<TripDetailsDTO>>.Failure(new List<TripDetailsDTO>(), "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        public async Task<Response<TripDetailsDTO>> GetById(string tripId)
        {
            try
            {
                var trip = await _context.Trips
                    .Include(ut => ut.UserTrips)
                        .ThenInclude(us => us.User)
                    .FirstOrDefaultAsync(t => t.Id == tripId);
                if (trip == null)
                {
                    return Response<TripDetailsDTO>.Failure(new TripDetailsDTO(), "الرحلة غير موجودة", 404);
                }
                var passengerTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Client);
                var driverTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Driver);
                var tripDto = new TripDetailsDTO
                {
                    TripId = trip.Id,
                    Price = trip.Price,
                    From = new LocationDTO { Lat = trip.StartLat, Lng = trip.StartLng, Address = trip.StartAddress },
                    To = new LocationDTO { Lat = trip.EndLat, Lng = trip.EndLng, Address = trip.EndAddress },
                    CreatedAt = trip.CreatedAt,
                    StartTime = trip.StartTime,
                    EndTime = trip.EndTime,
                    CancelReason = trip.CancelReason,
                    UserId = passengerTrip?.User.Id,
                    UserName = passengerTrip?.User.FullName,
                    UserPhone = passengerTrip?.User.PhoneNumber,
                    DriverId = driverTrip != null ? driverTrip.User.Id : "لم يتم تحديد سائق حتى الان",
                    DriverName = driverTrip != null ? driverTrip.User.FullName : "لم يتم تحديد سائق حتى الان",
                    DriverPhone = driverTrip?.User?.PhoneNumber ?? "",
                    UserProfileImage = passengerTrip?.User?.ProfilePicture,
                    DriverProfileImage = driverTrip?.User?.ProfilePicture,
                    DriverLat = driverTrip?.User.Latitude,
                    DriverLng = driverTrip?.User.Longitude,
                    Status = trip.Status.ToString(),
                    DistanceKm = trip.DistanceInKm,
                    PaymentMethod = trip.PaymentMethod,
                    IsFreeRide = trip.IsFreeRide,
                    DiscountAmount = trip.DiscountAmount,
                    RiderPrice = trip.Price - trip.DiscountAmount,
                    Ratings = await _ratingService.GetCurrentUserTripRates()
                };
                return Response<TripDetailsDTO>.Success(tripDto, "تم استرجاع الرحلة بنجاح", 200);
            }
            catch (Exception ex)
            {
                return Response<TripDetailsDTO>.Failure(new TripDetailsDTO(), "حدث خطأ غير متوقع، يرجى المحاولة لاحقًا", 500);
            }
        }

        // Lightweight projection used to relay live driver location: returns the
        // client id of the driver's active trip (Accepted/Arrived/InProgress).
        public async Task<string> GetActiveTripClientIdAsync(string driverId)
        {
            try
            {
                var clientId = await _context.Trips
                    .Where(t =>
                        (t.Status == TripStatus.Accepted ||
                         t.Status == TripStatus.Arrived ||
                         t.Status == TripStatus.InProgress) &&
                        t.UserTrips.Any(ut => ut.UserId == driverId && ut.Role == UserTripRole.Driver))
                    .OrderByDescending(t => t.CreatedAt)
                    .Select(t => t.UserTrips
                        .Where(ut => ut.Role == UserTripRole.Client)
                        .Select(ut => ut.UserId)
                        .FirstOrDefault())
                    .FirstOrDefaultAsync();
                return clientId ?? string.Empty;
            }
            catch
            {
                return string.Empty;
            }
        }

        public async Task<string> GetPickupTripDriverIdAsync(string clientId)
        {
            try
            {
                var driverId = await _context.Trips
                    .Where(t =>
                        (t.Status == TripStatus.Accepted ||
                         t.Status == TripStatus.Arrived) &&
                        t.UserTrips.Any(ut => ut.UserId == clientId && ut.Role == UserTripRole.Client))
                    .OrderByDescending(t => t.CreatedAt)
                    .Select(t => t.UserTrips
                        .Where(ut => ut.Role == UserTripRole.Driver)
                        .Select(ut => ut.UserId)
                        .FirstOrDefault())
                    .FirstOrDefaultAsync();
                return driverId ?? string.Empty;
            }
            catch
            {
                return string.Empty;
            }
        }

        public async Task<Response<PaginationPagedResponse<TripDetailsDTO>>> GetByUserId( string userId,PaginationRequest pagination,CancellationToken ct = default)
        {
            try
            {
                var userTripsQuery = _context.UserTrips
                    .Include(ut => ut.Trip)
                        .ThenInclude(t => t.UserTrips)
                            .ThenInclude(ut => ut.User)
                    .Include(ut => ut.Trip)
                        .ThenInclude(t => t.Payment)
                    .Include(ut => ut.Trip)
                        .ThenInclude(t => t.UserRates)
                    .Where(ut => ut.UserId == userId)
                    .AsQueryable();

                // ترتيب حسب تاريخ إنشاء الرحلة تنازلياً (زي GetAll)
                userTripsQuery = userTripsQuery
                    .OrderByDescending(ut => ut.Trip.CreatedAt);

                var totalCount = await userTripsQuery.CountAsync(ct);

                var userTrips = await userTripsQuery
                    .Skip((pagination.PageNumber - 1) * pagination.PageSize)
                    .Take(pagination.PageSize)
                    .ToListAsync(ct);

                var rates = await _ratingService.GetAverageRatesFor(
                    userTrips.SelectMany(ut => ut.Trip.UserTrips).Select(x => x.UserId));
                var tripDtos = userTrips.Select(ut =>
                {
                    var trip = ut.Trip;

                    var passengerTrip = trip.UserTrips.FirstOrDefault(tut => tut.Role == UserTripRole.Client);
                    var driverTrip = trip.UserTrips.FirstOrDefault(tut => tut.Role == UserTripRole.Driver);

                    return new TripDetailsDTO
                    {
                        TripId = trip.Id,
                        Price = trip.Price,
                        From = new LocationDTO { Lat = trip.StartLat, Lng = trip.StartLng, Address = trip.StartAddress },
                        To = new LocationDTO { Lat = trip.EndLat, Lng = trip.EndLng, Address = trip.EndAddress },
                        CreatedAt = trip.CreatedAt,
                        StartTime = trip.StartTime,
                        EndTime = trip.EndTime,
                        CancelReason = trip.CancelReason,
                        UserId = passengerTrip?.User.Id,
                        UserName = passengerTrip?.User.FullName,
                        UserPhone = passengerTrip?.User.PhoneNumber,
                        Userrating = passengerTrip != null ? rates.GetValueOrDefault(passengerTrip.UserId) : 0,
                        DriverId = driverTrip != null ? driverTrip.User.Id : "لم يتم تحديد سائق حتى الان",
                        DriverName = driverTrip != null ? driverTrip.User.FullName : "لم يتم تحديد سائق حتى الان",
                        DriverPhone = driverTrip?.User?.PhoneNumber ?? "",
                        UserProfileImage = passengerTrip?.User?.ProfilePicture,
                        DriverProfileImage = driverTrip?.User?.ProfilePicture,
                        DriverRating = driverTrip != null ? rates.GetValueOrDefault(driverTrip.UserId) : 0,
                        Status = trip.Status.ToString(),
                        DistanceKm = trip.DistanceInKm,
                        PaymentMethod = trip.PaymentMethod,
                        IsFreeRide = trip.IsFreeRide,
                        DiscountAmount = trip.DiscountAmount,
                        RiderPrice = trip.Price - trip.DiscountAmount,
                        // Was never set → every trip showed "awaiting payment" in
                        // the captain's earnings regardless of actual status.
                        IsPaid = trip.IsFreeRide || trip.Payment.Any(p => p.Status == PaymentStatus.Paid || p.Status == PaymentStatus.Captured),
                        IsRatedByMe = trip.UserRates.Any(r => r.FromUserId == userId),
                    };
                }).ToList();

                var pagedResponse = new PaginationPagedResponse<TripDetailsDTO>(
                    tripDtos,
                    totalCount,
                    pagination.PageNumber,
                    pagination.PageSize
                );

                if (!tripDtos.Any())
                {
                    pagedResponse.Data = new List<TripDetailsDTO>();
                    return Response<PaginationPagedResponse<TripDetailsDTO>>.Success(pagedResponse, "لا توجد رحلات لهذا المستخدم", 200);
                }

                return Response<PaginationPagedResponse<TripDetailsDTO>>.Success(pagedResponse, "تم جلب الرحلات بنجاح", 200);
            }
            catch (Exception ex)
            {
                return Response<PaginationPagedResponse<TripDetailsDTO>>.Failure(null, $"حدث خطأ", 500);
            }
        }

        public async Task<int> GetTripCountForUser(string userId)
        {
            if (userId == null) { return 0; }
            var tripsCount = await _context.UserTrips
                .Include(ut=>ut.Trip)
                .Where(us => us.UserId == userId && us.Trip.Status==TripStatus.Completed)
                .ToListAsync();
            
                return tripsCount.Count;     
        }

        public async Task SetTripToCache(TripResponseDTO trip)
        {
            if (trip == null || string.IsNullOrWhiteSpace(trip.Id))
                return;

            var cacheKey = $"Trip_{trip.Id}";

            _cacheService.SetData(cacheKey, trip);
            await _cacheService.SetKeyToList("TripsKeys", cacheKey);
        }

        public async Task UpdateTripStateInCache(string tripId, TripStatus newStatus)
        {
            if (string.IsNullOrWhiteSpace(tripId))
                return;

            var cacheKey = $"Trip_{tripId}";

          
            var trip = _cacheService.GetData<TripResponseDTO>(cacheKey);

            if (trip == null)
                return;

            trip.Status = newStatus;

            _cacheService.SetData(cacheKey, trip);

            await _cacheService.SetKeyToList("TripsKeys", cacheKey);
        }

        public async Task<List<TripResponseDTO>> GetAllTripsFromCache()
        {
            var keys = _cacheService.GetData<HashSet<string>>("TripsKeys");

            var trips = new List<TripResponseDTO>();

            if (keys == null || keys.Count == 0)
                return trips;

            foreach (var key in keys)
            {
                var trip = _cacheService.GetData<TripResponseDTO>(key);
                if (trip != null)
                    trips.Add(trip);
            }

            return trips;
        }

        public async Task<Response<PaginationPagedResponse<DashboardTripDTO>>> GetAllForDashboard(PaginationRequest pagination, TripStatus? status = null, CancellationToken ct = default)
        {
            try
            {
                var tripsQuery = _context.Trips
                    .Include(t => t.UserTrips)
                        .ThenInclude(ut => ut.User)
                    .AsQueryable();

                if (status.HasValue)
                    tripsQuery = tripsQuery.Where(t => t.Status == status.Value);

                tripsQuery = tripsQuery.OrderByDescending(t => t.CreatedAt);

                var totalCount = await tripsQuery.CountAsync(ct);

                var trips = await tripsQuery
                    .Skip((pagination.PageNumber - 1) * pagination.PageSize)
                    .Take(pagination.PageSize)
                    .ToListAsync(ct);

                // Batch-load average ratings for every user on this page in ONE query.
                // Previously each row called GetAverageRate(...).Result twice (client + driver),
                // producing ~2*PageSize blocking queries (the dashboard N+1).
                var userIds = trips
                    .SelectMany(t => t.UserTrips)
                    .Select(ut => ut.UserId)
                    .Distinct()
                    .ToList();

                var avgRates = await _context.Rates.AsNoTracking()
                    .Where(r => userIds.Contains(r.ToUserId))
                    .GroupBy(r => r.ToUserId)
                    .Select(g => new { UserId = g.Key, Avg = g.Average(x => (double)x.Score) })
                    .ToDictionaryAsync(x => x.UserId, x => x.Avg, ct);

                decimal RateFor(string? uid) =>
                    uid != null && avgRates.TryGetValue(uid, out var avg)
                        ? (decimal)Math.Round(avg, 1)
                        : 0;

                var tripDtos = trips.Select(trip =>
                {
                    var passengerTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Client);
                    var driverTrip = trip.UserTrips.FirstOrDefault(ut => ut.Role == UserTripRole.Driver);

                    return new DashboardTripDTO
                    {
                        TripId = trip.Id,
                        Price = trip.Price,
                        From = trip.StartAddress!,
                        To = trip.EndAddress!,
                        FromLat = trip.StartLat,
                        FromLng = trip.StartLng,
                        ToLat = trip.EndLat,
                        ToLng = trip.EndLng,
                        CreatedAt = trip.CreatedAt,
                        ClientName = passengerTrip?.User.FullName!,
                        ClientRate = RateFor(passengerTrip?.UserId),
                        DriverName = driverTrip != null ? driverTrip.User.FullName : "لم يتم تحديد سائق حتى الان",
                        DriverRate = RateFor(driverTrip?.UserId),
                        DriverId = driverTrip?.User.Id,
                        DriverLat = driverTrip?.User.Latitude,
                        DriverLng = driverTrip?.User.Longitude,
                        Status = trip.Status.ToString(),
                        DistanceKm = trip.DistanceInKm,
                        PaymentMethod = trip.PaymentMethod,
                        IsFreeRide = trip.IsFreeRide,
                        DiscountAmount = trip.DiscountAmount,
                        RiderPrice = trip.Price - trip.DiscountAmount,
                    };
                }).ToList();

                var pagedResponse = new PaginationPagedResponse<DashboardTripDTO>(
                    tripDtos,
                    totalCount,
                    pagination.PageNumber,
                    pagination.PageSize
                );
                pagedResponse.Statistics = new Dictionary<string, int>
                {
                    {"TotalTrips", await _context.Trips.CountAsync() },
                    { "PendingTrips", await _context.Trips.CountAsync(t => t.Status == TripStatus.Pending) },
                    { "InProgressTrips", await _context.Trips.CountAsync(t => t.Status == TripStatus.InProgress) },
                    { "CompletedTrips", await _context.Trips.CountAsync(t => t.Status == TripStatus.Completed) },
                    { "CanceledTrips", await _context.Trips.CountAsync(t => t.Status == TripStatus.Canceled)   }
                };

                if (!tripDtos.Any())
                {
                    pagedResponse.Data = new List<DashboardTripDTO>();
                    return Response<PaginationPagedResponse<DashboardTripDTO>>.Success(pagedResponse, "لا توجد رحلات متاحة", 200);
                }

                return Response<PaginationPagedResponse<DashboardTripDTO>>.Success(pagedResponse, "تم استرجاع الرحلات بنجاح", 200);
            }
            catch (Exception ex)
            {
                return Response<PaginationPagedResponse<DashboardTripDTO>>.Failure(null, $"حدث خطأ", 500);
            }
        }

    }

}
