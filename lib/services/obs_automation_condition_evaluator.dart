import 'dart:math' as math;
import 'dart:convert';

import '../models/obs_automation_preset.dart';
import '../models/obs_automation_value_expression.dart';
import '../models/quake_message.dart';
import '../models/unified_quake_data.dart';
import '../models/unified_event_presentation.dart';
import '../core/utils/quake_time.dart';
import 'obs_automation_input_service.dart';
import 'native_obs_automation_policy.dart';

class ObsAutomationEvaluationContext {
  const ObsAutomationEvaluationContext({
    this.eventVariables = const {},
    this.valueVariables = const {},
  });

  final Map<String, ObsAutomationInputEvent> eventVariables;
  final Map<String, Object?> valueVariables;
}

class ObsAutomationConditionEvaluator {
  const ObsAutomationConditionEvaluator({
    this.useRustScalarConditions = false,
    this.useRustDynamicComparison = false,
    this.useRustInputFields = false,
    this.useRustTemplates = false,
    this.useRustExpressionOps = false,
    this.useRustExpressionTree = false,
    this.useRustSourceSelector = false,
    this.useRustClassification = false,
    this.useRustSameEarthquake = false,
    this.useRustStationConditions = false,
    this.randomForTest,
    this.onScalarConditionError,
  });

  final bool useRustScalarConditions;
  final bool useRustDynamicComparison;
  final bool useRustInputFields;
  final bool useRustTemplates;
  final bool useRustExpressionOps;
  final bool useRustExpressionTree;
  final bool useRustSourceSelector;
  final bool useRustClassification;
  final bool useRustSameEarthquake;
  final bool useRustStationConditions;
  final math.Random? randomForTest;
  final void Function(String error)? onScalarConditionError;

  bool _rustScalarCondition(
    ObsAutomationBlockType type,
    Object? actual,
    String expected,
    String operator,
  ) {
    try {
      final result = NativeObsAutomationPolicy.programRequest({
        'op': 'evaluateScalarConditionV1',
        'kind': type.name,
        'actual': actual is double
            ? (actual.isFinite ? actual.toString() : null)
            : actual,
        'expected': expected,
        'operator': operator,
      });
      if (result?['matches'] case final bool matches) return matches;
      throw StateError('Rust OBS scalar condition capability unavailable');
    } catch (error) {
      onScalarConditionError?.call(error.toString());
      return false;
    }
  }

  static final math.Random _random = math.Random();

  bool runCompiledBranches(
    List<ObsAutomationBlock> blocks,
    List<List<int>> branches,
    ObsAutomationInputEvent event, {
    required bool hasInput,
    ObsAutomationEvaluationContext context =
        const ObsAutomationEvaluationContext(),
  }) {
    final answers = <bool>[];
    while (true) {
      Map<String, dynamic>? result;
      try {
        result = NativeObsAutomationPolicy.programRequest({
          'op': 'advanceObsBranchesV1',
          'branches': branches,
          'answers': answers,
          'hasInput': hasInput,
        });
        if (result?['matched'] case final bool value) return value;
        if (result?['next'] is! int ||
            result?['input'] is! bool ||
            answers.length >= blocks.length) {
          throw StateError('Rust OBS branch evaluation capability unavailable');
        }
      } catch (error) {
        onScalarConditionError?.call(error.toString());
        return false;
      }
      final block = blocks[result!['next'] as int];
      // Preserve real predicate evaluation errors and do not evaluate skipped operands.
      answers.add(
        result['input'] == true
            ? _matchesInput(block, event)
            : _matchesCondition(block, event, context),
      );
    }
  }

  bool matchesStack(ObsAutomationStack stack, ObsAutomationInputEvent event) {
    return matchesBlocks(stack.blocks, event);
  }

  bool matchesBlocks(
    List<ObsAutomationBlock> blocks,
    ObsAutomationInputEvent event, {
    ObsAutomationEvaluationContext context =
        const ObsAutomationEvaluationContext(),
  }) {
    var index = 0;
    var hasBranch = false;
    var anyBranchMatched = false;

    while (index < blocks.length) {
      final input = blocks[index];
      if (!_isInput(input.type)) return false;
      hasBranch = true;
      var branchMatched = _matchesInput(input, event);
      index++;

      var sawCondition = false;
      var expectsConditionAfterAnd = false;
      while (index < blocks.length) {
        final type = blocks[index].type;
        if (_isCondition(type)) {
          sawCondition = true;
          expectsConditionAfterAnd = false;
          if (branchMatched) {
            branchMatched = _matchesCondition(blocks[index], event, context);
          }
          index++;
          continue;
        }
        if (type == ObsAutomationBlockType.andBranch) {
          if (!sawCondition || expectsConditionAfterAnd) return false;
          expectsConditionAfterAnd = true;
          index++;
          continue;
        }
        break;
      }
      if (expectsConditionAfterAnd) return false;
      anyBranchMatched = anyBranchMatched || branchMatched;

      if (index >= blocks.length) break;
      if (_isAction(blocks[index].type)) {
        for (
          var actionIndex = index;
          actionIndex < blocks.length;
          actionIndex++
        ) {
          if (!_isAction(blocks[actionIndex].type)) return false;
        }
        break;
      }
      if (blocks[index].type != ObsAutomationBlockType.orBranch) return false;
      index++;
      if (index >= blocks.length) return false;
    }

    return hasBranch && anyBranchMatched;
  }

  bool matchesConditions(
    Iterable<ObsAutomationBlock> blocks,
    ObsAutomationInputEvent event, {
    ObsAutomationEvaluationContext context =
        const ObsAutomationEvaluationContext(),
  }) {
    var sawCondition = false;
    var expectsConditionAfterAnd = false;
    for (final block in blocks) {
      if (block.type == ObsAutomationBlockType.andBranch) {
        if (!sawCondition || expectsConditionAfterAnd) return false;
        expectsConditionAfterAnd = true;
        continue;
      }
      if (!_isCondition(block.type)) {
        return false;
      }
      sawCondition = true;
      expectsConditionAfterAnd = false;
      if (!_matchesCondition(block, event, context)) return false;
    }
    return !expectsConditionAfterAnd;
  }

  bool matchesInputKind(String? kind, ObsAutomationInputEvent event) {
    return switch (kind) {
      'networkDetection' =>
        event.kind == ObsAutomationInputKind.networkDetection,
      'stationChange' => event.kind == ObsAutomationInputKind.stationChange,
      _ => event.kind == ObsAutomationInputKind.unifiedEvent,
    };
  }

