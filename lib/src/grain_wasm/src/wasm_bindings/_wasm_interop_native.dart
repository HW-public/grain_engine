import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data' show Uint8List;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show WireSyncRust2DartDco, wireSyncRust2DartDcoIntoDart;
import 'package:meta/meta.dart';
import 'package:grain_engine/src/grain_wasm/src/logger.dart'
    show logWasiNoStartOrInitialize;
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart' as api;
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart'
    show
        CompiledModule,
        GrainWasmInstanceId,
        GrainWasmModuleId,
        GrainWasmSharedMemory;
import 'package:grain_engine/src/grain_wasm/src/rust/config.dart';
import 'package:grain_engine/src/grain_wasm/src/rust/frb_generated.dart' as api;
import 'package:grain_engine/src/grain_wasm/src/rust/frb_generated.io.dart'
    show wire_cst_list_wasm_val;
import 'package:grain_engine/src/grain_wasm/src/rust/lib.dart';
import 'package:grain_engine/src/grain_wasm/src/rust/types.dart';
import 'package:grain_engine/src/grain_wasm/src/wasm_bindings/make_function_num_args.dart';
import 'package:grain_engine/src/grain_wasm/src/wasm_bindings/wasm_interface.dart';

final _noReturnPlaceholder = Object();

bool isVoidReturn(dynamic value) => identical(value, _noReturnPlaceholder);

Future<GrainWasmtimeFeatures> wasmRuntimeFeatures() async =>
    api.grainWasmtimeFeatures();

Future<WasmModule> compileWasmModule(
  Uint8List bytes, {
  ModuleConfig? config,
}) async {
  final config_ = config ?? const ModuleConfig();
  final module = await api.compileWasm(moduleWasm: bytes, config: config_);
  return _WasmModule._(module, config_);
}

WasmModule compileWasmModuleSync(Uint8List bytes, {ModuleConfig? config}) {
  final config_ = config ?? const ModuleConfig();
  final module = api.compileWasmSync(moduleWasm: bytes, config: config_);
  return _WasmModule._(module, config_);
}

class _WasmModule extends WasmModule {
  final CompiledModule module;
  final ModuleConfig config;

  _WasmModule._(this.module, this.config);

  @override
  WasmSharedMemory createSharedMemory({
    required int minPages,
    required int maxPages,
  }) {
    final memory = module.createSharedMemory(
      memoryType: MemoryTy(shared: true, minimum: minPages, maximum: maxPages),
    );
    return _SharedMemory(memory);
  }

  @override
  WasmInstanceBuilder builder({
    WasiConfig? wasiConfig,
    WorkersConfig? workersConfig,
    int? epochTickMillis,
    int? maxMemoryBytes,
  }) {
    final builder = api.moduleBuilder(
      module: module,
      wasiConfig: wasiConfig,
      numThreads: workersConfig?.numberOfWorkers,
      epochTickMillis: epochTickMillis,
      maxMemoryBytes: maxMemoryBytes,
    );
    return _Builder(
      this,
      builder,
      wasiConfig,
      epochTickMillis: epochTickMillis,
    );
  }

  @override
  List<WasmModuleImport> getImports() {
    final imports = module.getModuleImports();
    return imports
        .map(
          (e) => WasmModuleImport(
            e.module,
            e.name,
            _toImpExpKind(e.ty),
            type: e.ty,
          ),
        )
        .toList(growable: false);
  }

  @override
  List<WasmModuleExport> getExports() {
    final exports = module.getModuleExports();
    return exports
        .map((e) => WasmModuleExport(e.name, _toImpExpKind(e.ty), type: e.ty))
        .toList(growable: false);
  }
}

WasmVal _fromWasmValue(WasmValue value, GrainWasmModuleId module) {
  return _fromWasmValueRaw(value.type, value.value, module);
}

