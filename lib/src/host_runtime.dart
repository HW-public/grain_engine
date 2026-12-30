import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart'
    show submitHostResult, postEventResponse;
import 'package:grain_engine/src/grain_wasm/src/rust/types.dart'
    show
        HostCallEvent,
        WasmVal,
        WasmVal_i32,
        WasmVal_i64,
        WasmVal_f32,
        WasmVal_f64,
        WasmVal_v128,
        WasmVal_funcRef,
        WasmVal_externRef;

import 'capability/capability.dart';
import 'capability/policy.dart';
import 'capability/registry.dart';
import 'http/grain_http_client.dart';
import 'protocol/abi_version.dart';
import 'protocol/metadata.dart';
import 'wasm_binary.dart';
import 'doc_worker.dart';
import 'exceptions.dart';
import 'lifecycle.dart';
import 'native_bootstrap.dart';
import 'source_provider.dart';

/// ABI v0.2 — 权威文档为 `docs/abi.md`（v0 差异见文档「v0 → v0.1」节）。
///
/// 字符串 ABI：guest 分配「NUL 结尾」UTF-8 缓冲区，宿主读后按 strlen 解码；
/// 宿主写完也必须显式写 NUL（复用的 ABI 堆块不保证零填充）。
/// guest 侧 ABI 堆为 2MB 静态堆，块头自带长度，dealloc 忽略 len 参数。
///
/// Guest 导出：
/// - alloc(len: i32) -> i32 ptr；dealloc(ptr: i32, len: i32)
/// - metadata_json() -> i32 ptr（NUL 结尾；每次调用新分配，宿主读后
///   free_result(ptr)——guest 不缓存该指针）
/// - latest(page: i32) -> i32 guest handle（0x4000_0000 前缀，非 0；
///   0 = 立即失败，宿主调 last_error）
/// - search(kw_ptr: i32) -> i32 guest handle（kw 是宿主写入的 NUL 结尾
///   UTF-8 串，单参签名）
/// - detail(url_ptr: i32) -> i32 guest handle（可选导出；url 同上）
/// - watch(url_ptr: i32) -> i32 guest handle（可选导出；url 同上）
/// - take_result(handle) -> i32
///   （非 0 = NUL 结尾结果 JSON ptr，宿主读后经 free_result(ptr) 释放；
///   0 = 未完成或出错——宿主查 last_error() 区分，出错为终态会反复上报）
/// - free_result(ptr: i32)（按指针释放结果/错误/元数据缓冲；task 结果
///   同时移除 task；每个指针只调一次）
/// - last_error() -> i32 ptr（NUL 结尾错误信封
///   {"code":"plugin|http|abi|fuel|timeout","message","detail"?,"httpStatus"?}；
///   无错误返回 0；读后所有权归宿主，free_result 释放）
///
/// Host import（module "grain"），host handle 取值 (0, 0x4000_0000)：
/// - grain_log(level: i32, msg_ptr: i32, msg_len: i32)
///   （级别 0=debug 1=info 2=warn 3=error）
/// - grain_http_request(req_ptr: i32, req_len: i32) -> i32
///   （req JSON {"url","method","headers":{...},"body":""}）
/// - grain_xpath_query(html_ptr, html_len, xpath_ptr, xpath_len) -> i32
/// - grain_crypto_md5(ptr, len) -> i32 / grain_crypto_base64_encode(ptr, len) -> i32
/// - grain_event_wait(handle: i32, buf_ptr: i32, buf_cap: i32) -> i32
///   （0=未完成；-1=buf 太小（guest 翻倍重试）；-2=未知 handle；
///   >0=已把响应 JSON 原始字节写入 guest buf 的字节数）
/// - grain_doc_open(html_ptr, html_len) -> i32 / grain_doc_extract(doc_id,
///   req_ptr, req_len) -> i32 / grain_doc_close(doc_id) -> i32
/// - grain_now() -> i32（v1 新增，宿主时钟；响应 {"value": epochMillis}）
///
/// import 装配（v1）：除 `grain_event_wait` 外全部由
/// `CapabilityRegistry.standard()` 按模块实际声明的 import 生成；能力实现见
/// `lib/src/capability/capabilities/`。
///
/// 响应 JSON 约定：
/// - http 信封 {"status":int,"body":string,"headers":{string:string}}；header 值纯字符串
/// - xpath {"results":[string,...]}；md5/base64 {"value":"..."}
/// - 通用错误信封 {"code":...,"message":...,"detail"?,"httpStatus"?}
///   （旧式 v0 {"error":"..."} 仍被 guest PDK 容忍，宿主侧回退 PluginException）
///
/// 异步桥（判决项 #2 核心结论）：grain_wasm 的 import 是纯同步 Dart 闭包，
/// guest 调用栈无法挂起，grain_wasm 无 async import。guest 的 future 每次
/// take_result 被 poll 一次，Pending 时 guest 调 grain_event_wait 同步取结果：
/// 宿主把已完成 Future 的响应写进 guest 申请的 buf；未完成返回 0。真正的
/// 异步推进在宿主 pump：take_result 返 0 且无错误时 await 已登记的未来再重试。
/// window).
///
/// v1 集成（G2）：metadata 校验走 [GrainPluginMetadata.parse]，宿主 import
/// 由 [CapabilityRegistry.standard] 装配（能力实现见 `capability/`），
/// `grain_event_wait` 是异步桥本体、不属于任何能力，仍由本类硬编码；
/// HTTP 权限经 [GrainHostPolicy] 与 [allowedHosts] 求交。
class GrainPlugin implements SourceProvider, CapabilityHost {
  /// 同名插件共享熔断状态：重载插件后仍连续计数（v1 阶段 4.3 / AC13）。
  static final PluginCircuitBreakerRegistry circuitBreakers =
      PluginCircuitBreakerRegistry();

  GrainPlugin._({
    required this.name,
    required this.module,
    required this.instance,
    required this.memory,
    required this.metadata,
    required this.parsedMetadata,
    required Map<String, WasmFunction> functions,
    required this.initialFuel,
    required this.perCallFuel,
    required this.allowedHosts,
    required GrainHostPolicy? policy,
    required this.logger,
    required PluginCircuitBreaker breaker,
    this.httpConnectTimeout,
    this.httpReceiveTimeout,
  }) : _functions = functions,
       _breaker = breaker {
    // 只有 v1 插件（声明了 abiVersion）或调用方显式启用时才注入策略；
    // v0.2 插件未声明 permissions，注入空策略会按「默认拒绝」把它的
    // HTTP 全部掐死（compatV02 语义：无权限声明 = 继承宿主策略）。
    _http = GrainHttpClient(
      allowedHosts: allowedHosts,
      policy: policy,
      connectTimeout: httpConnectTimeout,
      receiveTimeout: httpReceiveTimeout,
    );
  }

  @override
  final String name;
  final WasmModule module;
  final WasmInstance instance;
  final WasmMemory memory;

  /// 是否已启用「guest 调用跑在 frb 线程池、宿主回调回主 isolate」的
  /// 异步传输（v1 stage 1.4b）。为 false 时保持原来的同步路径。
  bool _offMainIsolate = false;

  /// 宿主回调事件的订阅（异步传输开启后非 null）。
  StreamSubscription<void>? _hostCallSub;

  /// 元数据（custom section "grain.metadata" 优先，其次 metadata_json）。
  ///
  /// 保持原始 JSON 文本供 grain_video 等调用方直接读取（向后兼容）。
  @override
  final String metadata;

