import '../../../../core/utils/price_format.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:v_go_captain/core/maps/csb_map.dart';
import 'package:toastification/toastification.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../core/services/location_service.dart';
import '../../../../core/theming/app_colors.dart';
import '../../../../core/theming/app_style.dart';
import '../../../../core/utils/app_constants.dart';
import '../../../../core/utils/payment_method_badge.dart';
import '../../../navigation/screens/navigation_screen.dart';
import '../../../trip_chat/presentation/trip_chat_button.dart';
import '../logic/cubit/captain_home_cubit.dart';

/// Panel shown while a trip is being served. The primary button advances the
/// trip through its stages: accepted -> arrived -> in progress -> completed.
class ActiveTripPanel extends StatelessWidget {
  const ActiveTripPanel({super.key, required this.state});
  final CaptainHomeState state;

  @override
  Widget build(BuildContext context) {
    final cubit = context.read<CaptainHomeCubit>();
    final trip = state.activeTrip!;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _stageHeader(),
        SizedBox(height: 20.h),
        // Scrollable middle so the panel never overflows when the visa banner /
        // long addresses make the content taller than the available height.
        Expanded(
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: EdgeInsets.all(18.w),
                  decoration: BoxDecoration(
                    color: AppColors.darkGrey,
                    borderRadius: BorderRadius.circular(18.r),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _row(Icons.person, trip.client.fullName),
                      SizedBox(height: 8.h),
                      _phoneRow(trip.client.phoneNumber, trip.tripId, trip.client.fullName),
                      SizedBox(height: 8.h),
                      _row(Icons.my_location, trip.start.displayAddress,
                          color: AppColors.success),
                      SizedBox(height: 8.h),
                      _row(Icons.location_on, trip.end.displayAddress,
                          color: AppColors.primaryOrange),
                    ],
                  ),
                ),
                SizedBox(height: 12.h),
                if (trip.isFreeRide)
                  const FreeRideBadge()
                else
                  PaymentMethodBadge(method: trip.paymentMethod),
                if (trip.hasDiscount) ...[
                  SizedBox(height: 12.h),
                  DiscountBadge(
                    discount: trip.discountAmount,
                    riderPrice: trip.riderPrice,
                    isVisa: trip.isVisa,
                  ),
                ],
                if (!trip.isFreeRide && trip.isVisa) ...[
                  SizedBox(height: 12.h),
                  _visaPaymentStatus(),
                ],
                SizedBox(height: 12.h),
                _priceBanner(),
                SizedBox(height: 12.h),
                SizedBox(
                  height: 48.h,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      // Solid dark fill so the yellow label is legible over the map.
                      backgroundColor: AppColors.darkGrey,
                      foregroundColor: AppColors.primary,
                      side: const BorderSide(color: AppColors.primary),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14.r),
                      ),
                    ),
                    onPressed: () => _openNavigation(context, state),
                    icon: Icon(Icons.navigation_outlined, size: 20.r),
                    label: Text(
                      state.stage == TripStage.inProgress
                          ? 'الملاحة إلى الوجهة'
                          : 'الملاحة إلى العميل',
                      style: AppStyle.body.copyWith(color: AppColors.primary),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        SizedBox(height: 12.h),
        SizedBox(
          height: 54.h,
          child: ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.primary,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14.r),
              ),
            ),
            onPressed: state.isBusy ? null : _onPressed(cubit, state),
            child: state.isBusy
                ? const CircularProgressIndicator(
                    strokeWidth: 2, color: AppColors.black)
                : Text(_buttonLabel(state), style: AppStyle.button),
          ),
        ),
        if (state.stage == TripStage.accepted || state.stage == TripStage.arrived)
          TextButton(
            onPressed: state.isBusy
                ? null
                : () async {
                    final confirmed = await showDialog<bool>(
                      context: context,
                      builder: (dialogContext) => AlertDialog(
                        title: const Text('إلغاء الرحلة؟'),
                        content: const Text('سيتم إعادة الطلب لكباتن آخرين'),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dialogContext, false),
                            child: const Text('رجوع'),
                          ),
                          TextButton(
                            onPressed: () => Navigator.pop(dialogContext, true),
                            child: const Text('تأكيد الإلغاء'),
                          ),
                        ],
                      ),
                    );
                    if (confirmed == true && context.mounted &&
                        cubit.state.activeTrip?.tripId == trip.tripId) {
                      await cubit.cancelActiveTrip();
                    }
                  },
            child: Text(
              'إلغاء الرحلة',
              style: AppStyle.body.copyWith(color: AppColors.danger),
            ),
          ),
        // Visa escape hatch: if the client never completes the card payment, the
        // captain must still be able to finish and move on. Only at the settle
        // stage, and only while still unpaid.
        if (state.stage == TripStage.completed &&
            (state.activeTrip?.isVisa ?? false) &&
            !state.activeTripPaid)
          TextButton(
            onPressed: state.isBusy ? null : cubit.markVisaRefusedAndFinish,
            child: Text(
              'العميل رفض الدفع',
              style: AppStyle.body.copyWith(color: AppColors.danger),
            ),
          ),
      ],
    );
  }

  /// Live payment indicator for visa trips — green once the client's card
  /// payment lands, amber while still pending. Updates from TripPaymentUpdated.
  Widget _visaPaymentStatus() {
    final paid = state.activeTripPaid;
    final color = paid ? AppColors.success : AppColors.primaryOrange;
    return Container(
      padding: EdgeInsets.symmetric(vertical: 10.h, horizontal: 14.w),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(14.r),
        border: Border.all(color: color, width: 1.2),
      ),
      child: Row(
        children: [
          Icon(paid ? Icons.check_circle : Icons.hourglass_top,
              color: color, size: 20.r),
          SizedBox(width: 10.w),
          Expanded(
            child: Text(
              paid
                  ? 'تم استلام دفع العميل عبر فيزا'
                  : 'بانتظار دفع العميل عبر فيزا',
              style: AppStyle.body.copyWith(color: AppColors.white),
            ),
          ),
        ],
      ),
    );
  }

  /// Big, clear fare display. Emphasised once the ride ends so the captain
  /// sees exactly how much to collect.
  Widget _priceBanner() {
    final trip = state.activeTrip;
    // With an offer discount the rider pays less; the company covers the rest.
    final price = trip?.riderPrice ?? 0;
    final isFreeRide = trip?.isFreeRide ?? false;
    final isCompleted = state.stage == TripStage.completed;
    late final String title;
    if (isFreeRide && isCompleted) {
      title = 'رحلة مجانية';
    } else if (isCompleted) {
      title = 'المبلغ المطلوب';
    } else {
      title = 'قيمة الرحلة';
    }
    return Container(
      width: double.infinity,
      padding: EdgeInsets.symmetric(vertical: isCompleted ? 16.h : 12.h),
      decoration: BoxDecoration(
        color: AppColors.primary.withValues(alpha: isCompleted ? 0.20 : 0.12),
        borderRadius: BorderRadius.circular(16.r),
        border: Border.all(color: AppColors.primary, width: 1.5),
      ),
      child: Column(
        children: [
          Text(
            title,
            style: AppStyle.hint.copyWith(color: AppColors.black),
          ),
          SizedBox(height: 4.h),
          if (isFreeRide && isCompleted)
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 12.w),
              child: Text(
                'متحصّلش فلوس من العميل — نصيبك هيتضاف لرصيدك',
                textAlign: TextAlign.center,
                style: AppStyle.body.copyWith(color: AppColors.black),
              ),
            )
          else
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  '${formatEgp(price)}',
                  style: GoogleFonts.cairo(
                    fontSize: isCompleted ? 40.sp : 28.sp,
                    fontWeight: FontWeight.bold,
                    color: AppColors.black,
                  ),
                ),
                SizedBox(width: 6.w),
                Text(
                  'ج.م',
                  style: GoogleFonts.cairo(
                    fontSize: isCompleted ? 20.sp : 16.sp,
                    fontWeight: FontWeight.bold,
                    color: AppColors.black,
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _stageHeader() {
    return Container(
      padding: EdgeInsets.symmetric(vertical: 12.h, horizontal: 16.w),
      decoration: BoxDecoration(
        // Solid dark background so the status stays readable over the light map
        // (the old translucent yellow blended into the map and was invisible).
        color: AppColors.darkGrey,
        borderRadius: BorderRadius.circular(14.r),
        border: Border.all(color: AppColors.primary, width: 1.5),
      ),
      child: Row(
        children: [
          Icon(Icons.local_taxi, color: AppColors.primary, size: 22.r),
          SizedBox(width: 10.w),
          Text(_stageLabel(state.stage),
              style: AppStyle.body.copyWith(color: AppColors.primary)),
        ],
      ),
    );
  }

  String _stageLabel(TripStage stage) {
    switch (stage) {
      case TripStage.accepted:
        return 'في الطريق إلى العميل';
      case TripStage.arrived:
        return 'وصلت إلى العميل';
      case TripStage.inProgress:
        return 'الرحلة جارية';
      case TripStage.completed:
        return 'اكتملت الرحلة';
    }
  }

  String _actionLabel(TripStage stage) {
    switch (stage) {
      case TripStage.accepted:
        return 'لقد وصلت';
      case TripStage.arrived:
        return 'بدء الرحلة';
      case TripStage.inProgress:
        return 'إنهاء الرحلة';
      case TripStage.completed:
        return 'تم';
    }
  }

  /// At the completed stage the captain settles payment: confirm cash, re-check
  /// the client's visa payment, or — if already paid — just finish.
  VoidCallback _onPressed(CaptainHomeCubit cubit, CaptainHomeState state) {
    if (state.stage == TripStage.completed) {
      if (state.activeTrip?.isFreeRide ?? false) return cubit.finishTrip;
      if (state.activeTripPaid) return cubit.finishTrip;
      return (state.activeTrip?.isVisa ?? false)
          ? () => cubit.recheckActivePayment(showFeedback: true)
          : cubit.confirmCashPayment;
    }
    return cubit.advanceStage;
  }

  String _buttonLabel(CaptainHomeState state) {
    if (state.stage == TripStage.completed) {
      if (state.activeTrip?.isFreeRide ?? false) return 'تم';
      if (state.activeTripPaid) return 'تم';
      return (state.activeTrip?.isVisa ?? false)
          ? 'تحقّق من دفع العميل'
          : 'تأكيد استلام الدفع';
    }
    return _actionLabel(state.stage);
  }

  /// Opens the in-app turn-by-turn navigation to the current target — the
  /// client's pickup before the ride starts, the destination once it's running.
  /// The captain never leaves V-Go; everything renders in [NavigationScreen].
  Future<void> _openNavigation(
      BuildContext context, CaptainHomeState state) async {
    final trip = state.activeTrip;
    if (trip == null) return;
    final isDropoff = state.stage == TripStage.inProgress;
    final target = isDropoff ? trip.end : trip.start;

    // Origin = captain's live location; fall back to a one-shot fix if the
    // stream hasn't produced a position yet.
    LatLng? origin;
    final pos = state.position;
    if (pos != null) {
      origin = LatLng(pos.latitude, pos.longitude);
    } else {
      try {
        final p = await LocationService().currentPosition();
        origin = LatLng(p.latitude, p.longitude);
      } catch (_) {
        origin = null;
      }
    }

    if (!context.mounted) return;
    if (origin == null) {
      toastification.show(
        context: context,
        type: ToastificationType.error,
        style: ToastificationStyle.fillColored,
        title: Text('تعذّر تحديد موقعك الحالي', style: AppStyle.body),
        autoCloseDuration: const Duration(seconds: 3),
        alignment: Alignment.bottomCenter,
      );
      return;
    }

    LatLng? clientOf(CaptainHomeState s) => s.hasClientLocation
        ? LatLng(s.clientLat!, s.clientLng!)
        : null;
    final cubit = context.read<CaptainHomeCubit>();

    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => NavigationScreen(
          origin: origin!,
          destination: LatLng(target.lat, target.lng),
          destinationName: target.displayAddress,
          phase: isDropoff ? 'dropoff' : 'pickup',
          initialClientLocation: isDropoff ? null : clientOf(cubit.state),
          clientLocationStream:
              isDropoff ? null : cubit.stream.map(clientOf).distinct(),
        ),
      ),
    );
  }

  /// Rider's phone with a one-tap call — so the captain can coordinate pickup.
  Widget _phoneRow(String phone, String tripId, String clientName) {
    final hasPhone = phone.trim().isNotEmpty;
    return Row(
      children: [
        Icon(Icons.phone, size: 20.r, color: AppColors.grey),
        SizedBox(width: 10.w),
        Expanded(
          child: Text(
            hasPhone ? phone : 'رقم العميل غير متاح',
            style: AppStyle.body,
            textDirection: TextDirection.ltr,
            textAlign: TextAlign.right,
          ),
        ),
        // Chat with the rider (unread dot), right next to the call button.
        TripChatButton(tripId: tripId, clientName: clientName),
        if (hasPhone)
          SizedBox(
            height: 36.h,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.primary,
                foregroundColor: AppColors.black,
                padding: EdgeInsets.symmetric(horizontal: 12.w),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12.r),
                ),
              ),
              onPressed: () =>
                  launchUrl(Uri(scheme: 'tel', path: phone.trim())),
              icon: Icon(Icons.call, size: 18.r),
              label: Text('اتصال',
                  style: AppStyle.body.copyWith(color: AppColors.black)),
            ),
          ),
      ],
    );
  }

  Widget _row(IconData icon, String text, {Color color = AppColors.grey}) {
    return Row(
      children: [
        Icon(icon, size: 20.r, color: color),
        SizedBox(width: 10.w),
        Expanded(child: Text(text, style: AppStyle.body)),
      ],
    );
  }
}
