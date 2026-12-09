import 'dart:convert';
import 'dart:io';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/scheduler.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/dispatch/dispatch_api_client.dart';
import '../../../core/dispatch/dispatch_constants.dart';
import '../../../core/dispatch/dispatch_finish_draft.dart';
import '../../../core/dispatch/dispatch_idempotency.dart';
import '../../../data/dispatch/datasource/dispatch_auth_datasource.dart';
import '../../../data/dispatch/models/dispatch_rider_model.dart';
import '../../../data/dispatch/offline/dispatch_queue_repository.dart';
import '../../../main.dart' show RootGate;
import '../service/dispatch_notice_service.dart';
import '../service/dispatch_sync_service.dart';
import 'dispatch_jobs_controller.dart';

/// Owns the dispatch session: bearer token, rider/company profile, and the
/// terminal 401 / 403-disabled state. Independent of the legacy AuthController.
class DispatchAuthController extends GetxController {
  final DispatchAuthDatasource _auth = DispatchAuthDatasource();

  final RxBool isLoading = false.obs;
  final RxBool isAuthenticated = false.obs;
  final Rxn<DispatchRider> rider = Rxn<DispatchRider>();
  final Rxn<DispatchCompany> company = Rxn<DispatchCompany>();

  /// Latched when the server returns 403 "disabled". UI shows a dead-end
  /// screen until the user dismisses it (per docs §6.5).
  final RxString disabledMessage = ''.obs;

  @override
  void onInit() {
    super.onInit();
    checkSession();
  }