WasmVal _fromWasmValueRaw(ValueTy ty, Object? value, GrainWasmModuleId module) {
  switch (ty) {
    case ValueTy.i32:
      return WasmVal.i32(value! as int);
    case ValueTy.i64:
      return WasmVal.i64(
        value is int ? value : (value! as BigInt).toSigned(64).toInt(),
      );
    case ValueTy.f32:
      return WasmVal.f32(value! as double);
    case ValueTy.f64:
      return WasmVal.f64(value! as double);
    case ValueTy.v128:
      return WasmVal.v128(value! as U8Array16);
    case ValueTy.externRef:
      return WasmVal.externRef(
        value == null ? null : _References.getOrCreateId(value, module),
      );
    case ValueTy.funcRef:
      if (value == null) {
        return WasmVal.funcRef();
      }
      return _makeFunction(value as WasmFunction, module);
  }
}

WasmVal_funcRef _makeFunction(WasmFunction function, GrainWasmModuleId module) {
  final functionId = _References.getOrCreateId(function, module);
  final func = module.createFunction(
    functionPointer: _References.globalWasmFunctionPointer,
    functionId: functionId,
    paramTypes: function.params.cast(),
    resultTypes: function.results!,
  );
  return WasmVal_funcRef(func);
}

WasmExternalKind _toImpExpKind(ExternalType kind) {
  return kind.when(
    func: (_) => WasmExternalKind.function,
    global: (_) => WasmExternalKind.global,
    table: (_) => WasmExternalKind.table,
    memory: (_) => WasmExternalKind.memory,
  );
}

WasmFunction _toWasmFunction(
  WFunc func,
  GrainWasmModuleId module,
  String? name,
) {
  final type = module.getFunctionType(func: func);
  final params = type.parameters;

  List<WasmVal> mapArgs([List<Object?>? args]) {
    int i = 0;
    return args == null || args.isEmpty
        ? const []
        : args
              .map((v) => _fromWasmValueRaw(params[i++], v, module))
              .toList(growable: false);
  }

  List<Object?> call([List<Object?>? args]) {
    final result = module.callFunctionHandleSync(
      func: func,
      args: mapArgs(args),
    );
    if (result.isEmpty) return const [];
    return result
        .map((r) => _References.dartValueFromWasm(r, module))
        .toList(growable: false);
  }

  return _WasmFunction(
    params: params,
    results: type.results,
    call: call,
    name: name,
    makeFunctionNumArgs(params.length, (List<Object?> args) {
      final result = call(args);
      if (result.isEmpty) return _noReturnPlaceholder;
      if (result.length == 1) return result[0];
      return result;
    }),
    func,
    module,
  );
}

WasmExternal _toWasmExternal(ModuleExportValue value, _Instance instance) {
  final module = instance.builder.mod;
  return value.value.when(
    sharedMemory: _SharedMemory.new,
    func: (func) => _toWasmFunction(func, module, value.desc.name),
    global: (global) => _Global(global, module),
    table: (table) => _Table(table, module),
    memory: (memory) => _Memory(memory, module),
  );

  // (value.desc.ty) {
  //   case wasm_io.ExternalType.Func:
  //     return _Function(value.func);
  //   case wasm_io.ExternalType.Table:
  //     return _Table(value.value.field0);
  //   case wasm_io.ExternalType.Memory:
  //     return _Memory(module.module, value.memory);
  //   case wasm_io.ExternalType.Global:
  //     return _Global(value.global);
  // }
}

@immutable
class _ModuleObjectReference {
  final GrainWasmModuleId module;
  final Object value;

  const _ModuleObjectReference(this.module, this.value);

  @override
  bool operator ==(Object other) =>
      other is _ModuleObjectReference &&
      other.module.field0 == module.field0 &&
      other.value == value;

  @override
  int get hashCode => module.field0.hashCode ^ value.hashCode;

  @override
  String toString() {
    return '_ModuleObjectReference(${module.field0}, $value)';
  }
}

typedef GlobalWasmFunction =
    ffi.Pointer<wire_cst_list_wasm_val> Function(
      ffi.Int64 functionId,
      WireSyncRust2DartDco wasmArguments,
    );

// ignore: avoid_classes_with_only_static_members
class _References {
  const _References._();

  static int _lastId = 1;
  static final Map<int, _ModuleObjectReference> _idToReference = {};
  static final Map<_ModuleObjectReference, int> _referenceToId = {};

