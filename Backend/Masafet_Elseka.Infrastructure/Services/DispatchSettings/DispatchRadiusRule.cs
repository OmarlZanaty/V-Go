using System.Globalization;
using Masafet_Elseka.Application.Helpers;

namespace Masafet_Elseka.Infrastructure.Services.DispatchSettings
{
    // Pure decisions behind "a captain only gets / accepts trips near him". Kept free of
    // I/O so every dispatch path (push, pending list, assign) shares one rule and it is testable.
    public static class DispatchRadiusRule
    {
        // Slack on top of the offer radius when a captain accepts (GPS drift, he moved a little).
        public const double AcceptSlackKm = 1.0;
        // The apps' fallback coordinates when they have no fix: never a real captain position.
        public const double DefaultLat = 30.0444;
        public const double DefaultLng = 31.2357;

        public static bool IsRealLocation(double? lat, double? lng)
        {
            if (lat == null || lng == null) return false;
            if (double.IsNaN(lat.Value) || double.IsNaN(lng.Value)) return false;
            if (Math.Abs(lat.Value) > 90 || Math.Abs(lng.Value) > 180) return false;
            if (Math.Abs(lat.Value) < 1e-9 && Math.Abs(lng.Value) < 1e-9) return false;
            if (Math.Abs(lat.Value - DefaultLat) < 1e-4 && Math.Abs(lng.Value - DefaultLng) < 1e-4) return false;
            return true;
        }

        public static double? ParseCoordinate(string? s) =>
            double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out var v) ? v : null;

        // Sent coordinates win when real; otherwise the server-cached one; otherwise unknown (null).
        public static (double Lat, double Lng)? Resolve(double? sentLat, double? sentLng, double? cachedLat, double? cachedLng)
        {
            if (IsRealLocation(sentLat, sentLng)) return (sentLat!.Value, sentLng!.Value);
            if (IsRealLocation(cachedLat, cachedLng)) return (cachedLat!.Value, cachedLng!.Value);
            return null;
        }

        // Offers / pending lists: inside the admin radius.
        public static bool IsWithinOfferRadius(double distanceKm, double radiusKm) => distanceKm <= radiusKm;

        // Accepting: radius + slack.
        public static bool IsWithinAcceptRadius(double distanceKm, double radiusKm) => distanceKm <= radiusKm + AcceptSlackKm;

        public static double DistanceKm(double fromLat, double fromLng, double toLat, double toLng) =>
            GeoHelper.CalculateDistance(fromLat, fromLng, toLat, toLng);

        public const string NoLocationMessage = "فعّل الموقع (GPS) وانتظر ثواني لتحديد مكانك قبل قبول الرحلة";
        public const string TooFarMessage = "الرحلة بعيدة عنك، اقترب من نقطة الركوب ثم حاول مرة أخرى";
    }

    public static class PendingTimeoutRule
    {
        public const string CancelReason = "لم يتم العثور على كابتن متاح";
        public const int DefaultMinutes = 10;

        public static TimeSpan Resolve(string? configured) =>
            double.TryParse(configured, NumberStyles.Float, CultureInfo.InvariantCulture, out var m) && m > 0
                ? TimeSpan.FromMinutes(m)
                : TimeSpan.FromMinutes(DefaultMinutes);

        // Egypt-time stamps, like Trip.CreatedAt. PendingSince wins; CreatedAt is the fallback.
        public static bool IsExpired(Masafet_Elseka.Domain.Enums.TripStatus status, DateTime? pendingSince, DateTime createdAt, DateTime nowEgypt, TimeSpan timeout)
            => status == Masafet_Elseka.Domain.Enums.TripStatus.Pending && (pendingSince ?? createdAt) < nowEgypt - timeout;
    }
}
