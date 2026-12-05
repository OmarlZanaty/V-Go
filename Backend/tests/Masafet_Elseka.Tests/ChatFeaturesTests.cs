using Masafet_Elseka.Application.Common.Pagination;
using Masafet_Elseka.Application.DTOs.AppVersion;
using Masafet_Elseka.Application.DTOs.Chat;
using Masafet_Elseka.Application.DTOs.Notification;
using Masafet_Elseka.Application.Interfaces.INotificationService;
using Masafet_Elseka.Application.Response;
using Masafet_Elseka.Domain.Entities;
using Masafet_Elseka.Domain.Enums;
using Masafet_Elseka.Infrastructure.Data;
using Masafet_Elseka.Infrastructure.Hubs;
using Masafet_Elseka.Infrastructure.Services.AppVersionSettings;
using Masafet_Elseka.Infrastructure.Services.ChatService;
using Masafet_Elseka.Presentation.Controllers;
using Microsoft.AspNetCore.Identity;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Logging.Abstractions;
using Xunit;

namespace Masafet_Elseka.Tests
{
    public class ChatFeaturesTests
    {
        // ---- fakes ----
        private sealed class Sent
        {
            public string Target = "";
            public string Method = "";
            public object?[] Args = Array.Empty<object>();
        }

        private sealed class Proxy(string target, List<Sent> log) : IClientProxy
        {
            public Task SendCoreAsync(string method, object?[] args, CancellationToken ct = default)
            {
                log.Add(new Sent { Target = target, Method = method, Args = args });
                return Task.CompletedTask;
            }
        }

        private sealed class FakeClients(List<Sent> log) : IHubClients
        {
            public IClientProxy All => new Proxy("all", log);
            public IClientProxy AllExcept(IReadOnlyList<string> c) => new Proxy("all", log);
            public IClientProxy Client(string id) => new Proxy("conn:" + id, log);
            public IClientProxy Clients(IReadOnlyList<string> ids) => new Proxy("conns", log);
            public IClientProxy Group(string g) => new Proxy("group:" + g, log);
            public IClientProxy GroupExcept(string g, IReadOnlyList<string> c) => new Proxy("group:" + g, log);
            public IClientProxy Groups(IReadOnlyList<string> g) => new Proxy("groups", log);
            public IClientProxy User(string id) => new Proxy("user:" + id, log);
            public IClientProxy Users(IReadOnlyList<string> ids) => new Proxy("users", log);
        }

        private sealed class FakeGroups : IGroupManager
        {
            public Task AddToGroupAsync(string c, string g, CancellationToken ct = default) => Task.CompletedTask;
            public Task RemoveFromGroupAsync(string c, string g, CancellationToken ct = default) => Task.CompletedTask;
        }

        private sealed class FakeHub<T> : IHubContext<T> where T : Hub
        {
            public List<Sent> Log { get; } = new();
            public IHubClients Clients => new FakeClients(Log);
            public IGroupManager Groups => new FakeGroups();
        }

        private sealed class PushCall
        {
            public string UserId = "";
            public string Title = "";
            public string Body = "";
            public Dictionary<string, string>? Data;
        }

        private sealed class FakeNotifications : INotificationService
        {
            public List<PushCall> Pushes { get; } = new();
            public Task SendNotificationToUserAsync(string userId, string title, string body, Dictionary<string, string>? data = null, CancellationToken ct = default)
            {
                Pushes.Add(new PushCall { UserId = userId, Title = title, Body = body, Data = data });
                return Task.CompletedTask;
            }
            public Task RegisterDeviceAsync(string userId, string deviceToken, string deviceType, string? deviceId = null, CancellationToken ct = default) => Task.CompletedTask;
            public Task UnregisterDeviceAsync(string deviceToken, CancellationToken ct = default) => Task.CompletedTask;
            public Task SendNotificationToUserWithSavingAsync(string userId, string title, string body, Dictionary<string, string>? data = null, CancellationToken ct = default) => Task.CompletedTask;
            public Task<Response<object>> BroadcastAsync(string title, string body, string? role, int? limit = null, bool onlyNew = true, CancellationToken ct = default) => throw new NotSupportedException();
            public Task<Response<object>> BroadcastStatsAsync(string? role, CancellationToken ct = default) => throw new NotSupportedException();
            public Task<Response<object>> DeleteNotificationsAsync(string userId, List<int> notificationIds, CancellationToken ct = default) => throw new NotSupportedException();
            public Task<Response<object>> MarkAsReadAsync(string userId, int notificationId, CancellationToken ct = default) => throw new NotSupportedException();
            public Task<Response<object>> MarkAllAsReadAsync(string userId, CancellationToken ct = default) => throw new NotSupportedException();
            public Task<Response<PaginationPagedResponse<NotificationDTO>>> GetAllForUser(string userId, PaginationRequest pagination, CancellationToken ct = default) => throw new NotSupportedException();
        }

