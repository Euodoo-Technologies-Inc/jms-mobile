// "No vehicle assigned" is a statement; the app may only make it when the
// server said so. The vehicle comes from /me alone: sign-in does not send it.
import 'dart:convert';

import 'package:firebase_core/firebase_core.dart';
// ignore: depend_on_referenced_packages
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/core/dispatch/dispatch_api_client.dart';
import 'package:fms/core/dispatch/dispatch_constants.dart';
import 'package:fms/core/theme/theme_controller.dart';
import 'package:fms/data/dispatch/datasource/dispatch_auth_datasource.dart';
import 'package:fms/data/dispatch/models/dispatch_rider_model.dart';
import 'package:fms/page/dispatch/controller/dispatch_auth_controller.dart';
import 'package:fms/page/dispatch/controller/dispatch_jobs_controller.dart';
import 'package:fms/page/dispatch/presentation/dispatch_profile_page.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What /auth/login and /auth/activate send: no vehicle at all.
const _signInRider = {
  'user_id': 9,
  'phone': '+639000000001',
  'fullname': 'Crew One',
  'company_id': 3,
};

/// What /me sends: the vehicle key is always there, null when none is paired.
Map<String, dynamic> _meRider(Map<String, dynamic>? vehicle) =>
    {..._signInRider, 'rider_id': 41, 'vehicle': vehicle};

class _SignedIn extends DispatchAuthController {
  _SignedIn({super.datasource});

  @override
  Future<void> checkSession() async {}
}

/// No polling, GPS or fetches.
class _IdleJobsController extends DispatchJobsController {
  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  // ignore: must_call_super
  void onClose() {}
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(Get.reset);

  Future<void> pumpProfile(WidgetTester tester, DispatchRider rider) async {
    final auth = Get.put<DispatchAuthController>(_SignedIn());
    auth.rider.value = rider;
    Get.put(ThemeController());
    await tester.pumpWidget(const GetMaterialApp(home: DispatchProfilePage()));
  }

  testWidgets('a rider known only from sign-in is not told they have no '
      'vehicle', (tester) async {
    await pumpProfile(tester, DispatchRider.fromJson(_signInRider));

    expect(find.text('No vehicle assigned'), findsNothing);
    expect(find.text('VEHICLE'), findsNothing);
    expect(find.text('ACTIVITY'), findsOneWidget); // the page did render
  });

  testWidgets('a rider the server says has no vehicle is told so, also from '
      'the saved copy', (tester) async {
    final fromMe = DispatchRider.fromJson(_meRider(null));
    final saved = DispatchRider.fromJson(
        jsonDecode(jsonEncode(fromMe.toJson())) as Map<String, dynamic>);

    await pumpProfile(tester, saved);

    expect(find.text('VEHICLE'), findsOneWidget);
    expect(find.text('No vehicle assigned'), findsOneWidget);
  });

  testWidgets('a paired vehicle is shown by name', (tester) async {
    await pumpProfile(
        tester,
        DispatchRider.fromJson(
            _meRider({'traxroot_id': 5, 'vehicle_name': 'ORM-4W-01'})));

    expect(find.text('ORM-4W-01'), findsOneWidget);
  });

  // An offline cold start shows the saved rider: it must be the one /me
  // sent, not the thinner one from sign-in.
  test('sign-in saves the rider /me sent, vehicle included', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupFirebaseCoreMocks();
    await Firebase.initializeApp();
    Get.put<DispatchJobsController>(_IdleJobsController());
    final server = MockClient((req) async {
      if (req.url.toString() == DispatchConstants.loginEndpoint) {
        return http.Response(
            jsonEncode({
              'data': {'token': 't', 'rider': _signInRider},
            }),
            200);
      }
      return http.Response(
          jsonEncode({
            'data': {
              'rider': _meRider({'traxroot_id': 5, 'vehicle_name': 'ORM-4W-01'}),
              'company': {'id': 3, 'name': 'Ormeco'},
            },
          }),
          200);
    });
    final auth = _SignedIn(
      datasource:
          DispatchAuthDatasource(client: DispatchApiClient(httpClient: server)),
    );

    await auth.login(phone: '+639000000001', password: 'p', deviceName: 'd');

    final prefs = await SharedPreferences.getInstance();
    final saved = DispatchRider.fromJson(
        jsonDecode(prefs.getString(DispatchConstants.prefRider)!)
            as Map<String, dynamic>);
    expect(saved.vehicleName, 'ORM-4W-01');
    expect(saved.riderId, 41);
  });
}
