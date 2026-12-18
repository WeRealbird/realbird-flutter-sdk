import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:realbird/realbird.dart';

/// An asset bundle with realbird.yaml, or without it.
class FakeBundle extends CachingAssetBundle {
  FakeBundle({this.hasConfig = true});

  final bool hasConfig;
  int loads = 0;

  @override
  Future<ByteData> load(String key) async {
    loads++;
    if (!hasConfig) throw FlutterError('Unable to load asset: "$key".');
    const yaml =
        'app_id: 0190a1b2-0000-7000-8000-000000000001\n'
        'base_url: https://patches.example.com\n'
        'public_key: abc\n'
        'auto_update: false\n';
    return ByteData.sublistView(Uint8List.fromList(yaml.codeUnits));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a start that failed can be tried again, and every call gets the same instance', () async {
    // realbird.yaml forgotten in the assets: a build mistake, reported at once.
    await expectLater(Realbird.initialize(bundle: FakeBundle(hasConfig: false)), throwsFormatException);

    // Two calls at the same time (main() and a widget, say): one start, one instance, so
    // never two updaters downloading the same patch.
    final bundle = FakeBundle();
    final started = await Future.wait([Realbird.initialize(bundle: bundle), Realbird.initialize(bundle: bundle)]);
    expect(identical(started[0], started[1]), isTrue);
    expect(bundle.loads, 1);
    expect(identical(await Realbird.initialize(bundle: bundle), started[0]), isTrue);
    expect(identical(Realbird.instance, started[0]), isTrue);
  });
}