        // ---- trip chat ----
        private static (TripChatService svc, Context db, FakeHub<TripChatHub> hub, FakeNotifications push) Trips(TripStatus status = TripStatus.InProgress)
        {
            var db = BetaServiceTests.NewDb();
            db.Trips.Add(new Trip { Id = "t1", Status = status, RowVersion = Array.Empty<byte>() });
            db.UserTrips.AddRange(
                new UserTrip { Id = "ut1", TripId = "t1", UserId = "client", Role = UserTripRole.Client },
                new UserTrip { Id = "ut2", TripId = "t1", UserId = "driver", Role = UserTripRole.Driver });
            db.SaveChanges();
            var hub = new FakeHub<TripChatHub>();
            var push = new FakeNotifications();
            return (new TripChatService(db, hub, push, NullLogger<TripChatService>.Instance), db, hub, push);
        }

        [Theory]
        [InlineData("stranger")]
        [InlineData("other-driver")]
        public async Task Non_participant_gets_403_on_read_and_write(string who)
        {
            var (svc, _, _, push) = Trips();
            Assert.Equal(403, (await svc.GetMessagesAsync("t1", who, isStaff: false)).StatusCode);
            var send = await svc.SendAsync("t1", who, "hi");
            Assert.Equal(403, send.StatusCode);
            Assert.Empty(push.Pushes);
        }

        [Fact]
        public async Task Staff_can_read_but_not_write()
        {
            var (svc, _, _, _) = Trips();
            Assert.True((await svc.GetMessagesAsync("t1", "staff", isStaff: true)).IsSuccess);
            Assert.Equal(403, (await svc.SendAsync("t1", "staff", "hi")).StatusCode);
            Assert.True(await svc.CanAccessAsync("t1", "staff", true));
            Assert.False(await svc.CanAccessAsync("t1", "staff", false));
            Assert.False(await svc.CanAccessAsync("missing", "staff", true));
        }

        [Theory]
        [InlineData(TripStatus.Accepted, true)]
        [InlineData(TripStatus.Arrived, true)]
        [InlineData(TripStatus.InProgress, true)]
        [InlineData(TripStatus.Pending, false)]
        [InlineData(TripStatus.Completed, false)]
        [InlineData(TripStatus.Canceled, false)]
        [InlineData(TripStatus.Rejected, false)]
        public async Task Send_only_while_trip_is_active_else_409(TripStatus status, bool allowed)
        {
            var (svc, db, _, _) = Trips(status);
            var r = await svc.SendAsync("t1", "client", "hello");
            if (allowed) Assert.True(r.IsSuccess);
            else
            {
                Assert.Equal(409, r.StatusCode);
                Assert.Equal("المحادثة متاحة أثناء الرحلة فقط", r.Message);
                Assert.Empty(db.Messages);
            }
        }

        [Fact]
        public async Task History_stays_readable_after_the_trip_ends()
        {
            var (svc, db, _, _) = Trips();
            await svc.SendAsync("t1", "client", "one");
            db.Trips.Single().Status = TripStatus.Completed;
            await db.SaveChangesAsync();
            var r = await svc.GetMessagesAsync("t1", "driver", false);
            Assert.True(r.IsSuccess);
            Assert.Single(r.Data);
        }

