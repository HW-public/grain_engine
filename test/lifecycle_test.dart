import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/src/exceptions.dart';
import 'package:grain_engine/src/lifecycle.dart';

void main() {
  group('PluginCircuitBreaker', () {
    test('opens after 3 consecutive SandboxError traps', () {
      final breaker = PluginCircuitBreaker(pluginName: 'p');

      breaker.recordTrap();
      expect(breaker.isOpen, isFalse);
      expect(breaker.consecutiveTraps, 1);

      breaker.recordTrap();
      expect(breaker.isOpen, isFalse);
      expect(breaker.consecutiveTraps, 2);

      breaker.recordTrap();
      expect(breaker.isOpen, isTrue);
      expect(breaker.consecutiveTraps, 3);
    });

    test('ensureCanCall throws CircuitOpenError once open', () {
      final breaker = PluginCircuitBreaker(pluginName: 'p')
        ..recordTrap()
        ..recordTrap()
        ..recordTrap();

      expect(breaker.isOpen, isTrue);
      expect(
        breaker.ensureCanCall,
        throwsA(
          isA<CircuitOpenError>()
              .having((e) => e.pluginName, 'pluginName', 'p')
              .having((e) => e.consecutiveTraps, 'consecutiveTraps', 3)
              .having((e) => e.code, 'code', CircuitOpenError.codeName),
        ),
      );
    });

    test('recordSuccess resets trap count and closes the breaker', () {
      final breaker = PluginCircuitBreaker(pluginName: 'p')
        ..recordTrap()
        ..recordTrap()
        ..recordTrap();
      expect(breaker.isOpen, isTrue);

      breaker.recordSuccess();
      expect(breaker.isOpen, isFalse);
      expect(breaker.consecutiveTraps, 0);
      expect(breaker.ensureCanCall, returnsNormally);
    });

    test('isTrap only counts SandboxError', () {
      expect(PluginCircuitBreaker.isTrap(SandboxError('p', 'trap')), isTrue);
      expect(PluginCircuitBreaker.isTrap(AbiError('p', 'abi')), isFalse);
      expect(
        PluginCircuitBreaker.isTrap(PluginLogicError('p', 'logic')),
        isFalse,
      );
      expect(PluginCircuitBreaker.isTrap(StateError('other')), isFalse);
    });

    test('call() counts traps and success via wrapper', () {
      final breaker = PluginCircuitBreaker(pluginName: 'p');

      void trapped() =>
          breaker.call(() => throw SandboxError('p', 'guest trap'));
      void business() =>
          breaker.call(() => throw PluginLogicError('p', 'business'));
      String ok() => breaker.call(() => 'ok');

      // 业务错误不计数也不清零。
      expect(business, throwsA(isA<PluginLogicError>()));
      expect(breaker.consecutiveTraps, 0);

      expect(trapped, throwsA(isA<SandboxError>()));
      expect(trapped, throwsA(isA<SandboxError>()));
      expect(breaker.isOpen, isFalse);
      expect(trapped, throwsA(isA<SandboxError>()));
      expect(breaker.isOpen, isTrue);
      expect(breaker.ensureCanCall, throwsA(isA<CircuitOpenError>()));

      // 成功可以「治愈」已熔断的插件。
      breaker.recordSuccess();
      expect(ok(), 'ok');
      expect(breaker.consecutiveTraps, 0);
      expect(breaker.isOpen, isFalse);
    });

    test('call() refuses when already open', () {
      final breaker = PluginCircuitBreaker(pluginName: 'p')
        ..recordTrap()
        ..recordTrap()
        ..recordTrap();

      expect(
        () => breaker.call(() => 'never'),
        throwsA(isA<CircuitOpenError>()),
      );
    });

    test('maxConsecutiveTraps threshold configurable', () {
      final breaker = PluginCircuitBreaker(
        pluginName: 'p',
        maxConsecutiveTraps: 2,
      )..recordTrap();
      expect(breaker.isOpen, isFalse);
      breaker.recordTrap();
      expect(breaker.isOpen, isTrue);
    });
  });

  group('PluginCircuitBreakerRegistry', () {
    test('breakers are isolated per plugin name', () {
      final registry = PluginCircuitBreakerRegistry(maxConsecutiveTraps: 2);
      final a = registry.breakerFor('a')..recordTrap();
      final b = registry.breakerFor('b')
        ..recordTrap()
        ..recordTrap();

      expect(identical(registry.breakerFor('a'), a), isTrue);
      expect(identical(registry.breakerFor('b'), b), isTrue);
      expect(a.consecutiveTraps, 1);
      expect(b.consecutiveTraps, 2);
      expect(a.isOpen, isFalse);
      expect(b.isOpen, isTrue);
      expect(registry.length, 2);
      expect(registry.names, containsAll(<String>['a', 'b']));
    });

    test('breakerFor creates with registry default threshold', () {
      final registry = PluginCircuitBreakerRegistry(maxConsecutiveTraps: 1);
      final breaker = registry.breakerFor('p')..recordTrap();
      expect(breaker.isOpen, isTrue);
    });

    test('breakerOf returns null for unknown names', () {
      final registry = PluginCircuitBreakerRegistry();
      expect(registry.breakerOf('nope'), isNull);
      expect(registry.breakerFor('x'), isNotNull);
      expect(registry.breakerOf('x'), isNotNull);
    });

    test('remove drops breaker state and reports existence', () {
      final registry = PluginCircuitBreakerRegistry();
      expect(registry.remove('a'), isFalse);

      final breaker = registry.breakerFor('a')..recordTrap();
      expect(registry.remove('a'), isTrue);
      expect(registry.length, 0);
      expect(registry.breakerOf('a'), isNull);
      // 移除后再次取是全新熔断器：旧状态不残留。
      expect(registry.breakerFor('a').consecutiveTraps, 0);
      expect(registry.breakerFor('a').isOpen, isFalse);
      expect(identical(registry.breakerFor('a'), breaker), isFalse);
    });
  });
}
