namespace Masafet_Elseka.Application.DTOs.Chat
{
    // Rider <-> captain chat of one trip. Ids are strings (trip and message ids are GUID strings).
    public class TripChatMessageDto
    {
        public string Id { get; set; } = string.Empty;
        public string TripId { get; set; } = string.Empty;
        public string SenderId { get; set; } = string.Empty;
        public string SenderRole { get; set; } = "Client"; // "Client" | "Driver"
        public string Content { get; set; } = string.Empty;
        public DateTime SentAt { get; set; }
    }

    public class SendChatMessageDTO
    {
        public string Content { get; set; } = string.Empty;
    }

    // Captain <-> back-office thread (one per captain).
    public class DriverAdminMessageDto
    {
        public string Id { get; set; } = string.Empty;
        public string DriverId { get; set; } = string.Empty;
        public string SenderId { get; set; } = string.Empty;
        public bool FromAdmin { get; set; }
        public string SenderName { get; set; } = string.Empty;
        public string Content { get; set; } = string.Empty;
        public DateTime SentAt { get; set; }
        public bool Read { get; set; }
    }

    public class DriverAdminThreadDto
    {
        public string DriverId { get; set; } = string.Empty;
        public string DriverName { get; set; } = string.Empty;
        public string? DriverPhone { get; set; }
        public string? LastMessage { get; set; }
        public DateTime? LastAt { get; set; }
        public int Unread { get; set; }
    }
}
