import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart' show kIsWeb;

import '../core/platform_info.dart';
import '../models/obs_automation_preset.dart';
import '../core/utils/quake_time.dart';
import 'obs_automation_condition_evaluator.dart';
import 'obs_automation_input_service.dart';
import 'obs_websocket_service.dart';
import 'native_obs_automation_policy.dart';

abstract interface class ObsAutomationActionExecutor {
  Future<void> execute(ObsAutomationBlock block);
}

class ObsWebSocketActionExecutor implements ObsAutomationActionExecutor {
  const ObsWebSocketActionExecutor(this.service);

  final ObsWebSocketService service;

  @override
  Future<void> execute(ObsAutomationBlock block) async {
    switch (block.type) {
      case ObsAutomationBlockType.startRecord:
        await service.startRecord();
      case ObsAutomationBlockType.stopRecord:
        await service.stopRecord();
      case ObsAutomationBlockType.pauseRecord:
        await service.pauseRecord();
      case ObsAutomationBlockType.resumeRecord:
        await service.resumeRecord();
      case ObsAutomationBlockType.splitRecordFile:
        await service.splitRecordFile();
      case ObsAutomationBlockType.createRecordChapter:
        await service.createRecordChapter(
          chapterName: block.parameters['text'],
        );
      case ObsAutomationBlockType.setTextSourceText:
        await service.setInputText(
          inputName: block.parameters['inputName'] ?? '',
          text: block.parameters['text'] ?? '',
        );
      case ObsAutomationBlockType.setCurrentProgramScene:
        await service.setCurrentProgramScene(
          block.parameters['sceneName'] ?? '',
        );
      case ObsAutomationBlockType.setSceneItemEnabled:
        await service.setSceneItemEnabled(
          sceneName: block.parameters['sceneName'] ?? '',
          sourceName: block.parameters['sourceName'] ?? '',
          enabled: block.parameters['enabled'] == 'true',
        );
      case ObsAutomationBlockType.startReplayBuffer:
        await service.startReplayBuffer();
      case ObsAutomationBlockType.stopReplayBuffer:
        await service.stopReplayBuffer();
      case ObsAutomationBlockType.saveReplayBuffer:
        await service.saveReplayBuffer();
      default:
        throw StateError(
          'Unsupported OBS automation action: ${block.type.name}',
        );
    }
  }
}

class ObsAutomationRunner {
  ObsAutomationRunner({
    required ObsAutomationInputService inputService,
    required ObsAutomationActionExecutor actionExecutor,
    ObsAutomationConditionEvaluator evaluator =
        const ObsAutomationConditionEvaluator(),
    DateTime Function()? now,
    bool useRustGlobalQuake = const bool.fromEnvironment(
      'RQ_OBS_RUST_GLOBALQUAKE',
    ),
    bool useRustSasmex = const bool.fromEnvironment('RQ_OBS_RUST_SASMEX'),
    bool useRustCeaCenc = const bool.fromEnvironment('RQ_OBS_RUST_CEA_CENC'),
    bool useRustCwa = const bool.fromEnvironment('RQ_OBS_RUST_CWA'),
    bool useRustJma = const bool.fromEnvironment('RQ_OBS_RUST_JMA'),
    bool useRustOtherBuiltIn = false,
    bool useRustRecordingBroker = false,
    bool useRustHostWaitQueue = false,
    bool useRustHostDelay = false,
    bool useRustStackPlanning = false,
    bool useRustProgramCursor = false,
    bool useRustVariableScopes = false,
    bool useRustVariableValues = false,
    bool useRustOncePerEvent = false,
    bool? useRustActionParametersForTest,
    void Function(String)? onRustActionParametersForTest,
    void Function(String?)? onRecordingBrokerStatus,
    int Function()? nativeMonotonicMs,
    Future<void> Function(Duration duration)? delay,
  }) : _inputService = inputService,
       _actionExecutor = actionExecutor,
       _evaluator = evaluator,
       _now = now ?? DateTime.now,
       _useRustGlobalQuake = useRustGlobalQuake,
       _useRustSasmex = useRustSasmex,
       _useRustCeaCenc = useRustCeaCenc,
       _useRustCwa = useRustCwa,
       _useRustJma = useRustJma,
       _useRustOtherBuiltIn = useRustOtherBuiltIn,
       _useRustRecordingBroker = useRustRecordingBroker,
       _useRustHostWaitQueue = useRustRecordingBroker && useRustHostWaitQueue,
       _useRustHostDelay = useRustRecordingBroker && useRustHostDelay,
       _useRustStackPlanning = useRustStackPlanning || useRustProgramCursor,
       _useRustProgramCursor = useRustProgramCursor,
       _useRustVariableScopes = useRustVariableScopes,
       _useRustVariableValues = useRustVariableValues,
       _useRustOncePerEvent = useRustOncePerEvent,
       _useRustActionParameters =
           useRustActionParametersForTest ??
           (!kIsWeb &&
               Platform.isWindows &&
               useRustRecordingBroker &&
               useRustProgramCursor),
       _onRustActionParametersForTest = onRustActionParametersForTest,
       _onRecordingBrokerStatus = onRecordingBrokerStatus,
       _nativeMonotonicMs = nativeMonotonicMs ?? _newMonotonicClock(),
       _delay = delay ?? Future<void>.delayed;

  static const triggerEventVariable = '触发事件';
  static const currentEventVariable = '当前事件';
  static const _maxActiveWaiters = 64;
  static const _maxRememberedEventTriggers = 512;

  final ObsAutomationInputService _inputService;
  final ObsAutomationActionExecutor _actionExecutor;
  final ObsAutomationConditionEvaluator _evaluator;
  final DateTime Function() _now;
  final bool _useRustGlobalQuake;
  final bool _useRustSasmex;
  final bool _useRustCeaCenc;
  final bool _useRustCwa;
  final bool _useRustJma;
  final bool _useRustOtherBuiltIn;
  final bool _useRustRecordingBroker;
  final bool _useRustOncePerEvent;
  final bool _useRustActionParameters;
  final void Function(String)? _onRustActionParametersForTest;
  bool? _actionParameterCapabilityReady;
  String? _oncePerEventError;
  int? _recordingBroker;
  String? _recordingBrokerError;
  final void Function(String?)? _onRecordingBrokerStatus;
  String? _hostWaitError;
  String? _stackPlanError;
  bool _hostWaitReady = false;
  bool _hostDelayReady = false;
  bool _programProbesEventWait = false;
  bool _programProbesFixedWait = false;
  String? get recordingBrokerError {
    final messages = [
      _recordingBrokerError,
      _hostWaitError,
      _stackPlanError,
      _oncePerEventError,
    ].whereType<String>();
    return messages.isEmpty ? null : messages.join('\n');
  }

  void _publishRecordingBrokerError(String? error) {
    _recordingBrokerError = error;
    _onRecordingBrokerStatus?.call(recordingBrokerError);
  }

  void _publishHostWaitError(String? error) {
    _hostWaitError = error;
    _onRecordingBrokerStatus?.call(recordingBrokerError);
  }

  final int Function() _nativeMonotonicMs;
  int? _nativeProgram;
  int _nativeActiveWaiters = 0;
  Timer? _nativeTimer;

  static int Function() _newMonotonicClock() {
    final clock = Stopwatch()..start();
    return () => clock.elapsedMilliseconds;
  }

  final Future<void> Function(Duration duration) _delay;
  final List<_WaitingExecution> _waiters = [];
  final bool _useRustHostWaitQueue;
  final bool _useRustHostDelay;
  final bool _useRustStackPlanning;
  final bool _useRustProgramCursor;
  final bool _useRustVariableScopes;
  final bool _useRustVariableValues;
  final Map<ObsAutomationStack, _ParsedStack?> _compiledStacks = Map.identity();
  final Map<String, _WaitingExecution> _nativeWaitContinuations = {};
  final Set<String> _recordingOwners = {};
  final Set<String> _replayBufferOwners = {};
  final Map<(String, String, String, String), String> _eventTriggerKeys = {};

  StreamSubscription<ObsAutomationInputEvent>? _subscription;
  Timer? _waiterExpiryTimer;
  List<ObsAutomationPreset> _presets = const [];
  Future<void> _inputQueue = Future.value();
  int _executionSequence = 0;
  int _generation = 0;
  bool _disposed = false;
  String? _lastError;

  bool get isListening => _subscription != null;
  bool get usesNativeRecordingProgram => _nativeProgram != null;
  bool get usesNativeRecordingBroker => _recordingBroker != null;
  bool get usesNativeProgramCursor =>
      _useRustProgramCursor &&
      _compiledStacks.values.any((stack) => stack?.instructions != null);
  int get activeWaiterCount => _nativeProgram != null
      ? _nativeActiveWaiters
      : _useRustHostWaitQueue
      ? _nativeWaitContinuations.length
      : _waiters.length;
  String? get lastError => _lastError;