  static int getOrCreateId(Object reference, GrainWasmModuleId module) {
    final ref = _ModuleObjectReference(module, reference);
    final id = _referenceToId.putIfAbsent(ref, () {
      final id = _lastId++;
      _idToReference[id] = ref;
      return id;
    });
    return id;
  }

  static Object? getReference(int? id, GrainWasmModuleId module) {
    if (id == null) return null;
    final ref = _idToReference[id];
    assert(ref != null, 'Invalid reference: id $id module ${module.field0}');
    assert(
      module.field0 == ref?.module.field0,
      'Invalid module: reference id $id module ${module.field0}',
    );
    return ref?.value;
  }

  static List<WasmVal> executeFunction(int functionId, List<WasmVal> input) {
    final ref = _idToReference[functionId]!;
    final module = ref.module;
    final function = ref.value;
    if (function is! WasmFunction) {
      throw Exception('Invalid function reference $functionId $function');
    } else if (function.results == null) {
      throw Exception('Function $functionId $function has no return values');
    }

    final args = input
        .map((v) => dartValueFromWasm(v, module))
        .toList(growable: false);
    final output = function.call(args);

    final results = function.results!;
    if (results.length != output.length) {
      throw Exception(
        'Invalid number of results: expected $results'
        ' got $output. Function: $function.',
      );
    }
    if (output.isEmpty) {
      return const [];
    }
    int i = 0;
    final mapped = output
        .map((e) => _fromWasmValueRaw(results[i++], e, module))
        .toList(growable: false);
    return mapped;
  }

  /// Like [executeFunction] but with already-converted Dart argument values
  /// (used by the async host-call service loop, where args come from a
  /// `HostCallEvent` rather than a JS/WASM value list).
  static List<Object?> executeFunctionRaw(int functionId, List<Object?> args) {
    final ref = _idToReference[functionId];
    if (ref == null) {
      throw Exception('Invalid function reference $functionId');
    }
    final function = ref.value;
    if (function is! WasmFunction) {
      throw Exception('Invalid function reference $functionId $function');
    }
    return function.call(args);
  }

  static int get globalWasmFunctionPointer =>
      ffi.Pointer.fromFunction<GlobalWasmFunction>(_globalWasmFunction).address;
  static ffi.Pointer<wire_cst_list_wasm_val> _globalWasmFunction(
    int functionId,
    WireSyncRust2DartDco value,
  ) {
    final ffi.Pointer<wire_cst_list_wasm_val> pointer;
    try {
      final l = wireSyncRust2DartDcoIntoDart(value);
      final input = _wire2api_list_wasm_val(l[0]);
      final mapped = executeFunction(functionId, input);

      // TODO: null pointer when mapped is empty?
      // ignore: invalid_use_of_internal_member
      pointer = (api.RustLib.instance.api as api.RustLibApiImpl)
          // ignore: invalid_use_of_protected_member
          .cst_encode_list_wasm_val(mapped);
    } catch (e, s) {
      print('_globalWasmFunction error: $e $s');
      rethrow;
    }
    return pointer;
  }

  // ignore: non_constant_identifier_names
  static List<WasmVal> _wire2api_list_wasm_val(dynamic raw) {
    final list = raw as List;
    return list.map(_wire2api_wasm_val).toList(growable: false);
  }

  // ignore: non_constant_identifier_names
  static WasmVal _wire2api_wasm_val(dynamic raw_) {
    final raw = raw_ as List;
    switch (raw[0]) {
      case 0:
        return WasmVal_i32(raw[1] as int);
      case 1:
        return WasmVal_i64(raw[1] as int);
      case 2:
        return WasmVal_f32(raw[1] as double);
      case 3:
        return WasmVal_f64(raw[1] as double);
      case 4:
        return WasmVal_v128(U8Array16(raw[1] as Uint8List));
      case 5:
        final r1 = raw[1] as List?;
        return WasmVal_funcRef(
          r1 == null
              ? null
              //  dco_decode_RustOpaque_WFunc, sse_decode_RustOpaque_WFunc
              // ignore: invalid_use_of_internal_member
              : (api.RustLib.instance.api as api.RustLibApiImpl)
                // ignore: invalid_use_of_protected_member
                .dco_decode_RustOpaque_WFunc(r1),
        );
      case 6:
        return WasmVal_externRef(raw[1] as int?);
      default:
        throw Exception('unreachable');
    }
  }