        [Fact]
        public async Task Send_trims_validates_pushes_live_and_notifies_the_other_party()
        {
            var (svc, db, hub, push) = Trips();
            Assert.Equal(400, (await svc.SendAsync("t1", "client", "   ")).StatusCode);
            Assert.Equal(400, (await svc.SendAsync("t1", "client", new string('x', 1001))).StatusCode);

            var r = await svc.SendAsync("t1", "client", "  " + new string('م', 100) + "  ");
            Assert.True(r.IsSuccess);
            Assert.Equal("Client", r.Data.SenderRole);
            Assert.Equal("t1", r.Data.TripId);
            Assert.Equal(DateTimeKind.Utc, r.Data.SentAt.Kind);
            Assert.Equal(new string('م', 100), r.Data.Content);

            var live = Assert.Single(hub.Log);
            Assert.Equal("group:trip-t1", live.Target);
            Assert.Equal("TripChatMessage", live.Method);

            var p = Assert.Single(push.Pushes);
            Assert.Equal("driver", p.UserId);
            Assert.Equal("رسالة جديدة من العميل", p.Title);
            Assert.Equal(80, p.Body.Length);
            Assert.Equal("trip_chat", p.Data!["type"]);
            Assert.Equal("t1", p.Data["tripId"]);

            var back = await svc.SendAsync("t1", "driver", "on my way");
            Assert.Equal("Driver", back.Data.SenderRole);
            Assert.Equal("client", push.Pushes.Last().UserId);
            Assert.Equal("رسالة جديدة من الكابتن", push.Pushes.Last().Title);

            Assert.Single(db.Chats);                  // one chat per trip, created on first message
            Assert.Equal(2, db.UserChats.Count());
            var all = (await svc.GetMessagesAsync("t1", "client", false)).Data;
            Assert.Equal(new[] { "Client", "Driver" }, all.Select(m => m.SenderRole));
        }

        [Fact]
        public async Task Missing_trip_is_404()
        {
            var (svc, _, _, _) = Trips();
            Assert.Equal(404, (await svc.GetMessagesAsync("nope", "client", false)).StatusCode);
            Assert.Equal(404, (await svc.SendAsync("nope", "client", "x")).StatusCode);
        }

        // ---- driver <-> admin thread ----
        private static (DriverChatService svc, Context db, FakeHub<SupportChatHub> hub, FakeNotifications push) Drivers(params string[] driverIds)
        {
            var db = BetaServiceTests.NewDb();
            db.Roles.Add(new IdentityRole { Id = "role-driver", Name = "Driver", NormalizedName = "DRIVER" });
            foreach (var d in driverIds)
            {
                db.Users.Add(new ApplicationUser { Id = d, FullName = "Captain " + d, Gender = "Male", PhoneNumber = "010" + d });
                db.UserRoles.Add(new IdentityUserRole<string> { UserId = d, RoleId = "role-driver" });
            }
            db.Users.Add(new ApplicationUser { Id = "admin1", FullName = "Admin One", Gender = "Male" });
            db.SaveChanges();
            var hub = new FakeHub<SupportChatHub>();
            var push = new FakeNotifications();
            return (new DriverChatService(db, hub, push, NullLogger<DriverChatService>.Instance), db, hub, push);
        }

        [Fact]
        public async Task Captain_thread_is_created_on_demand_once()
        {
            var (svc, db, _, _) = Drivers("d1");
            Assert.Empty((await svc.CaptainMessagesAsync("d1")).Data);
            await svc.CaptainMessagesAsync("d1");
            await svc.CaptainSendAsync("d1", "hello admin");
            var chat = await db.Chats.SingleAsync();
            Assert.Equal(ChatType.DriverAdmin, chat.Type);
            Assert.Equal(1, await db.UserChats.CountAsync(uc => uc.UserId == "d1" && uc.Role == "Driver"));
        }

