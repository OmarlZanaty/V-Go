import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_spinkit/flutter_spinkit.dart';
import 'package:toastification/toastification.dart';

import '../../../../core/routing/routes.dart';
import '../../../../core/theming/app_colors.dart';
import '../../../../core/theming/app_style.dart';
import '../../../../core/utils/widgets/password_field.dart';
import '../logic/phone_auth_cubit/phone_auth_cubit.dart';

/// Captain (driver) sign-up after phone verification — no password. Collects
/// name, optional email, national id, driver license, and scooter info.
class PhoneDriverSignupView extends StatefulWidget {
  const PhoneDriverSignupView({super.key, required this.phone});
  final String phone;

  @override
  State<PhoneDriverSignupView> createState() => _PhoneDriverSignupViewState();
}

class _PhoneDriverSignupViewState extends State<PhoneDriverSignupView> {
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _nationalId = TextEditingController();
  final _driverLicense = TextEditingController();
  final _scooterLicense = TextEditingController();
  String? _gender; // required: nothing chosen by default
  int _scooterType = 0; // 0 = Gasoline, 1 = Electric

  // Native sign-ups have no phone in state and use a provider token, so
  // they skip the password fields.
  bool get _isNativeSignIn => widget.phone.isEmpty;

  @override
  void dispose() {
    _password.dispose();
    _confirm.dispose();
    _name.dispose();
    _phone.dispose();
    _email.dispose();
    _nationalId.dispose();
    _driverLicense.dispose();
    _scooterLicense.dispose();
    super.dispose();
  }

  void _toast(String msg) {
    toastification.show(
      context: context,
      type: ToastificationType.error,
      style: ToastificationStyle.fillColored,
      title: Text(msg, style: AppStyle.body),
      autoCloseDuration: const Duration(seconds: 4),
      alignment: Alignment.bottomCenter,
    );
  }

  // Arabic-Indic digits (٠-٩, ۰-۹) -> ASCII, then keep only digits.
  static String _digitsOnly(String s) {
    final sb = StringBuffer();
    for (final r in s.runes) {
      if (r >= 0x0660 && r <= 0x0669) {
        sb.writeCharCode(0x30 + r - 0x0660);
      } else if (r >= 0x06F0 && r <= 0x06F9) {
        sb.writeCharCode(0x30 + r - 0x06F0);
      } else if (r >= 0x30 && r <= 0x39) {
        sb.writeCharCode(r);
      }
    }
    return sb.toString();
  }

  // Egyptian mobile: 010/011/012/015 + 8 digits, local (01...) or +20 form.
  static bool _isValidEgyptianPhone(String raw) {
    var p = raw.replaceAll(RegExp(r'[\s\-]'), '');
    if (p.startsWith('+')) {
      p = '+${_digitsOnly(p)}';
    } else {
      p = _digitsOnly(p);
    }
    if (p.startsWith('0020')) p = '+20${p.substring(4)}';
    if (p.startsWith('20') && p.length == 12) p = '+$p';
    if (p.startsWith('01')) p = '+20${p.substring(1)}';
    return RegExp(r'^\+201[0125]\d{8}$').hasMatch(p);
  }

  // Plate: 1-3 Arabic letters + 1-4 digits, either order (spaces/dashes ignored).
  static bool _isValidPlate(String raw) {
    final s = raw
        .replaceAll(RegExp(r'[\s\-ـ]'), '')
        .runes
        .map((r) {
          if (r >= 0x0660 && r <= 0x0669) return 0x30 + r - 0x0660;
          if (r >= 0x06F0 && r <= 0x06F9) return 0x30 + r - 0x06F0;
          return r;
        })
        .map(String.fromCharCode)
        .join();
    return RegExp(r'^[ء-ي]{1,3}\d{1,4}$').hasMatch(s) ||
        RegExp(r'^\d{1,4}[ء-ي]{1,3}$').hasMatch(s);
  }