  void configure(List<ObsAutomationPreset> presets) {
    if (_disposed) return;
    if (_useRustGlobalQuake ||
        _useRustSasmex ||
        _useRustCeaCenc ||
        _useRustCwa ||
        _useRustJma ||
        _useRustOtherBuiltIn) {
      final shape = {
        'op': 'configureGlobalQuakeV1',
        'allowGlobalQuake': _useRustGlobalQuake,
        'allowSasmex': _useRustSasmex,
        'allowCeaCenc': _useRustCeaCenc,
        'allowCwa': _useRustCwa,
        'allowJma': _useRustJma,
        'allowOtherBuiltIn': _useRustOtherBuiltIn,
        'clockMs': _nativeMonotonicMs(),
        'presets': presets.map((p) => p.toJson()).toList(),
      };
      if (!presets.any((preset) => preset.enabled)) {
        _presets = const [];
        unawaited(_stopListening());
        return;
      }
      if (_nativeProgram != null) {
        _nativeStep(shape);
        return;
      }
      // The backend is selected once per listening session. Never split
      // recording ownership between Dart and Rust or fail over mid-execution.
      if (_subscription == null) {
        final result = NativeObsAutomationPolicy.programRequest({
          'op': 'openGlobalQuakeRunnerV1',
          'step': shape,
        });
        if (result?['supported'] == true) {
          _nativeProgram = result!['id'] as int;
          _subscription = _inputService.events.listen(_enqueueInput);
          return;
        }
      }
    }
    if (_useRustProgramCursor) {
      if (!_configureProgramAdmission(presets)) return;
    } else {
      final selection = NativeObsAutomationPolicy.select(presets);
      _presets = [
        for (final entry in selection)
          presets[entry.presetIndex].copyWith(
            stacks: [
              for (final index in entry.stackIndices)
                presets[entry.presetIndex].stacks[index],
            ],
          ),
      ];
      if (_presets.isEmpty) {
        unawaited(_stopListening());
        return;
      }
      if (_useRustStackPlanning) _compileStacks();
    }
    if (_useRustRecordingBroker && _subscription == null) {
      try {
        final opened = NativeObsAutomationPolicy.programRequest({
          'op': 'openRecordingBrokerV1',
        });
        if (opened?['supported'] != true || opened?['id'] is! int) {
          throw StateError('Rust OBS recording broker ABI unavailable');
        }
        _recordingBroker = opened!['id'] as int;
        _publishRecordingBrokerError(null);
      } catch (error) {
        // A required broker must never silently allocate a Dart owner.
        _lastError = error.toString();
        _publishRecordingBrokerError(_lastError);
      }
    }
    if (_useRustHostWaitQueue &&
        !_hostWaitReady &&
        (_useRustProgramCursor
            ? _programProbesEventWait
            : _presets.any(
                (preset) => preset.stacks.any(
                  (stack) => stack.blocks.any(_isEventWait),
                ),
              ))) {
      try {
        _hostWaitStep({'op': 'hostWaiterStatusV1'});
        _hostWaitReady = true;
      } catch (_) {
        // Do not start a scripted action chain that cannot later finish waiting.
        // Presets with no event wait still have their usual execution path.
      }
    }
    if (_useRustHostDelay &&
        !_hostDelayReady &&
        (_useRustProgramCursor
            ? _programProbesFixedWait
            : _presets.any(
                (preset) => preset.stacks.any(
                  (stack) => stack.blocks.any(_isFixedWait),
                ),
              ))) {
      try {
        _hostWaitStep({'op': 'hostDelayStatusV1'});
        _hostDelayReady = true;
      } catch (_) {
        // An unsupported fixed wait must not leave a preceding START recording.
      }
    }
    _subscription ??= _inputService.events.listen(_enqueueInput);
  }

  static bool _isFixedWait(ObsAutomationBlock block) =>
      block.type == ObsAutomationBlockType.wait;

  static bool _isEventWait(ObsAutomationBlock block) =>
      block.type == ObsAutomationBlockType.waitForInput ||
      block.type == ObsAutomationBlockType.waitForUnifiedEvent;

