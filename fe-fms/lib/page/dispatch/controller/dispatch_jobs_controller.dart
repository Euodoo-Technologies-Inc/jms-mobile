import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:geolocator/geolocator.dart';
import 'package:get/get.dart';
import 'package:fms/core/utils/user_message.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/dispatch/dispatch_api_client.dart';
import '../../../core/dispatch/dispatch_constants.dart';
import '../../../core/dispatch/dispatch_idempotency.dart';
import '../../../core/models/geo.dart';
import '../../../core/theme/motion.dart';
import '../../../data/dispatch/datasource/dispatch_jobs_datasource.dart';
import '../../../data/dispatch/datasource/dispatch_osrm_datasource.dart';
import '../../../data/dispatch/models/dispatch_job_model.dart';
import '../../../data/dispatch/offline/dispatch_queue_repository.dart';
import '../service/dispatch_sync_service.dart';
import 'dispatch_auth_controller.dart';

/// Thrown when an action was successfully queued for later sync (offline /
/// 5xx). Distinct from a failed action — UI should show a "saved offline"
/// state, not a red error.
class DispatchQueuedException implements Exception {
  DispatchQueuedException(this.action, this.jobId);
  final String action;
  final int jobId;
  @override
  String toString() => 'Queued $action for job $jobId';
}