  static T _self<T>(T value) => value;

  static Object? dartValueFromWasm(WasmVal raw, GrainWasmModuleId module) {
    return raw.when(
      i32: _self,
      i64: _self,
      f32: _self,
      f64: _self,
      v128: _self,
      funcRef: (func) {
        if (func == null) return null;
        return _toWasmFunction(func, module, null);
      },
      externRef: (id) => getReference(id, module),
    );
  }
}

class _Builder extends WasmInstanceBuilder {
  @override
  final _WasmModule module;
  final GrainWasmModuleId mod;
  final WasiConfig? wasiConfig;
  final _WasmInstanceFuel? _fuel;

  _Builder(this.module, this.mod, this.wasiConfig, {int? epochTickMillis})
    : _fuel = (module.config.consumeFuel ?? false)
          ? _WasmInstanceFuel(mod)
          : null {
    // `epochTickMillis` is consumed natively by `moduleBuilder`; keep the
    // parameter so the abstract signature stays uniform across backends.
    assert(epochTickMillis == null || epochTickMillis > 0);
  }

  @override
  WasmGlobal createGlobal(WasmValue value, {required bool mutable}) {
    final global = mod.createGlobal(
      value: _fromWasmValue(value, mod),
      mutable: mutable,
    );
    return _Global(global, mod);
  }

  @override
  WasmMemory createMemory({required int minPages, int? maxPages}) {
    final memory = mod.createMemory(
      memoryType: MemoryTy(shared: false, minimum: minPages, maximum: maxPages),
    );
    return _Memory(memory, mod);
  }

  @override
  WasmTable createTable({
    required WasmValue value,
    required int minSize,
    int? maxSize,
  }) {
    final inner = _fromWasmValue(value, mod);
    return _Table(
      mod.createTable(
        value: inner,
        tableType: TableArgs(minimum: minSize, maximum: maxSize),
      ),
      mod,
    );
  }

  @override
  WasmInstanceBuilder addImport(
    String moduleName,
    String name,
    WasmExternal value,
  ) {
    final mapped = value.when(
      memory: (memory) => memory is _SharedMemory
          ? ExternalValue.sharedMemory(memory.memory)
          : ExternalValue.memory((memory as _Memory).memory),
      table: (table) => ExternalValue.table((table as _Table).table),
      global: (global) => ExternalValue.global((global as _Global).global),
      function: (function) {
        final desc = module.module.getModuleImports().firstWhere(
          (e) => e.module == moduleName && e.name == name,
          // TODO: this is different behavior from web. On web wrong imports are ignored
          orElse: () =>
              throw Exception('Import not found: $moduleName.$name = $value'),
        );
        final type = desc.ty;
        if (type is! ExternalType_Func) {
          throw Exception('Expected function import type found: $type');
        }
        final expectedParams = type.field0.parameters;
        {
          int i = 0;
          if (function.params.length != expectedParams.length ||
              function.params.any((e) => expectedParams[i++] != e)) {
            throw Exception(
              'WasmFunction.params != expectedParams.'
              ' $function.params != $expectedParams',
            );
          }
        }

        final expectedResults = type.field0.results;
        var functionToSave = function;
        if (function.results != null) {
          int i = 0;
          if (function.results!.length != expectedResults.length ||
              function.results!.any((e) => expectedResults[i++] != e)) {
            throw Exception(
              'WasmFunction.results != expectedResults.'
              ' $function.params != $expectedResults',
            );
          }
        } else {
          functionToSave = WasmFunction(
            function.inner,
            params: expectedParams,
            results: expectedResults,
          );
        }
        final functionId = _References.getOrCreateId(functionToSave, mod);
        if (name == 'grain_event_wait') {
          // Answered natively on the worker in async mode (v1 1.4b).
          api.setEventWaitFunctionId(
            moduleId: mod.field0,
            functionId: functionId,
          );
        }
        final func = mod.createFunction(
          functionPointer: _References.globalWasmFunctionPointer,
          functionId: functionId,
          paramTypes: type.field0.parameters,
          resultTypes: type.field0.results,
        );

        return ExternalValue.func(func);
      },
    );
    linkImport(moduleName, name, mapped);
    return this;
  }

