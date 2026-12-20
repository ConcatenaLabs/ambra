import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ambra/src/data/leaf_service.dart';

void main() {
  test('native timeout closes, reopens, logs and permits later commands', () async {
    final service = LeafService.instance..open = true;
    final logs = <String>[];
    final oldPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) { logs.add(message ?? ''); };
    var closes = 0;
    var reopens = 0;
    var calls = 0;
    LeafService.debugClose = () { closes++; };
    LeafService.debugReopen = () async { reopens++; };
    LeafService.debugLibrary = (command, args) async {
      if (calls++ == 0) throw LeafRefusal('io', 'LEAF_COMMAND_TIMEOUT');
      return '{"result": []}';
    };
    try {
      await expectLater(service.run('coins'), throwsA(isA<LeafRefusal>().having((e) => e.message, 'message', contains('Reading'))));
      expect(await service.run('coins'), isEmpty);
      expect(await service.run('send'), isEmpty);
      expect(closes, 0);
      expect(reopens, 1);
      expect(logs.any((s) => s.contains('coins start')), isTrue);
      expect(logs.any((s) => s.contains(' ms timeout')), isTrue);
      expect(logs.any((s) => s.contains(' ms ok')), isTrue);
    } finally {
      service.open = false;
      LeafService.debugLibrary = null;
      LeafService.debugClose = null;
      LeafService.debugReopen = null;
      debugPrint = oldPrint;
    }
  });
  test('reopen timeout does not claim an unstarted write completed', () async {
    final service = LeafService.instance..open = true;
    LeafService.debugLibrary = (_, _) async => throw LeafRefusal('io', 'LEAF_COMMAND_TIMEOUT');
    LeafService.debugReopen = () async => throw LeafRefusal('io', 'LEAF_COMMAND_TIMEOUT');
    try {
      await expectLater(service.run('coins'), throwsA(isA<LeafRefusal>()));
      await expectLater(service.run('send'), throwsA(isA<LeafRefusal>()
          .having((e) => e.message, 'message', contains('has not started'))));
    } finally {
      LeafService.debugReopen = () async {};
      LeafService.debugLibrary = (_, _) async => '{"result": []}';
      await service.run('coins');
      service.open = false;
      LeafService.debugReopen = null;
      LeafService.debugLibrary = null;
    }
  });
  test('write and unknown timeout outcomes remain uncertain', () {
    expect(leafTimeoutWords('send'), contains('Check your balance and history'));
    expect(leafTimeoutWords('unknown'), contains('may have completed'));
  });
}
