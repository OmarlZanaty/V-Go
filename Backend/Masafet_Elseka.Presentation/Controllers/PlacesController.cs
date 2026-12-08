using System.Net.Http.Json;
using System.Security.Claims;
using System.Text.Json;
using Masafet_Elseka.Presentation.Places;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Caching.Memory;

namespace Masafet_Elseka.Presentation.Controllers
{
    /// <summary>
    /// Google Places (New) proxy. The rider app can't call Google directly (its key is
    /// Android-restricted, so plain HTTP gets 403); the server calls it with a server key.
    /// Protected by an in-memory cache, a per-user hourly limit and a global daily ceiling
    /// so usage stays inside Google's free tier.
    /// </summary>
    [Authorize(AuthenticationSchemes = JwtBearerDefaults.AuthenticationScheme)]
    [Route("api/[controller]")]
    [ApiController]
    public class PlacesController : ControllerBase
    {
        private const string AutocompleteUrl = "https://places.googleapis.com/v1/places:autocomplete";
        private const string DetailsUrl = "https://places.googleapis.com/v1/places/";
        private static readonly TimeSpan GoogleTimeout = TimeSpan.FromSeconds(5);

        private readonly IHttpClientFactory _http;
        private readonly IMemoryCache _cache;
        private readonly IConfiguration _config;
        private readonly PlacesQuota _quota;
        private readonly ILogger<PlacesController> _log;

        public PlacesController(IHttpClientFactory http, IMemoryCache cache, IConfiguration config,
            PlacesQuota quota, ILogger<PlacesController> log)
        {
            _http = http;
            _cache = cache;
            _config = config;
            _quota = quota;
            _log = log;
        }

        // GET api/Places/autocomplete?q=&lat=&lng=&session=
        [HttpGet("autocomplete")]
        public async Task<IActionResult> Autocomplete([FromQuery] string? q, [FromQuery] double? lat,
            [FromQuery] double? lng, [FromQuery] string? session, CancellationToken ct)
        {
            if (PlacesLogic.IsTooLong(q)) return BadRequest(new { message = "النص طويل جدا" });
            var nq = PlacesLogic.NormalizeQuery(q);
            if (PlacesLogic.IsTooShort(nq)) return Ok(Array.Empty<PlaceSuggestionDto>());

            var hasOrigin = PlacesLogic.IsValidCoordinate(lat, lng);
            var key = PlacesLogic.AutocompleteCacheKey(nq, hasOrigin ? lat : null, hasOrigin ? lng : null);
            if (_cache.TryGetValue(key, out List<PlaceSuggestionDto>? cached) && cached != null)
                return Ok(cached);

            var apiKey = _config["GooglePlaces:ApiKey"];
            if (string.IsNullOrWhiteSpace(apiKey)) return Unavailable();
            var gate = Gate();
            if (gate != null) return gate;

            var body = new Dictionary<string, object?>
            {
                ["input"] = q!.Trim(),
                ["languageCode"] = "ar",
                ["regionCode"] = "eg",
                ["locationRestriction"] = new
                {
                    rectangle = new
                    {
                        low = new { latitude = 22.0, longitude = 25.0 },
                        high = new { latitude = 31.27, longitude = 34.1 },
                    }
                },
            };
            if (!string.IsNullOrWhiteSpace(session) && session.Length <= 100) body["sessionToken"] = session;
            if (hasOrigin) body["origin"] = new { latitude = lat, longitude = lng };

            using var req = new HttpRequestMessage(HttpMethod.Post, AutocompleteUrl) { Content = JsonContent.Create(body) };
            req.Headers.Add("X-Goog-Api-Key", apiKey);
            req.Headers.Add("X-Goog-FieldMask",
                "suggestions.placePrediction.placeId,suggestions.placePrediction.text.text,suggestions.placePrediction.distanceMeters");

            var json = await CallGoogle(req, ct);
            if (json == null) return Unavailable();

            var list = new List<PlaceSuggestionDto>();
            using (json)
            {
                if (json.RootElement.TryGetProperty("suggestions", out var sugg) && sugg.ValueKind == JsonValueKind.Array)
                {
                    foreach (var s in sugg.EnumerateArray())
                    {
                        if (!s.TryGetProperty("placePrediction", out var p)) continue;
                        if (!p.TryGetProperty("placeId", out var idEl) || idEl.GetString() is not { Length: > 0 } id) continue;
                        string desc = "";
                        if (p.TryGetProperty("text", out var t) && t.TryGetProperty("text", out var tt)) desc = tt.GetString() ?? "";
                        int? dist = p.TryGetProperty("distanceMeters", out var d) && d.ValueKind == JsonValueKind.Number ? d.GetInt32() : null;
                        list.Add(new PlaceSuggestionDto(id, desc, dist));
                    }
                }
            }
            var sorted = PlacesLogic.SortByDistance(list);
            _cache.Set(key, sorted, TimeSpan.FromHours(24));
            return Ok(sorted);
        }

