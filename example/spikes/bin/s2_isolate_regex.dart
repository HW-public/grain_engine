// S2：独立 isolate 里跑灾难性回溯正则，验证 Isolate.kill() 能否硬超时。
// 这决定「正则是否有硬兜底」还是「只能靠输入长度闸」。
import 'dart:async';
import 'dart:isolate';

String evilRun(String input) {
  final re = RegExp(r'^(a+)+$');
  final m = re.firstMatch(input);
  return m == null ? 'no-match' : 'match:${m.group(0)?.length}';
}

Future<void> main() async {
  print('== S2: isolate-killed catastrophic regex ==');

  // 标定：主 isolate 上的指数增长（短输入，别真卡死）
  for (final n in [16, 18, 20, 22]) {
    final sw = Stopwatch()..start();
    evilRun('${'a' * n}!');
    print(
      'main-isolate len=$n -> ${(sw.elapsedMicroseconds / 1000).toStringAsFixed(1)} ms',
    );
  }
  print('');

  for (final n in [30, 60]) {
    final sw = Stopwatch()..start();
    final exitPort = ReceivePort();
    final controlPort = ReceivePort();
    final iso = await Isolate.spawn(
      _evilWorker,
      controlPort.sendPort,
      onExit: exitPort.sendPort,
      errorsAreFatal: true,
    );

    var exited = false;
    var gotDone = false;
    exitPort.listen((_) => exited = true);
    controlPort.listen((msg) {
      if (msg == 'done') gotDone = true;
    });

    await Future<void>.delayed(const Duration(milliseconds: 200));
    final exitedBeforeKill = exited || gotDone;

    if (!exited) {
      iso.kill(priority: Isolate.immediate);
    }
    // 等 exit 事件，最多 1s
    final deadline = DateTime.now().add(const Duration(seconds: 1));
    while (!exited && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    sw.stop();
    exitPort.close();
    controlPort.close();

    print(
      'len=$n: exited_before_kill=$exitedBeforeKill, '
      'exited_after_kill=${exited && !exitedBeforeKill}, '
      'elapsed=${sw.elapsedMilliseconds} ms',
    );
  }

  print('');
  print('VERDICT 解读：');
  print('  · exited_after_kill=true 且 elapsed ≈ 200-300ms → kill 能硬超时');
  print('  · exited_before_kill=false 且 elapsed ≈ 1200ms → kill 无效，需长度闸');
}

void _evilWorker(SendPort done) {
  evilRun('${'a' * 60}!');
  done.send('done');
}
