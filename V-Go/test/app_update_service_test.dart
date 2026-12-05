import 'package:flutter_test/flutter_test.dart';
import 'package:scooter_app/core/services/app_update_service.dart';

void main() {
  test('compareVersions compares numerically part by part', () {
    expect(AppUpdateService.compareVersions('1.0.11', '1.0.12'), lessThan(0));
    expect(AppUpdateService.compareVersions('1.0.10', '1.0.9'), greaterThan(0));
    expect(AppUpdateService.compareVersions('1.0', '1.0.0'), 0);
    expect(AppUpdateService.compareVersions('1.0.11+18', '1.0.11'), 0);
    expect(AppUpdateService.compareVersions('2', '1.9.9'), greaterThan(0));
  });
}