  /// 已校验的 metadata（v1 协议层产物）；插件未提供 metadata 文本时为 null。
  ///
  /// 校验失败不会走到这里——[instantiate] 抛 [AbiError]。
  final GrainPluginMetadata? parsedMetadata;

  final Map<String, WasmFunction> _functions;

  /// 本插件的连续 trap 熔断器（来自 [circuitBreakers]）。
  final PluginCircuitBreaker _breaker;

  /// HTTP 连接/接收超时覆盖（null = 客户端默认 15s/30s）。
  final Duration? httpConnectTimeout;
  final Duration? httpReceiveTimeout;

  late final GrainHttpClient _http;

  /// host handle 空间，取值 (0, 0x4000_0000) 与 guest task handle 区分。
  ///
  /// 条目带登记时间：表满时先按 [hostResultTtl] 回收「过期且已落定」的条目
  /// （0.3 / AC12），而不是让表永久打满（Critic M4）。未落定条目永不回收，
  /// 避免清掉在途 HTTP 请求。
  final HostResultTable<_HostResult> _hostResults =
      HostResultTable<_HostResult>(
        ttl: hostResultTtl,
        isSettled: (r) => r.isCompleted,
      );
  int _nextHostHandle = 1;

  /// 每次登记 host 结果自增。pump 用它判断「这一轮 poll 期间 guest 有没有
  /// 发起新的 host 调用」：只要还在发起，pump 就不算空转——guest 是在靠
  /// 自己的状态机推进（典型的 poll 里发请求、下一轮再取结果），不是死锁。
  int _hostActivity = 0;

  /// 最近一次宿主结果交付给 guest 的时刻（off-main：`postEventResponse`
  /// 成功后）。pump 的空转判定用它给「完成→消费」窗口留宽限期。
  DateTime? _lastHostSettledAt;

  /// 本实例打开过、尚未关闭的 docId（契约 §3：dispose 必须全部释放）。
  final Set<int> _docIds = {};

  static const int guestHandleBase = 0x40000000;

  /// Default epoch ticker period (ms) when [epochInterruption] is enabled:
  /// the host bumps the epoch this often, so a deadline expressed in ticks is
  /// accurate to roughly this interval (v1 §10.2: coarse-grained, not exact).
  static const int kDefaultEpochTickMillis = 100;

  /// Guest-call epoch budget: 30 s worth of ticks by default. Callers that
  /// need a tighter budget pass [epochTicksPerCall] to [instantiate] or call
  /// [setGuestCallBudget] later.
  int? _epochTicksPerCall;

  /// Tightens (or restores) the epoch budget for subsequent guest calls.
  ///
  /// [budget] is the wall-clock allowance per call; it is converted to epoch
  /// ticks with the ticker period chosen at [instantiate] time. A null budget
  /// restores the default (30 s). No-op when epoch interruption is disabled.
  ///
  /// The deadline is pushed to the instance immediately so it also applies to
  /// raw exported function calls that bypass the host's own `_guard`.
  void setGuestCallBudget(Duration? budget) {
    final current = _epochTicksPerCall;
    if (current == null) return;
    final tick = _epochTickMillis ?? kDefaultEpochTickMillis;
    final ms = budget?.inMilliseconds;
    final ticks = ms == null
        ? (30000 ~/ tick).clamp(1, 1 << 20)
        : (ms ~/ tick).clamp(1, 1 << 20);
    _epochTicksPerCall = ticks;
    try {
      instance.setEpochDeadlineTicks(ticks);
    } catch (_) {
      // Deadline push is best-effort; the next `_guard` retries it.
    }
  }

  /// Ticker period chosen at instantiate time (null = epoch disabled).
  int? _epochTickMillis;

