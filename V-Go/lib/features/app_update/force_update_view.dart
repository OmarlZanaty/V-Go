import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/branding/al_mobarmg_branding.dart';
import '../../core/theming/app_colors.dart';

/// Full-screen page shown when the installed version is below the server's
/// minimum. Not dismissible: no back, one button to the store.
class ForceUpdateView extends StatelessWidget {
  const ForceUpdateView({
    super.key,
    required this.message,
    required this.updateUrl,
  });

  final String message;
  final String updateUrl;

  static Future<bool> openUpdateUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) return false;
    try {
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('Opening update url failed: $e');
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: AppColors.black,
        body: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 28),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Image.asset(
                          'assets/images/v-go-logo.png',
                          width: MediaQuery.of(context).size.width * 0.6,
                        ),
                        const SizedBox(height: 28),
                        const Icon(
                          Icons.system_update_alt_rounded,
                          color: AppColors.primary,
                          size: 44,
                        ),
                        const SizedBox(height: 16),
                        Text(
                          message,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 17,
                            height: 1.6,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 28),
                        SizedBox(
                          width: double.infinity,
                          height: 52,
                          child: FilledButton(
                            style: FilledButton.styleFrom(
                              backgroundColor: AppColors.primary,
                              foregroundColor: AppColors.black,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                              ),
                            ),
                            onPressed: () async {
                              final messenger = ScaffoldMessenger.of(context);
                              final ok = await openUpdateUrl(updateUrl);
                              if (!ok) {
                                messenger.showSnackBar(
                                  const SnackBar(
                                    content: Text('تعذّر فتح صفحة التحديث'),
                                  ),
                                );
                              }
                            },
                            child: const Text(
                              'تحديث الآن',
                              style: TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const DevLogo(height: 30),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }
}