  void linkImport(String moduleName, String name, ExternalValue value) {
    mod.linkImports(
      imports: [ModuleImport(module: moduleName, name: name, value: value)],
    );
  }

  @override
  WasmInstanceFuel? fuel() => _fuel;

  @override
  WasmInstance buildSync() {
    final instance = mod.instantiateSync();
    return _Instance(instance, this);
  }

  @override
  Future<WasmInstance> build() async {
    final instance = await mod.instantiate();
    return _Instance(instance, this);
  }
}

class _WasmInstanceFuel extends WasmInstanceFuel {
  final GrainWasmModuleId module;
  int _fuelAdded = 0;

  _WasmInstanceFuel(this.module);

  @override
  void addFuel(int delta) {
    module.addFuel(delta: delta);
    _fuelAdded += delta;
  }

  @override
  int consumeFuel(int delta) {
    return module.consumeFuel(delta: delta);
  }

  @override
  int fuelConsumed() {
    return module.fuelConsumed()!;
  }

  @override
  int fuelAdded() => _fuelAdded;
}

class _Instance extends WasmInstance {
  final GrainWasmInstanceId instance;
  final _Builder builder;
  @override
  _WasmModule get module => builder.module;

  @override
  int get nativeId => instance.field0;

  @override
  void setEpochDeadlineTicks(int ticks) =>
      instance.setEpochDeadlineTicks(ticks: ticks);

  @override
  void refreshMemoryView() => instance.refreshMemoryView();

  @override
  Stream<HostCallEvent> enableHostCalls() => builder.mod.enableHostCalls();

  @override
  List<Object?> runHostFunctionRef(int functionId, List<Object?> args) =>
      _References.executeFunctionRaw(functionId, args);

  @override
  Future<int> asyncAllocAndWrite({required List<int> data}) =>
      builder.mod.asyncAllocAndWrite(data: data);

  @override
  Future<void> asyncDealloc({required int ptr, required int len}) =>
      builder.mod.asyncDealloc(ptr: ptr, len: len);

  @override
  Future<String?> asyncTakeResult({required int handle}) =>
      builder.mod.asyncTakeResult(handle: handle);

  @override
  Future<String?> asyncLastError({required int handle}) =>
      builder.mod.asyncLastError(handle: handle);

  @override
  Future<List<WasmVal>> callFunctionByName({
    required String name,
    required List<WasmVal> args,
  }) => builder.mod.callFunctionByName(name: name, args: args);

  @override
  late final Map<String, WasmExternal> exports;

  Stream<Uint8List>? _stderr;
  Stream<Uint8List>? _stdout;

  _Instance(this.instance, this.builder) {
    final d = instance.exports();
    exports = Map.fromIterables(
      d.map((e) => e.desc.name),
      d.map((value) => _toWasmExternal(value, this)),
    );
    final wasiConfig = builder.wasiConfig;
    if (wasiConfig != null) {
      if (wasiConfig.captureStderr) {
        _stderr ??= builder.mod
            .stdioStream(kind: StdIOKind.stderr)
            .asBroadcastStream();
        _stderr!.first;
      }
      if (wasiConfig.captureStdout) {
        _stdout ??= builder.mod
            .stdioStream(kind: StdIOKind.stdout)
            .asBroadcastStream();
        _stdout!.first;
      }

      // TODO: extract into separate function
      if (getFunction('_start')?.params.isEmpty ?? false) {
        getFunction('_start')!();
      } else if (getFunction('_initialize')?.params.isEmpty ?? false) {
        getFunction('_initialize')!();
      } else {
        logWasiNoStartOrInitialize();
      }
    }
  }

