import 'package:flutter_test/flutter_test.dart';

import 'package:he4rtr4te/main.dart';

void main() {
  testWidgets('app renders title', (WidgetTester tester) async {
    await tester.pumpWidget(const HeartRateApp());
    expect(find.text('he4rtr4te'), findsOneWidget);
  });
}
