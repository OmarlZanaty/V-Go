using Masafet_Elseka.Application.DTOs.Chat;
using Masafet_Elseka.Application.Response;

namespace Masafet_Elseka.Application.Interfaces.IChatService
{
    public interface ITripChatService
    {
        /// <summary>The trip's client, its assigned driver, or staff.</summary>
        Task<bool> CanAccessAsync(string tripId, string userId, bool isStaff, CancellationToken ct = default);
        Task<Response<List<TripChatMessageDto>>> GetMessagesAsync(string tripId, string userId, bool isStaff, CancellationToken ct = default);
        /// <summary>Only the trip's client / assigned driver, only while Accepted / Arrived / InProgress (else 409).</summary>
        Task<Response<TripChatMessageDto>> SendAsync(string tripId, string userId, string? content, CancellationToken ct = default);
    }

    public interface IDriverChatService
    {
        // Captain side
        Task<Response<List<DriverAdminMessageDto>>> CaptainMessagesAsync(string driverId, CancellationToken ct = default);
        Task<Response<DriverAdminMessageDto>> CaptainSendAsync(string driverId, string? content, CancellationToken ct = default);
        Task<int> CaptainUnreadCountAsync(string driverId, CancellationToken ct = default);
        // Staff side
        Task<List<DriverAdminThreadDto>> AdminThreadsAsync(CancellationToken ct = default);
        Task<Response<List<DriverAdminMessageDto>>> AdminMessagesAsync(string driverId, CancellationToken ct = default);
        Task<Response<DriverAdminMessageDto>> AdminSendAsync(string staffId, string driverId, string? content, CancellationToken ct = default);
        Task<int> AdminUnreadCountAsync(CancellationToken ct = default);
    }
}
