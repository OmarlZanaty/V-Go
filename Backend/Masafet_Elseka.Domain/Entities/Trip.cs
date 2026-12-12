using Masafet_Elseka.Domain.Enums;
using System;
using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.ComponentModel.DataAnnotations.Schema;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Masafet_Elseka.Domain.Entities
{
    public class Trip
    {
        public string Id { get; set; }
        public decimal Price { get; set; }
        public double StartLat { get; set; }
        public double StartLng { get; set; }
        public double EndLat { get; set; }
        public double EndLng { get; set; }
        public double DistanceInKm { get; set; }
        public string? StartAddress { get; set;}
        public string? EndAddress { get; set; }
        public DateTime CreatedAt { get; set; }
        // When the trip (re-)entered Pending (created, or put back after a captain cancelled).
        // The pending-timeout sweep measures from here; falls back to CreatedAt when null.
        public DateTime? PendingSince { get; set; }
        public DateTime? StartTime { get; set; }
        public DateTime? EndTime { get; set; }
        public TripStatus Status { get; set; }

        // Payment method chosen by the client at request time: "Cash" or "Visa".
        // Drives the cash-vs-visa flow (cash = captain confirms at end; visa =
        // client pays online once the ride starts).
        public string PaymentMethod { get; set; } = "Cash";
        public bool IsFreeRide { get; set; }

        // The offer applied to this trip and what it took off the fare (the
        // company pays it). The rider pays Price - DiscountAmount.
        public int? PromotionId { get; set; }
        public decimal DiscountAmount { get; set; }
        public virtual Promotion? Promotion { get; set; }

        // Why the trip was cancelled (rider-supplied). Null unless cancelled.
        public string? CancelReason { get; set; }

        [Timestamp]
        public byte[] RowVersion { get; set; }

        public virtual Chat? Chat { get; set; }
        public virtual ICollection<Payment> Payment { get; set; } = new List<Payment>();
        public virtual ICollection<Rate> UserRates { get; set; }
        public virtual ICollection<UserTrip> UserTrips { get; set; } = new List<UserTrip>();


    }
}