        [Fact]
        public async Task Unread_counts_flip_when_each_side_reads()
        {
            var (svc, _, hub, push) = Drivers("d1", "d2");

            var fromCaptain = await svc.CaptainSendAsync("d1", "need help");
            Assert.False(fromCaptain.Data.FromAdmin);
            Assert.Equal(1, await svc.AdminUnreadCountAsync());
            Assert.Empty(push.Pushes);                       // captain -> admin sends no FCM

            var fromAdmin = await svc.AdminSendAsync("admin1", "d1", "on it");   // admin may also START threads
            Assert.True(fromAdmin.Data.FromAdmin);
            Assert.Equal("Admin One", fromAdmin.Data.SenderName);
            Assert.Equal(1, await svc.CaptainUnreadCountAsync("d1"));
            var p = Assert.Single(push.Pushes);
            Assert.Equal("d1", p.UserId);
            Assert.Equal("رسالة من الإدارة", p.Title);
            Assert.Equal("admin_chat", p.Data!["type"]);

            // live push goes to the captain's connection and to the staff group, for both sides
            Assert.Equal(2, hub.Log.Count(l => l.Target == "user:d1" && l.Method == "DriverAdminMessage"));
            Assert.Equal(2, hub.Log.Count(l => l.Target == "group:" + SupportChatHub.StaffGroup && l.Method == "DriverAdminMessage"));

            var thread = Assert.Single(await svc.AdminThreadsAsync());
            Assert.Equal("d1", thread.DriverId);
            Assert.Equal("Captain d1", thread.DriverName);
            Assert.Equal("on it", thread.LastMessage);
            Assert.Equal(1, thread.Unread);                  // the captain's message, not yet read by staff

            var seenByCaptain = (await svc.CaptainMessagesAsync("d1")).Data;
            Assert.Equal(2, seenByCaptain.Count);
            Assert.Equal(0, await svc.CaptainUnreadCountAsync("d1"));
            Assert.Equal(1, await svc.AdminUnreadCountAsync());   // reading as captain does not touch the staff side

            var seenByAdmin = (await svc.AdminMessagesAsync("d1")).Data;
            Assert.Equal(new[] { false, true }, seenByAdmin.Select(m => m.FromAdmin));
            Assert.Equal(0, await svc.AdminUnreadCountAsync());
            Assert.Equal(0, (await svc.AdminThreadsAsync()).Single().Unread);

            Assert.Empty((await svc.CaptainMessagesAsync("d2")).Data);   // threads are per captain
            Assert.Equal(0, await svc.CaptainUnreadCountAsync("d2"));
        }

        [Fact]
        public async Task Admin_threads_are_newest_first_and_validation_applies()
        {
            var (svc, db, _, _) = Drivers("d1", "d2");
            await svc.CaptainSendAsync("d1", "first");
            await Task.Delay(15);
            await svc.CaptainSendAsync("d2", "second");
            Assert.Equal(new[] { "d2", "d1" }, (await svc.AdminThreadsAsync()).Select(t => t.DriverId));

            Assert.Equal(400, (await svc.CaptainSendAsync("d1", " ")).StatusCode);
            Assert.Equal(400, (await svc.AdminSendAsync("admin1", "d1", new string('x', 1001))).StatusCode);
            Assert.Equal(404, (await svc.AdminSendAsync("admin1", "admin1", "hi")).StatusCode);   // not a captain
            Assert.Equal(404, (await svc.AdminMessagesAsync("ghost")).StatusCode);
            Assert.Equal(2, await db.Chats.CountAsync());
        }

        [Fact]
        public async Task Legacy_support_chat_lookup_ignores_the_new_chat_types()
        {
            // MessageService picks "the user's open chat" when no chatId is given; it must still be the support chat.
            var (svc, db, _, _) = Drivers("d1");
            await svc.CaptainSendAsync("d1", "x");
            Assert.Empty(await db.Chats.Where(c => c.Type == ChatType.SupportChat).ToListAsync());
        }

        // ---- app version ----
        [Theory]
        [InlineData("rider", "android", "https://play.google.com/store/apps/details?id=com.scooterapp.vgo")]
        [InlineData("rider", "ios", "https://apps.apple.com/app/id6820955516")]
        [InlineData("captain", "ios", "https://apps.apple.com/app/id6820956040")]
        [InlineData("captain", "android", "https://vgo-eg.com")]
        public async Task AppVersion_defaults_when_never_set(string app, string platform, string url)
        {
            var svc = new AppVersionService(BetaServiceTests.NewDb());
            var r = await svc.GetAsync(app, platform);
            Assert.Equal("0.0.0", r.Data.MinVersion);
            Assert.Equal("", r.Data.LatestVersion);
            Assert.Equal(url, r.Data.UpdateUrl);
            Assert.Equal(AppVersionService.DefaultMessage, r.Data.Message);
        }