  /// Compiles and instantiates a plugin with the grain imports wired up.
  ///
  /// 沙箱选项（默认全部关闭，由宿主显式开启）：
  /// - [consumeFuel]：启用燃料计量；[fuelAmount] 为实例初始预算（累计制，
  ///   烧完后续调用全部 trap）；[perCallFuel] 为每次 latest/search 调用
  ///   前自动充值，实现「单次调用燃料上限」语义（引擎内部兜底，不暴露给插件）。
  /// - [permission]：v1 权限声明（metadata.permissions）；非 null 时按三元组
  ///   放行 HTTP，未声明的模型走 [allowedHosts] 兼容路径。
  /// - [enforceMetadata]：强制把 metadata.permissions 编译成 [GrainHostPolicy]
  ///   并注入 HTTP 客户端，即使插件未声明 `abiVersion`（v0.2）。默认 false——
  ///   v0.2 插件没有 permission 字段，默认不注入以保持旧行为（compatV02）。
  ///   v1 插件（`abiVersion >= 1`）自动启用。
  /// - [epochInterruption]：按**时间**中断（v1 阶段 1）。开启后每次 guest
  ///   调用前设置 deadline（[epochTickMillis] × 期望秒数），死循环在 deadline
  ///   附近被 trap。单次调用的时间预算由宿主用本参数与 [setGuestCallBudget]
  ///   统一设定，插件不能自行申请。
  /// - [maxMemoryBytes]：单实例线性内存配额（默认 16 MiB），超出即
  ///   `memory.grow` 失败。
  /// - [allowedHosts]：非空时插件 HTTP 请求仅允许这些主机（防 SSRF 借道
  ///   访问内网）；null 则不限制（插件模型默认可达任意地址，见 SECURITY.md）。
  /// - [logger]：该插件的日志接收器（默认 [DefaultGrainLogger]）；无论注入
  ///   什么实现，guest 日志与宿主侧事件都会先进每插件日志环 [logs]。
  /// - [allowPrivateNetwork]：显式放行私有网段（默认拒绝）。插件 metadata
  ///   里声明私有 host 也**不会**自动放行（AC10）。
  /// - [httpConnectTimeout]/[httpReceiveTimeout]：覆盖 HTTP 客户端默认的
  ///   15s/30s 超时（阶段 0.4）；null 保持默认。
  /// - [enforceMetadata]：对未声明 abiVersion 的 v0.2 插件也强制 metadata
  ///   校验与权限策略（默认只在 `abiVersion >= 1` 时生效）。
  static Future<GrainPlugin> instantiate(
    String path, {
    bool consumeFuel = false,
    int? fuelAmount,
    int? perCallFuel,
    bool epochInterruption = false,
    int? epochTickMillis,
    int? maxMemoryBytes,
    bool allowPrivateNetwork = false,
    Set<String>? allowedHosts,
    bool enforceMetadata = false,
    GrainLogger? logger,
    Duration? httpConnectTimeout,
    Duration? httpReceiveTimeout,
    bool offMainIsolate = true,
  }) async {
    if (perCallFuel != null && !consumeFuel) {
      throw ArgumentError('perCallFuel requires consumeFuel: true');
    }
    await ensureBundledGrainWasmNative();
    final bytes = await File(path).readAsBytes();
    final name = path
        .split(Platform.pathSeparator)
        .last
        .replaceAll('.wasm', '');
    final metadataSection = WasmBinary.customSection(bytes, 'grain.metadata');
    // metadata 里的 maxMemoryBytes 在 builder 构造前就要生效（AC9）。
    final declaredMaxMemory = _declaredMaxMemoryBytes(metadataSection);

    final module = await compileWasmModule(
      bytes,
      config: ModuleConfig(
        consumeFuel: consumeFuel,
        epochInterruption: epochInterruption,
      ),
    );
    final builder = module.builder(
      epochTickMillis: epochInterruption
          ? (epochTickMillis ?? kDefaultEpochTickMillis)
          : null,
      maxMemoryBytes: maxMemoryBytes ?? declaredMaxMemory,
    );

    // 只注册模块实际声明的 import（如 panic_test 不引用 grain 模块）。
    final declared = module
        .getImports()
        .map((i) => '${i.module}.${i.name}')
        .toSet();

    // Imports fire during guest execution, after instantiation completes,
    // so a late-bound reference to the plugin under construction is safe.
    late final GrainPlugin plugin;

    // v1 能力层装配（G2）：九个硬编码 import 中除 `grain_event_wait` 外
    // 全部来自能力注册表。event_wait 是异步桥本体（guest 同步取结果），
    // 不属于任何能力的纯函数契约，留在本类；`grain_now` 由 ClockCapability
    // 提供（v1 新增，模块声明才会链接）。
    //
    // 装配发生在 builder.build() 之前，此时 GrainPlugin 尚未构造完成，故经
    // 延迟代理传入（能力 build() 只捕获宿主引用，调用发生在 guest 执行期）。
    final capabilityHost = _DeferredCapabilityHost(() => plugin);
    for (final built in CapabilityRegistry.standard().buildImports(
      declared,
      capabilityHost,
    )) {
      builder.addImport('grain', built.name, built.function);
    }

    // 异步桥：guest 在 Pending 时同步调用，宿主把已完成 Future 的响应
    // 写进 guest buf。这是 host_runtime 的核心机制，不是能力。
    if (declared.contains('grain.grain_event_wait')) {
      builder.addImport(
        'grain',
        'grain_event_wait',
        WasmFunction(
          (int handle, int bufPtr, int bufCap) =>
              plugin._eventWait(handle, bufPtr, bufCap),
          params: const [ValueTy.i32, ValueTy.i32, ValueTy.i32],
          results: const [ValueTy.i32],
        ),
      );
    }

    // 燃料计量下，实例化（start 函数）与随后的 metadata_json 调用都会烧
    // 燃料：初始预算必须在 build 之前注入。fuelAmount 是累计预算，
    // perCallFuel 作为首调预算；二者皆空则直接报错。
    if (consumeFuel) {
      final initial = fuelAmount ?? perCallFuel;
      if (initial == null) {
        throw ArgumentError('consumeFuel requires fuelAmount or perCallFuel');
      }
      builder.fuel()?.addFuel(initial);
    }

    final instance = await builder.build();
    final memory = instance.getMemory('memory');
    if (memory == null) {
      throw AbiError(name, 'plugin does not export linear memory');
    }

    final functions = <String, WasmFunction>{};
    for (final exportName in [
      'alloc',
      'dealloc',
      'metadata_json',
      'latest',
      'search',
      'category',
      'detail',
      'watch',
      'take_result',
      'free_result',
      'last_error',
      'last_error_for',
      'spin',
      'panic',
      'boom',
      'add',
    ]) {
      final fn = instance.getFunction(exportName);
      if (fn != null) functions[exportName] = fn;
    }
    // ABI 导出要求：只有真正使用 grain 能力（声明 grain import 或带 PDK 导出）
    // 的插件才强制 alloc/dealloc/take_result/free_result；裸探针模块
    // （如 panic_test 只有 spin/panic/add）放行。
    final usesGrainAbi =
        module.getImports().any((i) => i.module == 'grain') ||
        functions.keys.any(
          (k) =>
              k == 'metadata_json' ||
              k == 'latest' ||
              k == 'search' ||
              k == 'take_result' ||
              k == 'last_error',
        );
    if (usesGrainAbi) {
      for (final required in [
        'alloc',
        'dealloc',
        'take_result',
        'free_result',
      ]) {
        if (!functions.containsKey(required)) {
          // 协议违例（缺导出）→ AbiError。
          throw AbiError(
            name,
            'missing required export "$required"',
            detail: 'declared grain ABI but export not found',
          );
        }
      }
    }

    // metadata 来源：custom section 优先；否则读 metadata_json
    // （NUL 结尾，每次调用新分配，宿主读后 free_result）。
    var metadata = metadataSection ?? '';
    if (metadata.isEmpty && functions.containsKey('metadata_json')) {
      final ptr = (functions['metadata_json']!([]).first as num).toInt();
      if (ptr > 0) {
        try {
          metadata = _decodeCstr(memory.view, ptr);
        } finally {
          functions['free_result']!([ptr]);
        }
      }
    }

    // v1 协议校验（G2）：v1 插件必须给出合法 metadata；v0.2 插件允许缺省
    // （compatV02：按 v0 处理，能力/权限均继承宿主策略）。校验失败是协议
    // 违例 → AbiError。warning 先缓冲，插件实例建好后回放到日志环，便于
    // 排障时间线回溯（此时还没有可用的 logger/日志环）。
    GrainPluginMetadata? parsedMetadata;
    final metadataWarnings = <String>[];
    if (metadata.isNotEmpty) {
      try {
        parsedMetadata = GrainPluginMetadata.parse(
          metadata,
          onWarning: metadataWarnings.add,
        );
      } catch (e) {
        // 校验失败 = 协议违例：MetadataFormatException / FormatException
        // （abiVersion 类型错）/ AbiVersionException（版本过高）统一 AbiError。
        // 实例已 build，装载失败须回收，避免原生内存挂在无人持有的对象上。
        instance.dispose();
        if (e is AbiVersionException) {
          throw AbiError(name, 'ABI version mismatch', detail: e.toString());
        }
        throw AbiError(
          name,
          'invalid plugin metadata: '
          '${e is MetadataFormatException ? e.message : e}',
          detail: metadata,
        );
      }
    } else if (enforceMetadata) {
      instance.dispose();
      throw AbiError(
        name,
        'plugin has no metadata but metadata enforcement is enabled',
        detail:
            'v1 plugins must embed "grain.metadata" or export metadata_json',
      );
    }

    // 策略注入：v1 插件（abiVersion >= 1）或调用方显式 enforceMetadata 时，
    // 把 permissions 编译成 GrainHostPolicy 并交给 HTTP 客户端；v0.2 插件
    // 未声明 permissions，注入空策略 = 「全部拒绝」会破坏其网络能力。
    GrainHostPolicy? policy;
    final v1 = parsedMetadata != null && parsedMetadata.abiVersion >= 1;
    if ((v1 || enforceMetadata) && parsedMetadata != null) {
      // 私有网段默认拒绝（AC10）：metadata 里显式写私有 host 也不例外，
      // 必须由调用方用 allowPrivateNetwork 显式放行——否则插件只要声明
      // `net: ["https://127.0.0.1:8080"]` 就能访问本机服务。
      try {
        policy = GrainHostPolicy.fromPermissions(
          parsedMetadata.permissions,
          allowPrivateNetwork: allowPrivateNetwork,
        );
        // 装载期拒绝私有网段（AC10）：声明即拒，而不是等到运行时由 HTTP
        // 客户端拒绝。否则插件可以借「声明了所以放行」的错觉试探内网。
        if (!allowPrivateNetwork) {
          for (final rule in policy.netRules) {
            if (!rule.isWildcard &&
                GrainHostPolicy.isPrivateHost(rule.hostPattern)) {
              instance.dispose();
              throw AbiError(
                name,
                'permissions.net declares a private host: '
                '${rule.hostPattern}',
                detail:
                    'private network access requires allowPrivateNetwork: true',
              );
            }
          }
        }
      } on PolicyFormatException catch (e) {
        instance.dispose();
        throw AbiError(
          name,
          'invalid metadata permissions: ${e.message}',
          detail: e.toString(),
        );
      }
    }

    plugin = GrainPlugin._(
      name: name,
      module: module,
      instance: instance,
      memory: memory,
      metadata: metadata,
      parsedMetadata: parsedMetadata,
      functions: functions,
      initialFuel: fuelAmount,
      perCallFuel: perCallFuel,
      allowedHosts: allowedHosts,
      policy: policy,
      logger: logger ?? DefaultGrainLogger(),
      breaker: circuitBreakers.breakerFor(name),
      httpConnectTimeout: httpConnectTimeout,
      httpReceiveTimeout: httpReceiveTimeout,
    );
    if (offMainIsolate) {
      plugin._enableOffMainIsolate();
    }
    for (final message in metadataWarnings) {
      plugin._record(2, 'metadata warning: $message');
    }
    if (epochInterruption) {
      final tick = epochTickMillis ?? kDefaultEpochTickMillis;
      plugin._epochTickMillis = tick;
      // 30 s of ticks per guest call, matching the native default.
      plugin._epochTicksPerCall = (30000 ~/ tick).clamp(1, 1 << 20);
    }
    return plugin;
  }