  static final _obsNativeInputFields = Expando<Map<String, Object?>>();

  static const _presentationFields = {
    'uiTitle',
    'uiPrimaryText',
    'uiSecondaryText',
    'uiCompactSecondaryText',
    'uiTimeText',
    'uiBadgeLabel',
    'uiBadgeValue',
    'uiApiTypeLabel',
    'uiNotificationBody',
  };

  Object? readInputField(ObsAutomationInputEvent event, String? field) {
    if (!useRustInputFields) return _readInputFieldDart(event, field);
    // The former reader constructed presentation even for non-display fields.
    // Keep its failure behavior for malformed source values without deriving
    // any business field from that presentation object.
    final unified = event.unifiedEvent;
    final presentation = unified == null
        ? null
        : UnifiedEventPresentation.fromEvent(unified);
    if (_presentationFields.contains(field)) {
      return switch (field) {
        'uiTitle' => presentation?.title,
        'uiPrimaryText' => presentation?.primaryText,
        'uiSecondaryText' => presentation?.secondaryText,
        'uiCompactSecondaryText' => presentation?.compactSecondaryText,
        'uiTimeText' => presentation?.timeText,
        'uiBadgeLabel' => presentation?.intensityLabel,
        'uiBadgeValue' => presentation?.intensityValue,
        'uiApiTypeLabel' => presentation?.apiTypeLabel,
        'uiNotificationBody' => presentation?.notificationBody,
        _ => null,
      };
    }
    return _nativeInputField(event, field);
  }

  Object? _nativeInputField(ObsAutomationInputEvent input, String? field) {
    final cached = _obsNativeInputFields[input];
    if (cached != null) return cached[field];
    final event = input.unifiedEvent;
    List<int>? text(String? value) => value?.codeUnits;
    String? number(double? value) => value?.toString();
    List<Object>? date(DateTime? value) => value == null
        ? null
        : [
            value.year,
            value.month,
            value.day,
            value.hour,
            value.minute,
            value.second,
            value.millisecond,
            value.microsecond,
            value.isUtc,
          ];
    try {
      final result = NativeObsAutomationPolicy.programRequest({
        'op': 'projectObsInputFieldsV1',
        'input': {
          'kind': input.kind.name,
          'occurredAt': date(input.occurredAt),
          'unifiedPhase': input.unifiedPhase?.name,
          'networkPhase': input.networkPhase?.name,
          'stationPhase': input.stationPhase?.name,
          'network': text(input.network),
          'eventId': text(input.eventId),
          'stationId': text(input.stationId),
          'stationName': text(input.stationName),
          'latitude': number(input.latitude),
          'longitude': number(input.longitude),
          'currentStationLevel': input.intensityLevel,
          'previousStationLevel': input.previousIntensityLevel,
          'currentStationRawIntensity': number(input.intensity),
          'previousStationRawIntensity': number(input.previousIntensity),
          'detectedStationCount': input.detectedStationCount,
          'networkMaxRawIntensity': input.maxIntensity,
          'tsunamiReceipt': input.tsunamiEvent != null,
        },
        'event': event == null
            ? null
            : {
                'source': text(event.source),
                'isEew': event.isEew,
                'magnitude': number(event.magnitude),
                'depth': number(event.depth),
                'maxIntensity': text(event.maxIntensity),
                'useShindo': event.useShindo,
                'reportText': text(event.reportNumText),
                'title': text(event.titleText),
                'hypocenter': text(event.hypocenter),
                'latitude': number(event.lat),
                'longitude': number(event.lng),
                'isFinal': event.isFinal,
                'isCanceled': event.isCanceled,
                'isWarn': event.isWarn,
                'apiType': text(event.apiTypeLabel),
                'originTime': date(event.originTime),
                'reportTime': date(event.reportTime),
                'ashfall': event.volcanoEvent?.hasAshfallForecast,
                'rawSource': event.rawEvent?.source.name,
                'rawTsunami': event.rawEvent?.isTsunamiWarning,
                'rawReportNumber': event.rawEvent?.reportNumber,
                'reviewType': text(event.rawEvent?.reviewType),
                'infoTypeName': text(event.rawEvent?.infoTypeName),
              },
      });
      if (result?['fields'] case final Map fields) {
        Object? decode(Object? value) {
          if (value case {'utf16': final List units}) {
            return String.fromCharCodes(units.cast<int>());
          }
          if (value case {'double': final String number}) {
            return double.parse(number);
          }
          return value;
        }

        final projection = <String, Object?>{
          for (final row in fields.entries)
            row.key as String: decode(row.value),
        };
        _obsNativeInputFields[input] = projection;
        return projection[field];
      }
      throw StateError(
        'Rust OBS input field projection capability unavailable',
      );
    } catch (error) {
      onScalarConditionError?.call(error.toString());
      return null;
    }
  }

  Object? _readInputFieldDart(ObsAutomationInputEvent event, String? field) {
    final unified = event.unifiedEvent;
    final presentation = unified == null
        ? null
        : UnifiedEventPresentation.fromEvent(unified);
    return switch (field) {
      'inputKind' => event.kind.name,
      'occurredAt' => event.occurredAt.toIso8601String(),
      'phase' => switch (event.kind) {
        ObsAutomationInputKind.unifiedEvent => event.unifiedPhase?.name,
        ObsAutomationInputKind.networkDetection => event.networkPhase?.name,
        ObsAutomationInputKind.stationChange => event.stationPhase?.name,
      },
      'network' => event.network,
      'eventId' => event.eventId,
      'source' => unified?.source,
      'agency' =>
        unified?.isEew == true ? _eewAgency(event) : _informationAgency(event),
      'reviewType' => _informationReviewType(event),
      'eventType' => _eventType(event),
      'isEew' => unified?.isEew,
      'magnitude' =>
        unified != null && unified.magnitude >= 0 ? unified.magnitude : null,
      'estimatedIntensity' => _unifiedIntensity(event),
      'reportNumber' => _reportNumber(event),
      'reportText' => unified?.reportNumText,
      'title' => unified?.titleText,
      'uiTitle' => presentation?.title,
      'uiPrimaryText' => presentation?.primaryText,
      'uiSecondaryText' => presentation?.secondaryText,
      'uiCompactSecondaryText' => presentation?.compactSecondaryText,
      'uiTimeText' => presentation?.timeText,
      'uiBadgeLabel' => presentation?.intensityLabel,
      'uiBadgeValue' => presentation?.intensityValue,
      'uiApiTypeLabel' => presentation?.apiTypeLabel,
      'uiNotificationBody' => presentation?.notificationBody,
      'hypocenter' => unified?.hypocenter,
      'depth' => unified != null && unified.depth >= 0 ? unified.depth : null,
      'latitude' => unified?.lat ?? event.latitude,
      'longitude' => unified?.lng ?? event.longitude,
      'isFinal' => unified?.isFinal,
      'isCanceled' => unified?.isCanceled,
      'isWarn' => unified?.isWarn,
      'apiType' => unified?.apiTypeLabel,
      'originTime' => unified?.originTime?.toIso8601String(),
      'reportTime' => unified?.reportTime?.toIso8601String(),
      'stationId' => event.stationId,
      'stationName' => event.stationName,
      'currentStationIntensity' => _stationShindoIndex(
        event.network,
        event.intensityLevel,
      ),
      'currentStationRawIntensity' => event.intensity,
      'previousStationIntensity' => _stationShindoIndex(
        event.network,
        event.previousIntensityLevel,
      ),
      'previousStationRawIntensity' => event.previousIntensity,
      'detectedStationCount' => event.detectedStationCount,
      'networkMaxIntensity' => _broadShindoIndex(event.maxIntensity),
      'networkMaxRawIntensity' => event.maxIntensity,
      _ => null,
    };
  }

