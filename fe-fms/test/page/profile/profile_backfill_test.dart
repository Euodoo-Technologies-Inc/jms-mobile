// The profile page shows the name and email saved at sign-in. A session
// from before they were saved (a user who updates the app while signed in)
// has neither, and showed "Unknown" / "No email on file" until the next
// sign-in. The controller fetches them once and keeps them.
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/core/constants/variables.dart';
import 'package:fms/data/datasource/profile_remote_datasource.dart';
import 'package:fms/data/models/response/profile_response_model.dart';
import 'package:fms/page/auth/controller/auth_controller.dart';
import 'package:fms/page/profile/controller/profile_controller.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Auth extends AuthController {
  @override
  Future<void> checkSession() async {}
}

class _Profile extends ProfileRemoteDataSource {
  int calls = 0;

  @override
  Future<ProfileResponseModel> getProfile() async {
    calls++;
    return ProfileResponseModel.fromMap({
      'Success': true,
      'Data': {'Fullname': 'Juan Dela Cruz', 'Email': 'juan@example.com'},
    });
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(Get.reset);

  test('a session with no saved name fetches it once and keeps it', () async {
    final auth = Get.put<AuthController>(_Auth());
    final ds = _Profile();

    Get.put(ProfileController(profileDatasource: ds));
    await pumpEventQueue();

    expect(auth.fullName.value, 'Juan Dela Cruz');
    expect(auth.userEmail.value, 'juan@example.com');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(Variables.prefFullName), 'Juan Dela Cruz');
    expect(prefs.getString(Variables.prefEmail), 'juan@example.com');
    expect(ds.calls, 1);
  });

  test('a session that has them does not fetch', () async {
    Get.put<AuthController>(_Auth())
      ..fullName.value = 'Maria Santos'
      ..userEmail.value = 'maria@example.com';
    final ds = _Profile();

    Get.put(ProfileController(profileDatasource: ds));
    await pumpEventQueue();

    expect(ds.calls, 0);
  });
}
