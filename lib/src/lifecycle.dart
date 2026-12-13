// 插件生命周期策略：失效熔断（v1 阶段 4.3）与宿主结果表回收（阶段 0.3）。
//
// 本文件只放纯逻辑，不依赖 wasm/native，可脱离实例单测（AC12/AC13）。
// `host_runtime.dart` 持有实例并调用这里的状态机；两侧不互相反向依赖。

import 'exceptions.dart';

/// 熔断打开后再次调用插件抛出的错误。
///
/// `code` 为 `circuit_open`：宿主侧错误，不属于 guest 错误信封的 5 个 ABI
/// 错误码（`docs/abi.md`），因此不会出现在 `last_error()` 信封里，只在宿主
/// 直接拒绝调用时抛出，便于调用方区分「插件已熔断」与「本次调用失败」。
class CircuitOpenError extends GrainException {
  CircuitOpenError(
    String pluginName, {
    required this.consecutiveTraps,
    super.detail,
  }) : super(
         pluginName,
         codeName,
         'circuit open after $consecutiveTraps consecutive traps',
       );

  /// 该错误的稳定错误码。
  static const String codeName = 'circuit_open';

  /// 熔断时的连续 trap 次数。
  final int consecutiveTraps;
}

/// 单插件连续 trap 熔断器（设计 §5 阶段 4.3 / AC13）。
///
/// 语义：
/// - 连续 [maxConsecutiveTraps]（默认 3）次 trap 后打开，[isOpen] 为 true；
/// - 打开后 [ensureCanCall] 抛 [CircuitOpenError]，但在冷却期 [cooldown]
///   （默认 60s）过后放行**一次**探测调用（半开）：成功即关闭并清零，失败
///   则继续打开并重置冷却计时；
/// - 任意一次成功（正常返回）清零并关闭；
/// - 非 trap 的普通异常（[GrainException] 中除 [SandboxError] 外的业务错误）
///   既不计数也不清零——它们说明插件还能应答，只是本次业务失败。
class PluginCircuitBreaker {
  PluginCircuitBreaker({
    this.pluginName = 'plugin',
    this.maxConsecutiveTraps = 3,
    this.cooldown = const Duration(seconds: 60),
    DateTime Function()? clock,
  }) : assert(maxConsecutiveTraps > 0),
       assert(cooldown > Duration.zero),
       _clock = clock ?? DateTime.now;

  /// 实例名，用于错误消息。
  final String pluginName;

  /// 触发熔断所需的连续 trap 次数。
  final int maxConsecutiveTraps;

  /// 熔断打开后到允许半开探测之间的冷却时长。
  final Duration cooldown;

  final DateTime Function() _clock;

  int _consecutiveTraps = 0;
  bool _open = false;
  DateTime? _openedAt;
  bool _probeInFlight = false;

  /// 当前连续 trap 次数（成功后清零）。
  int get consecutiveTraps => _consecutiveTraps;

  /// 是否已熔断：为 true 时调用方必须拒绝后续调用（半开探测除外）。
  bool get isOpen => _open;

  /// 是否有一次半开探测在途。
  bool get isProbing => _probeInFlight;

  /// 记录一次成功：清零计数并关闭熔断（成功的调用可以「治愈」插件）。
  void recordSuccess() => reset();

  /// 记录一次 trap（含 fuel 耗尽、epoch 超时、`unreachable` 等）。
  void recordTrap() {
    _consecutiveTraps++;
    if (_probeInFlight) {
      // 半开探测失败：保持打开并重置冷却计时。
      _probeInFlight = false;
      _open = true;
      _openedAt = _clock();
      return;
    }
    if (_consecutiveTraps >= maxConsecutiveTraps) {
      if (!_open) _openedAt = _clock();
      _open = true;
    }
  }

  /// 无条件复位（关闭熔断、清零计数与计时）。
  void reset() {
    _consecutiveTraps = 0;
    _open = false;
    _openedAt = null;
    _probeInFlight = false;
  }

