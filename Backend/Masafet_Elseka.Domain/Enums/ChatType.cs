using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Masafet_Elseka.Domain.Enums
{
    public enum ChatType
    {
        TripChat,
        SupportChat,
        // Captain <-> back-office thread (one per captain). Appended: stored as int.
        DriverAdmin,
    }
}
