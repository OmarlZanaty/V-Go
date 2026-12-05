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
    // One Chat(DriverAdmin) per captain (UserChat role "Driver"). A message is "from admin"
    // when its sender is not the captain. Message.ReadAt marks it read by the OTHER side.
    public class DriverChatService : IDriverChatService
    {
        public const int MaxLength = 1000;
        public const string DriverRole = "Driver";
        public const string LiveEvent = "DriverAdminMessage";

        private readonly Context _db;
        private readonly IHubContext<SupportChatHub> _hub;
        private readonly INotificationService _notifications;
        private readonly ILogger<DriverChatService> _logger;

        public DriverChatService(Context db, IHubContext<SupportChatHub> hub, INotificationService notifications, ILogger<DriverChatService> logger)
        {
            _db = db;
            _hub = hub;
            _notifications = notifications;
            _logger = logger;
        }

        private IQueryable<Chat> ThreadsQuery() => _db.Chats.Where(c => c.Type == ChatType.DriverAdmin);

        private Task<Chat?> FindThreadAsync(string driverId, CancellationToken ct) =>
            ThreadsQuery().Where(c => c.UserChats.Any(uc => uc.Role == DriverRole && uc.UserId == driverId))
                .OrderBy(c => c.CreatedAt).ThenBy(c => c.Id).FirstOrDefaultAsync(ct);

        private async Task<Chat> GetOrCreateThreadAsync(string driverId, CancellationToken ct)
        {
            var chat = await FindThreadAsync(driverId, ct);
            if (chat != null) return chat;
            chat = new Chat { Id = Guid.NewGuid().ToString(), Type = ChatType.DriverAdmin, IsOpen = true, CreatedAt = DateTime.UtcNow };
            _db.Chats.Add(chat);
            _db.UserChats.Add(new UserChat { Id = Guid.NewGuid().ToString(), ChatId = chat.Id, UserId = driverId, Role = DriverRole });
            await _db.SaveChangesAsync(ct);
            return chat;
        }

        private static DriverAdminMessageDto ToDto(Message m, string driverId, string? senderName) => new()
        {
            Id = m.Id,
            DriverId = driverId,
            SenderId = m.UserId,
            FromAdmin = m.UserId != driverId,
            SenderName = senderName ?? string.Empty,
            Content = m.Content,
            SentAt = DateTime.SpecifyKind(m.SendAt, DateTimeKind.Utc),
            Read = m.ReadAt != null,
        };

        private async Task<List<DriverAdminMessageDto>> LoadAsync(string chatId, string driverId, CancellationToken ct)
        {
            var rows = await _db.Messages.AsNoTracking().Where(m => m.ChatId == chatId)
                .OrderBy(m => m.SendAt).ThenBy(m => m.Id)
                .ToListAsync(ct);
            var ids = rows.Select(r => r.UserId).Distinct().ToList();
            var names = await _db.Users.AsNoTracking().Where(u => ids.Contains(u.Id))
                .Select(u => new { u.Id, u.FullName }).ToDictionaryAsync(u => u.Id, u => u.FullName, ct);
            return rows.Select(r => ToDto(r, driverId, names.GetValueOrDefault(r.UserId))).ToList();
        }

        // Marks the messages the OTHER side wrote as read. fromAdmin=true: admin wrote them (captain reading).
        private async Task MarkReadAsync(string chatId, string driverId, bool adminWrote, CancellationToken ct)
        {
            var now = DateTime.UtcNow;
            var unread = await _db.Messages
                .Where(m => m.ChatId == chatId && m.ReadAt == null && (adminWrote ? m.UserId != driverId : m.UserId == driverId))
                .ToListAsync(ct);
            if (unread.Count == 0) return;
            foreach (var m in unread) m.ReadAt = now;
            await _db.SaveChangesAsync(ct);
        }

        private async Task<Response<DriverAdminMessageDto>> PostAsync(Chat chat, string driverId, string senderId, string content, CancellationToken ct)
        {
            var message = new Message
            {
                Id = Guid.NewGuid().ToString(),
                ChatId = chat.Id,
                UserId = senderId,
                Content = content,
                SendAt = DateTime.UtcNow,
            };
            _db.Messages.Add(message);
            await _db.SaveChangesAsync(ct);

            var name = await _db.Users.AsNoTracking().Where(u => u.Id == senderId).Select(u => u.FullName).FirstOrDefaultAsync(ct);
            var dto = ToDto(message, driverId, name);
            try
            {
                await _hub.Clients.User(driverId).SendAsync(LiveEvent, dto, ct);
                await _hub.Clients.Group(SupportChatHub.StaffGroup).SendAsync(LiveEvent, dto, ct);
            }
            catch (Exception ex) { _logger.LogWarning(ex, "Driver chat live push failed for {DriverId}", driverId); }

            if (dto.FromAdmin)
            {
                try
                {
                    var preview = content.Length > 80 ? content[..80] : content;
                    await _notifications.SendNotificationToUserAsync(driverId, "رسالة من الإدارة", preview,
                        new Dictionary<string, string> { ["type"] = "admin_chat" }, ct);
                }
                catch (Exception ex) { _logger.LogWarning(ex, "Admin chat push failed for {DriverId}", driverId); }
            }
            return Response<DriverAdminMessageDto>.Success(dto, "", 200);
        }

        private static string? Clean(string? content)
        {
            content = (content ?? string.Empty).Trim();
            return content.Length == 0 || content.Length > MaxLength ? null : content;
        }

        // ---- Captain ----

        public async Task<Response<List<DriverAdminMessageDto>>> CaptainMessagesAsync(string driverId, CancellationToken ct = default)
        {
            var chat = await GetOrCreateThreadAsync(driverId, ct);
            await MarkReadAsync(chat.Id, driverId, adminWrote: true, ct);
            return Response<List<DriverAdminMessageDto>>.Success(await LoadAsync(chat.Id, driverId, ct), "", 200);
        }

        public async Task<Response<DriverAdminMessageDto>> CaptainSendAsync(string driverId, string? content, CancellationToken ct = default)
        {
            var clean = Clean(content);
            if (clean == null) return Response<DriverAdminMessageDto>.Failure($"الرسالة من 1 إلى {MaxLength} حرف", 400);
            var chat = await GetOrCreateThreadAsync(driverId, ct);
            return await PostAsync(chat, driverId, driverId, clean, ct);
        }

        public async Task<int> CaptainUnreadCountAsync(string driverId, CancellationToken ct = default) =>
            await _db.Messages.AsNoTracking().CountAsync(m => m.Chat.Type == ChatType.DriverAdmin
                && m.ReadAt == null && m.UserId != driverId
                && m.Chat.UserChats.Any(uc => uc.Role == DriverRole && uc.UserId == driverId), ct);

        // ---- Staff ----

        public async Task<List<DriverAdminThreadDto>> AdminThreadsAsync(CancellationToken ct = default)
        {
            // One row per thread, aggregated in the database (no loading every message of every thread).
            var chats = await ThreadsQuery().AsNoTracking()
                .Select(c => new
                {
                    DriverId = c.UserChats.Where(uc => uc.Role == DriverRole).Select(uc => uc.UserId).FirstOrDefault(),
                    Last = c.Messages.OrderByDescending(m => m.SendAt).Select(m => new { m.Content, m.SendAt }).FirstOrDefault(),
                    Unread = c.Messages.Count(m => m.ReadAt == null
                        && c.UserChats.Any(uc => uc.Role == DriverRole && uc.UserId == m.UserId)),
                })
                .ToListAsync(ct);
            var driverIds = chats.Select(c => c.DriverId).Where(x => x != null).Distinct().ToList();
            var users = await _db.Users.AsNoTracking().Where(u => driverIds.Contains(u.Id))
                .Select(u => new { u.Id, u.FullName, u.PhoneNumber }).ToDictionaryAsync(u => u.Id, ct);

            return chats.Where(c => c.DriverId != null).Select(c =>
            {
                var u = users.GetValueOrDefault(c.DriverId!);
                return new DriverAdminThreadDto
                {
                    DriverId = c.DriverId!,
                    DriverName = u?.FullName ?? string.Empty,
                    DriverPhone = u?.PhoneNumber,
                    LastMessage = c.Last?.Content,
                    LastAt = c.Last == null ? null : DateTime.SpecifyKind(c.Last.SendAt, DateTimeKind.Utc),
                    Unread = c.Unread,
                };
            }).OrderByDescending(t => t.LastAt ?? DateTime.MinValue).ToList();
        }

        private async Task<bool> IsDriverAsync(string driverId, CancellationToken ct) =>
            await (from ur in _db.UserRoles
                   join r in _db.Roles on ur.RoleId equals r.Id
                   where ur.UserId == driverId && r.Name == "Driver"
                   select ur.UserId).AnyAsync(ct);

        public async Task<Response<List<DriverAdminMessageDto>>> AdminMessagesAsync(string driverId, CancellationToken ct = default)
        {
            var chat = await FindThreadAsync(driverId, ct);
            if (chat == null)
            {
                if (!await IsDriverAsync(driverId, ct)) return Response<List<DriverAdminMessageDto>>.Failure("الكابتن غير موجود", 404);
                return Response<List<DriverAdminMessageDto>>.Success(new List<DriverAdminMessageDto>(), "", 200);
            }
            await MarkReadAsync(chat.Id, driverId, adminWrote: false, ct);
            return Response<List<DriverAdminMessageDto>>.Success(await LoadAsync(chat.Id, driverId, ct), "", 200);
        }

        public async Task<Response<DriverAdminMessageDto>> AdminSendAsync(string staffId, string driverId, string? content, CancellationToken ct = default)
        {
            var clean = Clean(content);
            if (clean == null) return Response<DriverAdminMessageDto>.Failure($"الرسالة من 1 إلى {MaxLength} حرف", 400);
            if (!await IsDriverAsync(driverId, ct)) return Response<DriverAdminMessageDto>.Failure("الكابتن غير موجود", 404);
            var chat = await GetOrCreateThreadAsync(driverId, ct);
            return await PostAsync(chat, driverId, staffId, clean, ct);
        }

        public async Task<int> AdminUnreadCountAsync(CancellationToken ct = default) =>
            await _db.Messages.AsNoTracking().CountAsync(m => m.Chat.Type == ChatType.DriverAdmin && m.ReadAt == null
                && m.Chat.UserChats.Any(uc => uc.Role == DriverRole && uc.UserId == m.UserId), ct);
    }
}