        [Theory]
        [InlineData(null, "android")]
        [InlineData("rider", null)]
        [InlineData("web", "android")]
        [InlineData("rider", "windows")]
        public async Task AppVersion_unknown_app_or_platform_is_400(string? app, string? platform)
            => Assert.Equal(400, (await new AppVersionService(BetaServiceTests.NewDb()).GetAsync(app, platform)).StatusCode);

        [Fact]
        public async Task AppVersion_admin_lists_four_policies_and_put_round_trips()
        {
            var db = BetaServiceTests.NewDb();
            var svc = new AppVersionService(db);
            var all = await svc.GetAllAsync();
            Assert.Equal(4, all.Count);
            Assert.All(all, a => Assert.Null(a.UpdatedAt));

            var put = await svc.SetAsync(new AppVersionUpdateDTO
            {
                App = "Captain", Platform = "ANDROID", MinVersion = "1.0.12", LatestVersion = "1.0.14",
                UpdateUrl = "https://vgo-eg.com/captain.apk", Message = "حدّث",
            });
            Assert.True(put.IsSuccess);
            var got = (await svc.GetAsync("captain", "android")).Data;
            Assert.Equal("1.0.12", got.MinVersion);
            Assert.Equal("1.0.14", got.LatestVersion);
            Assert.Equal("https://vgo-eg.com/captain.apk", got.UpdateUrl);
            Assert.Equal("حدّث", got.Message);
            Assert.Equal("0.0.0", (await svc.GetAsync("captain", "ios")).Data.MinVersion);   // others untouched

            await svc.SetAsync(new AppVersionUpdateDTO { App = "captain", Platform = "android", MinVersion = "1.0.13" });
            var again = (await svc.GetAsync("captain", "android")).Data;
            Assert.Equal("1.0.13", again.MinVersion);
            Assert.Equal("https://vgo-eg.com", again.UpdateUrl);                              // empty url / message fall back
            Assert.Equal(AppVersionService.DefaultMessage, again.Message);
            Assert.Single(db.AppSettings);                                                    // upsert, not insert
            Assert.NotNull((await svc.GetAllAsync()).Single(a => a.App == "captain" && a.Platform == "android").UpdatedAt);
        }

        [Theory]
        [InlineData("1.0.12", "", "https://x.io", true)]
        [InlineData("", "", "", true)]
        [InlineData("2", "2.1.3.4", "https://x.io/a?b=1", true)]
        [InlineData("1.0.12+3", "", "", false)]
        [InlineData("v1.0", "", "", false)]
        [InlineData("1..2", "", "", false)]
        [InlineData("1.2.3.4.5", "", "", false)]
        [InlineData("1.0", "abc", "", false)]
        [InlineData("1.0", "", "http://x.io", false)]
        [InlineData("1.0", "", "javascript:alert(1)", false)]
        [InlineData("1.0", "", "not a url", false)]
        public async Task AppVersion_put_validates_versions_and_https_url(string min, string latest, string url, bool ok)
        {
            var db = BetaServiceTests.NewDb();
            var r = await new AppVersionService(db).SetAsync(new AppVersionUpdateDTO
            {
                App = "rider", Platform = "ios", MinVersion = min, LatestVersion = latest, UpdateUrl = url,
            });
            Assert.Equal(ok, r.IsSuccess);
            if (!ok) { Assert.Equal(400, r.StatusCode); Assert.Empty(db.AppSettings); }
        }

        [Fact]
        public async Task AppVersion_controller_returns_the_contract_shape()
        {
            var ctl = new AppVersionController(new AppVersionService(BetaServiceTests.NewDb()));
            var ok = Assert.IsType<OkObjectResult>(await ctl.Get("rider", "android", default));
            var dto = Assert.IsType<AppVersionDTO>(ok.Value);
            Assert.Equal("0.0.0", dto.MinVersion);
            Assert.IsType<BadRequestObjectResult>(await ctl.Get("rider", "pc", default));
            var bad = await ctl.Set(new AppVersionUpdateDTO { App = "rider", Platform = "ios", MinVersion = "x" }, default);
            Assert.Equal(400, Assert.IsType<ObjectResult>(bad).StatusCode);
        }
    }
}