  /// 实例初始燃料预算（null = 未启用燃料）。
  final int? initialFuel;

  /// 每次调用前充值的燃料（null = 不自动充值）。
  final int? perCallFuel;

  /// HTTP 主机白名单（null = 不限制）。
  final Set<String>? allowedHosts;

  /// 待消费宿主结果表上限：防插件狂发请求不消费导致的宿主内存膨胀。
  static const int maxPendingHostResults = 64;

  /// 未消费结果条目的存活上限：表满时先回收超过该时长且已落定的条目
  /// （阶段 0.3 / AC12）。60s = 2 × pump 默认预算（30s）：guest 只能在活动
  /// 调用内到达 event_wait，超过两倍预算仍未读走的条目必属被放弃的调用。
  ///
  /// 注意：off-main 路径下条目在 `postEventResponse` 成功后即从表里移除
  /// （见 [complete]），本 TTL 只对同步路径与「投递失败」的残留条目兜底。
  static const Duration hostResultTtl = Duration(seconds: 60);

  /// off-main 下宿主结果交付后立即从表里移除；从交付到 guest 经 event_wait
  /// 取走之间有一个很短的窗口（可能跨一轮 poll）。pump 的死锁快速判定
  /// （「pending 为空且表为空且无新 host 调用」）在这个窗口内必须让路，
  /// 否则会把正常推进误判成 deadlock（见 `ac_pump_liveness_test` 的反例）。
  /// 5s 远大于窗口、又远小于 30s 的 pump 预算：真卡死仍能快速失败。
  static const Duration hostSettledGrace = Duration(seconds: 5);

  /// 从 custom section 里取 metadata 声明的 maxMemoryBytes（缺失/非法返回 null）。
  ///
  /// 只读不校验其它字段：完整校验在 [GrainPluginMetadata.parse]，这里只为
  /// 在 builder 构造前拿到内存配额（AC9）。
  static int? _declaredMaxMemoryBytes(String? section) {
    if (section == null || section.isEmpty) return null;
    try {
      final decoded = jsonDecode(section);
      if (decoded is Map<String, dynamic>) {
        final value = decoded['maxMemoryBytes'];
        if (value is int && value > 0) return value;
      }
    } on FormatException {
      // 非法 JSON 交给后续 metadata 解析统一报错。
    }
    return null;
  }

  /// 每插件日志环上限：满了丢最旧。
  static const int maxLogEntries = 500;

  /// 该插件的日志接收器（instantiate 注入，可替换）。
  final GrainLogger logger;

  final List<LogEntry> _logRing = [];

  /// 排障时间线：guest grain_log 与该插件的宿主侧事件（http 异常、
  /// event_wait 错误、fuel/trap）都进这一个环，按时间先后排列。
  List<LogEntry> get logs => List.unmodifiable(_logRing);

  /// 写日志环 + 回调 logger（双写，logger 可替换）。logger 自身异常
  /// 不得击穿宿主（import 回调里抛异常会 segfault 整个进程）。
  void _record(int level, String msg, {Object? error}) {
    if (_logRing.length >= maxLogEntries) _logRing.removeAt(0);
    _logRing.add(
      LogEntry(
        ts: DateTime.now(),
        level: level,
        msg: msg,
        error: error?.toString(),
      ),
    );
    try {
      logger.log(name, level, msg, error: error);
    } catch (_) {
      // 日志器故障静默：绝不在 wasm import 回调路径上抛出。
    }
  }

  /// 包装 guest 导出调用：trap（含 fuel 耗尽、epoch deadline）记录进日志环后
  /// **包装成** [SandboxError] 抛出（`docs/abi.md`：trap 不走错误信封，由宿主
  /// 侧包装）。已是 [GrainException] 的异常原样透传，避免二次包装。
  ///
  /// 这里是 v1 阶段 1 的统一 deadline 入口（§16.3）：所有同步 guest 调用
  /// （含 take_result / free_result / metadata_json）都必须经过它，否则启用
  /// epoch 后默认 deadline=0 会立即 trap。
  R _guard<R>(String what, R Function() call) {
    _breaker.ensureCanCall();
    final ticks = _epochTicksPerCall;
    if (ticks != null) {
      try {
        instance.setEpochDeadlineTicks(ticks);
      } catch (e) {
        _record(3, 'set epoch deadline failed on $what', error: e);
      }
    }
    try {
      final result = call();
      _breaker.recordSuccess();
      return result;
    } catch (e) {
      _record(3, 'guest trap on $what', error: e);
      if (e is GrainException) {
        // 只有真正的 guest trap（含 epoch/fuel）计熔断；业务错误
        // （AbiError/PluginException/CircuitOpenError 等）不计也不清零。
        if (e is SandboxError) {
          _breaker.recordTrap();
        } else {
          _breaker.recordNonTrap();
        }
        rethrow;
      }
      _breaker.recordTrap();
      throw SandboxError(name, 'guest trap: $what', detail: e.toString());
    }
  }

  /// 单次调用前的燃料充值（同步 FFI）。
  ///
  /// **off-main 下不可直接调用**：`instance.fuel()` 是同步 frb 调用，要实例
  /// 锁，而 guest 调用期间锁在 worker 线程手里（与 F-02 的 ANR 同类，K-17）。
  /// 当前调用方都在无在途 guest 调用时进入（`callLatest` 在 `_invokeInt`
  /// 之前；`_callWithCString` 在 `asyncAllocAndWrite` 之后单独取锁），故现在
  /// 是安全的；一旦启用 fuel，必须把充值并入 Rust 的 `call_guest` 入口，
  /// 不要从 Dart 侧调用。**已评估：当前应用未启用 fuel，路径不可达。**
  void _refuel() {
    final amount = perCallFuel;
    if (amount == null) return;
    instance.fuel()?.addFuel(amount);
  }

