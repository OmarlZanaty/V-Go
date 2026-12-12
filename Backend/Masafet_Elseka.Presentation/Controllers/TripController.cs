using Masafet_Elseka.Application.Common.Pagination;
using Masafet_Elseka.Application.DTOs.Trip;
using Masafet_Elseka.Application.Interfaces.IAccountantService;
using Masafet_Elseka.Application.Interfaces.IPromotionService;
using Masafet_Elseka.Application.Interfaces.ITripService;
using Masafet_Elseka.Application.Interfaces.Statistics;
using Masafet_Elseka.Domain.Enums;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;

namespace Masafet_Elseka.Presentation.Controllers
{
    [Authorize(Roles = "Client, Driver, Admin, Dispatcher, Accountant")]
    [Route("api/[controller]")]
    [ApiController]
    public class TripController : ControllerBase
    {
        private readonly ITripService _tripService;
        private readonly IAccountantService _accountantService;
        private readonly IStatisticsService _statisticsService;
        private readonly IFareService _fareService;
        private readonly IPromotionService _promotionService;
        private readonly ITripInsightsService _insights;
        public TripController(ITripService tripService, IAccountantService accountantService, IStatisticsService statisticsService, IFareService fareService, IPromotionService promotionService, ITripInsightsService insights)
        {
            _insights = insights;
            _fareService = fareService;
            _tripService = tripService;
            _accountantService = accountantService;
            _statisticsService = statisticsService;
            _promotionService = promotionService;
        }

        // The id of the currently authenticated user (set as the "uid" claim by JWTService).
        private string? CurrentUserId => User.FindFirst("uid")?.Value;

        // Staff roles may query any user's trips; a Client/Driver may only query their own.
        private bool IsPrivileged =>
            User.IsInRole("Admin") || User.IsInRole("Dispatcher") || User.IsInRole("Accountant");

        // Prevents IDOR: non-privileged callers are forced to their own id regardless of input.
        private string ResolveUserId(string requestedUserId) =>
            IsPrivileged ? requestedUserId : (CurrentUserId ?? requestedUserId);

        // Busy pickup areas over the last `days` days, for the captain map.
        [Authorize(Roles = "Driver, Admin, Dispatcher")]
        [HttpGet("hotspots")]
        public async Task<IActionResult> Hotspots([FromQuery] int days = 7, CancellationToken ct = default)
            => Ok(await _insights.GetHotspotsAsync(days, ct));

        // Trip counts by status and payment method for the dashboard.
        [Authorize(Roles = "Admin, Dispatcher, Accountant")]
        [HttpGet("admin/counts")]
        public async Task<IActionResult> Counts([FromQuery] DateTime? from, [FromQuery] DateTime? to, CancellationToken ct = default)
            => Ok(await _insights.GetCountsAsync(from, to, ct));

        [HttpGet("GetAllTripsByStatus")]
        public async Task<IActionResult> GetAllTrips([FromQuery] TripStatus? status, [FromQuery] PaginationRequest pagination, CancellationToken ct = default)
        {
            var response = await _tripService.GetAll(pagination, status, ct);
            if (response.IsSuccess)
                return StatusCode(response.StatusCode, response.Data);
            return StatusCode(response.StatusCode, new { message = response.Message });
        }

        [HttpGet("allDashboardTrips")]
        public async Task<IActionResult> GetAllForDashboard([FromQuery] TripStatus? status, [FromQuery] PaginationRequest pagination, CancellationToken ct = default)
        {
            var response = await _tripService.GetAllForDashboard(pagination, status, ct);
            if (response.IsSuccess)
                return StatusCode(response.StatusCode, new { response.IsSuccess, response.Data, response.Message });
            return StatusCode(response.StatusCode, new { response.IsSuccess, response.Errors, response.Message });
        }

        [HttpGet("GetAllPendingTrips")]
        public async Task<IActionResult> GetPendingTrips([FromQuery] double? lat = null, [FromQuery] double? lng = null)
        {
            // Captains get only same-gender riders' trips; staff see everything.
            var forDriverId = User.IsInRole("Driver") && !IsPrivileged ? (CurrentUserId ?? "__none__") : null;
            var response = await _tripService.GetPendingTrips(forDriverId, lat, lng);
            if (response.IsSuccess)
            {
                return StatusCode(response.StatusCode, response.Data);
            }
            return StatusCode(response.StatusCode, response.Message);
        }
        [HttpGet("GetTripById/{id}")]
        public async Task<IActionResult> GetTripById(string id)
        {
            var response = await _tripService.GetById(id);
            if (response.IsSuccess)
            {
                return StatusCode(response.StatusCode, response.Data);
            }
            return StatusCode(response.StatusCode, response.Message);
        }