  void _enqueueInput(ObsAutomationInputEvent event) {
    _inputQueue = _inputQueue.then((_) => _processInput(event)).catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      _lastError = error.toString();
    });
  }

  Future<void> _processInput(ObsAutomationInputEvent event) async {
    if (_nativeProgram != null) {
      final unified = event.unifiedEvent;
      if (unified != null) {
        _nativeStep({
          'op': 'inputGlobalQuakeV1',
          'clockMs': _nativeMonotonicMs(),
          'phase': event.unifiedPhase?.name,
          'tsunamiReceipt': event.tsunamiEvent != null,
          'event': {
            'isEew': unified.isEew,
            'source': unified.source,
            'eventId': unified.eventId,
            if (_useRustSasmex ||
                _useRustCeaCenc ||
                _useRustCwa ||
                _useRustJma ||
                _useRustOtherBuiltIn) ...{
              'eventType': _evaluator.readInputField(event, 'eventType'),
              if (_useRustCeaCenc || _useRustJma || _useRustOtherBuiltIn)
                'titleText': unified.titleText,
              if (_useRustCeaCenc || _useRustOtherBuiltIn) ...{
                'rawReviewType': unified.rawEvent?.reviewType,
                'rawInfoTypeName': unified.rawEvent?.infoTypeName,
                'reportNumText': unified.reportNumText,
              },
              'originUtcUs': unified.originTime == null
                  ? null
                  : QuakeTime.unifiedInstantUtc(unified).microsecondsSinceEpoch,
              'lat': unified.lat?.isFinite == true ? unified.lat : null,
              'lng': unified.lng?.isFinite == true ? unified.lng : null,
            },
            'magnitude': unified.magnitude.isFinite ? unified.magnitude : null,
          },
        });
      }
      return;
    }
    if (_useRustHostWaitQueue) {
      _deliverNativeWaiters(event);
    } else {
      _deliverDartWaiters(event);
    }
    _triggerPresets(event);
  }

  void _deliverDartWaiters(ObsAutomationInputEvent event) {
    _removeExpiredWaiters();
    final matchingWaiters = _waiters
        .where((waiter) {
          if (!_evaluator.matchesInputKind(waiter.inputKind, event)) {
            return false;
          }
          return _matchesWaiterConditions(waiter, event);
        })
        .toList(growable: false);

    for (final waiter in matchingWaiters) {
      _waiters.remove(waiter);
      _resumeWaiter(waiter, event);
    }
    if (matchingWaiters.isNotEmpty) _scheduleWaiterExpiry();
  }

  void _triggerPresets(ObsAutomationInputEvent event) {
    // Tsunami receipts are wired only to existing ending waits. They must not
    // create new recordings through generic information-trigger rules.
    if (event.tsunamiEvent != null) return;

    for (final preset in _presets) {
      for (final stack in preset.stacks) {
        if (_useRustHostWaitQueue &&
            !_hostWaitReady &&
            (_useRustProgramCursor
                ? _compiledStacks[stack]?.requiresEventWait == true
                : stack.blocks.any(_isEventWait))) {
          continue;
        }
        if (_useRustHostDelay &&
            !_hostDelayReady &&
            (_useRustProgramCursor
                ? _compiledStacks[stack]?.requiresFixedWait == true
                : stack.blocks.any(_isFixedWait))) {
          continue;
        }
        final parsed = _useRustStackPlanning
            ? _compiledStacks[stack]
            : _parseStack(stack);
        if (parsed == null) continue;
        final branches = parsed.branches;
        if (!(branches == null
            ? _evaluator.matchesBlocks(parsed.triggerBlocks, event)
            : _evaluator.runCompiledBranches(
                stack.blocks,
                branches,
                event,
                hasInput: true,
              ))) {
          continue;
        }
        if (_useRustActionParameters &&
            stack.blocks.any(_needsNativeActionParameters) &&
            !_hasNativeActionParameterCapability()) {
          _lastError = 'Rust OBS action parameter plan unavailable';
          continue;
        }
        final executionId = '${preset.id}:${stack.id}:${_executionSequence++}';
        (String, String, String, String)? eventTriggerKey;
        final once =
            parsed.oncePerEvent ??
            (parsed.triggerBlocks.first.parameters['oncePerEvent'] == 'true');
        if (once && _useRustOncePerEvent) {
          if (!_admitRustTrigger(preset, stack, event, executionId)) continue;
        } else if (once) {
          final unified = event.unifiedEvent;
          if (unified == null ||
              unified.eventId.isEmpty ||
              (event.unifiedPhase != ObsUnifiedEventPhase.added &&
                  event.unifiedPhase != ObsUnifiedEventPhase.updated)) {
            continue;
          }
          eventTriggerKey = (
            preset.id,
            stack.id,
            _evaluator.readInputField(event, 'agency')?.toString() ??
                unified.source,
            unified.eventId,
          );
          if (_eventTriggerKeys.containsKey(eventTriggerKey)) continue;
          _eventTriggerKeys[eventTriggerKey] = executionId;
          while (_eventTriggerKeys.length > _maxRememberedEventTriggers) {
            (String, String, String, String)? completedKey;
            for (final entry in _eventTriggerKeys.entries) {
              if (entry.key != eventTriggerKey &&
                  !_executionOwnsRecording(entry.value)) {
                completedKey = entry.key;
                break;
              }
            }
            if (completedKey == null) break;
            _eventTriggerKeys.remove(completedKey);
          }
        }
        final hostSession = parsed.instructions == null
            ? null
            : _recordingBroker;
        if (parsed.instructions != null && hostSession == null) {
          throw StateError('Rust OBS execution owner unavailable');
        }
        final execution = _Execution(
          id: executionId,
          presetId: preset.id,
          generation: _generation,
          hostSession: hostSession,
          eventTriggerKey: eventTriggerKey,
          nativeTrigger: once && _useRustOncePerEvent,
          blocks: stack.blocks,
          compiledGroups: parsed.groups,
          instructions: parsed.instructions,
          currentEvent: event,
          variables: _scope<ObsAutomationInputEvent>(executionId, 'events')
            ..[triggerEventVariable] = event
            ..[currentEventVariable] = event,
          valueVariables: _scope<Object?>(executionId, 'values'),
        );
        if (hostSession != null &&
            _hostExecutionStep(execution, 'openHostObsExecutionV1')['opened'] !=
                true) {
          throw StateError('Rust OBS execution admission rejected');
        }
        unawaited(_advance(execution, parsed.programStart));
      }
    }
  }

  bool _admitRustTrigger(
    ObsAutomationPreset preset,
    ObsAutomationStack stack,
    ObsAutomationInputEvent event,
    String executionId,
  ) {
    final session = _recordingBroker;
    final unified = event.unifiedEvent;
    bool test(Map<String, Object?> step, String response) {
      try {
        if (session == null)
          throw StateError('Rust OBS once-per-event capability unavailable');
        final result = _brokerStep(session, step);
        if (result[response] case final bool value) {
          if (_oncePerEventError != null) {
            _oncePerEventError = null;
            _onRecordingBrokerStatus?.call(recordingBrokerError);
          }
          return value;
        }
        throw StateError('Rust OBS once-per-event capability unavailable');
      } catch (error) {
        _oncePerEventError = error.toString();
        _onRecordingBrokerStatus?.call(recordingBrokerError);
        return false;
      }
    }

    final eventId = unified?.eventId.codeUnits;
    if (!test({
      'op': 'hostTriggerEligibleV1',
      'phase': event.unifiedPhase?.name,
      'eventId': eventId,
    }, 'eligible'))
      return false;
    // Like the old runner, this can raise a projection error after eligibility.
    final agency = _evaluator.readInputField(event, 'agency')?.toString();
    return test({
      'op': 'hostTriggerAdmitV1',
      'executionId': executionId,
      'presetId': preset.id.codeUnits,
      'stackId': stack.id.codeUnits,
      'agency': agency?.codeUnits,
      'source': unified!.source.codeUnits,
      'eventId': eventId,
    }, 'admitted');
  }

  Future<void> _advance(_Execution execution, int startIndex) async {
    var index = startIndex;
    try {
      while (_executionIsActive(execution) && index < execution.blocks.length) {
        final block = execution.blocks[index];
        final instruction = execution.instructions?[index];
        if (execution.instructions != null && instruction == null) {
          throw StateError('Invalid Rust OBS program cursor');
        }
        final operation = instruction?.operation;
        final next = instruction?.next ?? index + 1;
        final compileGroup = execution.compiledGroups?[index];
        final evaluatesConditions = instruction != null
            ? operation == 'conditions'
            : compileGroup != null && !_isEventWait(block);
        if (evaluatesConditions) {
          if (compileGroup == null) {
            throw StateError('Missing Rust OBS condition group');
          }
          if (!_matchesCompiledGroup(
            execution,
            execution.currentEvent,
            compileGroup.conditions,
          )) {
            return;
          }
          index = instruction?.next ?? compileGroup.end;
          continue;
        }
        if (execution.compiledGroups == null && _isCondition(block.type)) {
          final conditionStart = index;
          index++;
          while (index < execution.blocks.length &&
              (_isCondition(execution.blocks[index].type) ||
                  execution.blocks[index].type ==
                      ObsAutomationBlockType.andBranch)) {
            index++;
          }
          if (!_evaluator.matchesConditions(
            execution.blocks.sublist(conditionStart, index),
            execution.currentEvent,
            context: ObsAutomationEvaluationContext(
              eventVariables: execution.variables,
              valueVariables: execution.valueVariables,
            ),
          )) {
            return;
          }
          continue;
        }
        switch (operation == null
            ? block.type
            : ObsAutomationBlockType.values.byName(operation)) {
          case ObsAutomationBlockType.wait:
            if (_useRustHostDelay) {
              final broker = _recordingBroker;
              final intent = _beginHostDelay(
                execution,
                block.parameters['seconds'],
              );
              // Keep a single host await, like the old Future.delayed path.
              await _delay(Duration(microseconds: intent.delayUs));
              if (broker != _recordingBroker ||
                  !_executionIsActive(execution) ||
                  !_finishHostDelay(execution, intent.ticket))
                return;
            } else {
              final seconds = _positiveDouble(
                block.parameters['seconds'],
                fallback: 1,
              );
              await _delay(Duration(milliseconds: (seconds * 1000).round()));
            }
            index = next;
          case ObsAutomationBlockType.setEventVariable:
            final name =
                instruction?.variableName ??
                block.parameters['name']?.trim() ??
                '';
            if (name.isNotEmpty) {
              execution.variables[name] = execution.currentEvent;
            }
            index = next;
          case ObsAutomationBlockType.setValueVariable:
            final name =
                instruction?.variableName ??
                block.parameters['name']?.trim() ??
                '';
            if (name.isNotEmpty) {
              final value = _evaluator.readInputField(
                execution.currentEvent,
                block.parameters['field'],
              );
              if (value != null) execution.valueVariables[name] = value;
            }
            index = next;
          case ObsAutomationBlockType.setVariable:
            final name =
                instruction?.variableName ??
                block.parameters['name']?.trim() ??
                '';
            if (name.isNotEmpty) {
              final value = _evaluator.resolveValueReference(
                execution.currentEvent,
                kind: block.parameters['valueKind'] ?? 'literal',
                value: block.parameters['value'] ?? '',
                context: ObsAutomationEvaluationContext(
                  eventVariables: execution.variables,
                  valueVariables: execution.valueVariables,
                ),
              );
              if (value != null) {
                execution.valueVariables[name] = value is String
                    ? (_useRustVariableValues
                          ? _rustVariableValue('assign', value)
                          : _parseScalar(value))
                    : value;
              }
            }
            index = next;
          case ObsAutomationBlockType.changeVariable:
            _changeVariable(execution, block, instruction?.variableName);
            index = next;
          case ObsAutomationBlockType.waitForUnifiedEvent:
          case ObsAutomationBlockType.waitForInput:
            final conditionStart = index + 1;
            var resumeIndex =
                instruction?.next ?? compileGroup?.end ?? conditionStart;
            if (execution.compiledGroups == null) {
              while (resumeIndex < execution.blocks.length &&
                  (_isCondition(execution.blocks[resumeIndex].type) ||
                      execution.blocks[resumeIndex].type ==
                          ObsAutomationBlockType.andBranch)) {
                resumeIndex++;
              }
            }

            if (!_useRustHostWaitQueue &&
                _waiters.length >= _maxActiveWaiters) {
              _dropVariableScopes(_waiters.removeAt(0).execution);
            }
            final clock = _now();
            late final Duration duration;
            late final DateTime checkedDeadline;
            try {
              if (instruction == null) {
                final timeoutSeconds = _positiveDouble(
                  block.parameters['timeoutSeconds'],
                  fallback: 1800,
                );
                duration = Duration(
                  milliseconds: (timeoutSeconds * 1000).round(),
                );
              } else {
                final us = instruction.timeoutUs;
                if (us == null) {
                  throw UnsupportedError('Infinity or NaN toInt');
                }
                duration = Duration(microseconds: us);
              }
              // Keep the existing VM configuration diagnostics for unrepresentable
              // values. The normal native queue ignores this validation result.
              checkedDeadline = clock.add(duration);
            } catch (_) {
              if (_useRustHostWaitQueue) {
                final reply = _hostWaitStep({
                  'op': 'enqueueHostWaiterV1',
                  'invalidDuration': true,
                });
                final evicted = _nativeWaitContinuations.remove(
                  reply['evictedId'],
                );
                if (evicted != null) _dropVariableScopes(evicted.execution);
              }
              rethrow;
            }
            final waiter = _WaitingExecution(
              execution: execution,
              inputKind:
                  instruction?.inputKind ??
                  (block.type == ObsAutomationBlockType.waitForUnifiedEvent
                      ? 'unifiedEvent'
                      : block.parameters['kind'] ?? 'unifiedEvent'),
              conditions: execution.blocks.sublist(conditionStart, resumeIndex),
              compiledConditions: compileGroup?.conditions,
              resumeIndex: resumeIndex,
              expiresAt: _useRustHostWaitQueue ? null : checkedDeadline,
              timeoutBehavior:
                  instruction?.timeoutBehavior ??
                  block.parameters['onTimeout'] ??
                  'stopScript',
            );
            execution.waiting = true;
            if (_useRustHostWaitQueue) {
              _addNativeWaiter(
                waiter,
                clock.microsecondsSinceEpoch,
                duration.inMicroseconds,
              );
            } else {
              _waiters.add(waiter);
              _scheduleWaiterExpiry();
            }
            return;
          case ObsAutomationBlockType.stopScript:
            if (instruction == null) return;
            index = next;
          case ObsAutomationBlockType.startRecord:
          case ObsAutomationBlockType.stopRecord:
          case ObsAutomationBlockType.pauseRecord:
          case ObsAutomationBlockType.resumeRecord:
          case ObsAutomationBlockType.splitRecordFile:
          case ObsAutomationBlockType.createRecordChapter:
          case ObsAutomationBlockType.setTextSourceText:
          case ObsAutomationBlockType.setCurrentProgramScene:
          case ObsAutomationBlockType.setSceneItemEnabled:
          case ObsAutomationBlockType.startReplayBuffer:
          case ObsAutomationBlockType.stopReplayBuffer:
          case ObsAutomationBlockType.saveReplayBuffer:
            await _executeAction(execution, block);
            index = next;
          default:
            throw StateError(
              'Invalid program block ${block.type.name} in ${execution.id}',
            );
        }
      }
    } catch (error) {
      if (execution.nativeTrigger) {
        final session = _recordingBroker;
        if (session != null && _executionIsActive(execution)) {
          try {
            _brokerStep(session, {
              'op': 'hostTriggerFailedV1',
              'executionId': execution.id,
            });
          } catch (_) {
            // Broker diagnostic is already published; never touch a newer session.
          }
        }
      } else if (execution.eventTriggerKey != null &&
          _eventTriggerKeys[execution.eventTriggerKey] == execution.id) {
        _eventTriggerKeys.remove(execution.eventTriggerKey);
      }
      _lastError = '${execution.presetId}: $error';
      execution.waiting = false;
    } finally {
      if (!execution.waiting) _dropVariableScopes(execution);
    }
  }

  bool _executionIsActive(_Execution execution) {
    if (_disposed) return false;
    final session = execution.hostSession;
    if (session == null) return execution.generation == _generation;
    return session == _recordingBroker &&
        _hostExecutionStep(execution, 'hostObsExecutionActiveV1')['active'] ==
            true;
  }

  Map<String, dynamic> _hostExecutionStep(
    _Execution execution,
    String op, [
    Map<String, Object?> fields = const {},
  ]) {
    final session = execution.hostSession;
    if (session == null || session != _recordingBroker) {
      throw StateError('Rust OBS execution session expired');
    }
    return _brokerStep(session, {
      'op': op,
      'executionId': execution.id,
      ...fields,
    });
  }

  bool _matchesCompiledGroup(
    _Execution execution,
    ObsAutomationInputEvent event,
    List<int> conditions,
  ) => _evaluator.runCompiledBranches(
    execution.blocks,
    [conditions],
    event,
    hasInput: false,
    context: ObsAutomationEvaluationContext(
      eventVariables: execution.variables,
      valueVariables: execution.valueVariables,
    ),
  );

  bool _matchesWaiterConditions(
    _WaitingExecution waiter,
    ObsAutomationInputEvent event,
  ) {
    final compiled = waiter.compiledConditions;
    if (compiled != null)
      return _matchesCompiledGroup(waiter.execution, event, compiled);
    return _evaluator.matchesConditions(
      waiter.conditions,
      event,
      context: ObsAutomationEvaluationContext(
        eventVariables: waiter.execution.variables,
        valueVariables: waiter.execution.valueVariables,
      ),
    );
  }

  bool _configureProgramAdmission(List<ObsAutomationPreset> presets) {
    // A reload replaces only the admission document, not existing waiters.
    try {
      final listening = _subscription != null;
      final reply = NativeObsAutomationPolicy.programRequest({
        'op': 'prepareObsPresetAdmissionV1',
        'listening': listening,
        'presets': [for (final preset in presets) preset.toJson()],
      });
      final action = reply?['action'];
      final rows = reply?['presets'];
      final probeEvent = reply?['probeEventWait'];
      final probeFixed = reply?['probeFixedWait'];
      if (rows is! List || probeEvent is! bool || probeFixed is! bool) {
        throw StateError('Invalid Rust OBS admission plan');
      }
      if (action == 'stop') {
        if (rows.isNotEmpty) throw StateError('Invalid Rust OBS stop plan');
        _presets = const [];
        unawaited(_stopListening());
        return false;
      }
      if (action != (listening ? 'retainSession' : 'start') || rows.isEmpty) {
        throw StateError('Invalid Rust OBS session action');
      }
      final selected = <ObsAutomationPreset>[];
      final nextPlans = Map<ObsAutomationStack, _ParsedStack?>.identity();
      for (final row in rows) {
        final preset = presets[row['index'] as int];
        final stacks = <ObsAutomationStack>[];
        for (final stackRow in row['stacks'] as List) {
          final stack = preset.stacks[stackRow['index'] as int];
          stacks.add(stack);
          final layout = stackRow['layout'];
          if (layout == null) continue;
          nextPlans[stack] = _readStackPlan(
            stack,
            layout,
            withCursor: true,
            requiresEventWait: stackRow['requiresEventWait'] as bool,
            requiresFixedWait: stackRow['requiresFixedWait'] as bool,
            oncePerEvent: stackRow['oncePerEvent'] as bool,
          );
        }
        selected.add(preset.copyWith(stacks: stacks));
      }
      _presets = selected;
      _compiledStacks
        ..clear()
        ..addAll(nextPlans);
      _programProbesEventWait = probeEvent;
      _programProbesFixedWait = probeFixed;
      _stackPlanError = null;
      _onRecordingBrokerStatus?.call(recordingBrokerError);
      return true;
    } catch (error) {
      // Fail closed for new triggers without disposing the current broker or
      // cancelling any already-issued host action.
      _presets = const [];
      _compiledStacks.clear();
      _programProbesEventWait = false;
      _programProbesFixedWait = false;
      _lastError = 'Rust OBS stack planning capability unavailable: $error';
      _stackPlanError = _lastError;
      _onRecordingBrokerStatus?.call(recordingBrokerError);
      return false;
    }
  }

  void _compileStacks() {
    _compiledStacks.clear();
    _stackPlanError = null;
    try {
      for (final preset in _presets) {
        for (final stack in preset.stacks) {
          final result = NativeObsAutomationPolicy.programRequest({
            'op': 'compileObsStackV1',
            'types': [for (final block in stack.blocks) block.type.name],
          });
          if (result == null || !result.containsKey('layout')) {
            throw StateError('Rust OBS stack planning capability unavailable');
          }
          final plan = result['layout'];
          if (plan == null) continue; // The old parser skipped invalid stacks.
          _compiledStacks[stack] = _readStackPlan(stack, plan);
        }
      }
    } catch (error) {
      _lastError = error.toString();
      _stackPlanError = _lastError;
    }
    _onRecordingBrokerStatus?.call(recordingBrokerError);
  }

  _ParsedStack _readStackPlan(
    ObsAutomationStack stack,
    Map plan, {
    bool withCursor = false,
    bool requiresEventWait = false,
    bool requiresFixedWait = false,
    bool? oncePerEvent,
  }) {
    final start = plan['start'] as int;
    return _ParsedStack(
      triggerBlocks: stack.blocks.sublist(0, start),
      programStart: start,
      branches: [
        for (final list in plan['branches'] as List) (list as List).cast<int>(),
      ],
      groups: {
        for (final entry in (plan['groups'] as Map).entries)
          int.parse(entry.key as String): _CompiledGroup(
            entry.value['end'] as int,
            (entry.value['conditions'] as List).cast<int>(),
          ),
      },
      instructions: withCursor
          ? _readInstructions(plan['instructions'], stack.blocks.length)
          : null,
      requiresEventWait: requiresEventWait,
      requiresFixedWait: requiresFixedWait,
      oncePerEvent: oncePerEvent,
    );
  }

  Map<int, _ProgramInstruction> _readInstructions(Object? raw, int length) {
    if (raw is! Map || raw.isEmpty) {
      throw StateError('Rust OBS program cursor capability unavailable');
    }
    final instructions = <int, _ProgramInstruction>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      final value = entry.value;
      final at = key is String ? int.tryParse(key) : null;
      final next = value is Map ? value['next'] : null;
      final operation = value is Map ? value['op'] : null;
      if (at == null ||
          at < 0 ||
          at >= length ||
          next is! int ||
          next <= at ||
          next > length ||
          operation is! String) {
        throw StateError('Invalid Rust OBS program instruction');
      }
      final fields = value as Map;
      if ((operation == 'setEventVariable' ||
              operation == 'setValueVariable' ||
              operation == 'setVariable' ||
              operation == 'changeVariable') &&
          fields['variableName'] is! String) {
        throw StateError('Rust OBS variable instruction unavailable');
      }
      if ((operation == 'waitForUnifiedEvent' || operation == 'waitForInput') &&
          (fields['inputKind'] is! String ||
              fields['onTimeout'] is! String ||
              !fields.containsKey('timeoutUs'))) {
        throw StateError('Rust OBS event wait instruction unavailable');
      }
      instructions[at] = _ProgramInstruction(
        operation,
        next,
        variableName: fields['variableName'] as String?,
        inputKind: fields['inputKind'] as String?,
        timeoutBehavior: fields['onTimeout'] as String?,
        timeoutUs: fields['timeoutUs'] as int?,
      );
    }
    return instructions;
  }

  _ParsedStack? _parseStack(ObsAutomationStack stack) {
    final blocks = stack.blocks;
    if (blocks.isEmpty || !_isInput(blocks.first.type)) return null;
    var index = 0;
    while (index < blocks.length) {
      if (!_isInput(blocks[index].type)) return null;
      index++;
      var sawCondition = false;
      var expectsConditionAfterAnd = false;
      while (index < blocks.length) {
        if (_isCondition(blocks[index].type)) {
          sawCondition = true;
          expectsConditionAfterAnd = false;
          index++;
          continue;
        }
        if (blocks[index].type == ObsAutomationBlockType.andBranch) {
          if (!sawCondition || expectsConditionAfterAnd) return null;
          expectsConditionAfterAnd = true;
          index++;
          continue;
        }
        break;
      }
      if (expectsConditionAfterAnd) return null;
      if (index < blocks.length &&
          blocks[index].type == ObsAutomationBlockType.orBranch) {
        index++;
        if (index >= blocks.length) return null;
        continue;
      }
      break;
    }
    if (index >= blocks.length) return null;
    final triggerBlocks = blocks.sublist(0, index);
    if (!_validProgram(blocks.sublist(index))) return null;
    return _ParsedStack(triggerBlocks: triggerBlocks, programStart: index);
  }

  bool _validProgram(List<ObsAutomationBlock> blocks) {
    var acceptsConditions = false;
    var previousWasCondition = false;
    var expectsConditionAfterAnd = false;
    for (final block in blocks) {
      if (block.type == ObsAutomationBlockType.waitForUnifiedEvent) {
        if (expectsConditionAfterAnd) return false;
        acceptsConditions = true;
        previousWasCondition = false;
        continue;
      }
      if (block.type == ObsAutomationBlockType.waitForInput) {
        if (expectsConditionAfterAnd) return false;
        acceptsConditions = true;
        previousWasCondition = false;
        continue;
      }
      if (_isCondition(block.type)) {
        if (!acceptsConditions) return false;
        previousWasCondition = true;
        expectsConditionAfterAnd = false;
        continue;
      }
      if (block.type == ObsAutomationBlockType.andBranch) {
        if (!previousWasCondition || expectsConditionAfterAnd) return false;
        expectsConditionAfterAnd = true;
        continue;
      }
      if (expectsConditionAfterAnd) return false;
      if (block.type == ObsAutomationBlockType.setEventVariable ||
          block.type == ObsAutomationBlockType.setValueVariable ||
          block.type == ObsAutomationBlockType.setVariable ||
          block.type == ObsAutomationBlockType.changeVariable) {
        acceptsConditions = true;
        previousWasCondition = false;
        continue;
      }
      if (_isProgramAction(block.type)) {
        acceptsConditions = false;
        previousWasCondition = false;
        continue;
      }
      return false;
    }
    return !expectsConditionAfterAnd;
  }

  ({int delayUs, int ticket}) _beginHostDelay(
    _Execution execution,
    String? seconds,
  ) {
    final response = _hostWaitStep({
      'op': 'beginHostDelayV1',
      'executionId': execution.id,
      'seconds': seconds,
    });
    if (response['configurationError'] case final String error) {
      throw UnsupportedError(error);
    }
    return (
      delayUs: response['delayUs'] as int,
      ticket: response['ticket'] as int,
    );
  }

  bool _finishHostDelay(_Execution execution, int ticket) {
    final completed = _hostWaitStep({
      'op': 'finishHostDelayV1',
      'executionId': execution.id,
      'ticket': ticket,
    });
    return completed['removed'] == true;
  }

  void _resumeWaiter(_WaitingExecution waiter, ObsAutomationInputEvent event) {
    waiter.execution.waiting = false;
    waiter.execution.currentEvent = event;
    waiter.execution.variables[currentEventVariable] = event;
    unawaited(_advance(waiter.execution, waiter.resumeIndex));
  }

  Map<String, dynamic> _hostWaitStep(Map<String, Object?> step) {
    try {
      final broker = _recordingBroker;
      if (broker == null) {
        throw StateError('Rust OBS wait queue capability unavailable');
      }
      final reply = NativeObsAutomationPolicy.programRequest({
        'op': 'stepGlobalQuakeRunnerV1',
        'id': broker,
        'step': step,
      });
      if (reply == null || !reply.containsKey('nextDeadlineUs')) {
        throw StateError('Rust OBS wait queue capability unavailable');
      }
      if (_hostWaitError != null) _publishHostWaitError(null);
      return reply;
    } catch (error) {
      _lastError = error.toString();
      _publishHostWaitError('Rust OBS wait queue: $error');
      rethrow;
    }
  }

  void _deliverNativeWaiters(ObsAutomationInputEvent event) {
    if (_nativeWaitContinuations.isEmpty) return;
    try {
      _expireNativeWaiters();
      if (_nativeWaitContinuations.isEmpty) return;
      final listed = _hostWaitStep({
        'op': 'listHostWaitersV1',
        'inputKind': event.kind.name,
      });
      final matching = [
        for (final id in (listed['candidates'] as List).cast<String>())
          if (_nativeWaitContinuations[id] case final waiter?)
            if (_matchesWaiterConditions(waiter, event)) waiter,
      ];
      for (final waiter in matching) {
        final id = waiter.execution.id;
        final reply = _hostWaitStep({
          'op': 'takeHostWaiterV1',
          'executionId': id,
        });
        if (reply['removed'] == true) {
          _nativeWaitContinuations.remove(id);
          _resumeWaiter(waiter, event);
        }
      }
      if (matching.isNotEmpty) _armNativeWaiters();
    } catch (error) {
      _lastError = error.toString();
    }
  }

  void _expireNativeWaiters() {
    final reply = _hostWaitStep({
      'op': 'expireHostWaitersV1',
      'clockUs': _now().microsecondsSinceEpoch,
    });
    final jobs = [
      for (final row in (reply['expired'] as List).cast<Map>())
        if (_nativeWaitContinuations.remove(row['executionId'])
            case final waiter?)
          (waiter, row['timeoutBehavior'] as String),
    ];
    for (final (waiter, behavior) in jobs) {
      _fireWaitTimeout(waiter, behavior);
    }
    _armNativeWaiters();
  }

  void _armNativeWaiters() {
    _waiterExpiryTimer?.cancel();
    _waiterExpiryTimer = null;
    if (_nativeWaitContinuations.isEmpty || _disposed) return;
    final status = _hostWaitStep({'op': 'hostWaiterStatusV1'});
    if (status['nextDeadlineUs'] case final int deadline) {
      final delayUs = deadline - _now().microsecondsSinceEpoch;
      _waiterExpiryTimer = Timer(
        Duration(microseconds: delayUs < 0 ? 0 : delayUs),
        () {
          try {
            _expireNativeWaiters();
          } catch (error) {
            _lastError = error.toString();
          }
        },
      );
    }
  }

  void _addNativeWaiter(
    _WaitingExecution continuation,
    int clockUs,
    int timeoutUs,
  ) {
    final id = continuation.execution.id;
    final reply = _hostWaitStep({
      'op': 'enqueueHostWaiterV1',
      'executionId': id,
      'inputKind': continuation.inputKind,
      'clockUs': clockUs,
      'timeoutUs': timeoutUs,
      'timeoutBehavior': continuation.timeoutBehavior,
    });
    final evicted = _nativeWaitContinuations.remove(reply['evictedId']);
    if (evicted != null) _dropVariableScopes(evicted.execution);
    _nativeWaitContinuations[id] = continuation;
    _armNativeWaiters();
  }

  void _fireWaitTimeout(_WaitingExecution waiter, String behavior) {
    waiter.execution.waiting = false;
    switch (behavior) {
      case 'continue':
        unawaited(_advance(waiter.execution, waiter.resumeIndex));
      case 'stopRecord':
        unawaited(
          _executeAction(
            waiter.execution,
            const ObsAutomationBlock(
              id: 'wait-timeout-stop-record',
              type: ObsAutomationBlockType.stopRecord,
            ),
          ).whenComplete(() => _dropVariableScopes(waiter.execution)),
        );
      default:
        _dropVariableScopes(waiter.execution);
    }
  }

  Map<String, T> _scope<T>(String execution, String namespace) {
    if (!_useRustVariableScopes) return <String, T>{};
    final id = _recordingBroker;
    if (id == null) throw StateError('Rust OBS variable context unavailable');
    return _NativeVariableScope<T>('$execution/$namespace', (step) {
      if (_recordingBroker != id)
        throw StateError('Expired Rust OBS variable context');
      return _brokerStep(id, step);
    });
  }

  void _dropVariableScopes(_Execution execution) {
    if ((!_useRustVariableScopes && execution.hostSession == null) ||
        !_executionIsActive(execution)) {
      return;
    }
    try {
      if (_useRustVariableScopes) {
        (execution.variables as _NativeVariableScope).drop();
        (execution.valueVariables as _NativeVariableScope).drop();
      }
    } catch (error) {
      _lastError = error.toString();
    } finally {
      if (execution.hostSession != null) {
        try {
          _hostExecutionStep(execution, 'closeHostObsExecutionV1');
        } catch (error) {
          _lastError = error.toString();
        }
      }
    }
  }

  void _removeExpiredWaiters() {
    final now = _now();
    final expired = _waiters
        .where((waiter) => !waiter.expiresAt!.isAfter(now))
        .toList(growable: false);
    if (expired.isNotEmpty) {
      _waiters.removeWhere(expired.contains);
      for (final waiter in expired) {
        _fireWaitTimeout(waiter, waiter.timeoutBehavior);
      }
    }
    _scheduleWaiterExpiry();
  }

  void _scheduleWaiterExpiry() {
    _waiterExpiryTimer?.cancel();
    _waiterExpiryTimer = null;
    if (_waiters.isEmpty || _disposed) return;
    var earliest = _waiters.first.expiresAt!;
    for (final waiter in _waiters.skip(1)) {
      if (waiter.expiresAt!.isBefore(earliest)) earliest = waiter.expiresAt!;
    }
    final delay = earliest.difference(_now());
    _waiterExpiryTimer = Timer(
      delay.isNegative ? Duration.zero : delay,
      _removeExpiredWaiters,
    );
  }

  Future<void> _executeAction(
    _Execution execution,
    ObsAutomationBlock block,
  ) async {
    final session = execution.hostSession;
    int? ticket;
    if (session != null) {
      if (!_executionIsActive(execution)) return;
      final reply = _hostExecutionStep(
        execution,
        'beginHostObsActionV1',
      )['ticket'];
      if (reply is! int) throw StateError('Rust OBS action intent rejected');
      ticket = reply;
    }
    var success = true;
    try {
      final resolvedBlock = _resolveActionParameters(execution, block);
      if (_useRustRecordingBroker &&
          (block.type == ObsAutomationBlockType.startRecord ||
              block.type == ObsAutomationBlockType.stopRecord ||
              block.type == ObsAutomationBlockType.startReplayBuffer ||
              block.type == ObsAutomationBlockType.stopReplayBuffer)) {
        final session = _recordingBroker;
        if (session == null) {
          throw StateError('Rust OBS recording broker unavailable');
        }
        await _executeBrokerAction(session, execution.id, resolvedBlock);
        return;
      }
      switch (block.type) {
        case ObsAutomationBlockType.startRecord:
          if (!_recordingOwners.add(execution.id)) return;
          if (_recordingOwners.length > 1) return;
          try {
            await _actionExecutor.execute(resolvedBlock);
          } catch (_) {
            _recordingOwners.remove(execution.id);
            rethrow;
          }
          return;
        case ObsAutomationBlockType.stopRecord:
          if (_recordingOwners.remove(execution.id)) {
            if (_recordingOwners.isNotEmpty) return;
          } else {
            _recordingOwners.clear();
          }
          await _actionExecutor.execute(resolvedBlock);
          return;
        case ObsAutomationBlockType.startReplayBuffer:
          if (!_replayBufferOwners.add(execution.id)) return;
          if (_replayBufferOwners.length > 1) return;
          try {
            await _actionExecutor.execute(resolvedBlock);
          } catch (_) {
            _replayBufferOwners.remove(execution.id);
            rethrow;
          }
          return;
        case ObsAutomationBlockType.stopReplayBuffer:
          if (_replayBufferOwners.remove(execution.id)) {
            if (_replayBufferOwners.isNotEmpty) return;
          } else {
            _replayBufferOwners.clear();
          }
          await _actionExecutor.execute(resolvedBlock);
          return;
        default:
          await _actionExecutor.execute(resolvedBlock);
      }
    } catch (_) {
      success = false;
      rethrow;
    } finally {
      // Stop/dispose closes its Rust session; obsolete I/O must not be sent
      // to a newly configured broker, irrespective of the eventual result.
      if (ticket != null && session == _recordingBroker) {
        final receipt = _hostExecutionStep(execution, 'finishHostObsActionV1', {
          'ticket': ticket,
          'success': success,
        });
        if (receipt['accepted'] != true || receipt['continue'] != success) {
          throw StateError('Rust OBS action ACK rejected');
        }
      }
    }
  }

  bool _needsNativeActionParameters(ObsAutomationBlock block) =>
      block.parameters.isNotEmpty &&
      (block.type == ObsAutomationBlockType.setTextSourceText ||
          block.type == ObsAutomationBlockType.setSceneItemEnabled);

  bool _hasNativeActionParameterCapability() {
    if (_actionParameterCapabilityReady case final bool ready) return ready;
    try {
      final native = NativeObsAutomationPolicy.programRequest({
        'op': 'planObsActionParametersV1',
        'action': 'setTextSourceText',
        'step': 'plan',
        'rows': [],
      });
      return _actionParameterCapabilityReady =
          native?['effect'] == 'return' && native?['rows'] is List;
    } catch (_) {
      return _actionParameterCapabilityReady = false;
    }
  }

  ObsAutomationBlock _resolveActionParameters(
    _Execution execution,
    ObsAutomationBlock block,
  ) {
    if (block.parameters.isEmpty) return block;
    final parameters = block.parameters.map<String, String>((key, raw) {
      final value = _resolveTemplate(execution, raw);
      return MapEntry(key, value);
    });
    final context = ObsAutomationEvaluationContext(
      eventVariables: execution.variables,
      valueVariables: execution.valueVariables,
    );
    if (_useRustActionParameters && _needsNativeActionParameters(block)) {
      return _resolveRustActionParameters(
        execution,
        block,
        parameters,
        context,
      );
    }
    if (block.type == ObsAutomationBlockType.setTextSourceText) {
      final text = _evaluator.resolveValueReference(
        execution.currentEvent,
        kind: parameters['textKind'] ?? 'literal',
        value: parameters['textValue'] ?? parameters['text'] ?? '',
        context: context,
      );
      parameters['text'] = text?.toString() ?? '';
    }
    if (block.type == ObsAutomationBlockType.setSceneItemEnabled) {
      final enabled = _evaluator.resolveValueReference(
        execution.currentEvent,
        kind: parameters['enabledKind'] ?? 'literal',
        value: parameters['enabledValue'] ?? 'true',
        context: context,
      );
      parameters['enabled'] =
          (execution.instructions != null
                  ? _rustSceneItemEnabled(enabled)
                  : _asBool(enabled))
              .toString();
    }
    return block.copyWith(parameters: parameters);
  }

  ObsAutomationBlock _resolveRustActionParameters(
    _Execution execution,
    ObsAutomationBlock block,
    Map<String, String> rendered,
    ObsAutomationEvaluationContext context,
  ) {
    final rows = [
      for (final entry in rendered.entries)
        [entry.key.codeUnits, entry.value.codeUnits],
    ];
    Map<String, dynamic> step(
      String stage, [
      Map<String, Object?> extra = const {},
    ]) {
      final Map<String, dynamic>? reply;
      try {
        reply = NativeObsAutomationPolicy.programRequest({
          'op': 'planObsActionParametersV1',
          'action': block.type.name,
          'step': stage,
          'rows': rows,
          ...extra,
        });
      } catch (error) {
        throw StateError('Rust OBS action parameter plan unavailable: $error');
      }
      if (reply?['effect'] is! String) {
        throw StateError('Rust OBS action parameter plan unavailable');
      }
      _onRustActionParametersForTest?.call(stage);
      return reply!;
    }

    String text(Object? value) =>
        String.fromCharCodes((value as List).cast<int>());
    var result = step('plan');
    if (result['effect'] == 'resolve') {
      final resolved = _evaluator.resolveValueReference(
        execution.currentEvent,
        kind: text(result['kind']),
        value: text(result['value']),
        context: context,
      );
      final serialized = (resolved?.toString() ?? '').codeUnits;
      result = step('finish', {
        'valueText': serialized,
        'value': resolved is bool
            ? {'boolean': resolved}
            : {'text': serialized},
      });
    }
    if (result['effect'] != 'return')
      throw StateError('Unknown Rust OBS action parameter effect');
    final output = <String, String>{};
    for (final raw in result['rows'] as List) {
      final row = raw as List;
      output[text(row[0])] = text(row[1]);
    }
    return block.copyWith(parameters: output);
  }

  String _resolveTemplate(_Execution execution, String raw) =>
      _evaluator.resolveActionTemplate(
        execution.currentEvent,
        raw,
        ObsAutomationEvaluationContext(
          eventVariables: execution.variables,
          valueVariables: execution.valueVariables,
        ),
      );

  bool _rustSceneItemEnabled(Object? value) {
    final reply = NativeObsAutomationPolicy.programRequest({
      'op': 'obsSceneItemEnabledV1',
      if (value is bool) 'boolean': value,
      if (value is! bool) 'text': (value?.toString() ?? '').codeUnits,
    });
    final enabled = reply?['enabled'];
    if (enabled is! bool) {
      throw StateError('Rust OBS scene item action capability unavailable');
    }
    return enabled;
  }

  bool _asBool(Object? value) {
    if (value is bool) return value;
    return value?.toString().trim().toLowerCase() == 'true';
  }

  Object _rustVariableValue(
    String mode,
    String operand, {
    String? operation,
    String? name,
    Object? left,
  }) {
    final broker = _recordingBroker;
    if (broker == null)
      throw StateError('Rust OBS variable value capability unavailable');
    final result = _brokerStep(broker, {
      'op': 'obsVariableValueV1',
      'mode': mode,
      'operand': operand.codeUnits,
      'operation': operation?.codeUnits,
      'leftText': (left?.toString() ?? '').codeUnits,
      'leftNumber': left is num ? left.toDouble().toString() : null,
    });
    if (result['error'] == 'numeric')
      throw StateError('Variable "$name" requires numeric operands.');
    if (result['error'] == 'zero')
      throw StateError('Variable "$name" cannot divide by zero.');
    if (result['boolean'] case final bool value) return value;
    if (result['integer'] case final int value) return value;
    if (result['double'] case final String value) return double.parse(value);
    if (result['text'] case final List units)
      return String.fromCharCodes(units.cast<int>());
    throw StateError('Rust OBS variable value capability unavailable');
  }

  Object _parseScalar(String raw) {
    final normalized = raw.trim();
    if (normalized == 'true') return true;
    if (normalized == 'false') return false;
    return num.tryParse(normalized) ?? raw;
  }

  void _changeVariable(
    _Execution execution,
    ObsAutomationBlock block,
    String? variableName,
  ) {
    final name = variableName ?? block.parameters['name']?.trim() ?? '';
    if (name.isEmpty) return;
    final operation = block.parameters['operation'] ?? 'add';
    final operandRaw = _resolveTemplate(
      execution,
      block.parameters['operand'] ?? '',
    );
    if (_useRustVariableValues) {
      execution.valueVariables[name] = _rustVariableValue(
        'change',
        operandRaw,
        operation: operation,
        name: name,
        left: execution.valueVariables[name],
      );
      return;
    }
    if (operation == 'append') {
      final current = execution.valueVariables[name]?.toString() ?? '';
      execution.valueVariables[name] = '$current$operandRaw';
      return;
    }
    final currentRaw = execution.valueVariables[name];
    final current = currentRaw is num
        ? currentRaw.toDouble()
        : double.tryParse(currentRaw?.toString() ?? '');
    final operand = double.tryParse(operandRaw.trim());
    if (current == null || operand == null) {
      throw StateError('Variable "$name" requires numeric operands.');
    }
    execution.valueVariables[name] = switch (operation) {
      'subtract' => current - operand,
      'multiply' => current * operand,
      'divide' when operand != 0 => current / operand,
      'divide' => throw StateError('Variable "$name" cannot divide by zero.'),
      _ => current + operand,
    };
  }

  bool _isInput(ObsAutomationBlockType type) => const {
    ObsAutomationBlockType.unifiedEvent,
    ObsAutomationBlockType.networkDetection,
    ObsAutomationBlockType.stationChange,
  }.contains(type);

  bool _isCondition(ObsAutomationBlockType type) => const {
    ObsAutomationBlockType.unifiedPhase,
    ObsAutomationBlockType.networkPhase,
    ObsAutomationBlockType.stationPhase,
    ObsAutomationBlockType.isEew,
    ObsAutomationBlockType.isInformation,
    ObsAutomationBlockType.eewAgency,
    ObsAutomationBlockType.informationAgency,
    ObsAutomationBlockType.informationReviewType,
    ObsAutomationBlockType.sameEarthquakeAsVariable,
    ObsAutomationBlockType.valueVariableCondition,
    ObsAutomationBlockType.inputFieldMatchesVariable,
    ObsAutomationBlockType.inputFieldCondition,
    ObsAutomationBlockType.compareValues,
    ObsAutomationBlockType.eventType,
    ObsAutomationBlockType.source,
    ObsAutomationBlockType.magnitude,
    ObsAutomationBlockType.estimatedIntensity,
    ObsAutomationBlockType.reportNumber,
    ObsAutomationBlockType.isFinal,
    ObsAutomationBlockType.networkMaxIntensity,
    ObsAutomationBlockType.detectedStationCount,
    ObsAutomationBlockType.stationId,
    ObsAutomationBlockType.stationName,
    ObsAutomationBlockType.currentStationIntensity,
    ObsAutomationBlockType.previousStationIntensity,
  }.contains(type);

  bool _isProgramAction(ObsAutomationBlockType type) => const {
    ObsAutomationBlockType.wait,
    ObsAutomationBlockType.setEventVariable,
    ObsAutomationBlockType.setValueVariable,
    ObsAutomationBlockType.setVariable,
    ObsAutomationBlockType.changeVariable,
    ObsAutomationBlockType.stopScript,
    ObsAutomationBlockType.startRecord,
    ObsAutomationBlockType.stopRecord,
    ObsAutomationBlockType.pauseRecord,
    ObsAutomationBlockType.resumeRecord,
    ObsAutomationBlockType.splitRecordFile,
    ObsAutomationBlockType.createRecordChapter,
    ObsAutomationBlockType.setTextSourceText,
    ObsAutomationBlockType.setCurrentProgramScene,
    ObsAutomationBlockType.setSceneItemEnabled,
    ObsAutomationBlockType.startReplayBuffer,
    ObsAutomationBlockType.stopReplayBuffer,
    ObsAutomationBlockType.saveReplayBuffer,
  }.contains(type);

  double _positiveDouble(String? raw, {required double fallback}) {
    final value = double.tryParse(raw ?? '');
    return value != null && value.isFinite && value > 0 ? value : fallback;
  }

  bool _executionOwnsRecording(String owner) {
    if (!_useRustRecordingBroker) return _recordingOwners.contains(owner);
    final session = _recordingBroker;
    if (session == null) return false;
    return _brokerStep(session, {
          'op': 'recordingOwnerQueryV1',
          'executionId': owner,
        })['owned'] ==
        true;
  }

  Map<String, dynamic> _brokerStep(int session, Map<String, Object?> step) {
    try {
      final reply = NativeObsAutomationPolicy.programRequest({
        'op': 'stepGlobalQuakeRunnerV1',
        'id': session,
        'step': step,
      });
      if (reply == null) {
        throw StateError('Rust OBS recording broker unavailable');
      }
      if (_recordingBrokerError != null) _publishRecordingBrokerError(null);
      return reply;
    } catch (error) {
      _publishRecordingBrokerError(error.toString());
      rethrow;
    }
  }

  Future<void> _executeBrokerAction(
    int session,
    String owner,
    ObsAutomationBlock block,
  ) async {
    final reply = _brokerStep(session, {
      'op': 'recordBlock',
      'executionId': owner,
      'resolvedBlock': block.toJson(),
    });
    final intents = reply['intents'] as List;
    if (intents.isEmpty) return;
    final intent = intents.single as Map;
    if (intent['intent'] != 'executeRecordingBlock' ||
        intent['executionId'] != owner) {
      throw StateError('Invalid Rust OBS recording intent');
    }
    final resolved = ObsAutomationBlock.fromJson(
      Map<String, dynamic>.from(intent['block'] as Map),
    );
    void acknowledge(bool success) {
      // A disabled/restarted program must never ACK into a newer owner.
      if (session != _recordingBroker) return;
      final ack = _brokerStep(session, {
        'op': 'recordingActionAckV1',
        'executionId': owner,
        'blockType': resolved.type.name,
        'success': success,
      });
      if (ack['acknowledged'] != true) {
        throw StateError('Rust OBS recording ACK rejected');
      }
    }

    try {
      await _actionExecutor.execute(resolved);
    } catch (_) {
      acknowledge(false);
      rethrow;
    }
    acknowledge(true);
  }

  void _nativeStep(Map<String, dynamic> step) {
    final session = _nativeProgram;
    if (session == null) return;
    final result = NativeObsAutomationPolicy.programRequest({
      'op': 'stepGlobalQuakeRunnerV1',
      'id': session,
      'step': step,
    })!;
    _nativeTimer?.cancel();
    final deadline = result['nextDeadlineMs'] as int?;
    _nativeActiveWaiters = result['activeWaiters'] as int;
    if (deadline != null) {
      _nativeTimer = Timer(
        Duration(
          milliseconds: (deadline - _nativeMonotonicMs()).clamp(0, deadline),
        ),
        () {
          if (_nativeProgram != session) return;
          try {
            _nativeStep({
              'op': 'tickGlobalQuakeV1',
              'clockMs': _nativeMonotonicMs(),
            });
          } catch (error) {
            _lastError = error.toString();
          }
        },
      );
    }
    for (final intent in result['intents'] as List) {
      final row = Map<String, dynamic>.from(intent as Map);
      final block = ObsAutomationBlock.fromJson(
        Map<String, dynamic>.from(row['block'] as Map),
      );
      unawaited(_runNativeAction(session, row['executionId'] as String, block));
    }
  }

  Future<void> _runNativeAction(
    int session,
    String execution,
    ObsAutomationBlock block,
  ) async {
    var success = false;
    try {
      await _actionExecutor.execute(block);
      success = true;
    } catch (error) {
      _lastError = error.toString();
    }
    if (_nativeProgram != session) return;
    try {
      if (block.type == ObsAutomationBlockType.startRecord) {
        _nativeStep({
          'op': 'startGlobalQuakeAckV1',
          'clockMs': _nativeMonotonicMs(),
          'executionId': execution,
          'success': success,
        });
      } else if (!success) {
        _nativeStep({'op': 'programFailed', 'executionId': execution});
      }
    } catch (error) {
      _lastError = error.toString();
    }
  }

  Future<void> _stopListening() async {
    _nativeTimer?.cancel();
    _nativeTimer = null;
    final session = _nativeProgram;
    _nativeProgram = null;
    final broker = _recordingBroker;
    _recordingBroker = null;
    _hostWaitReady = false;
    _hostDelayReady = false;
    _hostWaitError = null;
    _programProbesEventWait = false;
    _programProbesFixedWait = false;
    _stackPlanError = null;
    _oncePerEventError = null;
    _compiledStacks.clear();
    _publishRecordingBrokerError(null);
    if (broker != null) {
      NativeObsAutomationPolicy.programRequest({
        'op': 'closeGlobalQuakeRunnerV1',
        'id': broker,
      });
    }
    _nativeActiveWaiters = 0;
    if (session != null) {
      NativeObsAutomationPolicy.programRequest({
        'op': 'closeGlobalQuakeRunnerV1',
        'id': session,
      });
    }
    _generation++;
    _eventTriggerKeys.clear();
    final subscription = _subscription;
    _subscription = null;
    _waiterExpiryTimer?.cancel();
    _waiterExpiryTimer = null;
    _waiters.clear();
    _nativeWaitContinuations.clear();
    _recordingOwners.clear();
    _replayBufferOwners.clear();
    await subscription?.cancel();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _stopListening();
  }
}

