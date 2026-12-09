import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/data/dispatch/models/dispatch_job_model.dart';
import 'package:fms/page/dispatch/controller/dispatch_jobs_controller.dart';
import 'package:fms/page/dispatch/presentation/dispatch_jobs_page.dart';
import 'package:get/get.dart';

/// Jobs state only; skips the polling, GPS and fetches started in onInit.
class _IdleJobsController extends DispatchJobsController {
  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  // ignore: must_call_super
  void onClose() {}
}

/// Every label the MCS mapper can send in the Detail section, in its order.
const _detailLabels = [
  'Service code', 'Record id', 'Account no', 'Account code', 'Rate code',
  'District office', 'District code', 'Town code', 'Barangay code',
  'Pole number', 'Meter serial', 'Meter brand', 'Meter seal',
  'Transformer serial', 'Transformer brand', 'Basic multiplier',
  'Transformer multiplier', 'Approved load', 'Last reading (kWh)',
  'Job type', 'Inspection code', 'Inspection nature', 'Request id',
  'Request group', 'Request nature', 'Additional info', 'Nearest account',
  'Requestor', 'Receiver', 'Remarks', 'Encoder',
];

DispatchJob _ormecoJob({String? flag, String customer = 'JUAN DELA CRUZ'}) =>
    DispatchJob.fromJson({
      'id': 908192,
      'job_name': 'New Connection',
      'customer': customer,
      'address': 'Brgy. Lalud, Calapan City',
      'lat': 13.41,
      'lng': 121.18,
      'scheduled_arrival': '2026-10-29T09:30:00',
      'external_status': flag == null ? null : 'has_problem',
      'external_status_label': flag,
      'external_details': [
        {
          'heading': 'Detail',
          'fields': [
            for (final l in _detailLabels)
              {
                'label': l,
                'value': l == 'Remarks'
                    ? 'Customer requests a morning visit.\nCall first.'
                    : '012026940280',
              },
          ],
        },
      ],
    });