        // GET api/Places/{placeId}/location?session=
        [HttpGet("{placeId}/location")]
        public async Task<IActionResult> Location(string placeId, [FromQuery] string? session, CancellationToken ct)
        {
            if (!PlacesLogic.IsValidPlaceId(placeId)) return BadRequest(new { message = "معرف المكان غير صالح" });

            var key = PlacesLogic.LocationCacheKey(placeId);
            if (_cache.TryGetValue(key, out LatLngDto? cached) && cached != null) return Ok(cached);

            var apiKey = _config["GooglePlaces:ApiKey"];
            if (string.IsNullOrWhiteSpace(apiKey)) return Unavailable();
            var gate = Gate();
            if (gate != null) return gate;

            var url = DetailsUrl + placeId;
            if (!string.IsNullOrWhiteSpace(session) && session.Length <= 100)
                url += "?sessionToken=" + Uri.EscapeDataString(session);
            using var req = new HttpRequestMessage(HttpMethod.Get, url);
            req.Headers.Add("X-Goog-Api-Key", apiKey);
            req.Headers.Add("X-Goog-FieldMask", "location");

            var json = await CallGoogle(req, ct);
            if (json == null) return Unavailable();
            using (json)
            {
                if (!json.RootElement.TryGetProperty("location", out var loc)
                    || !loc.TryGetProperty("latitude", out var la) || !loc.TryGetProperty("longitude", out var lo)
                    || la.ValueKind != JsonValueKind.Number || lo.ValueKind != JsonValueKind.Number)
                    return Unavailable();
                var dto = new LatLngDto(la.GetDouble(), lo.GetDouble());
                _cache.Set(key, dto, TimeSpan.FromDays(30));
                return Ok(dto);
            }
        }

        public record LatLngDto(double Lat, double Lng);

        private IActionResult? Gate()
        {
            var userKey = User.FindFirstValue(ClaimTypes.NameIdentifier) ?? "anon";
            switch (_quota.TryAcquire(userKey))
            {
                case PlacesQuota.Result.DailyExceeded:
                    _log.LogWarning("Places daily ceiling reached");
                    return Unavailable();
                case PlacesQuota.Result.UserExceeded:
                    return StatusCode(429, new { message = "محاولات كتير، حاول بعد شوية" });
                default:
                    return null;
            }
        }

        // 424, not 503: the apps' RetryInterceptor retries 502/503/504 GETs 3 times,
        // which would burn Google quota and delay the app's Photon fallback.
        private ObjectResult Unavailable()
            => StatusCode(StatusCodes.Status424FailedDependency, new { message = "خدمة البحث غير متاحة حاليا" });

        /// <summary>Returns the parsed JSON, or null on any failure (status only is logged).</summary>
        private async Task<JsonDocument?> CallGoogle(HttpRequestMessage req, CancellationToken ct)
        {
            try
            {
                using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                cts.CancelAfter(GoogleTimeout);
                var client = _http.CreateClient();
                using var resp = await client.SendAsync(req, cts.Token);
                if (!resp.IsSuccessStatusCode)
                {
                    _log.LogWarning("Google Places returned {Status}", (int)resp.StatusCode);
                    return null;
                }
                return await JsonDocument.ParseAsync(await resp.Content.ReadAsStreamAsync(cts.Token), cancellationToken: cts.Token);
            }
            catch (Exception ex) when (!ct.IsCancellationRequested)
            {
                _log.LogWarning("Google Places call failed: {Type}", ex.GetType().Name);
                return null;
            }
        }
    }
}