  void _submit(PhoneAuthCubit cubit) {
    FocusManager.instance.primaryFocus?.unfocus();
    if (!_isNativeSignIn) {
      if (_password.text.length < 6) {
        return _toast('كلمة المرور يجب ألا تقل عن 6 أحرف.');
      }
      if (_password.text != _confirm.text) {
        return _toast('كلمتا المرور غير متطابقتين.');
      }
    }
    if (_name.text.trim().length < 2) return _toast('يرجى إدخال الاسم.');
    if (!_isValidEgyptianPhone(_isNativeSignIn ? _phone.text : widget.phone)) {
      return _toast('رقم الموبايل لازم يكون رقم مصري صحيح من 11 رقم');
    }
    if (_gender == null) return _toast('اختار النوع (ذكر أو أنثى).');
    if (_nationalId.text.trim().isNotEmpty &&
        _digitsOnly(_nationalId.text).length != 14) {
      return _toast('رقم البطاقة لازم 14 رقم');
    }
    if (_driverLicense.text.trim().isNotEmpty &&
        _digitsOnly(_driverLicense.text).length != 14) {
      return _toast('رقم رخصة القيادة لازم 14 رقم');
    }
    if (_scooterType == 0 && _scooterLicense.text.trim().isEmpty) {
      return _toast('يرجى إدخال رقم لوحة السكوتر (بنزين).');
    }
    if (_scooterLicense.text.trim().isNotEmpty &&
        !_isValidPlate(_scooterLicense.text)) {
      return _toast('رقم اللوحة لازم يكون حروف عربي وأرقام زي: أ ف ط 1234');
    }
    final fullName = _name.text.trim();
    final email = _email.text.trim().isEmpty ? null : _email.text.trim();
    final nationalId = _nationalId.text.trim().isEmpty
        ? null
        : _nationalId.text.trim();
    final driverLicense = _driverLicense.text.trim().isEmpty
        ? null
        : _driverLicense.text.trim();
    final scooterLicense = _scooterLicense.text.trim().isEmpty
        ? null
        : _scooterLicense.text.trim();

    if (_isNativeSignIn) {
      // Came from native sign-in (no phone number, no password).
      cubit.registerDriverWithNativeToken(
        fullName: fullName,
        phone: _phone.text.trim(),
        email: email,
        gender: _gender,
        nationalId: nationalId,
        driverLicense: driverLicense,
        scooterType: _scooterType,
        scooterLicense: scooterLicense,
      );
    } else {
      cubit.registerDriver(
        password: _password.text,
        fullName: fullName,
        email: email,
        gender: _gender,
        nationalId: nationalId,
        driverLicense: driverLicense,
        scooterType: _scooterType,
        scooterLicense: scooterLicense,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('إنشاء حساب كابتن')),
      body: SafeArea(
        child: BlocConsumer<PhoneAuthCubit, PhoneAuthState>(
          listener: (context, state) {
            if (state.status == PhoneAuthStatus.loginSuccess) {
              Navigator.of(context).pushNamedAndRemoveUntil(
                Routes.captainHomeViewRoute,
                (route) => false,
                arguments: {'openVerificationOnStart': true},
              );
            } else if (state.status == PhoneAuthStatus.failure) {
              _toast(state.errorMessage);
            }
          },
          builder: (context, state) {
            final busy = state.status == PhoneAuthStatus.authenticating;
            return SingleChildScrollView(
              padding: EdgeInsets.symmetric(horizontal: 24.w, vertical: 20.h),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    _isNativeSignIn
                        ? 'إكمال بيانات الكابتن'
                        : 'رقم الهاتف: ${widget.phone}',
                    style: AppStyle.hint,
                  ),
                  SizedBox(height: 16.h),
                  if (!_isNativeSignIn) ...[
                    PasswordField(controller: _password, hint: 'كلمة المرور'),
                    SizedBox(height: 12.h),
                    PasswordField(
                      controller: _confirm,
                      hint: 'تأكيد كلمة المرور',
                    ),
                    SizedBox(height: 12.h),
                  ],
                  _field(_name, 'الاسم بالكامل', Icons.person_outline),
                  SizedBox(height: 12.h),
                  if (_isNativeSignIn) ...[
                    // Riders need it to call the captain during a trip.
                    _field(
                      _phone,
                      'رقم الهاتف',
                      Icons.phone_outlined,
                      keyboard: TextInputType.phone,
                    ),
                    SizedBox(height: 12.h),
                  ],
                  _field(
                    _email,
                    'البريد الإلكتروني (اختياري)',
                    Icons.email_outlined,
                    keyboard: TextInputType.emailAddress,
                  ),
                  SizedBox(height: 12.h),
                  _field(
                    _nationalId,
                    'الرقم القومي',
                    Icons.badge_outlined,
                    keyboard: TextInputType.number,
                  ),
                  SizedBox(height: 12.h),
                  _field(_driverLicense, 'رخصة القيادة', Icons.card_membership),
                  SizedBox(height: 12.h),
                  DropdownButtonFormField<int>(
                    value: _scooterType,
                    dropdownColor: AppColors.darkGrey,
                    style: AppStyle.body,
                    decoration: _decoration('نوع السكوتر', Icons.two_wheeler),
                    items: const [
                      DropdownMenuItem(value: 0, child: Text('بنزين')),
                      DropdownMenuItem(value: 1, child: Text('كهرباء')),
                    ],
                    onChanged: (v) => setState(() => _scooterType = v ?? 0),
                  ),
                  SizedBox(height: 12.h),
                  _field(
                    _scooterLicense,
                    'رقم لوحة السكوتر (مثال: أ ف ط 1234)',
                    Icons.confirmation_number_outlined,
                  ),
                  SizedBox(height: 12.h),
                  Text('النوع (مطلوب)', style: AppStyle.hint),
                  Row(
                    children: [
                      Expanded(
                        child: RadioListTile<String>(
                          value: 'Male',
                          groupValue: _gender,
                          title: const Text('ذكر'),
                          activeColor: AppColors.primary,
                          contentPadding: EdgeInsets.zero,
                          onChanged: (v) => setState(() => _gender = v),
                        ),
                      ),
                      Expanded(
                        child: RadioListTile<String>(
                          value: 'Female',
                          groupValue: _gender,
                          title: const Text('أنثى'),
                          activeColor: AppColors.primary,
                          contentPadding: EdgeInsets.zero,
                          onChanged: (v) => setState(() => _gender = v),
                        ),
                      ),
                    ],
                  ),
                  SizedBox(height: 20.h),
                  SizedBox(
                    height: 52.h,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14.r),
                        ),
                      ),
                      onPressed: busy
                          ? null
                          : () => _submit(context.read<PhoneAuthCubit>()),
                      child: busy
                          ? const SpinKitThreeBounce(
                              color: AppColors.black,
                              size: 22,
                            )
                          : Text('إنشاء الحساب', style: AppStyle.button),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _field(
    TextEditingController c,
    String hint,
    IconData icon, {
    TextInputType? keyboard,
    bool obscure = false,
  }) {
    return TextField(
      controller: c,
      keyboardType: keyboard,
      obscureText: obscure,
      style: AppStyle.body,
      decoration: _decoration(hint, icon),
    );
  }

  InputDecoration _decoration(String hint, IconData icon) {
    return InputDecoration(
      hintText: hint,
      hintStyle: AppStyle.hint,
      prefixIcon: Icon(icon, color: AppColors.grey),
      filled: true,
      fillColor: AppColors.darkGrey,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14.r),
        borderSide: BorderSide.none,
      ),
    );
  }
}
