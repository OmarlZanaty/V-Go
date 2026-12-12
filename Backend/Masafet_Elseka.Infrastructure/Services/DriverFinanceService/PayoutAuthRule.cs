namespace Masafet_Elseka.Infrastructure.Services.DriverFinanceService
{
    public enum PayoutAuthMode { None, Password, Google, Apple }

    // How a captain re-authenticates before changing the payout account. Pure, so it is unit tested.
    public static class PayoutAuthRule
    {
        // Accounts with a password keep the password check. Accounts without one (Google /
        // Apple sign-up) must present a fresh ID token of that provider.
        public static PayoutAuthMode Decide(bool hasPassword, string? password, string? googleIdToken, string? appleIdentityToken)
        {
            if (hasPassword)
                return string.IsNullOrEmpty(password) ? PayoutAuthMode.None : PayoutAuthMode.Password;
            if (!string.IsNullOrWhiteSpace(googleIdToken)) return PayoutAuthMode.Google;
            if (!string.IsNullOrWhiteSpace(appleIdentityToken)) return PayoutAuthMode.Apple;
            return PayoutAuthMode.None;
        }

        public static bool EmailMatches(string? accountEmail, string? tokenEmail) =>
            !string.IsNullOrWhiteSpace(accountEmail) && !string.IsNullOrWhiteSpace(tokenEmail) &&
            string.Equals(accountEmail.Trim(), tokenEmail.Trim(), StringComparison.OrdinalIgnoreCase);

        // The sign-in provider is not stored on the account; use Identity logins when present,
        // Apple's private-relay address as a hint, else unknown (null).
        public static string? InferProvider(IEnumerable<string> loginProviders, string? email)
        {
            foreach (var p in loginProviders)
            {
                if (p.Contains("google", StringComparison.OrdinalIgnoreCase)) return "google";
                if (p.Contains("apple", StringComparison.OrdinalIgnoreCase)) return "apple";
            }
            if (email != null && email.EndsWith("@privaterelay.appleid.com", StringComparison.OrdinalIgnoreCase)) return "apple";
            return null;
        }
    }
}