  Object? resolveValueReference(
    ObsAutomationInputEvent event, {
    required String kind,
    required String value,
    ObsAutomationEvaluationContext context =
        const ObsAutomationEvaluationContext(),
  }) {
    return switch (kind) {
      'empty' => null,
      'inputField' => readInputField(event, value),
      'variable' =>
        useRustTemplates
            ? _rustValueReference(value, context, mode: 'variable')
            : context.valueVariables[value.trim()],
      'expression' =>
        useRustExpressionTree
            ? _runExpressionTree(value, event, context)
            : _evaluateValueNode(
                ObsAutomationValueNode.tryDecode(value),
                event,
                context,
              ),
      _ => _resolveVariableReferences(value, context),
    };
  }

  Object? _runExpressionTree(
    String raw,
    ObsAutomationInputEvent event,
    ObsAutomationEvaluationContext context,
  ) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) return null;
    final maps = <Map<String, dynamic>>[decoded];
    final wire = <Map<String, Object?>>[];
    for (var i = 0; i < maps.length; i++) {
      final row = maps[i];
      final kind = row['kind'];
      final args = row['arguments'];
      final ids = <int?>[];
      if (args is List) {
        for (final child in args) {
          if (child is Map<String, dynamic>) {
            ids.add(maps.length);
            maps.add(child);
          } else {
            ids.add(null);
          }
        }
      }
      wire.add({
        'kind': kind is String ? kind.codeUnits : null,
        'arguments': ids,
      });
    }
    final List steps;
    try {
      final result = NativeObsAutomationPolicy.programRequest({
        'op': 'planObsExpressionTreeV1',
        'maps': wire,
      });
      steps =
          result?['instructions'] as List? ??
          (throw StateError('Rust OBS expression tree capability unavailable'));
    } catch (error) {
      onScalarConditionError?.call(error.toString());
      return null;
    }
    final values = <Object?>[];
    for (final step in steps.cast<Map>()) {
      if (step['instruction'] == 'null') {
        values.add(null);
        continue;
      }
      final row = maps[step['node'] as int];
      final value = row['value']?.toString() ?? '';
      if (step['instruction'] == 'leaf') {
        values.add(
          resolveValueReference(
            event,
            kind: row['kind']?.toString() ?? 'literal',
            value: value,
            context: context,
          ),
        );
        continue;
      }
      final count = step['arity'] as int;
      final start = values.length - count;
      final left = count > 0 ? values[start] : null;
      final right = count > 1 ? values[start + 1] : null;
      values.removeRange(start, values.length);
      final options = row['options'];
      final operator = options is Map && options.containsKey('operator')
          ? options['operator']?.toString() ?? ''
          : null;
      values.add(
        value == 'comparison'
            ? _tryCompareDynamic(left, right, operator ?? 'equals')
            : _rustExpressionOperation(
                ObsAutomationValueNode.operation(
                  value,
                  options: {if (operator != null) 'operator': operator},
                ),
                left,
                right,
              ),
      );
    }
    return values.singleOrNull;
  }

  Object? _evaluateValueNode(
    ObsAutomationValueNode? node,
    ObsAutomationInputEvent event,
    ObsAutomationEvaluationContext context, {
    int depth = 0,
  }) {
    if (node == null || depth > 16) return null;
    if (!node.isOperation) {
      return resolveValueReference(
        event,
        kind: node.kind,
        value: node.value,
        context: context,
      );
    }
    final arguments = node.arguments
        .map(
          (argument) =>
              _evaluateValueNode(argument, event, context, depth: depth + 1),
        )
        .toList(growable: false);
    Object? argument(int index) =>
        index < arguments.length ? arguments[index] : null;
    if (node.value == 'comparison' && useRustDynamicComparison) {
      return _tryCompareDynamic(
        argument(0),
        argument(1),
        node.options['operator'] ?? 'equals',
      );
    }
    if (useRustExpressionOps && node.value != 'comparison') {
      return _rustExpressionOperation(node, argument(0), argument(1));
    }
    final leftNumber = _dynamicNumber(argument(0));
    final rightNumber = _dynamicNumber(argument(1));

    return switch (node.value) {
      'arithmetic' => _evaluateArithmetic(
        node.options['operator'] ?? 'add',
        leftNumber,
        rightNumber,
      ),
      'random' => _randomBetween(leftNumber, rightNumber),
      'modulo' =>
        leftNumber == null || rightNumber == null || rightNumber == 0
            ? null
            : leftNumber % rightNumber,
      'round' => leftNumber?.round(),
      'math' => _evaluateMath(node.options['operator'] ?? 'abs', leftNumber),
      'join' => '${argument(0) ?? ''}${argument(1) ?? ''}',
      'length' => (argument(0)?.toString() ?? '').runes.length,
      'contains' =>
        argument(0) == null || argument(1) == null
            ? null
            : argument(0).toString().contains(argument(1).toString()),
      'comparison' => _tryCompareDynamic(
        argument(0),
        argument(1),
        node.options['operator'] ?? 'equals',
      ),
      'boolean' => _evaluateBoolean(
        node.options['operator'] ?? 'and',
        _dynamicBool(argument(0)),
        _dynamicBool(argument(1)),
      ),
      'not' => _negate(_dynamicBool(argument(0))),
      _ => null,
    };
  }

  static Object? _operandWire(Object? value) => value == null
      ? null
      : {
          'text': value.toString().codeUnits,
          if (value is num) 'number': value.toDouble().toString(),
          if (value is bool) 'boolean': value,
        };

  Object? _rustExpressionOperation(
    ObsAutomationValueNode node,
    Object? left,
    Object? right,
  ) {
    final request = <String, dynamic>{
      'op': 'evalObsExpressionOperationV1',
      'operation': node.value.codeUnits,
      'operator': node.options['operator']?.codeUnits,
      'left': _operandWire(left),
      'right': _operandWire(right),
    };
    Object? evaluate() {
      try {
        final result = NativeObsAutomationPolicy.programRequest(request);
        if (result == null || !result.containsKey('value')) {
          throw StateError(
            'Rust OBS expression operation capability unavailable',
          );
        }
        return result['value'];
      } catch (error) {
        onScalarConditionError?.call(error.toString());
        return null;
      }
    }

    var result = evaluate();
    final random = randomForTest ?? _random;
    if (result case {'drawIntBelow': final int bound}) {
      // VM RNG only, keeping its integer limit/error unchanged.
      request['drawInt'] = random.nextInt(bound);
      result = evaluate();
    } else if (result case {'drawUnit': true}) {
      request['drawUnit'] = random.nextDouble().toString();
      result = evaluate();
    }
    if (result case {'error': final String error})
      throw UnsupportedError(error);
    if (result case {'double': final String value}) return double.parse(value);
    if (result case {'text': final List value}) {
      return String.fromCharCodes(value.cast<int>());
    }
    return result;
  }

  Object? _evaluateArithmetic(String operator, double? left, double? right) {
    if (left == null || right == null) return null;
    return switch (operator) {
      'add' => left + right,
      'subtract' => left - right,
      'multiply' => left * right,
      'divide' => right == 0 ? null : left / right,
      _ => null,
    };
  }

  Object? _randomBetween(double? first, double? second) {
    if (first == null || second == null) return null;
    final lower = math.min(first, second);
    final upper = math.max(first, second);
    if (lower == upper) return lower;
    if (lower == lower.roundToDouble() && upper == upper.roundToDouble()) {
      return lower.toInt() +
          (randomForTest ?? _random).nextInt(upper.toInt() - lower.toInt() + 1);
    }
    return lower + (randomForTest ?? _random).nextDouble() * (upper - lower);
  }

  Object? _evaluateMath(String operator, double? value) {
    if (value == null) return null;
    return switch (operator) {
      'abs' => value.abs(),
      'floor' => value.floor(),
      'ceil' => value.ceil(),
      'sqrt' => value < 0 ? null : math.sqrt(value),
      'sin' => math.sin(value * math.pi / 180),
      'cos' => math.cos(value * math.pi / 180),
      'tan' => math.tan(value * math.pi / 180),
      'ln' => value <= 0 ? null : math.log(value),
      'log10' => value <= 0 ? null : math.log(value) / math.ln10,
      'pow10' => math.pow(10, value),
      _ => null,
    };
  }

  Object? _evaluateBoolean(String operator, bool? left, bool? right) {
    if (left == null || right == null) return null;
    return switch (operator) {
      'and' => left && right,
      'or' => left || right,
      _ => null,
    };
  }

  bool? _negate(bool? value) => value == null ? null : !value;

  double? _dynamicNumber(Object? value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString().trim() ?? '');
  }

  bool? _dynamicBool(Object? value) {
    if (value is bool) return value;
    final normalized = value?.toString().trim().toLowerCase();
    if (normalized == 'true') return true;
    if (normalized == 'false') return false;
    return null;
  }

  bool _matchesInput(ObsAutomationBlock block, ObsAutomationInputEvent event) {
    if (useRustStationConditions &&
        (block.type == ObsAutomationBlockType.stationChange ||
            block.type == ObsAutomationBlockType.networkDetection)) {
      return _rustStationCondition(
        block.type,
        event,
        block.parameters['network'],
        '',
      );
    }
    switch (block.type) {
      case ObsAutomationBlockType.unifiedEvent:
        return event.kind == ObsAutomationInputKind.unifiedEvent;
      case ObsAutomationBlockType.networkDetection:
        return event.kind == ObsAutomationInputKind.networkDetection &&
            _matchesNetwork(block.parameters['network'], event.network);
      case ObsAutomationBlockType.stationChange:
        return event.kind == ObsAutomationInputKind.stationChange &&
            _matchesNetwork(block.parameters['network'], event.network);
      default:
        return false;
    }
  }

  bool _matchesCondition(
    ObsAutomationBlock block,
    ObsAutomationInputEvent event,
    ObsAutomationEvaluationContext context,
  ) {
    final operator = block.parameters['operator'] ?? 'equals';
    final expected = block.parameters['value'] ?? '';
    if (useRustStationConditions) {
      switch (block.type) {
        case ObsAutomationBlockType.unifiedPhase:
        case ObsAutomationBlockType.networkPhase:
        case ObsAutomationBlockType.stationPhase:
        case ObsAutomationBlockType.networkMaxIntensity:
        case ObsAutomationBlockType.stationId:
        case ObsAutomationBlockType.stationName:
        case ObsAutomationBlockType.currentStationIntensity:
        case ObsAutomationBlockType.previousStationIntensity:
        case ObsAutomationBlockType.estimatedIntensity:
        case ObsAutomationBlockType.reportNumber:
          return _rustStationCondition(block.type, event, expected, operator);
        default:
          break;
      }
    }
    if (useRustClassification) {
      switch (block.type) {
        case ObsAutomationBlockType.eewAgency:
        case ObsAutomationBlockType.informationAgency:
        case ObsAutomationBlockType.informationReviewType:
        case ObsAutomationBlockType.eventType:
          return _rustClassificationCondition(
            block.type,
            event,
            expected,
            operator,
          );
        default:
          break;
      }
    }
    if (useRustScalarConditions) {
      switch (block.type) {
        case ObsAutomationBlockType.isEew:
        case ObsAutomationBlockType.isInformation:
          return _rustScalarCondition(
            block.type,
            event.unifiedEvent?.isEew,
            expected,
            operator,
          );
        case ObsAutomationBlockType.isFinal:
          return _rustScalarCondition(
            block.type,
            event.unifiedEvent?.isFinal,
            expected,
            operator,
          );
        case ObsAutomationBlockType.magnitude:
          return _rustScalarCondition(
            block.type,
            event.unifiedEvent?.magnitude,
            expected,
            operator,
          );
        case ObsAutomationBlockType.detectedStationCount:
          return _rustScalarCondition(
            block.type,
            event.detectedStationCount?.toDouble(),
            expected,
            operator,
          );
        default:
          break;
      }
    }
    switch (block.type) {
      case ObsAutomationBlockType.unifiedPhase:
        return _compareText(event.unifiedPhase?.name, expected, operator);
      case ObsAutomationBlockType.networkPhase:
        return _compareText(event.networkPhase?.name, expected, operator);
      case ObsAutomationBlockType.stationPhase:
        return _compareText(event.stationPhase?.name, expected, operator);
      case ObsAutomationBlockType.isEew:
        return event.unifiedEvent?.isEew == true;
      case ObsAutomationBlockType.isInformation:
        final unifiedEvent = event.unifiedEvent;
        return unifiedEvent != null && !unifiedEvent.isEew;
      case ObsAutomationBlockType.eewAgency:
        return _compareText(_eewAgency(event), expected, operator);
      case ObsAutomationBlockType.informationAgency:
        return _compareText(_informationAgency(event), expected, operator);
      case ObsAutomationBlockType.informationReviewType:
        return _compareText(_informationReviewType(event), expected, operator);
      case ObsAutomationBlockType.sameEarthquakeAsVariable:
        if (useRustSameEarthquake) {
          return _rustSameEarthquake(block, event, context);
        }
        final variableName = block.parameters['variable']?.trim() ?? '触发事件';
        return _sameEarthquake(
          event,
          context.eventVariables[variableName],
          maxSeconds: _positiveDouble(
            block.parameters['maxSeconds'],
            fallback: 300,
          ),
          maxDistanceKm: _positiveDouble(
            block.parameters['maxDistanceKm'],
            fallback: 300,
          ),
        );
      case ObsAutomationBlockType.inputFieldMatchesVariable:
        final variableName = block.parameters['variable']?.trim() ?? '';
        if (variableName.isEmpty ||
            !context.valueVariables.containsKey(variableName)) {
          return false;
        }
        return _compareDynamic(
          readInputField(event, block.parameters['field']),
          context.valueVariables[variableName],
          operator,
        );
      case ObsAutomationBlockType.inputFieldCondition:
        return _compareDynamic(
          readInputField(event, block.parameters['field']),
          _resolveVariableReferences(expected, context),
          operator,
        );
      case ObsAutomationBlockType.compareValues:
        return _compareDynamic(
          resolveValueReference(
            event,
            kind: block.parameters['leftKind'] ?? 'inputField',
            value: block.parameters['leftValue'] ?? 'eventType',
            context: context,
          ),
          resolveValueReference(
            event,
            kind: block.parameters['rightKind'] ?? 'literal',
            value: block.parameters['rightValue'] ?? '',
            context: context,
          ),
          operator,
        );
      case ObsAutomationBlockType.valueVariableCondition:
        final variableName = block.parameters['variable']?.trim() ?? '';
        if (variableName.isEmpty ||
            !context.valueVariables.containsKey(variableName)) {
          return false;
        }
        return _compareDynamic(
          context.valueVariables[variableName],
          _resolveVariableReferences(expected, context),
          operator,
        );
      case ObsAutomationBlockType.eventType:
        return _compareText(_eventType(event), expected, operator);
      case ObsAutomationBlockType.source:
        if (useRustSourceSelector) {
          var malformedAlias = false;
          try {
            final result = NativeObsAutomationPolicy.programRequest({
              'op': 'sourceSelectorV1',
              'source': event.unifiedEvent?.source.codeUnits,
              'expected': expected.codeUnits,
              'operator': operator.codeUnits,
              'isJmaLpgm': event.unifiedEvent?.isJmaLpgm == true,
            });
            if (result?['matches'] case final bool value) return value;
            malformedAlias = result?['malformedLegacyAlias'] == true;
            if (!malformedAlias)
              throw StateError(
                'Rust OBS source selector capability unavailable',
              );
          } catch (error) {
            onScalarConditionError?.call(error.toString());
            return false;
          }
        }
        if (expected.trim().toLowerCase() == 'jmalpgm') {
          return NativeObsAutomationPolicy.sourceMatches(
            event.unifiedEvent?.source,
            expected,
            operator,
            isJmaLpgm: event.unifiedEvent?.isJmaLpgm == true,
          );
        }
        return _compareText(event.unifiedEvent?.source, expected, operator);
      case ObsAutomationBlockType.magnitude:
        final magnitude = event.unifiedEvent?.magnitude;
        return _compareNumber(
          magnitude != null && magnitude >= 0 ? magnitude : null,
          expected,
          operator,
        );
      case ObsAutomationBlockType.estimatedIntensity:
        return _compareNumber(_unifiedIntensity(event), expected, operator);
      case ObsAutomationBlockType.reportNumber:
        return _compareNumber(_reportNumber(event), expected, operator);
      case ObsAutomationBlockType.isFinal:
        final value = event.unifiedEvent?.isFinal;
        if (value == null) return false;
        return value == (expected == 'true');
      case ObsAutomationBlockType.networkMaxIntensity:
        return _compareNumber(
          _broadShindoIndex(event.maxIntensity),
          expected,
          operator,
        );
      case ObsAutomationBlockType.detectedStationCount:
        return _compareNumber(
          event.detectedStationCount?.toDouble(),
          expected,
          operator,
        );
      case ObsAutomationBlockType.stationId:
        return _compareText(event.stationId, expected, operator);
      case ObsAutomationBlockType.stationName:
        return _compareText(event.stationName, expected, operator);
      case ObsAutomationBlockType.currentStationIntensity:
        return _compareNumber(
          _stationShindoIndex(event.network, event.intensityLevel),
          expected,
          operator,
        );
      case ObsAutomationBlockType.previousStationIntensity:
        return _compareNumber(
          _stationShindoIndex(event.network, event.previousIntensityLevel),
          expected,
          operator,
        );
      default:
        return false;
    }
  }

  bool _rustStationCondition(
    ObsAutomationBlockType type,
    ObsAutomationInputEvent input,
    String? expected,
    String operator,
  ) {
    final event = input.unifiedEvent;
    try {
      final result = NativeObsAutomationPolicy.programRequest({
        'op': 'evaluateObsStationConditionV1',
        'kind': type.name,
        'expected': expected?.codeUnits,
        'operator': operator.codeUnits,
        'input': {
          'kind': input.kind.name,
          'network': input.network?.codeUnits,
          'unifiedPhase': input.unifiedPhase?.name,
          'networkPhase': input.networkPhase?.name,
          'stationPhase': input.stationPhase?.name,
          'stationId': input.stationId?.codeUnits,
          'stationName': input.stationName?.codeUnits,
          'networkMaxIntensity': input.maxIntensity,
          'currentStationLevel': input.intensityLevel,
          'previousStationLevel': input.previousIntensityLevel,
          'maxIntensity': event?.maxIntensity.codeUnits,
          'useShindo': event?.useShindo,
          'rawReportNumber': event?.rawEvent?.reportNumber,
          'reportText': event?.reportNumText.codeUnits,
        },
      });
      if (result?['matches'] case final bool value) return value;
      throw StateError('Rust OBS station condition capability unavailable');
    } catch (error) {
      onScalarConditionError?.call(error.toString());
      return false;
    }
  }

  bool _rustClassificationCondition(
    ObsAutomationBlockType type,
    ObsAutomationInputEvent input,
    String expected,
    String operator,
  ) {
    final event = input.unifiedEvent;
    try {
      final result = NativeObsAutomationPolicy.programRequest({
        'op': 'evaluateObsClassificationV1',
        'kind': type.name,
        'expected': expected.codeUnits,
        'operator': operator.codeUnits,
        'tsunamiReceipt': input.tsunamiEvent != null,
        'event': event == null
            ? null
            : {
                'source': event.source.codeUnits,
                'isEew': event.isEew,
                'ashfall': event.volcanoEvent?.hasAshfallForecast,
                'rawSource': event.rawEvent?.source.name,
                'rawTsunami': event.rawEvent?.isTsunamiWarning,
                'reviewType': event.rawEvent?.reviewType?.codeUnits,
                'infoTypeName': event.rawEvent?.infoTypeName?.codeUnits,
                'reportText': event.reportNumText.codeUnits,
                'title': event.titleText.codeUnits,
              },
      });
      if (result?['matches'] case final bool value) return value;
      throw StateError('Rust OBS event classification unavailable');
    } catch (error) {
      onScalarConditionError?.call(error.toString());
      return false;
    }
  }

  bool _matchesNetwork(String? expected, String? actual) {
    if (actual == null) return false;
    final normalized = expected?.trim().toLowerCase() ?? 'any';
    return normalized == 'any' || normalized == actual.trim().toLowerCase();
  }

  String? _eventType(ObsAutomationInputEvent input) {
    if (input.tsunamiEvent != null) return 'tsunami';
    final event = input.unifiedEvent;
    if (event == null) return null;
    if (event.isEew) return 'eew';
    final volcano = event.volcanoEvent;
    if (volcano != null) {
      return volcano.hasAshfallForecast ? 'ashfall' : 'volcano';
    }
    final raw = event.rawEvent;
    if (raw?.isTsunamiWarning == true) return 'tsunami';
    if (raw != null && _cmtSources.contains(raw.source)) return 'cmt';
    return 'earthquake';
  }

  String? _eewAgency(ObsAutomationInputEvent input) {
    final event = input.unifiedEvent;
    if (event == null || !event.isEew) return null;
    return switch (event.source.trim()) {
      'jmaEew' => 'jma',
      'cwaEew' => 'cwa',
      'ceaEew' => 'cea',
      'scEew' => 'sichuan',
      'fjEew' => 'fujian',
      'cqEew' => 'chongqing',
      'iclEew' => 'icl',
      'kmaEew' => 'kma',
      'sa' => 'shakeAlert',
      'sasmex' => 'sasmex',
      'globalQuakeEew' || 'gqEew' => 'globalQuake',
      _ => null,
    };
  }

  String? _informationAgency(ObsAutomationInputEvent input) {
    final event = input.unifiedEvent;
    if (event == null || event.isEew) return null;
    return switch (event.source.trim()) {
      'jmaEqlist' || 'p2pJmaEqlist' => 'jma',
      'cwaEqlist' => 'cwa',
      'cencEqlist' => 'cenc',
      'kmaEqlist' => 'kma',
      'usgsEqlist' => 'usgs',
      'fssnEqlist' => 'fssn',
      'hko' => 'hko',
      'emsc' => 'emsc',
      'bcsf' => 'bcsf',
      'gfz' => 'gfz',
      'usp' => 'usp',
      'geonet' || 'whews_geonet' => 'geonet',
      'whews_bmkg' => 'bmkg',
      'whews_tmd' => 'tmd',
      'whews_ingv' => 'ingv',
      'whews_nrcan' => 'nrcan',
      'whews_mmd' => 'mmd',
      'whews_phivolcs' => 'phivolcs',
      'whews_sgc' => 'sgc',
      'whews_ga' => 'ga',
      'whews_cenais' => 'cenais',
      'whews_gsras' => 'gsras',
      'whews_bgs' => 'bgs',
      'whews_ipma' => 'ipma',
      'whews_ssn' => 'ssn',
      'whews_afad' => 'afad',
      'whews_sed' => 'sed',
      'whews_noa' => 'noa',
      'whews_scsn' => 'scsn',
      'whews_iag' => 'iag',
      'whews_igp' => 'igp',
      'whews_nepal' => 'nepal',
      'ipgp' ||
      'infp' ||
      'isc' ||
      'knmi' ||
      'ncedc' ||
      'lmu' ||
      'koeri' ||
      'csn' ||
      'igepn' ||
      'earlyEst' => event.source.trim(),
      'ningxia' => 'ningxia',
      'guangxi' => 'guangxi',
      'shanxi' => 'shanxi',
      'beijing' => 'beijing',
      'yunnan' => 'yunnan',
      _ => null,
    };
  }

  String? _informationReviewType(ObsAutomationInputEvent input) {
    final event = input.unifiedEvent;
    if (event == null || event.isEew) return null;
    final raw = [
      event.rawEvent?.reviewType,
      event.rawEvent?.infoTypeName,
      event.reportNumText,
      event.titleText,
    ].whereType<String>().join(' ').toLowerCase();
    if (raw.contains('reviewed') || raw.contains('正式')) return 'reviewed';
    if (raw.contains('automatic') || raw.contains('自动')) return 'automatic';
    return null;
  }

  bool _rustSameEarthquake(
    ObsAutomationBlock block,
    ObsAutomationInputEvent current,
    ObsAutomationEvaluationContext context,
  ) {
    const op = 'evaluateObsSameEarthquakeV1';
    Map<String, dynamic>? request(Map<String, dynamic> fields) {
      try {
        final response = NativeObsAutomationPolicy.programRequest({
          'op': op,
          ...fields,
        });
        if (response != null) return response;
        throw StateError('Rust OBS same-earthquake capability unavailable');
      } catch (error) {
        onScalarConditionError?.call(error.toString());
        return null;
      }
    }

    Map<String, Object?>? wire(UnifiedQuakeData? event) {
      final t = event?.originTime;
      if (t == null) return null;
      return {
        'wall': [
          t.year,
          t.month,
          t.day,
          t.hour,
          t.minute,
          t.second,
          t.millisecond,
          t.microsecond,
        ],
        'zoneHours': event!.timeZone,
        'latitude': event.lat?.toString(),
        'longitude': event.lng?.toString(),
      };
    }

    final variable = request({
      'variable': block.parameters['variable']?.codeUnits,
    });
    if (variable?['variable'] case final List units) {
      final saved =
          context.eventVariables[String.fromCharCodes(units.cast<int>())];
      if (current.unifiedEvent == null || saved?.unifiedEvent == null)
        return false;
      final result = request({
        'left': wire(current.unifiedEvent),
        'right': wire(saved?.unifiedEvent),
        'maxSeconds': block.parameters['maxSeconds']?.codeUnits,
        'maxDistanceKm': block.parameters['maxDistanceKm']?.codeUnits,
      });
      if (result?['matches'] case final bool matches) return matches;
      if (result?['invalidUtcUs'] case final int invalid) {
        DateTime.fromMicrosecondsSinceEpoch(invalid, isUtc: true);
      }
      if (result == null) return false;
    } else if (variable == null) {
      return false;
    }
    onScalarConditionError?.call('Rust OBS same-earthquake invalid response');
    return false;
  }

  bool _sameEarthquake(
    ObsAutomationInputEvent current,
    ObsAutomationInputEvent? saved, {
    required double maxSeconds,
    required double maxDistanceKm,
  }) {
    final left = current.unifiedEvent;
    final right = saved?.unifiedEvent;
    if (left == null || right == null) return false;
    final leftTime = left.originTime;
    final rightTime = right.originTime;
    final leftLat = left.lat;
    final leftLng = left.lng;
    final rightLat = right.lat;
    final rightLng = right.lng;
    if (leftTime == null ||
        rightTime == null ||
        !_validCoordinate(leftLat, leftLng) ||
        !_validCoordinate(rightLat, rightLng)) {
      return false;
    }
    final seconds =
        QuakeTime.unifiedInstantUtc(left, value: leftTime)
            .difference(QuakeTime.unifiedInstantUtc(right, value: rightTime))
            .inMilliseconds
            .abs() /
        1000;
    if (seconds > maxSeconds) return false;
    return _haversineKm(leftLat!, leftLng!, rightLat!, rightLng!) <=
        maxDistanceKm;
  }

  bool _validCoordinate(double? lat, double? lng) {
    if (lat == null || lng == null || !lat.isFinite || !lng.isFinite) {
      return false;
    }
    if (lat < -90 || lat > 90 || lng < -180 || lng > 180) return false;
    return lat != 0 || lng != 0;
  }

  double _haversineKm(double lat1, double lng1, double lat2, double lng2) {
    const earthRadiusKm = 6371.0088;
    final latDelta = _radians(lat2 - lat1);
    final lngDelta = _radians(lng2 - lng1);
    final a =
        math.sin(latDelta / 2) * math.sin(latDelta / 2) +
        math.cos(_radians(lat1)) *
            math.cos(_radians(lat2)) *
            math.sin(lngDelta / 2) *
            math.sin(lngDelta / 2);
    return 2 * earthRadiusKm * math.asin(math.sqrt(a.clamp(0, 1)));
  }

  double _radians(double degrees) => degrees * math.pi / 180;

  double _positiveDouble(String? raw, {required double fallback}) {
    final value = double.tryParse(raw ?? '');
    return value != null && value.isFinite && value > 0 ? value : fallback;
  }

  double? _unifiedIntensity(ObsAutomationInputEvent input) {
    final event = input.unifiedEvent;
    if (event == null) return null;
    final raw = event.maxIntensity.trim();
    if (raw.isEmpty || raw == '-' || raw == '--') return null;
    if (!event.useShindo) return double.tryParse(raw);
    return _shindoLabelIndex(raw)?.toDouble();
  }

  double? _reportNumber(ObsAutomationInputEvent input) {
    final event = input.unifiedEvent;
    if (event == null) return null;
    final rawNumber = event.rawEvent?.reportNumber;
    if (rawNumber != null) return rawNumber.toDouble();
    final match = RegExp(r'\d+').firstMatch(event.reportNumText);
    return double.tryParse(match?.group(0) ?? '');
  }

  double? _broadShindoIndex(int? value) {
    if (value == null || value < 0) return null;
    return switch (value) {
      <= 4 => value.toDouble(),
      5 => 5,
      6 => 7,
      _ => 9,
    };
  }

  double? _stationShindoIndex(String? network, int? value) {
    if (value == null || value < 0) return null;
    final normalizedNetwork = network?.trim().toLowerCase();
    if (normalizedNetwork == 'kma' ||
        normalizedNetwork == 'fdsn' ||
        normalizedNetwork == 'seisjs') {
      return _broadShindoIndex(value);
    }
    return value.clamp(0, 9).toDouble();
  }

  int? _shindoLabelIndex(String value) {
    final normalized = value
        .trim()
        .replaceAll('强', '強')
        .replaceAll('強', '+')
        .replaceAll('弱', '-')
        .replaceAll('−', '-')
        .replaceAll('＋', '+')
        .replaceAll('震度', '')
        .replaceAll('級', '');
    return switch (normalized) {
      '0' => 0,
      '1' => 1,
      '2' => 2,
      '3' => 3,
      '4' => 4,
      '5' || '5-' => 5,
      '5+' => 6,
      '6' || '6-' => 7,
      '6+' => 8,
      '7' => 9,
      _ => null,
    };
  }

  bool _compareText(String? actual, String expected, String operator) {
    if (actual == null) return false;
    final left = actual.trim().toLowerCase();
    final right = expected.trim().toLowerCase();
    return switch (operator) {
      'equals' => left == right,
      'notEquals' => left != right,
      'contains' => left.contains(right),
      'notContains' => !left.contains(right),
      _ => false,
    };
  }

  bool _compareNumber(double? actual, String expected, String operator) {
    final right = double.tryParse(expected);
    if (actual == null || right == null || !actual.isFinite) return false;
    return switch (operator) {
      'equals' => actual == right,
      'notEquals' => actual != right,
      'greaterThan' => actual > right,
      'greaterThanOrEqual' => actual >= right,
      'lessThan' => actual < right,
      'lessThanOrEqual' => actual <= right,
      _ => false,
    };
  }

  bool _compareDynamic(Object? actual, Object? expected, String operator) =>
      _tryCompareDynamic(actual, expected, operator) ?? false;

  bool? _tryCompareDynamic(Object? actual, Object? expected, String operator) {
    if (!useRustDynamicComparison) {
      return _compareDynamicDart(actual, expected, operator);
    }
    try {
      final result = NativeObsAutomationPolicy.programRequest({
        'op': 'compareDynamicValuesV1',
        'left': _operandWire(actual),
        'right': _operandWire(expected),
        'operator': operator.codeUnits,
      });
      if (result?['matches'] case final bool matches) return matches;
      throw StateError('Rust OBS dynamic comparison capability unavailable');
    } catch (error) {
      onScalarConditionError?.call(error.toString());
      // Conditions do not match. Expression comparisons have no value rather
      // than substituting a synthetic boolean for an unavailable evaluator.
      return null;
    }
  }

  bool _compareDynamicDart(Object? actual, Object? expected, String operator) {
    if (actual == null || expected == null) return false;
    final leftNumber = actual is num
        ? actual.toDouble()
        : double.tryParse(actual.toString());
    final rightNumber = expected is num
        ? expected.toDouble()
        : double.tryParse(expected.toString());
    if (leftNumber != null && rightNumber != null) {
      return switch (operator) {
        'equals' => leftNumber == rightNumber,
        'notEquals' => leftNumber != rightNumber,
        'greaterThan' => leftNumber > rightNumber,
        'greaterThanOrEqual' => leftNumber >= rightNumber,
        'lessThan' => leftNumber < rightNumber,
        'lessThanOrEqual' => leftNumber <= rightNumber,
        _ => false,
      };
    }
    if (actual is bool && expected is bool) {
      return switch (operator) {
        'equals' => actual == expected,
        'notEquals' => actual != expected,
        _ => false,
      };
    }
    return _compareText(actual.toString(), expected.toString(), operator);
  }

  Object? _resolveVariableReferences(
    String raw,
    ObsAutomationEvaluationContext context,
  ) {
    if (useRustTemplates) {
      return _rustValueReference(raw, context, mode: 'literal');
    }
    final exact = RegExp(r'^\{\{([^{}]+)\}\}$').firstMatch(raw.trim());
    if (exact != null) {
      return context.valueVariables[exact.group(1)?.trim() ?? ''];
    }
    return raw.replaceAllMapped(RegExp(r'\{\{([^{}]+)\}\}'), (match) {
      final name = match.group(1)?.trim() ?? '';
      return context.valueVariables[name]?.toString() ?? match.group(0)!;
    });
  }

  String resolveActionTemplate(
    ObsAutomationInputEvent event,
    String raw,
    ObsAutomationEvaluationContext context,
  ) {
    if (useRustTemplates) {
      return _rustValueReference(raw, context, mode: 'action', event: event)
          as String;
    }
    return raw.replaceAllMapped(RegExp(r'\{\{([^{}]+)\}\}'), (match) {
      final name = match.group(1)?.trim() ?? '';
      final replacement = context.valueVariables.containsKey(name)
          ? context.valueVariables[name]
          : readInputField(event, name);
      return replacement?.toString() ?? match.group(0)!;
    });
  }

  Object? _rustValueReference(
    String raw,
    ObsAutomationEvaluationContext context, {
    required String mode,
    ObsAutomationInputEvent? event,
  }) {
    // An ordinary string with no opening token has no reference semantics.
    if (mode != 'variable' && !raw.contains('{{')) return raw;
    final entries = context.valueVariables.entries.toList(growable: false);
    try {
      final source = raw.codeUnits;
      final plan = NativeObsAutomationPolicy.programRequest({
        'op': 'planObsReferencesV1',
        'source': source,
        'mode': mode,
        'names': [for (final entry in entries) entry.key.codeUnits],
      });
      if (plan?['kind'] == 'value') {
        return switch (plan!['index']) {
          final int index => entries[index].value,
          _ => null,
        };
      }
      if (plan?['slots'] case final List slots) {
        final values = <List<int>?>[
          for (final slot in slots)
            switch (slot) {
              {'index': final int index} =>
                entries[index].value?.toString().codeUnits,
              {'field': final List units} => readInputField(
                event!,
                String.fromCharCodes(units.cast<int>()),
              )?.toString().codeUnits,
              _ => null,
            },
        ];
        final rendered = NativeObsAutomationPolicy.programRequest({
          'op': 'renderObsReferencesV1',
          'source': source,
          'values': values,
        });
        if (rendered?['text'] case final List units) {
          return String.fromCharCodes(units.cast<int>());
        }
      }
      throw StateError('Rust OBS template capability unavailable');
    } catch (error) {
      onScalarConditionError?.call(error.toString());
      if (mode == 'action') rethrow;
      return null;
    }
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

  bool _isAction(ObsAutomationBlockType type) => const {
    ObsAutomationBlockType.wait,
    ObsAutomationBlockType.waitForUnifiedEvent,
    ObsAutomationBlockType.waitForInput,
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
    ObsAutomationBlockType.startReplayBuffer,
    ObsAutomationBlockType.stopReplayBuffer,
    ObsAutomationBlockType.saveReplayBuffer,
  }.contains(type);

  static const _cmtSources = <QuakeSourceType>{
    QuakeSourceType.fssnCmt,
    QuakeSourceType.cencCmt,
    QuakeSourceType.usgsCmt,
    QuakeSourceType.jmaCmt,
    QuakeSourceType.fnetCmt,
    QuakeSourceType.hinetAquaCmt,
  };
}