  /// Cold start: if we have a cached token, hit /me to validate + refresh.
  Future<void> checkSession() async {
    isLoading.value = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final token = prefs.getString(DispatchConstants.prefToken);
      if (token == null || token.isEmpty) {
        isAuthenticated.value = false;
        return;
      }

      // Hydrate from cache first so the UI can render immediately.
      final riderRaw = prefs.getString(DispatchConstants.prefRider);
      if (riderRaw != null) {
        try {
          rider.value =
              DispatchRider.fromJson(jsonDecode(riderRaw) as Map<String, dynamic>);
        } catch (_) {}
      }
      final companyRaw = prefs.getString(DispatchConstants.prefCompany);
      if (companyRaw != null) {
        try {
          company.value = DispatchCompany.fromJson(
              jsonDecode(companyRaw) as Map<String, dynamic>);
        } catch (_) {}
      }
      _startSession();

      // Validate against /me in the background.
      try {
        final me = await _auth.me();
        rider.value = me.rider;
        company.value = me.company;
        await prefs.setString(
            DispatchConstants.prefRider, jsonEncode(me.rider.toJson()));
        if (me.company != null) {
          await prefs.setString(DispatchConstants.prefCompany,
              jsonEncode(me.company!.toJson()));
        } else {
          await prefs.remove(DispatchConstants.prefCompany);
        }
      } on DispatchApiException catch (e) {
        if (e.isUnauthorized) {
          await _wipe();
        } else if (e.isAccountDisabled) {
          disabledMessage.value = e.message;
          await _wipe();
        }
        // Other errors leave cached state intact — user can retry.
      }
    } finally {
      isLoading.value = false;
    }
  }

  Future<void> login({
    required String phone,
    required String password,
    required String deviceName,
  }) async {
    isLoading.value = true;
    try {
      final fcmToken = await _readFcmToken();
      final result = await _auth.login(
        phone: phone,
        password: password,
        deviceName: deviceName,
        fcmToken: fcmToken,
      );
      await _persistAuth(result.token, result.rider, null);
      // Refresh /me to pull company info; non-fatal if it fails.
      try {
        final me = await _auth.me();
        rider.value = me.rider;
        company.value = me.company;
        final prefs = await SharedPreferences.getInstance();
        if (me.company != null) {
          await prefs.setString(DispatchConstants.prefCompany,
              jsonEncode(me.company!.toJson()));
        }
      } catch (_) {}
    } finally {
      isLoading.value = false;
    }
  }

  Future<void> activate({
    required String phone,
    required String code,
    required String newPassword,
    required String deviceName,
  }) async {
    isLoading.value = true;
    try {
      final fcmToken = await _readFcmToken();
      final result = await _auth.activate(
        phone: phone,
        code: code,
        newPassword: newPassword,
        deviceName: deviceName,
        fcmToken: fcmToken,
      );
      await _persistAuth(result.token, result.rider, null);
      try {
        final me = await _auth.me();
        rider.value = me.rider;
        company.value = me.company;
        final prefs = await SharedPreferences.getInstance();
        if (me.company != null) {
          await prefs.setString(DispatchConstants.prefCompany,
              jsonEncode(me.company!.toJson()));
        }
      } catch (_) {}
    } finally {
      isLoading.value = false;
    }
  }

  /// Logout: best-effort revoke server-side, then wipe local state regardless.
  Future<void> logout() async {
    try {
      await _auth.logout();
    } catch (_) {
      // ignore network/4xx — wiping locally is what matters
    }
    await _wipe();
  }

  /// Called by any authenticated controller that catches a terminal 401.
  /// Wipes state and routes to sign-in with a "Session expired" notice.
  Future<void> handleUnauthorized() async {
    final wasSignedIn = isAuthenticated.value;
    await _wipe();
    if (!wasSignedIn) return; // a parallel 401 already routed
    _backToRootGate();
    // After the frame: the page whose call 401'd still catches the error in
    // this tick and would otherwise replace this notice with its own.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (Get.isRegistered<DispatchNoticeController>()) {
        Get.find<DispatchNoticeController>()
            .error('Session expired. Please sign in again.');
      }
    });
  }

  /// Called by any authenticated controller that catches a 403-disabled.
  /// Surfaces a non-dismissable message + wipes state.
  Future<void> handleDisabled(String message) async {
    disabledMessage.value =
        message.isNotEmpty ? message : 'Account disabled. Contact your dispatcher.';
    await _wipe();
    _backToRootGate();
  }

  /// Drops any pushed page (Finish, Profile, History…) so the rider isn't
  /// left on a screen whose controller [_wipe] just deleted. [RootGate] then
  /// shows sign-in or the disabled page.
  void _backToRootGate() => Get.offAll(() => const RootGate());

  /// Clears the latched disabled message so the login screen can be shown again.
  void dismissDisabled() => disabledMessage.value = '';

  Future<void> _persistAuth(
    String token,
    DispatchRider riderValue,
    DispatchCompany? companyValue,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(DispatchConstants.prefToken, token);
    await prefs.setString(
        DispatchConstants.prefRider, jsonEncode(riderValue.toJson()));
    if (companyValue != null) {
      await prefs.setString(DispatchConstants.prefCompany,
          jsonEncode(companyValue.toJson()));
    } else {
      await prefs.remove(DispatchConstants.prefCompany);
    }
    rider.value = riderValue;
    company.value = companyValue;
    _startSession();
  }

  /// The jobs controller is put BEFORE the flag flips, so services reacting
  /// to `isAuthenticated` (GPS, sync) find this session's controller.
  void _startSession() {
    _ensureJobsController();
    isAuthenticated.value = true;
    _requestNotificationPermission();
  }

  /// A dispatch-only rider never goes through the two-wheels FCM init, which
  /// is the only other place that asks. Without it Android 13+ shows no
  /// board pushes. No prompt once the user has decided.
  void _requestNotificationPermission() {
    FirebaseMessaging.instance
        .requestPermission(alert: true, badge: true, sound: true)
        .then((_) {}, onError: (_) {});
  }

  /// Eagerly instantiates [DispatchJobsController] the moment the session
  /// becomes authenticated, so by the time the user navigates to the map page
  /// the controller has already loaded cached jobs, kicked off the GPS fix,
  /// and fetched the OSRM polyline for the on-the-way job. The page mount
  /// becomes a pure Obx binding — no awaits, no spinners, no blank polyline.
  void _ensureJobsController() {
    if (Get.isRegistered<DispatchJobsController>()) return;
    // Permanent so GetX's SmartManagement never disposes it mid-session as
    // routes are pushed/popped — the finish-job page calls Get.find on submit
    // and would otherwise hit "DispatchJobsController not found". Dropped
    // explicitly on logout in _wipe().
    Get.put(DispatchJobsController(), permanent: true);
  }

  Future<void> _wipe() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(DispatchConstants.prefToken);
    await prefs.remove(DispatchConstants.prefRider);
    await prefs.remove(DispatchConstants.prefCompany);
    await DispatchIdempotencyStore.wipe();
    await DispatchFinishDraft.clear();
    // The queue is wiped whether or not the sync service is up yet (it
    // starts after the first frame, #62): what is left would replay under
    // the next rider's token.
    if (Get.isRegistered<DispatchSyncService>()) {
      await Get.find<DispatchSyncService>().wipe();
    } else {
      await DispatchQueueRepository().wipe();
    }
    rider.value = null;
    company.value = null;
    isAuthenticated.value = false;
    // Drop the jobs controller so the next session starts clean.
    if (Get.isRegistered<DispatchJobsController>()) {
      // force: it was registered permanent — see _ensureJobsController().
      Get.delete<DispatchJobsController>(force: true);
    }
    // After the controller, which writes these: the next rider's map starts
    // from the cached list, and it holds this rider's customers and addresses.
    await prefs.remove(DispatchConstants.prefJobsTodayCache);
    await prefs.remove(DispatchConstants.prefJobsTodayCachedAt);
    await prefs.remove(DispatchConstants.prefRouteCache);
  }

  Future<String?> _readFcmToken() async {
    // Bound the FCM lookup. On emulators / devices without Google Play
    // Services, getToken() can hang forever, which would block login.
    try {
      final token = await FirebaseMessaging.instance
          .getToken()
          .timeout(const Duration(seconds: 4));
      if (token != null && token.isNotEmpty) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(DispatchConstants.prefFcmToken, token);
        return token;
      }
    } catch (_) {
      // Timeout / no-services / misconfigured project — proceed without a
      // push token. FcmService.onTokenRefresh will hand it to the server
      // later if/when one is issued.
    }
    return null;
  }

  /// Best-effort device-name string for the auth payload.
  static Future<String> defaultDeviceName(String? riderLabel) async {
    String base;
    try {
      if (Platform.isAndroid) {
        base = 'Android';
      } else if (Platform.isIOS) {
        base = 'iOS';
      } else {
        base = 'Mobile';
      }
    } catch (_) {
      base = 'Mobile';
    }
    if (riderLabel != null && riderLabel.isNotEmpty) {
      final trimmed = '$base — $riderLabel';
      return trimmed.length > 120 ? trimmed.substring(0, 120) : trimmed;
    }
    return base;
  }
}