  @override
  Future<List<List<Object?>>> runParallel(
    WasmFunction function,
    List<List<Object?>> argsLists,
  ) async {
    if (function is! _WasmFunction) {
      throw Exception('Expected _WasmFunction');
    }
    final exportEntry = exports.entries.firstWhere(
      (element) => element.value == function,
      orElse: () => throw Exception(
        'Only exported function can be run with `runParallel`',
      ),
    );
    final runner = builder.mod;
    if (argsLists.any((args) => args.length != function.params.length)) {
      throw Exception(
        'argsLists.any((element) => element.length != function.params.length)',
      );
    }

    Iterable<WasmVal> mapArgs([List<Object?>? args]) {
      int i = 0;
      return args == null || args.isEmpty
          ? const []
          : args.map(
              (v) => _fromWasmValueRaw(function.params[i++]!, v, runner),
            );
    }

    final Completer<List<List<Object?>>> completer = Completer();

    runner
        .callFunctionHandleParallel(
          funcName: exportEntry.key,
          args: argsLists.expand(mapArgs).toList(growable: false),
          numTasks: argsLists.length,
        )
        .listen(
          (event) {
            event.when(
              ok: (result) {
                final resultsLength = function.results!.length;
                final mappedResults = List.generate(
                  argsLists.length,
                  (index) => result
                      .sublist(
                        index * resultsLength,
                        (index + 1) * resultsLength,
                      )
                      .map((e) => _References.dartValueFromWasm(e, runner))
                      .toList(growable: false),
                  growable: false,
                );
                completer.complete(mappedResults);
              },
              err: (err) => completer.completeError(Exception(err)),
              call: (call) {
                final results = _References.executeFunction(
                  call.functionId,
                  call.args,
                );
                builder.mod.workerExecution(
                  // TODO(migrationv1): don't use big ints
                  workerIndex: call.workerIndex.toInt(),
                  results: results,
                );
              },
            );
          },
          cancelOnError: true,
          onError: completer.completeError,
        );

    return completer.future;
  }

  @override
  WasmInstanceFuel? fuel() => builder.fuel();

  @override
  Future<WasiFile?> wasiOpenFile(
    String path, {
    bool create = false,
    bool truncate = false,
    // bool directory = false,
    bool exclusive = false,
  }) async {
    if (builder.wasiConfig == null) return null;
    final wasi = builder.wasiConfig!;
    final dir = wasi.preopenedDirs.firstWhere(
      (element) => path.startsWith(element.wasmGuestPath),
      orElse: () => throw Exception('No preopened dir for $path'),
    );
    final filePath = path.substring(dir.wasmGuestPath.length);
    final fileUri = Uri.parse(dir.hostPath).resolve(filePath);
    final file = File.fromUri(fileUri);
    if (create) {
      await file.create(recursive: true, exclusive: exclusive);
    }
    final Uint8List bytes;
    if (truncate) {
      bytes = Uint8List(0);
      await file.writeAsBytes(bytes);
    } else {
      bytes = await file.readAsBytes();
    }
    return WasiFile(bytes);
  }

  @override
  Stream<Uint8List> get stderr {
    if (builder.wasiConfig == null) {
      throw Exception('Wasi is not enabled');
    } else if (builder.wasiConfig!.captureStderr == false) {
      throw Exception('Wasi is not capturing stderr');
    }
    return _stderr!;
  }

  @override
  Stream<Uint8List> get stdout {
    if (builder.wasiConfig == null) {
      throw Exception('Wasi is not enabled');
    } else if (builder.wasiConfig!.captureStdout == false) {
      throw Exception('Wasi is not capturing stdout');
    }
    return _stdout!;
  }

  @override
  void dispose() {
    builder.mod.dispose();
  }
}

class _Memory extends WasmMemory {
  final Memory memory;
  final GrainWasmModuleId module;
  PointerAndLength? _previous;
  late Uint8List _view;

  _Memory(this.memory, this.module);

  @override
  void grow(int deltaPages) {
    module.growMemory(memory: memory, pages: deltaPages);
  }

  @override
  int get lengthInBytes => lengthInPages * WasmMemory.bytesPerPage;

  @override
  int get lengthInPages => module.getMemoryPages(memory: memory);

