// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:mobile_app/admin_geofencing.dart';
import 'package:mobile_app/main.dart';

void main() {
  testWidgets('App starts and shows Manual Login', (WidgetTester tester) async {
    // Build our app and trigger a frame.
    await tester.pumpWidget(const AttendanceMobileApp());

    // Verify that our welcome screen is shown.
    expect(find.text('Sign In'), findsWidgets);
    expect(find.text('Register Face'), findsOneWidget);
  });

  testWidgets('Geofence map pills have proper spacing without touching', (WidgetTester tester) async {
    String currentMapType = 'm';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 320,
              height: 264,
              child: StatefulBuilder(
                builder: (context, setState) => Stack(
                  children: [
                    GeofenceMapTopOverlay(
                      siteName: 'Guwahati Central Hub',
                      radiusMeters: 100,
                      mapType: currentMapType,
                      onToggleMapType: () {
                        setState(() {
                          currentMapType = currentMapType == 'm' ? 'y' : 'm';
                        });
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final siteRect = tester.getRect(find.byKey(const Key('geofence_site_pill')));
    final satelliteRect = tester.getRect(find.byKey(const Key('geofence_map_type_pill')));
    final radiusRect = tester.getRect(find.byKey(const Key('geofence_radius_pill')));

    // Confirm site pill and Satellite toggle do not overlap and keep clear spacing.
    expect(siteRect.right + 16, lessThanOrEqualTo(satelliteRect.left));
    expect(radiusRect.bottom + 10, lessThanOrEqualTo(satelliteRect.top));

    await tester.tap(find.byKey(const Key('geofence_map_type_pill')));
    await tester.pump();
    expect(find.text('Roadmap'), findsOneWidget);
  });
}
