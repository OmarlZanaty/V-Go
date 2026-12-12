using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Masafet_Elseka.Application.DTOs.PricingRule
{
    public class PricingRuleDTO
    {
        public decimal PricePerKillo { get; set; }
        // null = keep the current minimum fare. Allowed 0..1000.
        public decimal? MinimumFare { get; set; }
    }
}
