import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../domain/enums/session_phase.dart';
import '../../domain/enums/sync_state.dart';
import '../../domain/models/session.dart';
import '../../domain/models/session_event.dart';
import '../../core/extensions/date_time_x.dart';
import '../../data/repositories/session_repository_impl.dart';
import 'session_engine_state.dart';

class SessionEngine extends Notifier<SessionEngineState> with WidgetsBindingObserver {
  static const Duration graceWindow = Duration(minutes: 3);

  Timer? _ticker;
  SessionRepositoryImpl get _repo => ref.read(sessionRepositoryProvider);
  final _uuid = const Uuid();

  @override
  SessionEngineState build() {
    WidgetsBinding.instance.addObserver(this);
    ref.onDispose(() {
      WidgetsBinding.instance.removeObserver(this);
      _ticker?.cancel();
    });
    _restore();
    return const SessionEngineState();
  }

  Future<void> _restore() async {
    final session = await _repo.getActiveSession();
    if (session == null) {
      state = const SessionEngineState(phase: SessionPhase.idle);
      return;
    }

    final now = DateTime.now();

    switch (session.phase) {
      case SessionPhase.running:
        if (session.endsAt != null && !session.endsAt!.isAfter(now)) {
          await _completeInternal(session, now);
          return;
        }
        _enterRunning(session);
        return;

      case SessionPhase.paused:
        if (session.graceEndsAt != null && session.graceEndsAt!.isAfter(now) && session.autoResumeEnabled) {
          await resume(auto: true);
          return;
        }
        if (session.graceEndsAt != null && !session.graceEndsAt!.isAfter(now)) {
          final rested = session.copyWith(
            phase: SessionPhase.resting,
            syncState: SyncState.localOnly,
          );
          await _repo.saveSession(rested);
          state = SessionEngineState(
            phase: SessionPhase.resting,
            session: rested,
            remaining: Duration(seconds: rested.remainingSeconds),
            syncState: rested.syncState,
          );
          return;
        }
        state = SessionEngineState(
          phase: SessionPhase.paused,
          session: session,
          remaining: Duration(seconds: session.remainingSeconds),
          syncState: session.syncState,
        );
        return;

      case SessionPhase.resting:
        state = SessionEngineState(
          phase: SessionPhase.resting,
          session: session,
          remaining: Duration(seconds: session.remainingSeconds),
          syncState: session.syncState,
        );
        return;

      case SessionPhase.completed:
      case SessionPhase.abandoned:
      case SessionPhase.idle:
        state = const SessionEngineState(phase: SessionPhase.idle);
        return;
    }
  }

  Future<void> start({
    required Duration plannedDuration,
    required String saplingId,
    bool autoResumeEnabled = true,
  }) async {
    _ticker?.cancel();

    final now = DateTime.now();
    final sessionId = _uuid.v7();
    final session = Session(
      id: sessionId,
      saplingId: saplingId,
      plannedSeconds: plannedDuration.inSeconds,
      remainingSeconds: plannedDuration.inSeconds,
      phase: SessionPhase.running,
      syncState: SyncState.localOnly,
      startedAt: now,
      endsAt: now.add(plannedDuration),
      autoResumeEnabled: autoResumeEnabled,
      localRevision: _uuid.v7(),
    );

    await _repo.createSession(session);
    await _repo.appendEvent(SessionEvent(
      id: _uuid.v7(),
      sessionId: sessionId,
      type: SessionEventType.sessionStarted,
      occurredAt: now,
      payload: {
        'plannedSeconds': plannedDuration.inSeconds,
        'saplingId': saplingId,
      },
    ));

    _enterRunning(session);
  }

  Future<void> pause() async {
    final current = state.session;
    if (current == null || state.phase != SessionPhase.running) return;

    final now = DateTime.now();
    final remaining = _remainingFrom(current, now);
    _ticker?.cancel();

    final paused = current.copyWith(
      phase: SessionPhase.paused,
      remainingSeconds: remaining.inSeconds,
      pausedAt: now,
      graceEndsAt: now.add(graceWindow),
      endsAt: null,
      localRevision: _uuid.v7(),
    );

    await _repo.saveSession(paused);
    await _repo.appendEvent(SessionEvent(
      id: _uuid.v7(),
      sessionId: paused.id,
      type: SessionEventType.sessionPaused,
      occurredAt: now,
      payload: {
        'remainingSeconds': remaining.inSeconds,
        'graceEndsAt': paused.graceEndsAt!.toIso8601String(),
      },
    ));

    state = SessionEngineState(
      phase: SessionPhase.paused,
      session: paused,
      remaining: remaining,
      syncState: paused.syncState,
    );
  }

