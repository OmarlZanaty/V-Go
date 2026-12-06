using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace Masafet_Elseka.Application.Validation
{
    // Shared format rules for Egyptian phone numbers, national ids / licence numbers
    // and motorbike plates. Used by the captain signup validators and the admin
    // edit paths so the same rule applies everywhere.
    public static class EgyptianFormats
    {
        public const int PlateMaxLength = 20; // Scooter.License column

        private static readonly Regex PhoneRegex = new(@"^\+201[0125]\d{8}$", RegexOptions.Compiled);
        private static readonly Regex PlateLettersFirst = new(@"^([ء-ي]{1,3})(\d{1,4})$", RegexOptions.Compiled);
        private static readonly Regex PlateDigitsFirst = new(@"^(\d{1,4})([ء-ي]{1,3})$", RegexOptions.Compiled);

        // Arabic-Indic (٠-٩) and Extended Arabic-Indic (۰-۹) digits -> ASCII.
        public static string NormalizeDigits(string? s)
        {
            if (string.IsNullOrEmpty(s)) return string.Empty;
            var sb = new StringBuilder(s.Length);
            foreach (var c in s)
            {
                if (c >= '٠' && c <= '٩') sb.Append((char)('0' + (c - '٠')));
                else if (c >= '۰' && c <= '۹') sb.Append((char)('0' + (c - '۰')));
                else sb.Append(c);
            }
            return sb.ToString();
        }

        // Returns the stored form "+201XXXXXXXXX", or null when the value is not a valid
        // Egyptian mobile number (010/011/012/015).
        public static string? NormalizePhone(string? raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return null;
            var p = NormalizeDigits(raw).Replace(" ", "").Replace("-", "").Trim();

            if (p.StartsWith("0020")) p = "+20" + p.Substring(4);
            else if (p.StartsWith("+20")) { /* already international */ }
            else if (p.StartsWith("20") && p.Length == 12) p = "+" + p;
            else if (p.StartsWith("01")) p = "+20" + p.Substring(1);

            return PhoneRegex.IsMatch(p) ? p : null;
        }

        public static bool IsValidPhone(string? raw) => NormalizePhone(raw) != null;

        // National id and driving licence number: exactly 14 digits.
        // Returns the ASCII-digit value, or null when invalid.
        public static string? NormalizeFourteenDigits(string? raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return null;
            var d = NormalizeDigits(raw).Trim();
            if (d.Length != 14) return null;
            foreach (var c in d) if (c < '0' || c > '9') return null;
            return d;
        }

        public static bool IsNationalId(string? raw) => NormalizeFourteenDigits(raw) != null;

        // Plate = 1-3 Arabic letters + 1-4 digits (either order). Canonical output:
        // letters separated by single spaces, a space, then the digits ("أ ف ط 1234").
        // Returns null when invalid.
        public static string? NormalizePlate(string? raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return null;
            var s = NormalizeDigits(raw)
                .Replace(" ", "").Replace("-", "").Replace("ـ", "") // tatweel
                .Trim();

            string letters, digits;
            var m = PlateLettersFirst.Match(s);
            if (m.Success) { letters = m.Groups[1].Value; digits = m.Groups[2].Value; }
            else
            {
                m = PlateDigitsFirst.Match(s);
                if (!m.Success) return null;
                digits = m.Groups[1].Value; letters = m.Groups[2].Value;
            }

            var result = string.Join(" ", letters.Select(c => c.ToString())) + " " + digits;
            return result.Length <= PlateMaxLength ? result : null;
        }

        public static bool IsValidPlate(string? raw) => NormalizePlate(raw) != null;

        // Messages shared by the validators and the admin edit paths.
        public const string PhoneMessage = "رقم الموبايل لازم يكون رقم مصري صحيح من 11 رقم";
        public const string PlateMessage = "رقم اللوحة لازم يكون حروف عربي وأرقام زي: أ ف ط 1234";
        public const string NationalIdMessage = "رقم البطاقة لازم 14 رقم";
        public const string LicenseMessage = "رقم رخصة القيادة لازم 14 رقم";
    }
}
