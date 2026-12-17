import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import 'review_service.dart';

/// Stores the active Windows intervals reported by the native window.
class WindowsReviewSession {
  WindowsReviewSession(this._service, this._projectId) {
    _activity = const EventChannel('voicex/review_activity')
        .receiveBroadcastStream()
        .listen(
          _onActivity,
          onError: (Object error) {
            _interval = null;
            debugPrint('Could not monitor Windows review activity: $error');
          },
        );
  }

  final ReviewService _service;
  final String _projectId;
  late final StreamSubscription<dynamic> _activity;
  ({String id, int start})? _interval;
  Future<void> _writes = Future<void>.value();

  void _onActivity(dynamic event) {
    if (event case [final bool active, final int timestamp]) {
      if (active && _interval == null) {
        _interval = (id: const Uuid().v4(), start: timestamp);
        return;
      }
      _checkpoint(timestamp);
      if (!active) _interval = null;
    }
  }

  void _checkpoint(int timestamp) {
    final interval = _interval;
    if (interval == null || timestamp <= interval.start) return;
    // Keep an explicit end at every checkpoint, even if the process quits.
    _writes = _writes
        .then(
          (_) => _service.saveWindowsSession(
            sessionId: interval.id,
            projectId: _projectId,
            startedAtMs: interval.start,
            endedAtMs: timestamp,
          ),
        )
        .catchError((Object error) {
          debugPrint('Could not save Windows review activity: $error');
        });
  }

  Future<void> close() async {
    final cancelled = _activity.cancel();
    _checkpoint(DateTime.now().millisecondsSinceEpoch);
    _interval = null;
    await Future.wait([cancelled, _writes]);
  }
}
