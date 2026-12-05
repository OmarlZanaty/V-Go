namespace Masafet_Elseka.Application.DTOs.AppVersion
{
    // What the apps read on start / resume (anonymous).
    public class AppVersionDTO
    {
        public string MinVersion { get; set; } = string.Empty;
        public string LatestVersion { get; set; } = string.Empty;
        public string UpdateUrl { get; set; } = string.Empty;
        public string Message { get; set; } = string.Empty;
    }

    public class AppVersionAdminDTO : AppVersionDTO
    {
        public string App { get; set; } = string.Empty;
        public string Platform { get; set; } = string.Empty;
        public DateTime? UpdatedAt { get; set; }
    }

    public class AppVersionUpdateDTO : AppVersionDTO
    {
        public string App { get; set; } = string.Empty;
        public string Platform { get; set; } = string.Empty;
    }
}
