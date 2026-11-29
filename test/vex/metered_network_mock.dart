import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Answers the fork's `isActiveNetworkMetered` like Android would; removed at
/// the end of the test.
void mockActiveNetworkMetered(bool metered) {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.plezy.vex/refill');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    if (call.method == 'isActiveNetworkMetered') return metered;
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}