  /// Calls guest `latest(page)` and pumps until the guest handle resolves.
  /// [timeout] 为泵的总预算（默认 30s），超时抛 [TimeoutError]。
  @override
  Future<String> callLatest(int page, {Duration? timeout}) async {
    final fn = _functions['latest'];
    if (fn == null) {
      throw AbiError(name, 'no latest export', detail: 'plugin_fn latest?');
    }
    _refuel();
    final handle = await _invokeInt('latest', fn, [page]);
    return pump(handle, timeout: timeout);
  }

  /// 发起一次 guest 导出调用并取回 i32 handle。
  ///
  /// 异步传输开启时走 `callAsync`（frb 线程池），否则同步调用；两条路径都
  /// 包在 [_guard] 里（熔断 + epoch deadline）。
  Future<int> _invokeInt(
    String what,
    WasmFunction fn,
    List<Object?> args,
  ) async {
    if (_offMainIsolate) {
      final out = await _guardAsync(what, () => fn.callAsync(args));
      return (out.first as num).toInt();
    }
    return _guard(what, () => (fn(args).first as num).toInt());
  }

  /// 发起一次无返回值的 guest 调用（如 dealloc）。
  Future<void> _invokeVoid(
    String what,
    WasmFunction fn,
    List<Object?> args,
  ) async {
    if (_offMainIsolate) {
      await _guardAsync(what, () => fn.callAsync(args));
      return;
    }
    _guard(what, () => fn(args));
  }

  /// 异步版 [_guard]：熔断、epoch deadline 与异常包装语义完全一致，只是
  /// 调用体是 `Future`（guest 跑在 frb 线程池）。
  ///
  /// **不再**在此调 `setEpochDeadlineTicks`：异步期间 worker 线程持有实例
  /// 锁，主 isolate 调它会阻塞。deadline 由 Rust 侧在 `call_guest` 进入时
  /// 用 store 内保存的 `epoch_ticks` 刷新（与同步路径同一份策略）。
  Future<R> _guardAsync<R>(String what, Future<R> Function() call) async {
    // dispose 后实例已被销毁：任何 off-main guest 调用都不再安全（worker
    // 可能仍持锁），直接以沙箱错误退出，避免在途 pump 永久等待。
    if (_disposed) {
      throw SandboxError(name, 'disposed during pump', detail: 'while $what');
    }
    _breaker.ensureCanCall();
    try {
      final result = await call();
      _breaker.recordSuccess();
      return result;
    } catch (e) {
      _record(3, 'guest trap on $what', error: e);
      if (e is GrainException) {
        if (e is SandboxError) {
          _breaker.recordTrap();
        } else {
          _breaker.recordNonTrap();
        }
        rethrow;
      }
      _breaker.recordTrap();
      throw SandboxError(name, 'guest trap: $what', detail: e.toString());
    }
  }

  /// Calls guest [exportName] with one string argument and pumps until the
  /// guest handle resolves.
  ///
  /// 入参为 NUL 结尾 UTF-8 串：复用堆块不保证零填充，必须显式写 NUL。
  /// 缺导出抛 [AbiError]（`detail`/`watch` 是可选导出，行为与缺 `search` 一致）。
  Future<String> _callWithCString(
    String exportName,
    String arg, {
    List<int> extraIntArgs = const [],
    Duration? timeout,
  }) async {
    final fn = _functions[exportName];
    if (fn == null) {
      throw AbiError(
        name,
        'no $exportName export',
        detail: 'plugin_fn $exportName?',
      );
    }
    final bytes = utf8.encode(arg);
    final tail = [for (final v in extraIntArgs) WasmVal.i32(v)];
    int handle;
    if (_offMainIsolate) {
      // Async: alloc + write happen in Rust on the worker thread so the main
      // isolate never touches guest memory.
      final ptr = await instance.asyncAllocAndWrite(data: bytes);
      // No worker call is in flight at this point, so taking the instance lock
      // for the refuel cannot deadlock. Without it a metered plugin gets one
      // call's budget for its whole lifetime and traps on the second call.
      _refuel();
      if (ptr <= 0) {
        throw AbiError(
          name,
          'guest alloc failed (temporary buffer)',
          detail: 'requested ${bytes.length + 1} bytes',
        );
      }
      try {
        // Epoch deadline is refreshed inside Rust's call_function_by_name
        // (the worker holds the store lock; setting it here would deadlock).
        final out = await _guardAsync(
          exportName,
          () => instance.callFunctionByName(
            name: exportName,
            args: [WasmVal.i32(ptr), ...tail],
          ),
        );
        handle = _wasmValToDart(out.first) as int;
      } finally {
        await instance.asyncDealloc(ptr: ptr, len: bytes.length + 1);
      }
    } else {
      final allocFn = _functions['alloc']!;
      final ptr = await _invokeInt('alloc', allocFn, [bytes.length + 1]);
      if (ptr <= 0) {
        throw AbiError(
          name,
          'guest alloc failed (temporary buffer)',
          detail: 'requested ${bytes.length + 1} bytes',
        );
      }
      try {
        memory.view.setRange(ptr, ptr + bytes.length, bytes);
        memory.view[ptr + bytes.length] = 0;
        _refuel();
        handle = await _invokeInt(exportName, fn, [ptr, ...extraIntArgs]);
      } finally {
        await _invokeVoid('dealloc', _functions['dealloc']!, [
          ptr,
          bytes.length + 1,
        ]);
      }
    }
    return pump(handle, timeout: timeout);
  }

  /// Calls guest `search(kw)` and pumps until the guest handle resolves.
  @override
  Future<String> callSearch(String keyword, {Duration? timeout}) =>
      _callWithCString('search', keyword, timeout: timeout);

  /// 是否导出了 `category`（元数据白名单在 instantiate 时固定）。
  @override
  bool get supportsCategory => _functions.containsKey('category');

  /// Calls guest `category(cat, page)` and pumps until the guest handle resolves.
  /// 可选导出：插件未实现分类入口时抛 [AbiError]。
  @override
  Future<String> callCategory(String category, int page, {Duration? timeout}) =>
      _callWithCString(
        'category',
        category,
        extraIntArgs: [page],
        timeout: timeout,
      );

  /// Calls guest `detail(url)` and pumps until the guest handle resolves.
  /// 可选导出：插件未实现时抛 [AbiError]。
  @override
  Future<String> callDetail(String url, {Duration? timeout}) =>
      _callWithCString('detail', url, timeout: timeout);

  /// Calls guest `watch(url)` and pumps until the guest handle resolves.
  /// 可选导出：插件未实现时抛 [AbiError]。
  @override
  Future<String> callWatch(String url, {Duration? timeout}) =>
      _callWithCString('watch', url, timeout: timeout);

