using Masafet_Elseka.Application.Common.Pagination;
using Masafet_Elseka.Application.DTOs.Trip;
using Masafet_Elseka.Application.Response;
using Masafet_Elseka.Domain.Enums;
using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Masafet_Elseka.Application.Interfaces.ITripService
{
    public interface ITripService
    {
        public Task<Response<TripResponseDTO>> AddTrip(TripRequest request);
        public Task<Response<PaginationPagedResponse<TripDetailsDTO>>> GetAll(PaginationRequest pagination, TripStatus? status = null, CancellationToken ct = default);
        public Task<Response<TripDetailsDTO>> GetById(string id);
        public Task<Response<PaginationPagedResponse<TripDetailsDTO>>> GetByUserId(string userId, PaginationRequest pagination, CancellationToken ct = default);
        public Task<Response<TripDetailsDTO>> GetCurrentTrip(string userId, UserTripRole role);
        public Task<Response<List<TripDetailsDTO>>> GetCurrentTrips(string userId);
        // Oldest trip the rider refused to pay and still hasn't settled, or null.
        public Task<OutstandingDebtDTO?> GetOutstandingDebt(string userId);
        // Lightweight lookup: the client id of the driver's current active trip
        // (Accepted/Arrived/InProgress), or empty. Used to relay live driver
        // location to the rider during a trip.
        public Task<string> GetActiveTripClientIdAsync(string driverId);
        // Reverse lookup: the driver id of the client's trip that is still heading
        // to the pickup (Accepted/Arrived), or empty. Used to relay the rider's
        // live location to the captain so they can find them.
        public Task<string> GetPickupTripDriverIdAsync(string clientId);
        public Task SetTripToCache(TripResponseDTO trip);
        public Task UpdateTripStateInCache(string tripId, TripStatus newStatus);
        public Task<List<TripResponseDTO>> GetAllTripsFromCache();
        public Task<int> GetTripCountForUser(string userId);
        // forDriverId: when set, only trips whose rider has the same gender as that captain.
        public Task<Response<List<TripDetailsDTO>>> GetPendingTrips(string? forDriverId = null, double? lat = null, double? lng = null);
        public Task<Response<TripProgressDTO>> ArrivedToTrip(string tripId);
        public Task<Response<TripProgressDTO>> StartTrip(string tripId);
        public Task<Response<TripProgressDTO>> EndTrip(string tripId);
        public Task<Response<string>> CancelTrip(string tripId, string userId, string? reason = null);
        public Task<Response<string>> AdminForceCancel(string tripId, string? reason = null);
        public Task<Response<PaginationPagedResponse<DashboardTripDTO>>> GetAllForDashboard(PaginationRequest pagination, TripStatus? status = null, CancellationToken ct = default);
    }
}