class _ParsedStack {
  const _ParsedStack({
    required this.triggerBlocks,
    required this.programStart,
    this.branches,
    this.groups,
    this.instructions,
    this.requiresEventWait = false,
    this.requiresFixedWait = false,
    this.oncePerEvent,
  });

  final List<ObsAutomationBlock> triggerBlocks;
  final int programStart;
  final List<List<int>>? branches;
  final Map<int, _CompiledGroup>? groups;
  final Map<int, _ProgramInstruction>? instructions;
  final bool requiresEventWait;
  final bool requiresFixedWait;
  final bool? oncePerEvent;
}

class _ProgramInstruction {
  const _ProgramInstruction(
    this.operation,
    this.next, {
    this.variableName,
    this.inputKind,
    this.timeoutBehavior,
    this.timeoutUs,
  });
  final String operation;
  final int next;
  final String? variableName;
  final String? inputKind;
  final String? timeoutBehavior;
  final int? timeoutUs;
}

class _CompiledGroup {
  const _CompiledGroup(this.end, this.conditions);
  final int end;
  final List<int> conditions;
}

class _Execution {
  _Execution({
    required this.id,
    required this.presetId,
    required this.generation,
    this.hostSession,
    this.eventTriggerKey,
    this.nativeTrigger = false,
    required this.blocks,
    this.compiledGroups,
    this.instructions,
    required this.currentEvent,
    required this.variables,
    required this.valueVariables,
  });

