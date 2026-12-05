using Masafet_Elseka.Application.DTOs.AppVersion;
using Masafet_Elseka.Application.Interfaces.IChatService;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;

namespace Masafet_Elseka.Presentation.Controllers
{
    // Forced-update policy the rider / captain apps read on start and resume.
    [Route("api/[controller]")]
    [ApiController]
    public class AppVersionController(IAppVersionService versions) : ControllerBase
    {
        [AllowAnonymous]
        [HttpGet]
        public async Task<IActionResult> Get([FromQuery] string? app, [FromQuery] string? platform, CancellationToken ct)
        {
            var r = await versions.GetAsync(app, platform, ct);
            return r.IsSuccess ? Ok(r.Data) : BadRequest(new { message = r.Message });
        }

        [Authorize(AuthenticationSchemes = JwtBearerDefaults.AuthenticationScheme, Roles = "Admin")]
        [HttpGet("admin")]
        public async Task<IActionResult> All(CancellationToken ct) => Ok(await versions.GetAllAsync(ct));

        [Authorize(AuthenticationSchemes = JwtBearerDefaults.AuthenticationScheme, Roles = "Admin")]
        [HttpPut("admin")]
        public async Task<IActionResult> Set([FromBody] AppVersionUpdateDTO dto, CancellationToken ct)
        {
            var r = await versions.SetAsync(dto, ct);
            return r.IsSuccess ? Ok(r.Data) : StatusCode(r.StatusCode, new { message = r.Message });
        }
    }
}
