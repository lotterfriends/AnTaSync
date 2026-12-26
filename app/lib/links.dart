import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Links with `antasync:` that the user opened, for example from the page of an invitation. Only on Android.
class AppLinks extends ChangeNotifier {
  static const _channel = MethodChannel('antasync/links');

  String? _link;

  Future<void> init() async {
    if (!Platform.isAndroid) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'open') _set(call.arguments as String?);
    });
    _set(await _channel.invokeMethod<String>('take'));
  }

  void _set(String? link) {
    if (link == null) return;
    _link = link;
    notifyListeners();
  }

  /// The last link, once.
  String? take() {
    final link = _link;
    _link = null;
    return link;
  }
}