Future<void> _pumpPanel(WidgetTester tester,
    [DispatchJob? job,
    double? etaMeters,
    double textScale = 1,
    Size screen = const Size(360, 780),
    bool fresh = true,
    ValueChanged<double>? onFracChanged]) async {
  tester.view.physicalSize = screen;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  // Fresh tree each time, so a second pump doesn't inherit expanded tiles —
  // unless the test is about the same panel getting an updated job.
  if (fresh) await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: Scaffold(
      body: Align(
        alignment: Alignment.bottomCenter,
        child: debugFocusedJobPanel(
          job ?? _ormecoJob(),
          etaMeters: etaMeters,
          onFracChanged: onFracChanged,
        ),
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

final _handle = find.byWidgetPredicate(
    (w) => w is Semantics && w.properties.label == 'Resize job panel');

/// Drags the panel all the way down and returns its settled rect.
Future<Rect> _dragToPeek(WidgetTester tester) async {
  await tester.drag(_handle, const Offset(0, 700));
  await tester.pumpAndSettle();
  return tester.getRect(find.byType(AnimatedContainer));
}

/// A job with three sections; the middle one holds only a note, so it is
/// moved to the top block (and its section dropped) once the job is flagged.
DispatchJob _threeSections({String? flag}) => DispatchJob.fromJson({
      'id': 908193,
      'job_name': 'Reconnection',
      'customer': 'MARIA SANTOS',
      'address': 'Brgy. Lalud, Calapan City',
      'lat': 13.41,
      'lng': 121.18,
      'external_status': flag == null ? null : 'has_problem',
      'external_status_label': flag,
      'external_details': [
        for (final (heading, label) in [
          ('Detail', 'Account no'),
          ('Action', 'Action taken'),
          ('Billing', 'Amount due'),
        ])
          {
            'heading': heading,
            'fields': [
              {'label': label, 'value': '012026940280'},
            ],
          },
      ],
    });

/// A job whose labels and values are short enough to sit two to a row in
/// the test font. Remarks is one of ORMECO's notes.
DispatchJob _shortFields({String? flag, String? scheduled}) =>
    DispatchJob.fromJson({
      'id': 908194,
      'job_name': 'Disconnection',
      'customer': 'PEDRO REYES',
      'address': 'Brgy. Lalud, Calapan City',
      'lat': 13.41,
      'lng': 121.18,
      'scheduled_arrival': scheduled,
      'external_status': flag == null ? null : 'has_problem',
      'external_status_label': flag,
      'external_details': [
        {
          'heading': 'Detail',
          'fields': [
            for (final (label, value) in [
              ('Account no', '0012'),
              ('Meter no', '0034'),
              ('Meter brand', 'EDMI'),
              ('Pole no', '77'),
              ('Action taken', 'Read the meter.\nSealed it.'),
              ('Encoder', 'ADMIN'),
              ('Remarks', 'CLOSED'),
            ])
              {'label': label, 'value': value},
          ],
        },
      ],
    });

void main() {
  // A poll can change the job under an open panel.
  testWidgets('an expanded section does not hand its state to the next one '
      'when it disappears', (tester) async {
    await _pumpPanel(tester, _threeSections());
    await tester.ensureVisible(find.text('Action'));
    await tester.tap(find.text('Action'));
    await tester.pumpAndSettle();
    expect(find.text('Action taken'), findsOneWidget);

    // Flagged: the Action section's only field moves to the top block.
    await _pumpPanel(tester, _threeSections(flag: 'Has problem'), null, 1,
        const Size(360, 780), false);

    expect(find.text('Billing'), findsOneWidget);
    expect(find.text('Amount due'), findsNothing,
        reason: 'Billing was never opened');
  });

  testWidgets('the panel grows when the job under it gains content',
      (tester) async {
    await _pumpPanel(tester, _ormecoJob());
    final before = tester.getRect(find.byType(AnimatedContainer)).height;

    // Flagged: the status pill and the remarks appear in the top block.
    await _pumpPanel(tester, _ormecoJob(flag: 'Has problem'), null, 1,
        const Size(360, 780), false);

    expect(tester.getRect(find.byType(AnimatedContainer)).height,
        greaterThan(before));
  });

  // The same panel stays up when the rider goes straight from one job to
  // another; what it kept for the first job must not carry over.
  testWidgets('another job under the panel starts with its sections closed',
      (tester) async {
    await _pumpPanel(tester, _threeSections());
    await tester.ensureVisible(find.text('Detail'));
    await tester.tap(find.text('Detail'));
    await tester.pumpAndSettle();
    expect(find.text('Account no'), findsOneWidget);

    await _pumpPanel(
        tester, _shortFields(), null, 1, const Size(360, 780), false);

    expect(find.text('PEDRO REYES'), findsOneWidget);
    expect(find.text('Account no'), findsNothing,
        reason: 'Detail was opened on the other job');
  });

  testWidgets('another job under a panel the rider dragged down opens to '
      'show all of it', (tester) async {
    await _pumpPanel(tester, _threeSections());
    final peek = (await _dragToPeek(tester)).height;

    await _pumpPanel(
        tester, _shortFields(), null, 1, const Size(360, 780), false);

    final panel = tester.getRect(find.byType(AnimatedContainer));
    expect(panel.height, greaterThan(peek));
    expect(tester.getRect(find.text('Accept job')).bottom,
        lessThanOrEqualTo(panel.bottom));
  });

  testWidgets('another job under a scrolled panel starts from the top',
      (tester) async {
    // A short screen and 2x text: neither job fits, so the panel scrolls.
    const screen = Size(360, 480);
    await _pumpPanel(tester, _ormecoJob(), null, 2, screen);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -200));
    await tester.pumpAndSettle();
    ScrollPosition position() => tester
        .state<ScrollableState>(find.descendant(
          of: find.byType(CustomScrollView),
          matching: find.byType(Scrollable),
        ))
        .position;
    expect(position().pixels, greaterThan(0));

    await _pumpPanel(tester, _shortFields(), null, 2, screen, false);

    expect(position().pixels, 0);
  });

  testWidgets('an opened panel shows everything: nothing is left to scroll',
      (tester) async {
    await _pumpPanel(tester);
    final position = tester
        .state<ScrollableState>(find.descendant(
          of: find.byType(CustomScrollView),
          matching: find.byType(Scrollable),
        ))
        .position;
    expect(position.maxScrollExtent, 0);
    expect(find.text('Navigate'), findsOneWidget);
  });

  // The map frames the route above the height the panel reports. A fresh
  // copy of the job arrives with every 30 s poll.
  testWidgets('a panel the rider dragged down still reports its own height '
      'when the job under it is refreshed', (tester) async {
    double? reported;
    void report(double f) => reported = f;
    await _pumpPanel(tester, _ormecoJob(), null, 1, const Size(360, 780), true,
        report);
    final peek = (await _dragToPeek(tester)).height / 780;
    expect(reported, closeTo(peek, 0.001));

    await _pumpPanel(tester, _ormecoJob(), null, 1, const Size(360, 780),
        false, report);

    expect(tester.getRect(find.byType(AnimatedContainer)).height / 780,
        closeTo(peek, 0.001),
        reason: 'the rider\'s size is kept');
    expect(reported, closeTo(peek, 0.001));
  });

  testWidgets('the content scrolls when even the summary does not fit',
      (tester) async {
    // A short screen, 2x text and a three-line name: the summary alone is
    // taller than the panel is allowed to be.
    await _pumpPanel(
      tester,
      _ormecoJob(customer: 'JUAN MIGUEL DELA CRUZ SANTOS REYES III AND SONS'),
      null,
      2,
      const Size(360, 480),
    );

    await tester.drag(
        find.byType(CustomScrollView), const Offset(0, -200));
    await tester.pumpAndSettle();

    final scroll = tester.state<ScrollableState>(find.descendant(
      of: find.byType(CustomScrollView),
      matching: find.byType(Scrollable),
    ));
    expect(scroll.position.pixels, greaterThan(0));
  });

  // Dragged shorter than its content, or with a section open, the panel
  // scrolls: the way back to the list must not scroll away with it.
  testWidgets('the close button and the name stay put when the content '
      'scrolls', (tester) async {
    await _pumpPanel(tester);
    await tester.ensureVisible(find.text('Detail'));
    await tester.tap(find.text('Detail'));
    await tester.pumpAndSettle();
    final close = find.byTooltip('Back to list');
    final name = find.text('JUAN DELA CRUZ');
    final closeBefore = tester.getRect(close);
    final nameBefore = tester.getRect(name);
    final destination = tester.getRect(find.text('DESTINATION'));

    await tester.drag(find.text('Detail'), const Offset(0, -200));
    await tester.pumpAndSettle();

    expect(tester.getRect(find.text('DESTINATION')).top,
        lessThan(destination.top),
        reason: 'the content did scroll');
    expect(tester.getRect(close), closeBefore);
    expect(tester.getRect(name), nameBefore);
    // And it still closes: nothing scrolled over it takes the tap.
    await tester.tap(close);
    expect(tester.takeException(), isNull);
  });

  // ORMECO's notes on a flagged job are not part of the schedule. (Short
  // texts: the test font is wide, and only what fits half the width pairs.)
  testWidgets('a short note is not put beside a timestamp', (tester) async {
    await _pumpPanel(
        tester, _shortFields(flag: 'Has problem', scheduled: '9:30 AM'));
    final note = tester.getRect(find.text('REMARKS'));
    final scheduled = tester.getRect(find.text('SCHEDULED'));
    expect(scheduled.top, greaterThan(note.bottom));
    expect(scheduled.left, note.left, reason: 'each starts its own row');
  });

  // The rule chosen in #72: rows are filled in the mapper's order, so no
  // short field sits beside a gap. Only a field that needs the width (here
  // the two-line Action taken) takes a row alone.
  testWidgets('detail fields fill rows two by two, in order', (tester) async {
    await _pumpPanel(tester, _shortFields());
    await tester.ensureVisible(find.text('Detail'));
    await tester.tap(find.text('Detail'));
    await tester.pumpAndSettle();
    Rect at(String label) => tester.getRect(find.text(label));

    expect(at('Meter no').top, at('Account no').top);
    expect(at('Meter no').left, greaterThan(at('Account no').right));
    expect(at('Meter brand').top, greaterThan(at('Account no').top));
    expect(at('Pole no').top, at('Meter brand').top);
    expect(at('Action taken').top, greaterThan(at('Meter brand').top));
    expect(at('Encoder').top, greaterThan(at('Action taken').top));
    expect(at('Encoder').left, at('Account no').left);
  });

  testWidgets('the close button is a full 48dp target', (tester) async {
    await _pumpPanel(tester);
    // The button with its tap-target padding, not just the inked box.
    final size = tester.getSize(find.widgetWithIcon(IconButton, Icons.close));
    expect(size.width, greaterThanOrEqualTo(48));
    expect(size.height, greaterThanOrEqualTo(48));
  });

  testWidgets('detail labels stay on one line at 1.0x on a 360dp phone',
      (tester) async {
    await _pumpPanel(tester);
    await tester.ensureVisible(find.text('Detail'));
    await tester.tap(find.text('Detail'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final oneLine = tester.getSize(find.text('Record id')).height;
    for (final label in _detailLabels) {
      expect(tester.getSize(find.text(label)).height, oneLine,
          reason: '"$label" wrapped');
    }
    // The schedule caption too (it wrapped as "Schedule/d" at 1.3x).
    expect(tester.getSize(find.text('SCHEDULED')).height,
        lessThanOrEqualTo(oneLine));
  });

  testWidgets('detail labels are bold and smaller than their values',
      (tester) async {
    await _pumpPanel(tester);
    await tester.ensureVisible(find.text('Detail'));
    await tester.tap(find.text('Detail'));
    await tester.pumpAndSettle();

    final label = tester.widget<Text>(find.text('Account no')).style!;
    final value = tester.widget<Text>(find.text('012026940280').first).style!;
    expect(label.fontWeight, FontWeight.w700);
    expect(value.fontWeight, isNot(FontWeight.w700));
    expect(label.fontSize!, lessThan(value.fontSize!));
  });

  testWidgets('section header is clipped round; its chevron turns',
      (tester) async {
    await _pumpPanel(tester);
    final header = find.ancestor(
        of: find.byType(ListTile), matching: find.byType(Material));
    final material = tester.widget<Material>(header.first);
    expect(material.clipBehavior, isNot(Clip.none));
    final shape = material.shape;
    expect(shape, isA<RoundedRectangleBorder>());
    expect((shape! as RoundedRectangleBorder).borderRadius,
        isNot(BorderRadius.zero));

    double turns() =>
        tester.widget<AnimatedRotation>(find.byType(AnimatedRotation)).turns;
    expect(turns(), 0);
    await tester.ensureVisible(find.text('Detail'));
    await tester.tap(find.text('Detail'));
    await tester.pumpAndSettle();
    expect(turns(), 0.5);
  });

  testWidgets('account button is a circle centred in the island\'s round end',
      (tester) async {
    final ctrl = _IdleJobsController();
    addTearDown(Get.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SafeArea(child: debugMapTopBar(ctrl))),
    ));

    final materials = find.ancestor(
        of: find.byTooltip('Profile'), matching: find.byType(Material));
    final button = materials.at(0);
    final island = materials.at(1);
    expect(tester.widget<Material>(button).shape, isA<CircleBorder>());
    final b = tester.getRect(button);
    final i = tester.getRect(island);
    expect(b.width, b.height, reason: 'a circle, not an oval');
    expect(b.width, greaterThanOrEqualTo(48));
    final inset = b.top - i.top;
    expect(i.bottom - b.bottom, inset, reason: 'vertically centred');
    expect(i.right - b.right, inset, reason: 'same gap on the right');
    // The island's end is a semicircle, so the gap is even all round.
    final radius =
        (tester.widget<Material>(island).borderRadius! as BorderRadius)
            .topRight;
    expect(radius.x, i.height / 2);
  });

  testWidgets('close button sits on the name row, centred on it',
      (tester) async {
    await _pumpPanel(tester);
    final name = find.text('JUAN DELA CRUZ');
    final close = find.byTooltip('Back to list');
    expect(tester.getCenter(close).dy, closeTo(tester.getCenter(name).dy, 1));
    // The stop disc shares that centre too.
    final disc = find
        .ancestor(of: find.text('1'), matching: find.byType(Container))
        .first;
    expect(tester.getCenter(disc).dy, closeTo(tester.getCenter(close).dy, 1));
    expect(tester.getTopLeft(disc).dx, 18, reason: 'same left edge');
    expect(tester.getTopLeft(name).dx, 18 + 24 + 10);
    final oneLine = tester.getSize(name).height;

    // A long name wraps before the ✕ and never runs under it.
    await _pumpPanel(
        tester,
        _ormecoJob(
            customer: 'JUAN DELA CRUZ Y SANTOS ELECTRICAL SUPPLY AND '
                'HARDWARE TRADING'));
    final long = find.textContaining('JUAN DELA CRUZ Y SANTOS');
    expect(tester.getSize(long).height, greaterThan(oneLine));
    expect(tester.getRect(long).right,
        lessThanOrEqualTo(tester.getRect(close).left));
    expect(tester.getCenter(close).dy, closeTo(tester.getCenter(long).dy, 1));
    // With a wrapped name the disc moves down with it, level with the ✕
    // (user feedback 2026-10-30: it sat on the first line, above the ✕).
    expect(tester.getCenter(disc).dy, closeTo(tester.getCenter(close).dy, 1));
  });

  testWidgets('dragged all the way down, the panel shows exactly the summary',
      (tester) async {
    await _pumpPanel(tester, _ormecoJob(flag: 'Has problem'), 1200);
    final panel = await _dragToPeek(tester);
    // The pills + distance row is the summary's last row: fully in, and
    // exactly: its 16 bottom gap, no more.
    expect(find.text('Has problem'), findsOneWidget);
    final row = find
        .ancestor(of: find.text('away'), matching: find.byType(Wrap))
        .first;
    expect(panel.bottom - tester.getRect(row).bottom, closeTo(16, 1));
    // The next caption isn't.
    expect(tester.getRect(find.text('REMARKS')).top,
        greaterThanOrEqualTo(panel.bottom));
  });

  testWidgets('at the smallest size the content does not scroll',
      (tester) async {
    await _pumpPanel(tester);
    await _dragToPeek(tester);
    // The name row is pinned either way; the content under it is what moves.
    final content = find.text('DESTINATION');
    final before = tester.getRect(content);
    await tester.drag(content, const Offset(0, -200));
    await tester.pumpAndSettle();
    expect(tester.getRect(content), before);
    // Opened again, it scrolls as before.
    await tester.tap(_handle);
    await tester.pumpAndSettle();
    await tester.tap(_handle); // fit → near-full
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Detail'));
    await tester.tap(find.text('Detail'));
    await tester.pumpAndSettle();
    final opened = tester.getRect(content);
    await tester.drag(content, const Offset(0, -200));
    await tester.pumpAndSettle();
    expect(tester.getRect(content).top, lessThan(opened.top));
  });

  testWidgets('the smallest size grows with a long name and 1.3x text',
      (tester) async {
    await _pumpPanel(tester);
    final short = (await _dragToPeek(tester)).height;
    await _pumpPanel(
        tester,
        _ormecoJob(
            customer: 'JUAN DELA CRUZ Y SANTOS ELECTRICAL SUPPLY AND '
                'HARDWARE TRADING CORPORATION OF ORIENTAL MINDORO'));
    final longName = await _dragToPeek(tester);
    expect(longName.height, greaterThan(short));
    expect(tester.getRect(find.text('SCHEDULED')).top,
        greaterThanOrEqualTo(longName.bottom));
    await _pumpPanel(tester, null, null, 1.3);
    final large = await _dragToPeek(tester);
    expect(large.height, greaterThan(short));
    final pill = tester.getRect(find.text('Not started'));
    expect(pill.bottom, lessThanOrEqualTo(large.bottom));
    expect(tester.getRect(find.text('SCHEDULED')).top,
        greaterThanOrEqualTo(large.bottom));
  });

  testWidgets('a flagged job shows its notes once, up top, not in Detail',
      (tester) async {
    await _pumpPanel(tester, _ormecoJob(flag: 'Has problem'));
    expect(find.text('REMARKS'), findsOneWidget);
    expect(find.text('Customer requests a morning visit.\nCall first.'),
        findsOneWidget);
    expect(find.text('ADDITIONAL INFO'), findsOneWidget);
    await tester.ensureVisible(find.text('Detail'));
    await tester.tap(find.text('Detail'));
    await tester.pumpAndSettle();
    expect(find.text('Remarks'), findsNothing);
    expect(find.text('Additional info'), findsNothing);
    expect(find.text('Customer requests a morning visit.\nCall first.'),
        findsOneWidget);
    expect(find.text('Encoder'), findsOneWidget); // the rest of Detail stays

    // Unflagged: nothing up top, notes stay in Detail.
    await _pumpPanel(tester);
    expect(find.text('REMARKS'), findsNothing);
    await tester.ensureVisible(find.text('Detail'));
    await tester.tap(find.text('Detail'));
    await tester.pumpAndSettle();
    expect(find.text('Remarks'), findsOneWidget);
  });
}