  @override
  Uint8List get view {
    final ptrLen = module.getMemoryDataPointerAndLength(memory: memory);
    if (_previous?.length != ptrLen.length ||
        _previous!.pointer != ptrLen.pointer) {
      _previous = ptrLen;
      _view = ffi.Pointer<ffi.Uint8>.fromAddress(
        ptrLen.pointer,
      ).asTypedList(ptrLen.length);
    }
    return _view;
  }

  @override
  MemoryTy get type => module.getMemoryType(memory: memory);
}

class _SharedMemory extends WasmSharedMemory {
  final GrainWasmSharedMemory memory;

  _SharedMemory(this.memory);

  @override
  int atomicNotify(int addr, int count) {
    return memory.atomicNotify(addr: addr, count: count);
  }

  @override
  SharedMemoryWaitResult atomicWait32(int addr, int expected) {
    return memory.atomicWait32(addr: addr, expected: expected);
  }

  @override
  SharedMemoryWaitResult atomicWait64(int addr, int expected) {
    return memory.atomicWait64(addr: addr, expected: expected);
  }

  @override
  void grow(int deltaPages) {
    memory.grow(delta: deltaPages);
  }

  @override
  int get lengthInBytes => memory.dataSize();

  @override
  int get lengthInPages => memory.size();

  @override
  Uint8List get view {
    final address = memory.dataPointer();
    final pointer = ffi.Pointer<ffi.Uint8>.fromAddress(address);
    return pointer.asTypedList(lengthInBytes);
  }

  @override
  MemoryTy get type => memory.ty();
}

class _WasmFunction extends WasmFunction {
  const _WasmFunction(
    super.inner,
    this.func,
    this.module, {
    required super.params,
    required super.results,
    super.name,
    super.call,
  });

  final WFunc func;

  /// The module this function was exported from (needed for async calls).
  final GrainWasmModuleId module;

  /// Async variant: runs the guest call on the frb thread pool instead of
  /// blocking the calling isolate (v1 stage 1.4b). Host imports are then
  /// answered by a `HostCallEvent` service loop on the main isolate.
  ///
  /// Calls by export name: decoding a `RustOpaque<WFunc>` would run a Dart
  /// callback on the pool thread, which the VM rejects with "Cannot invoke
  /// native callback outside an isolate".
  @override
  Future<List<Object?>> callAsync([List<Object?>? args]) async {
    final exportName = name;
    if (exportName == null) {
      throw StateError('callAsync requires a named export');
    }
    final type = module.getFunctionType(func: func);
    final params = type.parameters;
    int i = 0;
    final mapped = args == null || args.isEmpty
        ? const <WasmVal>[]
        : args
              .map((v) => _fromWasmValueRaw(params[i++], v, module))
              .toList(growable: false);
    final result = await module.callFunctionByName(
      name: exportName,
      args: mapped,
    );
    if (result.isEmpty) return const [];
    return result
        .map((r) => _References.dartValueFromWasm(r, module))
        .toList(growable: false);
  }
}

class _Global extends WasmGlobal {
  final Global global;
  final GrainWasmModuleId module;

  _Global(this.global, this.module);

  @override
  Object? get() {
    final nativeValue = module.getGlobalValue(global: global);
    return _References.dartValueFromWasm(nativeValue, module);
  }

  @override
  void set(WasmValue value) {
    final nativeValue = _fromWasmValue(value, module);
    module.setGlobalValue(global: global, value: nativeValue);
  }

  @override
  GlobalTy get type => module.getGlobalType(global: global);
}

class _Table extends WasmTable {
  final Table table;
  final GrainWasmModuleId module;

  _Table(this.table, this.module);

  @override
  Object? get(int index) {
    final nativeValue = module.getTable(table: table, index: index);
    if (nativeValue == null) return null;
    return _References.dartValueFromWasm(nativeValue, module);
  }

  @override
  void set(int index, WasmValue value) {
    final nativeValue = _fromWasmValue(value, module);
    module.setTable(table: table, value: nativeValue, index: index);
  }

  @override
  int get length => module.getTableSize(table: table);

  @override
  int grow(int delta, WasmValue fillValue) {
    return module.growTable(
      table: table,
      delta: delta,
      value: _fromWasmValue(fillValue, module),
    );
  }

  @override
  TableTy get type => module.getTableType(table: table);
}
