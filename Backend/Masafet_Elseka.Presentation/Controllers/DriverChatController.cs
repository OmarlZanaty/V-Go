using System.Security.Claims;
using Masafet_Elseka.Application.DTOs.Chat;
using Masafet_Elseka.Application.Interfaces.IChatService;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;

namespace Masafet_Elseka.Presentation.Controllers
{
    // Captain <-> back-office thread (one per captain; live over /supportChatHub).
    [Authorize(AuthenticationSchemes = JwtBearerDefaults.AuthenticationScheme)]
    [Route("api/[controller]")]
    [ApiController]
    public class DriverChatController(IDriverChatService chat) : ControllerBase
    {
        private const string SupportStaff = "Admin, Dispatcher";

        private IActionResult From<T>(Masafet_Elseka.Application.Response.Response<T> r) =>
            r.IsSuccess ? Ok(r.Data) : StatusCode(r.StatusCode, new { message = r.Message });

        // ---- Captain ----

        [Authorize(Roles = "Driver")]
        [HttpGet("messages")]
        public async Task<IActionResult> Messages(CancellationToken ct)
        {
            var id = User.FindFirstValue(ClaimTypes.NameIdentifier);
            return string.IsNullOrEmpty(id) ? Unauthorized() : From(await chat.CaptainMessagesAsync(id, ct));
        }

        [Authorize(Roles = "Driver")]
        [HttpPost("messages")]
        public async Task<IActionResult> Send([FromBody] SendChatMessageDTO body, CancellationToken ct)
        {
            var id = User.FindFirstValue(ClaimTypes.NameIdentifier);
            return string.IsNullOrEmpty(id) ? Unauthorized() : From(await chat.CaptainSendAsync(id, body?.Content, ct));
        }

        [Authorize(Roles = "Driver")]
        [HttpGet("unread-count")]
        public async Task<IActionResult> Unread(CancellationToken ct)
        {
            var id = User.FindFirstValue(ClaimTypes.NameIdentifier);
            return string.IsNullOrEmpty(id) ? Unauthorized() : Ok(new { count = await chat.CaptainUnreadCountAsync(id, ct) });
        }

        // ---- Staff ----

        [Authorize(Roles = SupportStaff)]
        [HttpGet("admin/threads")]
        public async Task<IActionResult> Threads(CancellationToken ct) => Ok(await chat.AdminThreadsAsync(ct));

        [Authorize(Roles = SupportStaff)]
        [HttpGet("admin/unread-count")]
        public async Task<IActionResult> AdminUnread(CancellationToken ct) => Ok(new { count = await chat.AdminUnreadCountAsync(ct) });

        [Authorize(Roles = SupportStaff)]
        [HttpGet("admin/{driverId}/messages")]
        public async Task<IActionResult> AdminMessages(string driverId, CancellationToken ct) =>
            From(await chat.AdminMessagesAsync(driverId, ct));

        [Authorize(Roles = SupportStaff)]
        [HttpPost("admin/{driverId}/messages")]
        public async Task<IActionResult> AdminSend(string driverId, [FromBody] SendChatMessageDTO body, CancellationToken ct)
        {
            var staffId = User.FindFirstValue(ClaimTypes.NameIdentifier);
            return string.IsNullOrEmpty(staffId) ? Unauthorized() : From(await chat.AdminSendAsync(staffId, driverId, body?.Content, ct));
        }
    }
}