  final String id;
  final String presetId;
  final int generation;
  final int? hostSession;
  final (String, String, String, String)? eventTriggerKey;
  final bool nativeTrigger;
  final List<ObsAutomationBlock> blocks;
  final Map<int, _CompiledGroup>? compiledGroups;
  final Map<int, _ProgramInstruction>? instructions;
  ObsAutomationInputEvent currentEvent;
  bool waiting = false;
  final Map<String, ObsAutomationInputEvent> variables;
  final Map<String, Object?> valueVariables;
}

class _NativeVariableScope<T> extends MapBase<String, T> {
  _NativeVariableScope(this.scope, this.request);
  final String scope;
  final Map<String, dynamic> Function(Map<String, Object?>) request;
  final Map<int, T> objects = {};
  int next = 0;
  List<dynamic> get rows =>
      request({'op': 'hostVarsReadV1', 'scope': scope})['rows'] as List? ??
      const [];
  String key(List row) => String.fromCharCodes((row[0] as List).cast<int>());
  @override
  Iterable<String> get keys => [for (final row in rows.cast<List>()) key(row)];
  @override
  T? operator [](Object? name) {
    for (final row in rows.cast<List>()) {
      if (key(row) == name) return objects[row[1]];
    }
    return null;
  }

  @override
  void operator []=(String name, T value) {
    final token = ++next;
    final result = request({
      'op': 'hostVarsSetV1',
      'scope': scope,
      'key': name.codeUnits,
      'token': token,
    });
    objects.remove(result['prior']);
    objects[token] = value;
  }

  void drop() {
    request({'op': 'hostVarsDropV1', 'scope': scope});
    objects.clear();
  }

  @override
  void clear() => drop();
  @override
  T? remove(Object? key) =>
      throw UnsupportedError('OBS scope keys cannot be removed individually');
}

class _WaitingExecution {
  const _WaitingExecution({
    required this.execution,
    required this.inputKind,
    required this.conditions,
    this.compiledConditions,
    required this.resumeIndex,
    required this.expiresAt,
    required this.timeoutBehavior,
  });

  final _Execution execution;
  final String inputKind;
  final List<ObsAutomationBlock> conditions;
  final List<int>? compiledConditions;
  final int resumeIndex;
  final DateTime? expiresAt;
  final String timeoutBehavior;
}