/// Owns the list of today's jobs and the rider's live map state (position,
/// selected job, OSRM polyline, ETA). Survives page rebuilds so the route the
/// rider is following is *already there* the moment the map remounts — no
/// blank-then-snap on revisit.
///
/// Also orchestrates start/finish with persistent idempotency. Per docs §6.6:
/// one logical action = one Idempotency-Key, persisted across retries,
/// cleared on terminal response.
class DispatchJobsController extends GetxController
    with WidgetsBindingObserver, GetTickerProviderStateMixin {
  DispatchJobsController({
    DispatchJobsDatasource? datasource,
    DispatchOsrmDatasource? osrm,
  })  : _ds = datasource ?? DispatchJobsDatasource(),
        _osrm = osrm ?? DispatchOsrmDatasource();

  final DispatchJobsDatasource _ds;
  final DispatchOsrmDatasource _osrm;

  // ---- Jobs list state ------------------------------------------------------

  final RxBool isLoading = false.obs;
  final RxnString error = RxnString();
  final RxList<DispatchJob> jobs = <DispatchJob>[].obs;
  final RxBool isStale = false.obs;
  final Rxn<DateTime> lastFetchedAt = Rxn<DateTime>();

  // ---- Map state (lives across page rebuilds) ------------------------------

  final RxnInt selectedJobId = RxnInt();
  final Rxn<GeoPoint> riderPos = Rxn<GeoPoint>();
  final RxBool locating = false.obs;

  /// Live compass heading of the rider in degrees clockwise from north, used
  /// to orient the driver marker on the map. `null` until a usable GPS bearing
  /// arrives. GPS bearing is only meaningful while moving, so this is held
  /// across stationary fixes rather than snapped back to an arbitrary value.
  final RxnDouble riderHeading = RxnDouble();

  /// When true, the map center continuously tracks the live [riderPos] (the
  /// "center on me" follow mode). Cleared on selection changes.
  final RxBool followRider = false.obs;

  /// Bumped every time the user taps "center on me". The map widget treats a
  /// change in this value as an explicit re-snap request — needed because
  /// neither [followRider] nor [riderPos] necessarily change between taps
  /// (e.g. the user pinched to zoom out without us knowing), so the widget's
  /// center/zoom props would otherwise look identical and skip the animation.
  final RxInt recenterTick = 0.obs;

  /// Road-following polyline from rider → navigation target. `null` means no
  /// route yet / fetch failed — the polyline is hidden entirely.
  final Rxn<List<GeoPoint>> routePoints = Rxn<List<GeoPoint>>();

  /// Drive distance (meters) from rider to the current target. Drives the
  /// "12 min away" label on the active card.
  final RxnDouble etaMeters = RxnDouble();

  /// Number of polyline points currently revealed, used to animate the line
  /// "drawing" from rider towards the job once OSRM data arrives.
  final RxInt routeRevealCount = 0.obs;

  /// When true, the map shows every unfinished job pin framed together with a
  /// single multi-stop polyline threading them in route order — a quick
  /// "here's the whole day" preview. A plain UI toggle, not persisted.
  final RxBool routePreview = false.obs;

  /// Multi-stop polyline for [routePreview], threading all job stops in route
  /// order. `null` while the preview is off or its fetch hasn't landed.
  final Rxn<List<GeoPoint>> previewRoutePoints = Rxn<List<GeoPoint>>();

  /// Number of [previewRoutePoints] currently revealed — animates the preview
  /// line "drawing" from the first stop through to the last.
  final RxInt previewRevealCount = 0.obs;

  static const String _startAction = 'start';
  static const String _finishAction = 'finish';

  /// Foreground polling cadence — picks up new admin assignments without
  /// relying on FCM push delivery. Short enough to feel "live", long
  /// enough that 24h of idle polling costs ~2.8k requests/device.
  static const Duration _pollInterval = Duration(seconds: 30);

  /// Silent GPS poll cadence — keeps [riderPos] and the OSRM origin in sync
  /// with real movement. A fix within [_onRouteMeters] of the drawn line
  /// costs no request, so this is also the floor between route refetches.
  static const Duration _riderTrackInterval = Duration(seconds: 10);

  /// A rider this close to the drawn route is still on it: no refetch, just
  /// the remaining distance read off the line (#61).
  static const double _onRouteMeters = 50;

  /// Polyline "draw-on" reveal: a vsync ticker with eased progress, so it
  /// runs once per frame and pauses with the app instead of a 16 ms timer.
  late final AnimationController _routeAnim =
      _revealAnim(Motion.long, routeRevealCount, routePoints);

  /// Longer reveal for the all-jobs preview — it spans the whole day's route,
  /// so it draws stop-by-stop over a more deliberate beat.
  late final AnimationController _previewAnim =
      _revealAnim(Motion.long * 3, previewRevealCount, previewRoutePoints);

  Timer? _pollTimer;
  Timer? _riderTrackTimer;
  bool _isForeground = true;

  int _routeRequestSeq = 0;
  int _etaRequestSeq = 0;
  int _previewRequestSeq = 0;
  int? _lastRouteTargetId;
  int? _routeInFlightFor;

  /// Last rider→job route per job id, so a revisited job draws at once and
  /// GPS drift along a drawn line costs no request (#61). The current
  /// target's is also persisted for the next app start.
  /// ponytail: unbounded, fine for one rider's day of jobs.
  final Map<int, _Routed> _routes = {};
  String? _lastEtaKey;

  /// Signature of the stops currently used by the all-jobs preview line. Re-
  /// fetching OSRM is skipped when the new jobs list produces the same
  /// signature — only a job added / removed / finished / re-ordered should
  /// redraw the preview (per user feedback). Without this, every periodic
  /// `/jobs/today` refresh re-fetched and re-assigned the polyline, briefly
  /// blanking the line on screen.
  String? _lastPreviewKey;

  Worker? _jobsWorker;

  /// Completes once the cached job list (if any) is in [jobs], so a page can
  /// decide on the list the app holds instead of on an empty one.
  Future<void> cacheLoaded = Future.value();

  @override
  void onInit() {
    super.onInit();
    WidgetsBinding.instance.addObserver(this);
    cacheLoaded = _loadCache();
    cacheLoaded.then((_) => refreshToday());
    _startPolling();
    _startRiderTracking();

    // Recompute ETA + route whenever the jobs list changes (refresh, accept,
    // finish, sync). Both are cheap if memoised by (rider, target).
    _jobsWorker = ever<List<DispatchJob>>(jobs, _onJobsChanged);

    // Kick off a one-shot rider fix so the initial overview centres on the
    // user instead of falling back to Manila.
    refreshRiderPosition();
  }

  @override
  void onClose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopPolling();
    _stopRiderTracking();
    _routeAnim.dispose();
    _previewAnim.dispose();
    _jobsWorker?.dispose();
    super.onClose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasForeground = _isForeground;
    _isForeground = state == AppLifecycleState.resumed;
    if (_isForeground) {
      if (!wasForeground) refreshToday();
      _startPolling();
      _startRiderTracking();
    } else {
      _stopPolling();
      _stopRiderTracking();
    }
  }

  // ---- Selection ------------------------------------------------------------

  /// Called when the user taps a job card. Returns false if the job has no
  /// coordinates (caller should surface a notice).
  bool selectJob(DispatchJob job) {
    if (job.lat == null || job.lng == null) return false;
    // Focusing a single job exits the all-jobs route preview.
    if (routePreview.value) {
      routePreview.value = false;
      _clearPreview();
    }
    selectedJobId.value = job.id;
    debugPrint('[sel] selectJob(${job.id})');
    // Don't blank the polyline — keep the old one visible until the new fetch
    // lands so the user never sees a flash of routeless map. Likewise keep the
    // last ETA distance on the card; nulling it here is what made the distance
    // flicker. _maybeFetchRoute overwrites it with the new target's distance.
    _lastEtaKey = null;
    followRider.value = false;
    // Best-effort refresh; the card already shows the cached copy.
    fetchDetail(job.id).catchError((_) => null);
    refreshRiderPosition().then((_) => _maybeFetchRoute());
    return true;
  }

  void clearSelection() {
    debugPrint('[sel] clearSelection() called');
    selectedJobId.value = null;
    _lastEtaKey = null;
    followRider.value = false;
    // Returning to overview — recompute ETA + route. The existing polyline
    // stays visible until the new one lands; _maybeFetchRoute will animate
    // only if the *target* changes (not on rider drift).
    unawaited(_maybeFetchEta());
    unawaited(_maybeFetchRoute());
  }

  /// Recenters the map. With a job focused this re-frames the rider→job route
  /// (the user may have panned the map away); in the overview it pins the
  /// camera onto the rider and follows it as the silent GPS poll updates
  /// [riderPos].
  Future<void> recenterOnRider() async {
    // Recenter exits route preview either way.
    if (routePreview.value) {
      routePreview.value = false;
      _clearPreview();
    }
    // Follow-the-rider only in the overview. With a job focused, leaving
    // [followRider] false keeps the focused map data's route bounds — and the
    // bumped [recenterTick] makes the map re-fit them.
    followRider.value = selectedJobId.value == null;
    recenterTick.value++;
    await refreshRiderPosition(force: true);
  }

  /// Flips the all-jobs route preview. Turning it on drops any focused
  /// selection (the preview frames every stop) and fetches the multi-stop
  /// polyline; turning it off clears that polyline.
  Future<void> toggleRoutePreview() async {
    routePreview.value = !routePreview.value;
    debugPrint('[sel] toggleRoutePreview -> ${routePreview.value}');
    if (routePreview.value) {
      selectedJobId.value = null;
      followRider.value = false;
      await _fetchPreviewRoute(animate: true);
    } else {
      _clearPreview();
    }
  }

  /// Fetches a single OSRM route threading every unfinished, geocoded job in
  /// route order. Leaves [previewRoutePoints] null when there are fewer than
  /// two routable stops (nothing to connect).
  Future<void> _fetchPreviewRoute({bool animate = false}) async {
    final stops = _previewStops();
    if (stops.length < 2) {
      // A transient "no stops" — typically a refresh tick where coordinates
      // haven't landed yet — must NOT blank an already-drawn preview line.
      // Only the explicit toggle-off path (`_clearPreview` called directly
      // from `toggleRoutePreview`) is allowed to wipe the polyline.
      debugPrint(
          '[preview] skip: only ${stops.length} routable stop(s) (keep current)');
      if (animate && previewRoutePoints.value == null) _clearPreview();
      return;
    }
    // Skip the fetch when the stop set hasn't actually changed — a periodic
    // `/jobs/today` refresh produces a new list object every tick, but unless
    // a job was added / finished / re-ordered, the preview line is identical
    // and reassigning it would visibly flicker the polyline. `animate: true`
    // overrides this so an explicit user toggle always plays the reveal.
    final key = stops
        .map((j) =>
            '${j.id}:${j.routeOrder ?? -1}:${j.lat}:${j.lng}:${j.status ?? -1}')
        .join('|');
    if (!animate && key == _lastPreviewKey && previewRoutePoints.value != null) {
      debugPrint('[preview] skip: stop set unchanged');
      return;
    }
    _lastPreviewKey = key;
    final waypoints =
        stops.map((j) => GeoPoint(j.lat!, j.lng!)).toList();
    final seq = ++_previewRequestSeq;
    debugPrint('[preview] fetching OSRM for ${waypoints.length} stops');
    try {
      final result = await previewRouteFor(waypoints);
      if (seq != _previewRequestSeq || !routePreview.value) {
        debugPrint('[preview] stale/cancelled response ignored');
        return;
      }
      final pts = result?.points;
      if (pts == null || pts.length < 2) {
        debugPrint('[preview] OSRM returned no usable polyline');
        _clearPreview();
        return;
      }
      debugPrint('[preview] OK: ${pts.length} pts');
      previewRoutePoints.value = pts;
      if (animate) {
        // Draw the line on — stop by stop, in route order.
        previewRevealCount.value = 2;
        _startPreviewAnim();
      } else {
        // A silent refetch (jobs changed) — snap to the full line.
        _stopPreviewAnim();
        previewRevealCount.value = pts.length;
      }
    } catch (e) {
      // Leave the preview line absent — the job pins still frame together.
      debugPrint('[preview] OSRM fetch FAILED: $e');
    }
  }

  /// Every unfinished, geocoded job in route order.
  List<DispatchJob> _previewStops() => jobs
      .where((j) => !j.isFinished && j.lat != null && j.lng != null)
      .toList()
    ..sort((a, b) =>
        (a.routeOrder ?? 1 << 30).compareTo(b.routeOrder ?? 1 << 30));

  String? _previewFetchKey;
  Future<DispatchRoute?>? _previewFetch;

  /// The route through [waypoints], fetched once per stop set: the fetch
  /// starts when the jobs change, so opening the preview finds it ready
  /// instead of waiting on the router (#87). A failed or empty fetch is not
  /// kept, so the next call retries.
  @visibleForTesting
  Future<DispatchRoute?> previewRouteFor(List<GeoPoint> waypoints) {
    final key = _stopsKey(waypoints);
    if (key == _previewFetchKey) return _previewFetch!;
    _previewFetchKey = key;
    return _previewFetch = () async {
      try {
        final route = await _osrm.route(waypoints);
        if (route == null && _previewFetchKey == key) _previewFetchKey = null;
        return route;
      } catch (_) {
        if (_previewFetchKey == key) _previewFetchKey = null;
        rethrow;
      }
    }();
  }

  /// Clears the all-jobs preview line and its reveal animation.
  void _clearPreview() {
    _stopPreviewAnim();
    previewRevealCount.value = 0;
    previewRoutePoints.value = null;
    // Forget the stop signature so the next toggle-on always refetches.
    _lastPreviewKey = null;
  }

  /// Reveals [previewRoutePoints] progressively — the line draws itself from
  /// the first stop through to the last.
  void _startPreviewAnim() => _startReveal(_previewAnim);

  void _stopPreviewAnim() => _previewAnim.stop();

  // ---- Rider tracking -------------------------------------------------------

  void _startRiderTracking() {
    _riderTrackTimer?.cancel();
    _riderTrackTimer = Timer.periodic(_riderTrackInterval, (_) {
      if (!_isForeground) return;
      refreshRiderPosition(force: true, silent: true);
    });
  }

  void _stopRiderTracking() {
    _riderTrackTimer?.cancel();
    _riderTrackTimer = null;
  }

  /// Android's "turn on location" dialog was declined. Asking for a fresh fix
  /// opens that dialog again every time, and the tracker asks every 10 s, so
  /// from here on only the rider's own ask (recenter) requests one. Not reset
  /// on resume: the dialog itself pauses and resumes the app. Observable: the
  /// map says so, since nothing else explains the missing position.
  final RxBool locationPromptDeclined = false.obs;

  /// A fresh GPS fix, or a [TimeoutException] after [limit]. The limit is
  /// ours, not the plugin's: the plugin stops listening when its own runs
  /// out, and the answer to Android's dialog comes when the rider taps, which
  /// can be later. A decline is noted here whenever it comes, and so is the
  /// fix that ends one.
  ///
  /// One ask at a time: with location accuracy off every ask opens the
  /// dialog, and two at once (the map's and a GPS ping's, at a cold start)
  /// put two on screen. A second ask waits for the first, at most that one's
  /// limit, and then does not ask if the first was declined or the app is
  /// no longer in front (the dialog is what covers it).
  Future<Position> freshFix(LocationAccuracy accuracy, Duration limit) async {
    var waited = false;
    while (_asking != null) {
      waited = true;
      await _asking;
    }
    if (waited && locationPromptDeclined.value) {
      throw const LocationServiceDisabledException();
    }
    if (waited && !_isForeground) {
      throw TimeoutException('The app is not in front', limit);
    }
    final ask = Geolocator.getCurrentPosition(
      locationSettings: LocationSettings(accuracy: accuracy),
    );
    ask.then((_) {
      locationPromptDeclined.value = false;
    }, onError: (Object e) {
      if (e is LocationServiceDisabledException) {
        locationPromptDeclined.value = true;
      }
    });
    final limited = ask.timeout(limit);
    _asking = limited
        .then((_) {}, onError: (_) {})
        .whenComplete(() => _asking = null);
    return limited;
  }

  /// Settles when the ask in flight is answered or its limit runs out.
  Future<void>? _asking;

  /// One-shot rider fix. Deliberately *not* a position-stream subscription —
  /// every emission would invalidate the map widget's ValueKey and tear down
  /// the native view, which crashes on lower-end devices.
  ///
  /// Fires the OSRM + ETA fetches as soon as a *last-known* position is
  /// available, without waiting for the (up to 6s) fresh-fix call. Last-known
  /// is the rider's real coordinates from the most recent GPS sample the OS
  /// recorded — not stale in the misleading sense, just slightly older. A
  /// fresh fix still on the drawn line makes the second pass a no-op.
  Future<void> refreshRiderPosition({
    bool force = false,
    bool silent = false,
  }) async {
    if (locating.value && !silent) return;
    if (!force && riderPos.value != null) return;
    if (!silent) locating.value = true;
    try {
      if (riderPos.value == null) {
        final last = await Geolocator.getLastKnownPosition();
        if (last != null) {
          riderPos.value = GeoPoint(last.latitude, last.longitude);
          _updateHeading(last);
          // Don't wait for the fresh-fix — kick OSRM + ETA off the last-known
          // position so the polyline can render in ~one network round trip
          // instead of (GPS_timeout + network).
          unawaited(_maybeFetchRoute());
          if (selectedJobId.value == null) {
            unawaited(_maybeFetchEta());
          }
        }
      }
      // After a decline only the rider's own ask (recenter) tries again.
      if (!locationPromptDeclined.value || (force && !silent)) {
        final fresh = await freshFix(
          LocationAccuracy.medium,
          const Duration(seconds: 6),
        );
        riderPos.value = GeoPoint(fresh.latitude, fresh.longitude);
        _updateHeading(fresh);
      }
    } catch (_) {
      // Permission / timeout — leave whatever we already had.
    } finally {
      if (!silent) locating.value = false;
    }
    // Second pass with the fresh fix. While the rider is on the drawn line
    // these are cheap no-ops; otherwise the polyline updates in place (no
    // reveal-animation replay).
    unawaited(_maybeFetchRoute());
    if (selectedJobId.value == null) {
      unawaited(_maybeFetchEta());
    }
  }

  /// Updates [riderHeading] from a GPS fix. A GPS bearing is only reliable
  /// while the device is actually moving — below a walking-pace threshold the
  /// reported bearing is noise, so we keep the last good heading instead of
  /// letting the marker spin in place.
  void _updateHeading(Position p) {
    if (p.speed >= 0.7 && p.heading >= 0 && p.heading <= 360) {
      riderHeading.value = p.heading;
    }
  }

  // ---- OSRM ----------------------------------------------------------------

  void _onJobsChanged(List<DispatchJob> list) {
    // Drop the selection only when the previously-selected job is *present and
    // finished*. A job momentarily missing from a refreshed list (a transient
    // API hiccup) must not collapse the focused panel on its own.
    final sid = selectedJobId.value;
    if (sid != null) {
      final sel = list.firstWhereOrNull((j) => j.id == sid);
      if (sel != null && sel.isFinished) {
        debugPrint('[sel] cleared: job $sid is finished');
        selectedJobId.value = null;
      }
    }
    _maybeFetchEta();
    _maybeFetchRoute();
    // Keep the all-jobs preview line in sync as jobs are added / finished.
    if (routePreview.value) {
      _fetchPreviewRoute();
    } else {
      prefetchPreview();
    }
  }

  String? _prefetchedKey;

  /// Fetches the preview route ahead, so opening the preview draws at once
  /// (#87). Once per stop set, whatever the outcome: this runs on every jobs
  /// change (each 30 s poll, each job tap), and retrying a failed fetch here
  /// would call a router that is down over and over with the preview closed.
  /// Opening the preview still retries.
  @visibleForTesting
  void prefetchPreview() {
    final stops = _previewStops();
    if (stops.length < 2) return;
    final waypoints = [for (final j in stops) GeoPoint(j.lat!, j.lng!)];
    final key = _stopsKey(waypoints);
    if (key == _prefetchedKey) return;
    _prefetchedKey = key;
    unawaited(previewRouteFor(waypoints).then((_) {}, onError: (_) {}));
  }

  static String _stopsKey(List<GeoPoint> waypoints) =>
      waypoints.map((p) => '${p.lat},${p.lng}').join(';');

  /// The stop the rider is currently heading to: on-the-way job if any
  /// (accepts are sequential, so at most one), else the first non-reschedule
  /// assigned job.
  DispatchJob? _etaTarget() {
    final list = jobs.where((j) => !j.isFinished).toList();
    return list.firstWhereOrNull((j) => j.isOnTheWay) ??
        list.firstWhereOrNull((j) => !j.isReschedulePending);
  }

  Future<void> _maybeFetchRoute() async {
    final rider = riderPos.value;
    if (rider == null) {
      debugPrint('[route] skip: rider position is null');
      return;
    }
    // Target = focused job if selected and active, else the on-the-way job so
    // the route stays drawn whenever there's work in progress even with the
    // panel closed.
    final sid = selectedJobId.value;
    DispatchJob? job;
    if (sid != null) {
      job = jobs.firstWhereOrNull((j) => j.id == sid && !j.isFinished);
    }
    job ??= jobs.firstWhereOrNull((j) => j.isOnTheWay);
    if (job == null || job.lat == null || job.lng == null) {
      debugPrint('[route] skip: no target job (selected=$sid)');
      // No target — clear any stale polyline only in overview (focused mode
      // is awaiting the new target's route and will overwrite shortly).
      if (selectedJobId.value == null) {
        routePoints.value = null;
        routeRevealCount.value = 0;
        _stopRouteAnim();
        _lastRouteTargetId = null;
      }
      return;
    }
    final targetId = job.id;
    // A job routed before draws its last line at once — while that line is
    // still the rider's: they are on it, or have not moved since it was
    // fetched. Otherwise what is on screen stays until the fetch below lands.
    final known = _knownRoute(job);
    if (known != null) {
      final at = projectOnPolyline(rider, known.route.points);
      final onRoute = at.offMeters <= _onRouteMeters;
      // Off the road network the line starts further than that from the
      // rider however often it is fetched; ask again only once they move.
      if (onRoute || metersBetween(rider, known.from) <= _onRouteMeters) {
        if (_lastRouteTargetId != targetId) {
          _showRoute(targetId, known.route);
        } else if (onRoute && at.segment > 1 && !_routeAnim.isAnimating) {
          // Drop the part already driven, so the line starts at the rider.
          final ahead = [at.at, ...known.route.points.skip(at.segment)];
          routePoints.value = ahead;
          routeRevealCount.value = ahead.length;
        }
        if (onRoute) {
          etaMeters.value = known.route.distanceMeters * at.remaining;
        }
        debugPrint('[route] skip: rider on the drawn route for job $targetId');
        return;
      }
    }
    if (_routeInFlightFor == targetId) {
      debugPrint('[route] skip: fetch for job $targetId already in flight');
      return;
    }
    _routeInFlightFor = targetId;
    debugPrint('[route] fetching OSRM for job $targetId');

    final seq = ++_routeRequestSeq;
    try {
      final to = GeoPoint(job.lat!, job.lng!);
      final result = await _osrm.route([rider, to]);
      if (result != null) {
        _routes[targetId] = _Routed(result, from: rider, to: to);
      }
      if (seq != _routeRequestSeq) {
        debugPrint('[route] stale response ignored');
        return;
      }
      final stillCurrent = selectedJobId.value != null
          ? selectedJobId.value == targetId
          : (jobs.firstWhereOrNull((j) => j.isOnTheWay)?.id == targetId);
      if (!stillCurrent) {
        debugPrint('[route] target changed mid-flight, ignoring');
        return;
      }
      if (result == null) {
        // Upstream gave us nothing usable. Nothing is cached, so the next
        // poll retries — and the last good polyline stays on screen.
        debugPrint('[route] OSRM returned no usable polyline');
        return;
      }
      _showRoute(targetId, result);
      unawaited(_writeRouteCache(targetId, _routes[targetId]!));
      debugPrint('[route] OK: ${result.points.length} pts, routePoints set, '
          'revealCount=${routeRevealCount.value}');
    } catch (e) {
      // Transient failure (network / rate-limited demo OSRM). Nothing is
      // cached, so the next tick retries. Keep any existing polyline visible.
      debugPrint('[route] OSRM fetch FAILED for job $targetId: $e');
    } finally {
      if (seq == _routeRequestSeq) _routeInFlightFor = null;
    }
  }

  /// Draws [route] as the line to [targetId]. Animate-vs-snap rule: animate
  /// on *target change* (different job, or first appearance). Snap on
  /// rider-drift refetches against the same target, otherwise the line looks
  /// like it keeps redrawing itself.
  void _showRoute(int targetId, DispatchRoute route) {
    final targetChanged = _lastRouteTargetId != targetId;
    _lastRouteTargetId = targetId;
    routePoints.value = route.points;
    etaMeters.value = route.distanceMeters;
    if (targetChanged) {
      routeRevealCount.value = 2;
      _startRouteAnim();
    } else {
      _stopRouteAnim();
      routeRevealCount.value = route.points.length;
    }
  }

  /// The cached route to [job], unless the job has moved since it was
  /// fetched (a corrected address): that line ends at the old spot.
  _Routed? _knownRoute(DispatchJob job) {
    final known = _routes[job.id];
    if (known == null) return null;
    if (known.to.lat != job.lat || known.to.lng != job.lng) {
      _routes.remove(job.id);
      return null;
    }
    return known;
  }

  /// True when [rider] is within [_onRouteMeters] of the cached route to
  /// [job]; the distance left is then read off the line instead of fetched.
  bool _onKnownRoute(DispatchJob job, GeoPoint rider) {
    final known = _knownRoute(job);
    if (known == null) return false;
    final at = projectOnPolyline(rider, known.route.points);
    if (at.offMeters > _onRouteMeters) return false;
    etaMeters.value = known.route.distanceMeters * at.remaining;
    return true;
  }

  Future<void> _maybeFetchEta() async {
    if (selectedJobId.value != null) return; // covered by _maybeFetchRoute
    final rider = riderPos.value;
    if (rider == null) return;
    final target = _etaTarget();
    if (target == null || target.lat == null || target.lng == null) {
      // Keep the last distance on the card — a momentarily un-geocoded target
      // (a backend geocoding race) must not blank a perfectly good estimate.
      _lastEtaKey = null;
      return;
    }
    if (_onKnownRoute(target, rider)) return;
    final key = '${rider.lat.toStringAsFixed(4)},'
        '${rider.lng.toStringAsFixed(4)}->${target.id}';
    if (key == _lastEtaKey && etaMeters.value != null) return;
    _lastEtaKey = key;

    final seq = ++_etaRequestSeq;
    try {
      final to = GeoPoint(target.lat!, target.lng!);
      final result = await _osrm.route([rider, to]);
      if (result != null) {
        _routes[target.id] = _Routed(result, from: rider, to: to);
      }
      if (seq != _etaRequestSeq) return;
      if (selectedJobId.value != null) return;
      if (_etaTarget()?.id != target.id) return;
      final meters = result?.distanceMeters;
      if (meters != null) {
        etaMeters.value = meters;
      } else {
        // OSRM returned nothing usable (rate-limited demo server / no route).
        // Keep the last good distance on the card and clear the memo so the
        // next poll retries, rather than blanking the estimate.
        _lastEtaKey = null;
      }
    } catch (_) {
      // Transient failure — leave the previous value in place and retry.
      _lastEtaKey = null;
    }
  }

  // ---- Route reveal animation ----------------------------------------------

  void _startRouteAnim() => _startReveal(_routeAnim);

  void _stopRouteAnim() => _routeAnim.stop();

  /// A reveal driver: eases [count] from 2 up to all of [points] as [anim]
  /// runs. Only writes [count] when it changes, so the map rebuilds per new
  /// point rather than per frame.
  AnimationController _revealAnim(
    Duration duration,
    RxInt count,
    Rxn<List<GeoPoint>> points,
  ) {
    final anim = AnimationController(vsync: this, duration: duration);
    final eased = CurvedAnimation(parent: anim, curve: Motion.emphasized);
    anim.addListener(() {
      final total = points.value?.length ?? 0;
      if (total < 2) return;
      final target = (total * eased.value).round().clamp(2, total);
      if (target != count.value) count.value = target;
    });
    return anim;
  }

  /// Draws a line on from its first point — or all at once under the OS
  /// "Remove animations" setting.
  void _startReveal(AnimationController anim) {
    if (Motion.reducedNow) {
      anim.value = 1;
    } else {
      anim.forward(from: 0);
    }
  }

  // ---- Polling --------------------------------------------------------------

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(_pollInterval, (_) {
      if (!_isForeground) return;
      refreshToday();
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  /// Hydrate from SharedPreferences so the user sees something on the first
  /// frame, even when the network call hasn't completed yet (or fails).
  Future<void> _loadCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      // Before the jobs land: their change handler is what draws the route.
      _loadRouteCache(prefs);
      final raw = prefs.getString(DispatchConstants.prefJobsTodayCache);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      _todayJson = decoded.whereType<Map<String, dynamic>>().toList();
      jobs.assignAll(_todayJson.map(DispatchJob.fromJson));
      final stamp = prefs.getString(DispatchConstants.prefJobsTodayCachedAt);
      if (stamp != null) lastFetchedAt.value = DateTime.tryParse(stamp);
      isStale.value = true; // mark stale until next successful refresh
    } catch (e) {
      log(
        'DispatchJobsController: failed to load cache: $e',
        name: 'DispatchJobsController',
        level: 900,
      );
    }
  }

  /// The last drawn route, so reopening the app shows it before any fetch.
  void _loadRouteCache(SharedPreferences prefs) {
    try {
      final raw = prefs.getString(DispatchConstants.prefRouteCache);
      if (raw == null) return;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      GeoPoint point(dynamic p) =>
          GeoPoint((p[0] as num).toDouble(), (p[1] as num).toDouble());
      // An entry from before `from`/`to` were stored throws here and is
      // skipped: its line cannot be checked against the rider or the job.
      _routes[m['job_id'] as int] = _Routed(
        DispatchRoute(
          points: [for (final p in m['points'] as List) point(p)],
          durationSeconds: m['duration'] as int,
          distanceMeters: (m['distance'] as num).toDouble(),
        ),
        from: point(m['from']),
        to: point(m['to']),
      );
    } catch (_) {
      // A corrupt entry just means the first route is fetched, as before.
    }
  }

  Future<void> _writeRouteCache(int jobId, _Routed routed) async {
    if (isClosed) return;
    try {
      final route = routed.route;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        DispatchConstants.prefRouteCache,
        jsonEncode({
          'job_id': jobId,
          'duration': route.durationSeconds,
          'distance': route.distanceMeters,
          'from': [routed.from.lat, routed.from.lng],
          'to': [routed.to.lat, routed.to.lng],
          'points': [
            for (final p in route.points) [p.lat, p.lng],
          ],
        }),
      );
    } catch (e) {
      log(
        'DispatchJobsController: failed to write route cache: $e',
        name: 'DispatchJobsController',
        level: 900,
      );
    }
  }

  /// Today's jobs exactly as the API sent them — what the cache stores, so
  /// a cold start or offline session renders the same cards as online.
  List<Map<String, dynamic>> _todayJson = [];

  Future<void> _writeCache() async {
    // Signed out while a request was on its way: nothing is kept.
    if (isClosed) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        DispatchConstants.prefJobsTodayCache,
        jsonEncode(_todayJson),
      );
      await prefs.setString(
        DispatchConstants.prefJobsTodayCachedAt,
        DateTime.now().toIso8601String(),
      );
    } catch (e) {
      log(
        'DispatchJobsController: failed to write cache: $e',
        name: 'DispatchJobsController',
        level: 900,
      );
    }
  }

  /// [quiet] is for a refresh nobody asked for (the one that follows a
  /// finish): if it fails, the screen keeps what it has and says nothing;
  /// the 30 s poll reports a lost connection soon enough.
  Future<void> refreshToday({bool quiet = false}) async {
    isLoading.value = true;
    if (!quiet) error.value = null;
    try {
      final patchesBefore = _patches;
      var fetched = await _ds.jobsTodayJson();
      if (patchesBefore != _patches) {
        // A job changed here (a Start, a Finish) while this list was on its
        // way: the list is the older of the two and would undo it. Once
        // more; the 30 s poll covers a second collision.
        fetched = await _ds.jobsTodayJson();
      }
      _todayJson = [...fetched];
      jobs.assignAll(_todayJson.map(DispatchJob.fromJson));
      isStale.value = false;
      lastFetchedAt.value = DateTime.now();
      await _writeCache();
    } on DispatchApiException catch (e) {
      if (await _handleTerminalAuth(e)) return;
      if (quiet) return;
      // Keep any cached jobs visible; surface a friendly error.
      error.value = userMessage(e);
      if (jobs.isNotEmpty) isStale.value = true;
    } catch (e) {
      if (quiet) return;
      error.value = userMessage(e);
      if (jobs.isNotEmpty) isStale.value = true;
    } finally {
      isLoading.value = false;
    }
  }

  /// Fetches the latest snapshot for one job and patches it into [jobs].
  /// Returns the fresh copy, or null on failure (caller may surface error).
  Future<DispatchJob?> fetchDetail(int id) async {
    try {
      final fresh = await _ds.jobDetail(id);
      _patch(fresh);
      return fresh;
    } on DispatchApiException catch (e) {
      if (await _handleTerminalAuth(e)) return null;
      rethrow;
    }
  }

  /// Completed jobs as last fetched, so the history page shows them at once
  /// and refreshes behind them (#62). Dies with this controller at sign-out,
  /// so a new rider never sees the previous one's list.
  List<DispatchJob> history = const [];

  Future<void> refreshHistory() async {
    try {
      history = await _ds.jobsHistory();
    } on DispatchApiException catch (e) {
      if (await _handleTerminalAuth(e)) return;
      rethrow;
    }
  }

  /// Starts a job. Returns the updated job on success.
  /// Throws [DispatchQueuedException] if the call failed transiently and was
  /// queued for later sync. On 401/403 wipes auth and rethrows.
  Future<DispatchJob> startJob(int jobId) async {
    final startedAt = DateTime.now();
    final key = await DispatchIdempotencyStore.getOrCreate(
      action: _startAction,
      jobId: jobId,
    );
    try {
      final updated = await _ds.startJob(
        jobId,
        idempotencyKey: key,
        startedAt: startedAt,
      );
      _patch(updated);
      await DispatchIdempotencyStore.clear(action: _startAction, jobId: jobId);
      return updated;
    } on DispatchApiException catch (e) {
      if (e.isUnauthorized || e.isAccountDisabled) {
        await _handleTerminalAuth(e);
        rethrow;
      }
      // Transient: queue for later. Keeps the idempotency key in place so
      // the sync service replays the same key.
      if (e.isNetwork || e.statusCode >= 500) {
        // The sync service starts after the first frame (#62). Before that
        // the action goes straight into the queue it drains once it is up.
        final enqueue = Get.isRegistered<DispatchSyncService>()
            ? Get.find<DispatchSyncService>().enqueueStart
            : DispatchQueueRepository().enqueueStart;
        await enqueue(jobId, startedAt: startedAt);
        await _showQueued(jobId, {'status': 1});
        throw DispatchQueuedException(_startAction, jobId);
      }
      if (e.statusCode >= 400 && e.statusCode < 500 && e.statusCode != 409) {
        await DispatchIdempotencyStore.clear(
            action: _startAction, jobId: jobId);
      }
      if (e.isConflict) {
        await fetchDetail(jobId);
        await DispatchIdempotencyStore.clear(
            action: _startAction, jobId: jobId);
      }
      rethrow;
    }
  }

  /// Finishes a job with optional notes and photos.
  /// Throws [DispatchQueuedException] if queued for later sync.
  Future<DispatchJob> finishJob(
    int jobId, {
    String? notes,
    String? meterNumber,
    List<File> photos = const [],
  }) async {
    final finishedAt = DateTime.now();
    final key = await DispatchIdempotencyStore.getOrCreate(
      action: _finishAction,
      jobId: jobId,
    );
    try {
      final updated = await _ds.finishJob(
        jobId,
        idempotencyKey: key,
        notes: notes,
        meterNumber: meterNumber,
        photos: photos,
        finishedAt: finishedAt,
      );
      _patch(updated);
      await DispatchIdempotencyStore.clear(
          action: _finishAction, jobId: jobId);
      // Renumber the remaining stops now, not at the next poll (#85).
      unawaited(refreshToday(quiet: true));
      return updated;
    } on DispatchApiException catch (e) {
      if (e.isUnauthorized || e.isAccountDisabled) {
        await _handleTerminalAuth(e);
        rethrow;
      }
      if (e.isNetwork || e.statusCode >= 500) {
        // Same as Start: queued even before the sync service is up.
        final enqueue = Get.isRegistered<DispatchSyncService>()
            ? Get.find<DispatchSyncService>().enqueueFinish
            : DispatchQueueRepository().enqueueFinish;
        await enqueue(
          jobId,
          notes: notes,
          meterNumber: meterNumber,
          photos: photos,
          finishedAt: finishedAt,
        );
        await _showQueued(jobId, {'status': 2});
        throw DispatchQueuedException(_finishAction, jobId);
      }
      if (e.statusCode >= 400 && e.statusCode < 500 && e.statusCode != 409) {
        await DispatchIdempotencyStore.clear(
            action: _finishAction, jobId: jobId);
      }
      if (e.isConflict) {
        await fetchDetail(jobId);
        await DispatchIdempotencyStore.clear(
            action: _finishAction, jobId: jobId);
      }
      rethrow;
    }
  }

  /// Shows a queued Start/Finish on the job (and in the cache) before it
  /// syncs, so the panel stops offering the same action again. The
  /// pending-sync badge covers it until the queue drains.
  Future<void> _showQueued(int jobId, Map<String, dynamic> changes) async {
    final i = _todayJson.indexWhere((j) => j['id'] == jobId);
    if (i < 0) return;
    _todayJson[i] = {..._todayJson[i], ...changes};
    _patch(DispatchJob.fromJson(_todayJson[i]));
    await _writeCache();
  }

  /// Counts single-job updates, so [refreshToday] can tell that a list it
  /// asked for earlier is older than what is on screen.
  int _patches = 0;

  void _patch(DispatchJob fresh) {
    _patches++;
    final idx = jobs.indexWhere((j) => j.id == fresh.id);
    if (idx >= 0) {
      jobs[idx] = fresh;
    } else {
      jobs.add(fresh);
    }
  }

  /// Returns true if [e] was a terminal auth failure and the caller should
  /// stop. The dispatch auth controller is responsible for routing to login.
  Future<bool> _handleTerminalAuth(DispatchApiException e) async {
    if (!Get.isRegistered<DispatchAuthController>()) return false;
    final auth = Get.find<DispatchAuthController>();
    if (e.isUnauthorized) {
      await auth.handleUnauthorized();
      return true;
    }
    if (e.isAccountDisabled) {
      await auth.handleDisabled(e.message);
      return true;
    }
    return false;
  }
}

/// A fetched route with the two ends it was asked for: where the rider was,
/// and where the job was. Both decide whether the line can still be used.
class _Routed {
  const _Routed(this.route, {required this.from, required this.to});

  final DispatchRoute route;
  final GeoPoint from;
  final GeoPoint to;
}
