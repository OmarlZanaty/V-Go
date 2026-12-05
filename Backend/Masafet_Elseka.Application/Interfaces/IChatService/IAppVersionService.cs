using Masafet_Elseka.Application.DTOs.AppVersion;
using Masafet_Elseka.Application.Response;

namespace Masafet_Elseka.Application.Interfaces.IChatService
{
    // Forced-update policy per app (rider|captain) and platform (android|ios).
    public interface IAppVersionService
    {
        Task<Response<AppVersionDTO>> GetAsync(string? app, string? platform, CancellationToken ct = default);
        Task<List<AppVersionAdminDTO>> GetAllAsync(CancellationToken ct = default);
        Task<Response<AppVersionAdminDTO>> SetAsync(AppVersionUpdateDTO dto, CancellationToken ct = default);
    }
}