  Future<void> resume({bool auto = false}) async {
    final current = state.session;
    if (current == null) return;
    if (state.phase != SessionPhase.paused && state.phase != SessionPhase.resting) return;

    final now = DateTime.now();
    final remaining = Duration(seconds: current.remainingSeconds);

    final resumed = current.copyWith(
      phase: SessionPhase.running,
      endsAt: now.add(remaining),
      pausedAt: null,
      graceEndsAt: null,
      localRevision: _uuid.v7(),
    );

    await _repo.saveSession(resumed);
    await _repo.appendEvent(SessionEvent(
      id: _uuid.v7(),
      sessionId: resumed.id,
      type: SessionEventType.sessionResumed,
      occurredAt: now,
      payload: {
        'auto': auto,
        'remainingSeconds': remaining.inSeconds,
      },
    ));

    _enterRunning(resumed);
  }

  Future<void> abandon() async {
    final current = state.session;
    if (current == null) return;

    final now = DateTime.now();
    final abandoned = current.copyWith(
      phase: SessionPhase.abandoned,
      abandonedAt: now,
      endsAt: null,
      localRevision: _uuid.v7(),
    );

    _ticker?.cancel();
    await _repo.saveSession(abandoned);
    await _repo.appendEvent(SessionEvent(
      id: _uuid.v7(),
      sessionId: abandoned.id,
      type: SessionEventType.sessionAbandoned,
      occurredAt: now,
      payload: {},
    ));

    state = SessionEngineState(
      phase: SessionPhase.abandoned,
      session: abandoned,
      remaining: Duration(seconds: abandoned.remainingSeconds),
      syncState: abandoned.syncState,
    );
  }

  void _enterRunning(Session session) {
    _ticker?.cancel();

    state = SessionEngineState(
      phase: SessionPhase.running,
      session: session,
      remaining: _remainingFrom(session, DateTime.now()),
      syncState: session.syncState,
    );

    _ticker = Timer.periodic(const Duration(seconds: 1), (_) async {
      final current = state.session;
      if (current == null || current.phase != SessionPhase.running) return;

      final now = DateTime.now();
      final remaining = _remainingFrom(current, now);

      if (remaining <= Duration.zero) {
        await _completeInternal(current, now);
        return;
      }

      state = state.copyWith(remaining: remaining);
    });
  }

  Future<void> _completeInternal(Session current, DateTime now) async {
    _ticker?.cancel();

    final completed = current.copyWith(
      phase: SessionPhase.completed,
      remainingSeconds: 0,
      completedAt: now,
      endsAt: null,
      syncState: SyncState.pending,
      localRevision: _uuid.v7(),
    );

    await _repo.completeSessionAndEnqueueSync(completed);

    await _repo.appendEvent(SessionEvent(
      id: _uuid.v7(),
      sessionId: completed.id,
      type: SessionEventType.sessionCompleted,
      occurredAt: now,
      payload: {
        'plannedSeconds': completed.plannedSeconds,
        'focusedSeconds': completed.plannedSeconds,
        'saplingId': completed.saplingId,
        'dayKey': now.toDayKey(),
      },
    ));

    state = SessionEngineState(
      phase: SessionPhase.completed,
      session: completed,
      remaining: Duration.zero,
      syncState: SyncState.pending,
    );
  }

  Duration _remainingFrom(Session session, DateTime now) {
    final endsAt = session.endsAt;
    if (endsAt == null) return Duration(seconds: session.remainingSeconds);
    final diff = endsAt.difference(now);
    return diff.isNegative ? Duration.zero : diff;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycleState) {
    final current = state.session;
    if (current == null) return;

    if (lifecycleState == AppLifecycleState.resumed) {
      _restore();
      return;
    }

    if (lifecycleState == AppLifecycleState.paused && state.phase == SessionPhase.running) {
      // Don't auto-pause on every background immediately.
      // Let restore logic decide based on endAt timestamps.
      _repo.touchSessionRevision(current.id, _uuid.v7());
    }
  }
}