  /// 熔断时抛 [CircuitOpenError]；调用方在任何 guest 调用前调用。
  ///
  /// 冷却期过后的第一次调用作为半开探测放行（同一时刻只允许一次）。
  void ensureCanCall() {
    if (!_open) return;
    final openedAt = _openedAt;
    final cooledDown =
        openedAt != null && _clock().difference(openedAt) >= cooldown;
    if (cooledDown && !_probeInFlight) {
      _probeInFlight = true;
      return;
    }
    throw CircuitOpenError(
      pluginName,
      consecutiveTraps: _consecutiveTraps,
      detail:
          'refusing call: plugin tripped '
          '$_consecutiveTraps times without a success',
    );
  }

  /// 记录一次「非 trap 的业务失败」（[GrainException] 中除 [SandboxError]
  /// 外的子类，如 HTTP 业务错误）：不计数、不清零，但若这次恰好是半开探测，
  /// 说明插件能应答——保持熔断打开并重置冷却计时，等下一轮探测。
  void recordNonTrap() {
    if (!_probeInFlight) return;
    _probeInFlight = false;
    _open = true;
    _openedAt = _clock();
  }

  /// 包装一次同步 guest 调用：先检查熔断，成功清零，trap 计数。
  ///
  /// 判定规则见 [isTrap]：只有 [SandboxError] 计为 trap。
  T call<T>(T Function() body) {
    ensureCanCall();
    try {
      final value = body();
      recordSuccess();
      return value;
    } catch (e) {
      if (isTrap(e)) {
        recordTrap();
      } else if (e is GrainException) {
        recordNonTrap();
      }
      rethrow;
    }
  }

  /// 该异常是否算一次 trap。
  ///
  /// `host_runtime._guard` 把 guest trap 统一包成 [SandboxError]；其余
  /// [GrainException]（业务错误、HTTP、权限、ABI 违例）不算。
  static bool isTrap(Object error) => error is SandboxError;
}

/// 按插件名管理熔断器，供多实例宿主共用（卸载插件时 [remove]）。
class PluginCircuitBreakerRegistry {
  PluginCircuitBreakerRegistry({this.maxConsecutiveTraps = 3})
    : assert(maxConsecutiveTraps > 0);

  /// 新建熔断器的默认阈值。
  final int maxConsecutiveTraps;

  final Map<String, PluginCircuitBreaker> _breakers = {};

  /// 已登记的插件名。
  Iterable<String> get names => _breakers.keys;

  int get length => _breakers.length;

  /// 取（必要时创建）[pluginName] 的熔断器。
  PluginCircuitBreaker breakerFor(String pluginName) => _breakers.putIfAbsent(
    pluginName,
    () => PluginCircuitBreaker(
      pluginName: pluginName,
      maxConsecutiveTraps: maxConsecutiveTraps,
    ),
  );

  /// 取已存在的熔断器（不存在返回 null，不创建）。
  PluginCircuitBreaker? breakerOf(String pluginName) => _breakers[pluginName];

  /// 卸载插件：移除该插件的熔断状态，返回是否确有状态。
  bool remove(String pluginName) => _breakers.remove(pluginName) != null;

  void clear() => _breakers.clear();
}

/// 宿主结果表条目：登记序号、登记时间与结果值。
///
/// 时间戳是阶段 0.3「按 handle 超时回收」的依据：guest 登记后不消费
/// （不调 `event_wait`）的条目会因 [createdAt] 过期被清扫，而不是让表
/// 永久打满（Critic M4）。
class HostResultEntry<T> {
  HostResultEntry({
    required this.handle,
    required this.createdAt,
    required this.value,
  });

  final int handle;
  final DateTime createdAt;
  final T value;
}

/// 宿主结果表（阶段 0.3 / AC12），纯 Dart、可注入时钟。
///
/// 与 `host_runtime._hostResults` 语义一致：handle 单调递增，guest 消费
/// （`event_wait` 成功投递）后移除。差别在于本表把「表满即永久拒绝」换成
/// 「先把过期且已落定的条目扫掉，再判定是否真的满」。
class HostResultTable<T> {
  HostResultTable({
    this.ttl = const Duration(seconds: 60),
    DateTime Function()? clock,
    bool Function(T value)? isSettled,
  }) : assert(ttl > Duration.zero),
       _clock = clock ?? DateTime.now,
       _isSettled = isSettled ?? _alwaysSettled;