  /// Host-side pump: poll take_result; 0 = pending or error (distinguished
  /// via last_error); while pending, await registered host futures (real
  /// async progress on the Dart event loop) and retry.
  ///
  /// [timeout] 为总预算（默认 30s）：每次 await 宿主 Future 只等到剩余
  /// 预算，烧完抛 [TimeoutError]。错误信封（ABI v0.2）解析为类型化异常。
  Future<String> pump(int guestHandle, {Duration? timeout}) async {
    if (_offMainIsolate) {
      return _pumpAsync(guestHandle, timeout: timeout);
    }
    final budget = timeout ?? const Duration(seconds: 30);
    final sw = Stopwatch()..start();
    while (true) {
      final activityBefore = _hostActivity;
      final ptr = _guard(
        'take_result',
        () => (_functions['take_result']!([guestHandle]).first as num).toInt(),
      );
      if (ptr > 0) {
        try {
          return _decodeCstr(memory.view, ptr);
        } finally {
          // 按指针释放 task 结果缓冲（每个指针只调一次）。
          _functions['free_result']!([ptr]);
        }
      }
      // ptr == 0：未完成或出错。错误导出非空即终态错误。
      // v1：优先按 handle 取（并发任务互不串扰），旧插件回退全局单槽。
      final errPtr = _errorPointer(guestHandle);
      if (errPtr > 0) {
        final errJson = _decodeCstr(memory.view, errPtr);
        _functions['free_result']!([errPtr]);
        final ex = grainExceptionFromEnvelope(name, errJson);
        throw ex;
      }
      final pending = _hostResults.values
          .where((r) => !r.isCompleted)
          .map((r) => r.done.future)
          .toList(growable: false);
      if (pending.isEmpty) {
        // See _pumpAsync: a completed-but-unconsumed result or a host call
        // issued during this poll keeps the task alive; only a truly empty,
        // idle table means the guest is stuck.
        if (_hostResults.isEmpty && _hostActivity == activityBefore) {
          throw PluginException(
            this,
            'guest handle ${guestHandle.toRadixString(16)} pending '
            'but no host work registered',
          );
        }
        final idle = budget - sw.elapsed;
        if (idle <= Duration.zero) {
          throw TimeoutError(
            name,
            'pump timed out after ${budget.inSeconds}s',
            detail:
                'guest handle ${guestHandle.toRadixString(16)} still pending',
          );
        }
        await _yieldPoll(idle);
        continue;
      }
      final remaining = budget - sw.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutError(
          name,
          'pump timed out after ${budget.inSeconds}s',
          detail: 'guest handle ${guestHandle.toRadixString(16)} still pending',
        );
      }
      try {
        await Future.any(pending).timeout(remaining);
      } on TimeoutException {
        throw TimeoutError(
          name,
          'pump timed out after ${budget.inSeconds}s',
          detail: 'guest handle ${guestHandle.toRadixString(16)} still pending',
        );
      }
      // 不在此清理已完成结果：guest 尚未经 event_wait 消费，
      // 提前移除会导致 unknown host handle。清理发生在 event_wait 成功投递时。
    }
  }

  /// Terminal-error pointer for [guestHandle] (sync path).
  ///
  /// v1 plugins export `last_error_for(handle)` so concurrent tasks do not
  /// overwrite each other's error slot; v0.2 plugins only have the global
  /// `last_error()` and fall back to it.
  int _errorPointer(int guestHandle) {
    final perTask = _functions['last_error_for'];
    if (perTask != null) {
      return _guard(
        'last_error_for',
        () => (perTask([guestHandle]).first as num).toInt(),
      );
    }
    return _guard(
      'last_error',
      () => (_functions['last_error']!([]).first as num).toInt(),
    );
  }

  /// Async-path pump: `take_result` / `last_error` run on a frb worker and
  /// their guest-memory reads plus `free_result` happen in Rust under the
  /// instance lock. The Dart isolate never touches guest memory here.
  Future<String> _pumpAsync(int guestHandle, {Duration? timeout}) async {
    final budget = timeout ?? const Duration(seconds: 30);
    final sw = Stopwatch()..start();

    // 每次 await 都要吃剩余预算：实例 dispose 或 worker 卡死时，await 本身
    // 可能永不返回，只在两次 await 之间检查预算兜不住（K-01/K-15）。
    TimeoutError budgetExhausted() => TimeoutError(
      name,
      'pump timed out after ${budget.inSeconds}s',
      detail: 'guest handle ${guestHandle.toRadixString(16)} still pending',
    );
    Future<T> bounded<T>(Future<T> future) async {
      final remaining = budget - sw.elapsed;
      if (remaining <= Duration.zero) throw budgetExhausted();
      try {
        return await future.timeout(remaining);
      } on TimeoutException {
        throw budgetExhausted();
      }
    }

    while (true) {
      if (_disposed) {
        throw SandboxError(
          name,
          'disposed during pump',
          detail: 'guest handle ${guestHandle.toRadixString(16)} orphaned',
        );
      }
      final activityBefore = _hostActivity;
      final result = await bounded(
        _guardAsync(
          'take_result',
          () => instance.asyncTakeResult(handle: guestHandle),
        ),
      );
      if (result != null) return result;
      final errJson = await bounded(
        _guardAsync(
          'last_error',
          () => instance.asyncLastError(handle: guestHandle),
        ),
      );
      if (errJson != null) {
        throw grainExceptionFromEnvelope(name, errJson);
      }
      final pending = _hostResults.values
          .where((r) => !r.isCompleted)
          .map((r) => r.done.future)
          .toList(growable: false);
      if (pending.isEmpty) {
        // No *unsettled* host future to await — but that is not necessarily a
        // deadlock:
        //  1. a host result may be completed yet still unconsumed (the guest
        //     reads it via event_wait on the next poll), or
        //  2. the guest may have issued a fresh host call during this poll
        //     (a state machine that requests in one poll, reads the next).
        // Only when nothing is outstanding AND nothing new was issued is the
        // plugin genuinely stuck. Otherwise yield and retry.
        //
        // off-main 下 worker 发起的宿主结果交付后立即从表里移除（见
        // [complete]），因此「表为空」不再代表无在途工作：交付到 guest 读走
        // 之间还有窗口，窗口内必须给宽限，不能判死锁。
        final recentlySettled =
            _lastHostSettledAt != null &&
            DateTime.now().difference(_lastHostSettledAt!) < hostSettledGrace;
        if (_hostResults.isEmpty &&
            _hostActivity == activityBefore &&
            !recentlySettled) {
          throw PluginException(
            this,
            'guest handle ${guestHandle.toRadixString(16)} pending '
            'but no host work registered',
          );
        }
        final idle = budget - sw.elapsed;
        if (idle <= Duration.zero) throw budgetExhausted();
        await _yieldPoll(idle);
        continue;
      }
      final remaining = budget - sw.elapsed;
      if (remaining <= Duration.zero) throw budgetExhausted();
      try {
        await Future.any(pending).timeout(remaining);
      } on TimeoutException {
        throw budgetExhausted();
      }
    }
  }

  /// 两次空转 poll 之间的让出：把控制权交回事件循环，好让排队中的
  /// host-call 事件（异步路径）与已完成 future 的回调跑起来。[budget] 是
  /// 剩余预算——单次让出不超过它，避免吃掉剩余时间。
  Future<void> _yieldPoll(Duration budget) {
    final slice = budget < const Duration(milliseconds: 5)
        ? budget
        : const Duration(milliseconds: 5);
    return Future<void>.delayed(slice);
  }

  /// 从「NUL 结尾」ABI 缓冲区解码 UTF-8 字符串。
  static String _decodeCstr(Uint8List view, int ptr) {
    var len = 0;
    while (ptr + len < view.length && view[ptr + len] != 0) {
      len++;
    }
    return utf8.decode(view.sublist(ptr, ptr + len));
  }

  /// Guest memory window used while a host callback runs off the main
  /// isolate: the worker holds the instance lock, so [WasmMemory.view] (a
  /// sync frb call) would deadlock. The event carries the raw base pointer
  /// and size, which are stable for the duration of the guest call.
  Uint8List? _directView;

  /// 当前是否正在服务一个来自 worker 的异步 host 回调。只有此时才禁止
  /// 回退同步 `memory.view`（worker 持锁）；主 isolate 上直接调用导出函数
  /// 的同步路径（harness 探针、`_pumpAsync` 之外的用例）仍可安全读 view。
  bool _servingHostCall = false;

  @override
  Uint8List readBytes(int ptr, int len) {
    final direct = _directView;
    if (direct != null) return Uint8List.sublistView(direct, ptr, ptr + len);
    // 服务 worker 回调时内存指针缺失（契约 memoryPtr == 0）属于协议违例。
    // **不能**回退同步 `memory.view`：那要实例锁，而 worker 正持锁等 reply
    // → 互等死锁（K-06）。`_serveHostCall` 已提前拒绝这类回调，这里兜底。
    if (_servingHostCall) {
      throw AbiError(
        name,
        'guest memory unavailable for host callback (no direct view)',
      );
    }
    return Uint8List.sublistView(memory.view, ptr, ptr + len);
  }

  @override
  String readStr(int ptr, int len) => utf8.decode(readBytes(ptr, len));

  // ---- CapabilityHost 实现（v1 能力层装配入口，见 capability/）----------
  //
  // 九个 grain import 中除 event_wait（异步桥本体，见 instantiate）外都由
  // CapabilityRegistry.standard().buildImports 按模块实际 import 装配；下面
  // 只暴露能力实现所需的宿主状态，语义与原私有方法逐一对应（log / http /
  // xpath / crypto / doc 的实现已迁入 capability/capabilities/）。

  @override
  String get pluginName => name;

  /// 登记一个待完成 host handle；结果表打满（插件发请求不消费）返回 null，
  /// 能力层据此回 `fuel` 信封，防宿主内存膨胀。
  @override
  int? registerPending() => _registerHostResult();

  /// 登记已完成结果（同步能力路径）。与原件一致：不检查结果表上限。
  @override
  int registerCompleted(String responseJson) => _completeSync(responseJson);

  /// 回填待完成 handle 的响应；handle 已失效（dispose 清表 / 重复完成）时
  /// 静默丢弃——能力层的异步回调可能晚于 dispose 返回。
  @override
  void complete(int handle, String responseJson) {
    final result = _hostResults.valueOf(handle);
    if (result == null || result.isCompleted) return;
    result.complete(responseJson);
    if (result.ownedByWorker) {
      // worker 发起的 host 调用：event_wait 由原生层应答（`EVENT_RESPONSES`
      // 投递成功即删），Dart 侧条目已无人再读：立即移除，避免表长期非空
      // 拖累 pump 的「no host work」快速判定与 64 条上限。主 isolate 直接
      // 调导出函数产生的条目仍留给 `_eventWait` 消费。
      postEventResponse(
        moduleId: instance.nativeId,
        handle: handle,
        response: responseJson,
      );
      _hostResults.remove(handle);
      _lastHostSettledAt = DateTime.now();
    }
  }

  @override
  void record(int level, String msg, {Object? error}) =>
      _record(level, msg, error: error);

  @override
  bool get isDisposed => _disposed;

  /// 与宿主共享同一实例：dispose 的 doc 归属释放语义不变。
  @override
  Set<int> get docIds => _docIds;

  /// 连接池生命周期仍由 [dispose] 收尾，能力层不接管。
  @override
  GrainHttpClient get httpClient => _http;

  /// 登记一个新的 host handle，返回其编号；表满且无可回收条目时返回 null。
  ///
  /// 拒绝时不消耗 handle：编号只在登记成功后推进。
  int? _registerHostResult() {
    final handle = _nextHostHandle;
    assert(handle < guestHandleBase);
    if (!_hostResults.register(
      handle,
      _HostResult(ownedByWorker: _servingHostCall),
      cap: maxPendingHostResults,
    )) {
      _record(2, 'host result table full, rejecting doc request');
      return null;
    }
    _nextHostHandle = handle + 1;
    _hostActivity++;
    return handle;
  }

  int _completeSync(String responseJson) {
    final handle = _nextHostHandle;
    assert(handle < guestHandleBase);
    _nextHostHandle = handle + 1;
    _hostActivity++;
    if (_servingHostCall) {
      // worker 发起（reply 阶段已通过 postEventResponse/complete 投递），
      // 直接走原生 event_wait，不占表（否则 60s TTL 内表一直非空）。
      postEventResponse(
        moduleId: instance.nativeId,
        handle: handle,
        response: responseJson,
      );
      _lastHostSettledAt = DateTime.now();
      return handle;
    }
    // 主 isolate 直接调导出函数的同步路径沿用旧语义：不检查上限（调用方
    // 立即经 Dart 侧 `_eventWait` 消费，不占表）。
    _hostResults.register(handle, _HostResult()..complete(responseJson));
    return handle;
  }

  /// 同步闭包无法挂起：已完成则把响应原始字节写进 guest buf；未完成 0。
  /// 成功投递后移除登记：guest 的 HostOp 一旦取到结果便不再使用该 handle。
  /// 注意：import 回调里抛异常会直接 segfault 整个进程（grain_wasm 实测），
  /// 这里兜成 -2 未知 handle，错误细节走宿主日志。
  int _eventWait(int handle, int bufPtr, int bufCap) {
    try {
      final result = _hostResults.valueOf(handle);
      if (result == null) return -2;
      if (!result.isCompleted) return 0;
      final bytes = utf8.encode(result.response);
      if (bytes.length > bufCap) return -1;
      memory.view.setRange(bufPtr, bufPtr + bytes.length, bytes);
      _hostResults.remove(handle);
      return bytes.length;
    } catch (e) {
      // -2 兜住：错误细节进该插件日志环（排障时间线），guest 侧只拿到未知 handle。
      _record(3, 'event-wait error', error: e);
      return -2;
    }
  }

  /// Raw export access for the fuel / panic verdicts and test probes.
  /// Falls back to a dynamic lookup for names outside the fixed ABI probe list.
  WasmFunction? export(String name) =>
      _functions[name] ?? instance.getFunction(name);

  bool _disposed = false;

  /// 释放宿主与 guest 资源：关闭 HTTP 连接池、清空未消费的宿主结果表、
  /// 释放本实例在 Worker 内打开的文档，再销毁 wasm 实例。幂等——重复调用
  /// 直接返回。
  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _hostCallSub?.cancel();
    _hostCallSub = null;
    _http.close();
    _hostResults.clear();
    _releaseDocs();
    instance.dispose();
    // 卸载即丢弃熔断状态：先复位再移除（更新插件时同名实例会复用注册表，
    // 不 reset 会把旧实例的 open 状态带进新实例，K-16）。
    circuitBreakers.breakerFor(name).reset();
    circuitBreakers.remove(name);
  }

  /// 开启「guest 调用跑在 frb 线程池」的异步传输（v1 stage 1.4b）。
  ///
  /// 建立后：`callLatest/search/detail/watch` 走向异步的
  /// `callFunctionHandle`；guest 在 worker 线程上需要宿主能力时，经
  /// [HostCallEvent] 回到主 isolate 执行，再 `submitHostResult` 回填。
  void _enableOffMainIsolate() {
    if (_offMainIsolate) return;
    _offMainIsolate = true;
    // 先刷新一次内存视图（instantiate 后即可用），失败不影响同步路径。
    try {
      instance.refreshMemoryView();
    } catch (_) {
      _offMainIsolate = false;
      return;
    }
    _hostCallSub = instance
        .enableHostCalls()
        .asyncMap(_serveHostCall)
        .listen(
          (_) {},
          onError: (Object e) => _record(3, 'host call stream error', error: e),
        );
  }

  /// 主 isolate 侧服务循环：执行一个宿主回调并把结果回填给 worker 线程。
  Future<void> _serveHostCall(HostCallEvent event) async {
    final callId = event.callId;
    List<WasmVal> results;
    // 契约：memoryPtr == 0 表示「内存未知」。此时**不能**执行回调：能力层
    // 读参（readBytes）会回退到同步 `memory.view`，而 worker 线程正持实例
    // 锁等这次 reply → 主 isolate 与 worker 互等死锁（K-06）。按回调异常
    // 同形处理：记日志 + 回零结果，让 guest 侧的导入调用拿到确定的失败值。
    if (event.memoryPtr <= 0) {
      _record(
        3,
        'host callback skipped: guest memory unavailable '
        '(memoryPtr=${event.memoryPtr})',
      );
      submitHostResult(
        callId: callId,
        results: List<WasmVal>.filled(event.numResults, const WasmVal.i32(0)),
      );
      return;
    }
    _directView = ffi.Pointer<ffi.Uint8>.fromAddress(
      event.memoryPtr,
    ).asTypedList(event.memorySize);
    _servingHostCall = true;
    try {
      final out = instance.runHostFunctionRef(
        event.functionId,
        _dartArgs(event),
      );
      results = _toWasmVals(out, event.numResults);
    } catch (e) {
      // 宿主回调异常在 guest 侧表现为一个 0 结果；记录用于排障。
      _record(3, 'host callback failed', error: e);
      // ignore: avoid_print
      results = List<WasmVal>.filled(event.numResults, const WasmVal.i32(0));
    } finally {
      _directView = null;
      _servingHostCall = false;
    }
    submitHostResult(callId: callId, results: results);
    // ignore: avoid_print
  }

  /// HostCallEvent.args 已由 Rust 侧从 WasmVal 转发而来；Dart 侧仍是同一
  /// WasmVal 列表，直接转换成宿主函数需要的 Dart 值。
  List<Object?> _dartArgs(HostCallEvent event) =>
      event.args.map(_wasmValToDart).toList(growable: false);

  Object? _wasmValToDart(WasmVal v) => switch (v) {
    WasmVal_i32(:final field0) => field0,
    WasmVal_i64(:final field0) => field0,
    WasmVal_f32(:final field0) => field0,
    WasmVal_f64(:final field0) => field0,
    WasmVal_v128(:final field0) => field0,
    WasmVal_funcRef(:final field0) => field0,
    WasmVal_externRef(:final field0) => field0,
  };

  List<WasmVal> _toWasmVals(List<Object?> out, int expected) {
    if (out.length != expected) {
      _record(
        3,
        'host callback returned ${out.length} results, guest expects $expected',
      );
    }
    return out
        .map(
          (o) => switch (o) {
            final WasmVal v => v,
            final int i => WasmVal.i32(i),
            _ => const WasmVal.i32(0),
          },
        )
        .toList(growable: false);
  }

  /// 契约 §3：dispose 必须关闭本实例打开过的全部 doc（防 Worker 侧 DOM 泄漏）。  /// 失败只记日志：dispose 不抛异常。
  void _releaseDocs() {
    if (_docIds.isEmpty) return;
    final ids = Set<int>.of(_docIds);
    _docIds.clear();
    unawaited(_releaseDocsAsync(ids));
  }

  Future<void> _releaseDocsAsync(Set<int> ids) async {
    try {
      await DocWorker.instance.releasePluginDocs(ids);
    } catch (e) {
      _record(3, 'doc release on dispose failed', error: e);
    }
  }
}

