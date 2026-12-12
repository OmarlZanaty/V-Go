using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Masafet_Elseka.Domain.Entities
{
    public class PricingRule
    {
        public int Id { get; set; }
        public decimal PricePerKm { get; set; } = 0;
        // Smallest fare for any trip (EGP). Admin-editable, default 15.
        [System.ComponentModel.DataAnnotations.Schema.Column(TypeName = "decimal(18,2)")]
        public decimal MinimumFare { get; set; } = 15;
        public decimal DriverCommissionPercentage { get; set; } = 0;
        public DateTime LastUpdated { get; set; }

        // Captain finance. Debt at or above CashLimit blocks the captain from going
        // online; 0 disables the lock. WarningPercent of the limit triggers a heads-up.
        [System.ComponentModel.DataAnnotations.Schema.Column(TypeName = "decimal(18,2)")]
        public decimal CashLimit { get; set; } = 1000;
        public int WarningPercent { get; set; } = 80;
        // Trips that ended before this moment are not posted to captain ledgers.
        public DateTime? LedgerStartAt { get; set; }

        // Daily wallet collection. At NoticeHour (Egypt time) captains who owe more than
        // the tolerance are asked to transfer; at DeadlineHour (the next day when it is
        // not after NoticeHour) anyone still above the tolerance is kept offline until
        // the receipt SMS confirms the transfer. Off until an admin enables it.
        public bool CollectionEnabled { get; set; }
        public int CollectionNoticeHour { get; set; } = 20;
        public int CollectionDeadlineHour { get; set; } = 0;
        [System.ComponentModel.DataAnnotations.Schema.Column(TypeName = "decimal(18,2)")]
        public decimal CollectionTolerance { get; set; } = 50;

        public bool FreeRidesEnabled { get; set; } = true;
        public int FreeRidesPerRider { get; set; } = 2;
        public int FreeRidesRiderLimit { get; set; } = 100;

    }
}
