using System;
using FluentValidation;
using Masafet_Elseka.Application.DTOs.AuthDTOs;
using Masafet_Elseka.Application.Validation;

namespace Masafet_Elseka.Infrastructure.Validations
{
    // Shared captain-signup rules. Egyptian mobile, 14-digit national id / licence,
    // plate required for gasoline scooters (ScooterType 0) and valid whenever given.
    internal static class DriverSignupRules
    {
        public static void Apply<T>(
            AbstractValidator<T> v,
            System.Linq.Expressions.Expression<Func<T, string?>> phone,
            System.Linq.Expressions.Expression<Func<T, string?>> nationalId,
            System.Linq.Expressions.Expression<Func<T, string?>> driverLicense,
            System.Linq.Expressions.Expression<Func<T, string?>> scooterLicense,
            Func<T, int> scooterType)
        {
            v.RuleFor(phone)
                .NotEmpty().WithMessage("يرجى إدخال رقم الهاتف")
                .Must(EgyptianFormats.IsValidPhone).WithMessage(EgyptianFormats.PhoneMessage);

            v.RuleFor(nationalId)
                .Must(EgyptianFormats.IsNationalId).WithMessage(EgyptianFormats.NationalIdMessage)
                .When(x => !string.IsNullOrWhiteSpace(nationalId.Compile()(x)));

            v.RuleFor(driverLicense)
                .Must(EgyptianFormats.IsNationalId).WithMessage(EgyptianFormats.LicenseMessage)
                .When(x => !string.IsNullOrWhiteSpace(driverLicense.Compile()(x)));

            v.RuleFor(scooterLicense)
                .NotEmpty().WithMessage("يرجى إدخال رقم لوحة السكوتر (بنزين)")
                .When(x => scooterType(x) == 0);

            v.RuleFor(scooterLicense)
                .Must(EgyptianFormats.IsValidPlate).WithMessage(EgyptianFormats.PlateMessage)
                .When(x => !string.IsNullOrWhiteSpace(scooterLicense.Compile()(x)));
        }
    }

    // Phone + OTP captain signup.
    public class PhoneRegisterDriverValidator : AbstractValidator<PhoneRegisterDriverDTO>
    {
        public PhoneRegisterDriverValidator()
        {
            DriverSignupRules.Apply(this,
                x => x.Phone, x => x.NationalId, x => x.DriverLicense, x => x.ScooterLicense,
                x => x.ScooterType);
        }
    }

    // Google / Apple captain signup (the second call that carries the signup form).
    // Rider login (GoogleTokenLoginDTO) is a different DTO and is not touched.
    public class GoogleTokenDriverValidator : AbstractValidator<GoogleTokenDriverDTO>
    {
        public GoogleTokenDriverValidator()
        {
            DriverSignupRules.Apply(this,
                x => x.Phone, x => x.NationalId, x => x.DriverLicense, x => x.ScooterLicense,
                x => x.ScooterType);
        }
    }
}
