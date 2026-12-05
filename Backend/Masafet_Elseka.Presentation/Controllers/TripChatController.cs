using System.Security.Claims;
using Masafet_Elseka.Application.DTOs.Chat;
using Masafet_Elseka.Application.Interfaces.IChatService;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;

namespace Masafet_Elseka.Presentation.Controllers
{
    // Rider <-> captain chat of one trip (live over /tripChatHub).
    [Authorize(AuthenticationSchemes = JwtBearerDefaults.AuthenticationScheme)]
    [Route("api/[controller]")]
    [ApiController]
    public class TripChatController(ITripChatService chat) : ControllerBase
    {
        private bool IsStaff => User.IsInRole("Admin") || User.IsInRole("Dispatcher") || User.IsInRole("SuperAdmin");

        [HttpGet("{tripId}/messages")]
        public async Task<IActionResult> Messages(string tripId, CancellationToken ct)
        {
            var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);
            if (string.IsNullOrEmpty(userId)) return Unauthorized();
            var r = await chat.GetMessagesAsync(tripId, userId, IsStaff, ct);
            return r.IsSuccess ? Ok(r.Data) : StatusCode(r.StatusCode, new { message = r.Message });
        }

        [HttpPost("{tripId}/messages")]
        public async Task<IActionResult> Send(string tripId, [FromBody] SendChatMessageDTO body, CancellationToken ct)
        {
            var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);
            if (string.IsNullOrEmpty(userId)) return Unauthorized();
            var r = await chat.SendAsync(tripId, userId, body?.Content, ct);
            return r.IsSuccess ? Ok(r.Data) : StatusCode(r.StatusCode, new { message = r.Message });
        }
    }
}
