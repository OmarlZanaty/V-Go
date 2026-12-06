using Masafet_Elseka.Application.DTOs.AuthDTOs;
using Masafet_Elseka.Application.Validation;
using Masafet_Elseka.Domain.Enums;
using Masafet_Elseka.Infrastructure.Services.TripService;
using Masafet_Elseka.Infrastructure.Validations;
using Xunit;

namespace Masafet_Elseka.Tests
{
    public class SignupValidationTests
    {
        // ---------- phone ----------
        [Theory]
        [InlineData("01012345678", "+201012345678")]
        [InlineData("01112345678", "+201112345678")]
        [InlineData("01212345678", "+201212345678")]
        [InlineData("01512345678", "+201512345678")]
        [InlineData("+201012345678", "+201012345678")]
        [InlineData("00201012345678", "+201012345678")]
        [InlineData("201012345678", "+201012345678")]
        [InlineData("010 1234-5678", "+201012345678")]
        [InlineData("٠١٠١٢٣٤٥٦٧٨", "+201012345678")]
        public void Phone_valid_is_normalized(string input, string expected)
            => Assert.Equal(expected, EgyptianFormats.NormalizePhone(input));

        [Theory]
        [InlineData("0101234567")]      // 10 digits
        [InlineData("01412345678")]     // 014 not a mobile prefix
        [InlineData("0101234abcd")]
        [InlineData("abc")]
        [InlineData("")]
        [InlineData(null)]
        [InlineData("+2012053126")]     // the short number found in prod
        public void Phone_invalid_is_null(string? input)
            => Assert.Null(EgyptianFormats.NormalizePhone(input));

        // ---------- national id / licence ----------
        [Theory]
        [InlineData("29901011234567")]
        [InlineData("٢٩٩٠١٠١١٢٣٤٥٦٧")]
        public void NationalId_14_digits_is_valid(string input)
            => Assert.True(EgyptianFormats.IsNationalId(input));

        [Theory]
        [InlineData("2990101123456")]    // 13
        [InlineData("299010112345678")]  // 15
        [InlineData("2990101123456a")]
        [InlineData("")]
        [InlineData(null)]
        public void NationalId_other_is_invalid(string? input)
            => Assert.False(EgyptianFormats.IsNationalId(input));

        // ---------- plate ----------
        [Theory]
        [InlineData("أ ف ط 1234", "أ ف ط 1234")]
        [InlineData("أفط1234", "أ ف ط 1234")]
        [InlineData("1234 أ ف ط", "أ ف ط 1234")]
        [InlineData("أ ف ط ١٢٣٤", "أ ف ط 1234")]
        [InlineData("أ-ف-ط-1234", "أ ف ط 1234")]
        [InlineData("س 5", "س 5")]
        public void Plate_valid_is_canonical(string input, string expected)
            => Assert.Equal(expected, EgyptianFormats.NormalizePlate(input));

        [Theory]
        [InlineData("29901011234567")]   // a national id number
        [InlineData("أ ف ط")]            // letters only
        [InlineData("أ ب ج د 1234")]     // 4 letters
        [InlineData("أ ف ط 12345")]      // 5 digits
        [InlineData("ABC 1234")]         // latin letters
        [InlineData("")]
        [InlineData(null)]
        public void Plate_invalid_is_null(string? input)
            => Assert.Null(EgyptianFormats.NormalizePlate(input));

        // ---------- validators ----------
        private static PhoneRegisterDriverDTO Phone(int type = 1, string? plate = null, string phone = "01012345678",
            string? nid = "29901011234567", string? lic = "29901011234567")
            => new() { Phone = phone, Password = "x", FullName = "n", ScooterType = type, ScooterLicense = plate, NationalId = nid, DriverLicense = lic };

        [Fact]
        public void Validator_accepts_electric_without_plate() =>
            Assert.True(new PhoneRegisterDriverValidator().Validate(Phone(1, null)).IsValid);

        [Fact]
        public void Validator_requires_plate_for_gasoline() =>
            Assert.False(new PhoneRegisterDriverValidator().Validate(Phone(0, null)).IsValid);

        [Fact]
        public void Validator_accepts_gasoline_with_good_plate() =>
            Assert.True(new PhoneRegisterDriverValidator().Validate(Phone(0, "أ ف ط 1234")).IsValid);

        [Fact]
        public void Validator_rejects_bad_plate_even_for_electric() =>
            Assert.False(new PhoneRegisterDriverValidator().Validate(Phone(1, "29901011234567")).IsValid);

        [Fact]
        public void Validator_rejects_bad_phone_and_ids()
        {
            var v = new PhoneRegisterDriverValidator();
            Assert.False(v.Validate(Phone(phone: "0101234567")).IsValid);
            Assert.False(v.Validate(Phone(nid: "123")).IsValid);
            Assert.False(v.Validate(Phone(lic: "123")).IsValid);
        }

        [Fact]
        public void Google_driver_validator_uses_same_rules()
        {
            var v = new GoogleTokenDriverValidator();
            Assert.True(v.Validate(new GoogleTokenDriverDTO { Phone = "+201012345678", ScooterType = 0, ScooterLicense = "أفط1234" }).IsValid);
            Assert.False(v.Validate(new GoogleTokenDriverDTO { Phone = "+201012345678", ScooterType = 0, ScooterLicense = "1234" }).IsValid);
            Assert.False(v.Validate(new GoogleTokenDriverDTO { Phone = "123", ScooterType = 1 }).IsValid);
        }

        // ---------- stale trips ----------
        private static readonly DateTime Now = new(2026, 12, 6, 12, 0, 0);
        private static readonly TimeSpan Age = TimeSpan.FromHours(3);

        [Theory]
        [InlineData(TripStatus.Accepted, -181, true)]
        [InlineData(TripStatus.Arrived, -181, true)]
        [InlineData(TripStatus.Accepted, -179, false)]   // not old enough
        [InlineData(TripStatus.Pending, -600, false)]
        [InlineData(TripStatus.InProgress, -600, false)]
        [InlineData(TripStatus.Completed, -600, false)]
        [InlineData(TripStatus.Canceled, -600, false)]
        public void Stale_rule_selects_only_old_accepted_or_arrived(TripStatus status, int minutesFromNow, bool expected)
            => Assert.Equal(expected, StaleTripRule.IsStale(status, Now.AddMinutes(minutesFromNow), Now, Age));

        [Fact]
        public void Stale_cutoff_is_now_minus_age() =>
            Assert.Equal(Now.AddHours(-3), StaleTripRule.Cutoff(Now, Age));
    }
}
