import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
      'session routing keeps in-app screens instead of always resetting to main',
      () {
    final source =
        File('lib/controller/user_controller.dart').readAsStringSync();

    expect(source, contains('_shouldNavigateToMain'));
    expect(source, contains('currentRoute == AppRoutes.splash'));
    expect(source, contains('currentRoute == AppRoutes.login'));
    expect(source, contains('currentRoute == AppRoutes.verifyEmail'));
    expect(source, contains('currentRoute == AppRoutes.resetPassword'));
    // The guard has to be consulted with the arguments the navigation will
    // actually carry, not with a bare call that always answers the same way.
    //
    // `resolvedArguments` rather than `routeArguments` since a tapped share
    // link survives the login screen: the held request is merged in just
    // above, and a signed-out recipient's video would be dropped again if
    // this check still read the raw, empty arguments.
    expect(
      source,
      contains('if (!_shouldNavigateToMain(routeArguments: resolvedArguments))'),
    );
    expect(
      source,
      contains('await _safeOffAllNamed(AppRoutes.main, '
          'arguments: resolvedArguments);'),
    );
    expect(source, contains('PendingVideoLink.consumeRouteArguments()'));
  });
}