/// One host-side import result: a completion signal for the host pump plus
/// the response JSON served through grain_event_wait.
class _HostResult {
  _HostResult({this.ownedByWorker = false});

  /// 该结果源自 worker 线程上的 guest 调用（异步 host call）。只有这类条目
  /// 在 `postEventResponse` 后由原生层的 event_wait 消费；主 isolate 上直接
  /// 调导出函数产生的条目仍由 Dart 侧 [_eventWait] 消费（harness 探针）。
  final bool ownedByWorker;

  final Completer<void> done = Completer<void>();
  late final String _response;

  bool get isCompleted => done.isCompleted;
  String get response => _response;

  void complete(String responseJson) {
    _response = responseJson;
    done.complete();
  }
}

/// 日志级别（与 ABI grain_log 的 level 参数一致）：
/// 0=debug 1=info 2=warn 3=error。
abstract class GrainLogger {
  /// [plugin] 为插件实例名；[level] 见上；[error] 是可选的关联异常/对象。
  void log(String plugin, int level, String msg, {Object? error});
}

/// 默认日志器：debugPrint 输出 `[plugin] msg`（error 附加在末尾）。
class DefaultGrainLogger implements GrainLogger {
  const DefaultGrainLogger();

  static const List<String> _levelNames = ['DEBUG', 'INFO', 'WARN', 'ERROR'];

