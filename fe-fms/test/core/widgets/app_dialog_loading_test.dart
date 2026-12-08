// The blocking spinner's closer removes the spinner and nothing else. A
// logout can replace every route while the request is still in flight; a
// plain pop() then took the sign-in page off the stack and left a blank
// screen.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/core/widgets/app_dialog.dart';

void main() {
  Future<BuildContext> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('job page'))),
    );
    return tester.element(find.text('job page'));
  }

  testWidgets('the closer takes the spinner down, once', (tester) async {
    final close = AppDialog.showLoading(await pumpPage(tester));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    close();
    close();
    await tester.pumpAndSettle();

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('job page'), findsOneWidget);
  });

  testWidgets('after a logout replaced the stack, the closer pops nothing',
      (tester) async {
    final context = await pumpPage(tester);
    final navigator = Navigator.of(context, rootNavigator: true);
    final close = AppDialog.showLoading(context);
    await tester.pump();

    navigator.pushAndRemoveUntil(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('sign in')),
      ),
      (_) => false,
    );
    await tester.pumpAndSettle();

    close();
    await tester.pumpAndSettle();

    expect(find.text('sign in'), findsOneWidget);
  });
}
