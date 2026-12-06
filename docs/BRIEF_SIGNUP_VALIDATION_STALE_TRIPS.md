# Brief: captain signup validation + stale trips (2026-12-06)

Read `D:/Projects/V-Go/FOLLOWUP.md` first (last entry = diagnosis). Append your own entry at the bottom when done.
Rules: edits only. NO builds, NO `dotnet`/`flutter`/`npm run build` on this PC, NO commits, NO deploy, NO prod DB access.
Keep changes narrow; touch only the files named (plus new files you need).

## A. Backend (D:/Projects/V-Go/Backend, .NET, FluentValidation)
Problem: captain signup has no validation. `PhoneRegisterDriverDTO` (AuthService.RegisterDriverWithPhoneAsync, ~line 496)
and the driver part of `GoogleTokenLoginDTO` (AuthService.GoogleTokenLoginAsync ~1106 / helper ~1217) are never validated.
Only `RegisterDTO` has `Validations/RegisterValidator.cs`.

1. New shared helper `Masafet_Elseka.Application/Validation/EgyptianFormats.cs` (static):
   - `NormalizePhone(string?)`: Arabic-Indic digits -> ASCII, strip spaces/dashes; `0020`/`20` -> `+20`; `01..` -> `+201..`.
     Valid only if `^\+201[0125]\d{8}$`. Check how phones are stored today (they are stored as `+20...`) and keep that.
   - `IsNationalId` / licence number: exactly 14 digits (after digit normalization).
   - `NormalizePlate(string?)`: Arabic-Indic digits -> ASCII, remove spaces/dashes, accept letters-then-digits or
     digits-then-letters; valid = 1-3 Arabic letters `[\u0621-\u064A]` + 1-4 digits. Canonical form: letters
     separated by single spaces, then a space, then digits, e.g. `أ ف ط 1234`. Return null if invalid. Max 20 chars (DB column).
2. New validators in `Masafet_Elseka.Infrastructure/Validations/`: `PhoneRegisterDriverValidator`, and rules for the
   driver path of `GoogleTokenLoginDTO` (only when the request is a driver/captain signup with those fields present —
   read the code to see how driver vs client is decided; do not break client Google/Apple login).
   Rules: phone valid Egyptian mobile; NationalId 14 digits when given; DriverLicense 14 digits when given;
   ScooterLicense required when ScooterType == 0 (gasoline) and must be a valid plate; optional for electric (1) but valid if given.
   Arabic messages, e.g. «رقم الموبايل لازم يكون رقم مصري صحيح من 11 رقم», «رقم اللوحة لازم يكون حروف عربي وأرقام زي: أ ف ط 1234», «رقم البطاقة لازم 14 رقم».
3. Call them in AuthService like RegisterValidator is used (~line 91): return the existing error Response shape with the first message.
   Store the NORMALIZED phone and plate.
4. Admin/driver update paths that write `Scooter.License` or the phone (DriverUpdateDTO, UpdateAllDTO in UserService ~559,
   any admin captain edit): same plate/phone/national-id checks when the field is sent, so the admin can fix old records
   but cannot save new bad ones. Do NOT touch existing DB rows.
5. Stale trips: new hosted service `Services/TripService/StaleTripExpiryService.cs` (follow the pattern of
   `PaymentService/PreAuthExpiryService.cs`, register it the same way in Program.cs). Every 10 min: trips with
   Status Accepted(2) or Arrived(3) and CreatedAt older than 3 hours -> Status Canceled(6), CancelReason
   «إلغاء تلقائي: الرحلة لم تبدأ خلال 3 ساعات». No ledger/commission entry. Release whatever the normal cancel path
   releases (driver busy/online state, pre-auth hold if any) — reuse the existing cancel logic in TripService if it can be
   called without a user context; otherwise mirror its side effects. Make the 3 h configurable via the existing AppSettings
   pattern if there is one, else a const. Use RowVersion/concurrency the same way other trip updates do.
6. Tests in `tests/Masafet_Elseka.Tests/`: phone (valid 010/011/012/015, +20 form, Arabic digits; invalid 10-digit, 014, letters),
   plate (valid `أ ف ط 1234`, `أفط1234`, `1234 أ ف ط`, Arabic digits; invalid 14-digit number, letters only, 4 letters, 5 digits),
   national id 14 digits, and the stale-trip selection rule (pure function for the cutoff so it is testable).

## B. Admin (D:/Projects/V-Go/V-Go-Admin, Next.js, separate local git repo)
`app/(dashboard)/rides/[id]/page.tsx` ~line 105 shows only «تاريخ الطلب». Add «بداية الرحلة» and «نهاية الرحلة» rows
(from the trip's start/end time — check the admin API response / backend admin trip DTO; if the DTO lacks them, add
StartTime/EndTime to that backend DTO + mapping) and the cancel reason when present. Same formatDate helper.

## C. Captain app (D:/Projects/V-Go/V-GoCaptain, Flutter) — edits only, no build
`lib/features/auth/presentation/views/phone_driver_signup_view.dart` ~lines 63-91: phone must be a valid Egyptian
mobile (11 digits starting 010/011/012/015, or +20 form); national id and driver licence 14 digits when filled; plate
required for gasoline and must match letters+digits (same rule as backend); same Arabic messages. Add a hint text
on the plate field «مثال: أ ف ط 1234». Also check `features/verification/presentation/views/verification_view.dart`
if it lets the captain edit these fields — apply the same checks.

## Report back
List every file changed, what each change does, test names added, and anything you could not do.
