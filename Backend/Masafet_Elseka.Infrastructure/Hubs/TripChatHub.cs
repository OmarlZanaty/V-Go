using Masafet_Elseka.Application.Interfaces.IChatService;
using Masafet_Elseka.Infrastructure.Services.ChatService;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.SignalR;

namespace Masafet_Elseka.Infrastructure.Hubs
{
    // Live side of the per-trip rider <-> captain chat. Messages are SENT with
    // POST /api/TripChat/{tripId}/messages; the server pushes "TripChatMessage" to the
    // group of everyone who joined the trip.
    [Authorize(AuthenticationSchemes = JwtBearerDefaults.AuthenticationScheme)]
    public class TripChatHub : Hub
    {
        private readonly ITripChatService _chat;

        public TripChatHub(ITripChatService chat) => _chat = chat;

        private bool IsStaff =>
            Context.User != null && (Context.User.IsInRole("Admin") || Context.User.IsInRole("Dispatcher") || Context.User.IsInRole("SuperAdmin"));

        public async Task JoinTrip(string tripId)
        {
            var userId = Context.UserIdentifier;
            if (string.IsNullOrEmpty(tripId) || string.IsNullOrEmpty(userId)
                || !await _chat.CanAccessAsync(tripId, userId, IsStaff, Context.ConnectionAborted))
                throw new HubException("غير مسموح");
            await Groups.AddToGroupAsync(Context.ConnectionId, TripChatService.GroupName(tripId));
        }

        public Task LeaveTrip(string tripId) =>
            string.IsNullOrEmpty(tripId)
                ? Task.CompletedTask
                : Groups.RemoveFromGroupAsync(Context.ConnectionId, TripChatService.GroupName(tripId));
    }
}