  @override
  void log(String plugin, int level, String msg, {Object? error}) {
    final lvl = level >= 0 && level < _levelNames.length
        ? _levelNames[level]
        : level.toString();
    // ignore: avoid_print
    print('[$plugin/$lvl] $msg${error == null ? '' : ' ($error)'}');
  }
}

/// 每插件日志环的一条记录。
class LogEntry {
  const LogEntry({
    required this.ts,
    required this.level,
    required this.msg,
    this.error,
  });

  final DateTime ts;
  final int level;
  final String msg;
  final String? error;

  @override
  String toString() {
    final e = error == null ? '' : ' ($error)';
    return '${ts.toIso8601String()} [$level] $msg$e';
  }
}

/// 装载期的 [CapabilityHost] 延迟代理。
///
/// `instantiate` 必须在 `builder.build()` 之前装配 import，而 GrainPlugin
/// 依赖 build 产物才能构造；能力实现的 `build()` 只捕获宿主引用、真正调用
/// 发生在 guest 执行期（此时实例已就绪），故代理持有取实例的闭包即可。
class _DeferredCapabilityHost implements CapabilityHost {
  _DeferredCapabilityHost(this._resolve);

  final GrainPlugin Function() _resolve;

  GrainPlugin get _plugin => _resolve();

  @override
  String get pluginName => _plugin.pluginName;

  @override
  Uint8List readBytes(int ptr, int len) => _plugin.readBytes(ptr, len);

  @override
  String readStr(int ptr, int len) => _plugin.readStr(ptr, len);

  @override
  int? registerPending() => _plugin.registerPending();

  @override
  int registerCompleted(String responseJson) =>
      _plugin.registerCompleted(responseJson);

  @override
  void complete(int handle, String responseJson) =>
      _plugin.complete(handle, responseJson);

  @override
  void record(int level, String msg, {Object? error}) =>
      _plugin.record(level, msg, error: error);

  @override
  bool get isDisposed => _plugin.isDisposed;

  @override
  Set<int> get docIds => _plugin.docIds;

  @override
  GrainHttpClient get httpClient => _plugin.httpClient;
}
