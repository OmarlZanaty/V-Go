using Masafet_Elseka.Application.DTOs.Chat;
using Masafet_Elseka.Application.Interfaces.IChatService;
using Masafet_Elseka.Application.Interfaces.INotificationService;
using Masafet_Elseka.Application.Response;
using Masafet_Elseka.Domain.Entities;
using Masafet_Elseka.Domain.Enums;
using Masafet_Elseka.Infrastructure.Data;
using Masafet_Elseka.Infrastructure.Hubs;
using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Logging;

namespace Masafet_Elseka.Infrastructure.Services.ChatService
{
    // Rider <-> captain chat of ONE trip. Participants come from UserTrips; messages
    // live in a Chat(TripChat, TripId) created on the first message.
    public class TripChatService : ITripChatService
    {
        public const int MaxLength = 1000;
        public const string InactiveMessage = "المحادثة متاحة أثناء الرحلة فقط";
        public static string GroupName(string tripId) => $"trip-{tripId}";

        private readonly Context _db;
        private readonly IHubContext<TripChatHub> _hub;
        private readonly INotificationService _notifications;
        private readonly ILogger<TripChatService> _logger;

        public TripChatService(Context db, IHubContext<TripChatHub> hub, INotificationService notifications, ILogger<TripChatService> logger)
        {
            _db = db;
            _hub = hub;
            _notifications = notifications;
            _logger = logger;
        }

        private static bool IsActive(TripStatus s) =>
            s == TripStatus.Accepted || s == TripStatus.Arrived || s == TripStatus.InProgress;

        private sealed record Participants(string? ClientId, string? DriverId, TripStatus Status);

        private async Task<Participants?> LoadAsync(string tripId, CancellationToken ct)
        {
            var status = await _db.Trips.AsNoTracking().Where(t => t.Id == tripId)
                .Select(t => (TripStatus?)t.Status).FirstOrDefaultAsync(ct);
            if (status == null) return null;
            var ut = await _db.UserTrips.AsNoTracking().Where(u => u.TripId == tripId)
                .Select(u => new { u.UserId, u.Role }).ToListAsync(ct);
            return new Participants(
                ut.FirstOrDefault(u => u.Role == UserTripRole.Client)?.UserId,
                ut.FirstOrDefault(u => u.Role == UserTripRole.Driver)?.UserId,
                status.Value);
        }

        private static bool IsParticipant(Participants p, string userId) =>
            !string.IsNullOrEmpty(userId) && (p.ClientId == userId || p.DriverId == userId);

        public async Task<bool> CanAccessAsync(string tripId, string userId, bool isStaff, CancellationToken ct = default)
        {
            var p = await LoadAsync(tripId, ct);
            return p != null && (isStaff || IsParticipant(p, userId));
        }

        private static TripChatMessageDto ToDto(Message m, string tripId, Participants p) => new()
        {
            Id = m.Id,
            TripId = tripId,
            SenderId = m.UserId,
            SenderRole = m.UserId == p.DriverId ? "Driver" : "Client",
            Content = m.Content,
            SentAt = DateTime.SpecifyKind(m.SendAt, DateTimeKind.Utc),
        };

        public async Task<Response<List<TripChatMessageDto>>> GetMessagesAsync(string tripId, string userId, bool isStaff, CancellationToken ct = default)
        {
            var p = await LoadAsync(tripId, ct);
            if (p == null) return Response<List<TripChatMessageDto>>.Failure("الرحلة غير موجودة", 404);
            if (!isStaff && !IsParticipant(p, userId)) return Response<List<TripChatMessageDto>>.Failure("غير مسموح", 403);

            var rows = await _db.Messages.AsNoTracking()
                .Where(m => m.Chat.Type == ChatType.TripChat && m.Chat.TripId == tripId)
                .OrderBy(m => m.SendAt).ThenBy(m => m.Id)
                .ToListAsync(ct);
            return Response<List<TripChatMessageDto>>.Success(rows.Select(m => ToDto(m, tripId, p)).ToList(), "", 200);
        }

        public async Task<Response<TripChatMessageDto>> SendAsync(string tripId, string userId, string? content, CancellationToken ct = default)
        {
            var p = await LoadAsync(tripId, ct);
            if (p == null) return Response<TripChatMessageDto>.Failure("الرحلة غير موجودة", 404);
            if (!IsParticipant(p, userId)) return Response<TripChatMessageDto>.Failure("غير مسموح", 403);
            if (!IsActive(p.Status)) return Response<TripChatMessageDto>.Failure(InactiveMessage, 409);

            content = (content ?? string.Empty).Trim();
            if (content.Length == 0 || content.Length > MaxLength)
                return Response<TripChatMessageDto>.Failure($"الرسالة من 1 إلى {MaxLength} حرف", 400);

            var chat = await _db.Chats.FirstOrDefaultAsync(c => c.TripId == tripId && c.Type == ChatType.TripChat, ct);
            if (chat == null)
            {
                chat = new Chat { Id = Guid.NewGuid().ToString(), Type = ChatType.TripChat, TripId = tripId, IsOpen = true, CreatedAt = DateTime.UtcNow };
                _db.Chats.Add(chat);
                foreach (var uid in new[] { p.ClientId, p.DriverId }.Where(x => !string.IsNullOrEmpty(x)).Distinct())
                    _db.UserChats.Add(new UserChat
                    {
                        Id = Guid.NewGuid().ToString(),
                        ChatId = chat.Id,
                        UserId = uid!,
                        Role = uid == p.DriverId ? "Driver" : "Client",
                    });
            }
            var message = new Message
            {
                Id = Guid.NewGuid().ToString(),
                ChatId = chat.Id,
                UserId = userId,
                Content = content,
                SendAt = DateTime.UtcNow,
            };
            _db.Messages.Add(message);
            await _db.SaveChangesAsync(ct);

            var dto = ToDto(message, tripId, p);
            try { await _hub.Clients.Group(GroupName(tripId)).SendAsync("TripChatMessage", dto, ct); }
            catch (Exception ex) { _logger.LogWarning(ex, "Trip chat live push failed for trip {TripId}", tripId); }

            var fromDriver = userId == p.DriverId;
            var recipient = fromDriver ? p.ClientId : p.DriverId;
            if (!string.IsNullOrEmpty(recipient))
            {
                try
                {
                    var preview = content.Length > 80 ? content[..80] : content;
                    await _notifications.SendNotificationToUserAsync(recipient,
                        fromDriver ? "رسالة جديدة من الكابتن" : "رسالة جديدة من العميل", preview,
                        new Dictionary<string, string> { ["type"] = "trip_chat", ["tripId"] = tripId }, ct);
                }
                catch (Exception ex) { _logger.LogWarning(ex, "Trip chat push failed for trip {TripId}", tripId); }
            }
            return Response<TripChatMessageDto>.Success(dto, "", 200);
        }
    }
}