  static bool _alwaysSettled(Object? value) => true;

  /// 条目存活上限：登记后达到该时长仍未消费的条目在下一次登记/清扫时回收。
  ///
  /// 默认 60s，与 0.3 的宿主接线取值一致。
  final Duration ttl;

  /// 条目是否已落定（宿主侧工作已完成）。未落定的条目即使过期也不回收：
  /// 清掉它会让 guest 收到 -2（unknown handle），而迟到的完成结果又无处投递。
  /// 宿主接 `_HostResult` 时传 `(r) => r.isCompleted`。
  final bool Function(T value) _isSettled;

  final DateTime Function() _clock;
  final Map<int, HostResultEntry<T>> _entries = {};

  int get length => _entries.length;

  bool get isEmpty => _entries.isEmpty;

  /// 当前所有未消费 handle（升序不保证）。
  Iterable<int> get handles => _entries.keys;

  bool contains(int handle) => _entries.containsKey(handle);

  /// 未消费条目的值；不存在返回 null。
  T? valueOf(int handle) => _entries[handle]?.value;

  /// 未消费条目的完整记录（含 [HostResultEntry.createdAt]）。
  HostResultEntry<T>? entryOf(int handle) => _entries[handle];

  /// 全部未消费条目（遍历用）。
  Iterable<HostResultEntry<T>> get entries => _entries.values;

  /// 全部未消费条目的值（pump 等待已登记 future 用）。
  Iterable<T> get values => _entries.values.map((e) => e.value);

  /// 现在是否还能登记新条目。
  ///
  /// 表未满 → true；表满但按 [ttl] 计算存在「已过期且已落定」的条目
  /// （清扫会腾出空间）→ true；否则 false。本方法**不修改**表。
  bool canRegister(DateTime now, int cap) {
    if (_entries.length < cap) return true;
    final cutoff = now.subtract(ttl);
    return _entries.values.any(_isReclaimable(cutoff));
  }

  /// 登记一个条目；[cap] 为 null 时不做上限检查（同步能力路径沿用旧语义），
  /// 否则表满且无可回收条目时返回 false（不覆盖已有 handle）。
  ///
  /// [now] 缺省用注入的时钟；先按 [ttl] 清扫过期条目再插入。
  bool register(int handle, T value, {int? cap, DateTime? now}) {
    final at = now ?? _clock();
    if (cap != null && !canRegister(at, cap)) return false;
    _sweepExpired(ttl, at);
    assert(!_entries.containsKey(handle), 'duplicate host handle $handle');
    _entries[handle] = HostResultEntry(
      handle: handle,
      createdAt: at,
      value: value,
    );
    return true;
  }

  /// guest 消费成功后移除条目；返回是否确有该条目。
  bool remove(int handle) => _entries.remove(handle) != null;

  /// 清扫「已过期且已落定」的条目，返回回收条数。
  ///
  /// [ttl] 缺省用表默认值；时间取自注入的时钟，单测可传自定义时钟。
  int sweepExpired([Duration? ttl]) => _sweepExpired(ttl ?? this.ttl, _clock());

  void clear() => _entries.clear();

  bool Function(HostResultEntry<T> entry) _isReclaimable(DateTime cutoff) =>
      (HostResultEntry<T> entry) =>
          !entry.createdAt.isAfter(cutoff) && _isSettled(entry.value);

  int _sweepExpired(Duration ttl, DateTime now) {
    final isReclaimable = _isReclaimable(now.subtract(ttl));
    final stale = <int>[
      for (final e in _entries.values)
        if (isReclaimable(e)) e.handle,
    ];
    for (final handle in stale) {
      _entries.remove(handle);
    }
    return stale.length;
  }
}
