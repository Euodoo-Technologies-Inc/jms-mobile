import 'dart:developer';

import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fms/core/constants/variables.dart';
import 'package:fms/core/widgets/app_feedback.dart';
import 'package:fms/data/datasource/auth_remote_datasource.dart';
import 'package:fms/data/datasource/profile_remote_datasource.dart';
import 'package:fms/data/models/response/profile_response_model.dart';
import 'package:fms/page/auth/controller/auth_controller.dart';

/// Controller for managing user profile data and authentication state.
class ProfileController extends GetxController {
  ProfileController({ProfileRemoteDataSource? profileDatasource})
      : _profileDs = profileDatasource ?? ProfileRemoteDataSource();

  final ProfileRemoteDataSource _profileDs;

  final AuthRemoteDataSource _authDs = AuthRemoteDataSource();

  final Rx<ProfileResponseModel?> profile = Rx<ProfileResponseModel?>(null);
  final RxBool isLoading = true.obs;
  final RxBool isChangingPassword = false.obs;
  final RxnString error = RxnString();

  // Note: the profile page renders from the cached identity on
  // [AuthController] (persisted at login), so this controller only fetches
  // when that identity is missing — a session from before it was saved.
  // Otherwise it exists for change-password and logout.

  @override
  void onInit() {
    super.onInit();
    _backfillIdentity();
  }

  /// A session that began before the name and email were saved at sign-in
  /// (a user who updated the app while signed in) has neither, and would
  /// read "Unknown" until the next sign-in. Fetched once, then kept.
  Future<void> _backfillIdentity() async {
    if (!Get.isRegistered<AuthController>()) return;
    final auth = Get.find<AuthController>();
    bool missing(String? v) => v == null || v.trim().isEmpty;
    if (!missing(auth.fullName.value) && !missing(auth.userEmail.value)) return;

    await fetchProfile();
    final data = profile.value?.data;
    if (data == null) return;
    final prefs = await SharedPreferences.getInstance();
    if (missing(auth.fullName.value) && !missing(data.fullname)) {
      auth.fullName.value = data.fullname;
      await prefs.setString(Variables.prefFullName, data.fullname!);
    }
    if (missing(auth.userEmail.value) && !missing(data.email)) {
      auth.userEmail.value = data.email;
      await prefs.setString(Variables.prefEmail, data.email!);
    }
  }

  /// Fetches the user's profile information.
  Future<void> fetchProfile() async {
    isLoading.value = true;
    error.value = null;
    try {
      final res = await _profileDs.getProfile();
      profile.value = res;
    } catch (e) {
      log('Failed to fetch profile: $e', name: 'ProfileController', level: 1000);
      error.value = 'Failed to load profile';
    } finally {
      isLoading.value = false;
    }
  }

  /// Changes the user's password via the API.
  ///
  /// Returns success message on success, throws on failure.
  Future<String> changePassword({
    required String currentPassword,
    required String newPassword,
    required String confirmPassword,
  }) async {
    isChangingPassword.value = true;
    try {
      final message = await _authDs.changePassword(
        currentPassword: currentPassword,
        newPassword: newPassword,
        confirmPassword: confirmPassword,
      );
      return message;
    } finally {
      isChangingPassword.value = false;
    }
  }

  /// Logs out the user, clearing all local data and navigating to login.
  ///
  /// Delegates to [AuthController.logout] — the one path that also clears
  /// secure storage (the release-build API key), the FCM token and the
  /// offline queue/cache, and lands on the chooser.
  Future<void> logout({
    required BuildContext context,
    required bool mounted,
  }) async {
    try {
      await Get.find<AuthController>().logout();
      AppFeedback.success('Logout successful');
    } catch (_) {
      if (mounted) {
        AppFeedback.error('Logout failed');
      }
    }
  }
}