        [HttpGet("tripByUserId/{userId}")]
        public async Task<IActionResult> GetTripByUserId(string userId,[FromQuery] PaginationRequest pagination,CancellationToken ct)
        {
            userId = ResolveUserId(userId);
            var response = await _tripService.GetByUserId(userId, pagination, ct);

            if (response.IsSuccess)
                return StatusCode(response.StatusCode, response.Data);

            return StatusCode(response.StatusCode, new { message = response.Message });
        }


        [HttpGet("currentTrip")]
        public async Task<IActionResult> GetCurrentTrip(string userId, UserTripRole role)
        {
            userId = ResolveUserId(userId);
            var response = await _tripService.GetCurrentTrip(userId, role);
            if (response.IsSuccess)
            {
                return StatusCode(response.StatusCode, response.Data);
            }
            return StatusCode(response.StatusCode, response.Message);
        }

        [HttpGet("currentTrips")]
        public async Task<IActionResult> GetCurrentTrips(string userId)
        {
            userId = ResolveUserId(userId);
            var response = await _tripService.GetCurrentTrips(userId);
            if (response.IsSuccess)
            {
                return StatusCode(response.StatusCode, response.Data);
            }
            return StatusCode(response.StatusCode, response.Message);
        }

        [HttpGet("GetTripsFromCach")]
        public async Task<IActionResult> GetTripsFromCach()
        {
            var response = await _tripService.GetAllTripsFromCache();
            if (response != null && response.Count > 0)
            {
                return StatusCode(200, response);
            }
            return StatusCode(404, "لا توجد رحلات في الذاكرة المؤقتة");

        }
        
        // Drivers end trips via the (authenticated) TripHub, which verifies the
        // caller is the assigned driver. This HTTP route is staff-only to prevent
        // any logged-in user from ending an arbitrary trip by id (IDOR).
        [Authorize(Roles = "Admin, Dispatcher")]
        [HttpPut("endtrip")]
        public async Task<IActionResult> EndTrip(string tripId)
        {
            var response = await _tripService.EndTrip(tripId);
            if (response.IsSuccess)
            {
                return StatusCode(response.StatusCode, response.Data);
            }
            return StatusCode(response.StatusCode, response.Message);
        }

        // The fare the server will charge for this pickup → destination. The app
        // shows this instead of computing a price itself.
        [HttpGet("quote")]
        public async Task<IActionResult> Quote([FromQuery] double startLat, [FromQuery] double startLng,
            [FromQuery] double endLat, [FromQuery] double endLng, CancellationToken ct = default)
        {
            var quote = await _fareService.QuoteAsync(startLat, startLng, endLat, endLng, ct);
            if (quote == null)
                return StatusCode(400, new { message = "لم يتم تحديد سعر الكيلو" });
            var userId = CurrentUserId ?? User.FindFirst(System.Security.Claims.ClaimTypes.NameIdentifier)?.Value;
            var offer = await _promotionService.BestOfferAsync(userId, quote.Price);
            var discount = offer?.Discount ?? 0m;
            var isFreeRide = offer != null && discount >= quote.Price;
            return Ok(new
            {
                distanceKm = quote.DistanceKm,
                price = quote.Price,
                source = quote.Source,
                isFreeRide,
                riderPrice = quote.Price - discount,
                freeRidesLeft = isFreeRide ? offer!.RidesLeft : 0,
                discount,
                promotionId = offer?.PromotionId,
                promotionTitle = offer?.Title,
                promotionType = offer?.Type,
                promotionRidesLeft = offer?.RidesLeft ?? 0
            });
        }

        [HttpPost("addtrip")]
        public async Task<IActionResult> AddTrip(TripRequest request)
        {
            var response = await _tripService.AddTrip(request);
            if (response.IsSuccess)
            {
                return StatusCode(response.StatusCode, response.Data);
            }
            return StatusCode(response.StatusCode, response.Message);
        }

        // Admin force-cancel any non-completed trip.
        [Authorize(Roles = "Admin, Dispatcher")]
        [HttpPut("admin/cancel/{tripId}")]
        public async Task<IActionResult> AdminForceCancel(string tripId, [FromQuery] string? reason = null)
        {
            var response = await _tripService.AdminForceCancel(tripId, reason);
            return StatusCode(response.StatusCode, new { response.IsSuccess, response.Message });
        }

    }
}
