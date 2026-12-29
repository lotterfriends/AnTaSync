import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:antasync_core/antasync_core.dart';
import 'package:antasync_core/src/api.dart';
import 'package:antasync_core/src/code_pairing.dart' show cleanDeviceName;
import 'package:antasync_core/src/cpace.dart';
import 'package:antasync_core/src/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:webcrypto/webcrypto.dart';

import 'support.dart';

/// A private key for P-256 from its number. BoringSSL adds the public one.
Future<EcdhPrivateKey> _scalar(String hex) => EcdhPrivateKey.importPkcs8Key(
  decodeHex('3041020100301306072a8648ce3d020106082a8648ce3d030107042730250201010420$hex'),
  EllipticCurve.p256,
);

Matcher _fails(PairingProblem problem) => throwsA(isA<PairingException>().having((e) => e.problem, 'problem', problem));

void main() {
  group('CPace', () {
    // From the appendix of draft-irtf-cfrg-cpace, "Test vector for CPace using group NIST P-256 and hash SHA-256".
    final sid = decodeHex('34b36454cab2e7842c389f7d88ecb7df');
    final ya = decodeHex(
      '041f12ad5fc65010a24fc04c86197109a36df0e9ce85a7479e1e1364692fdace17'
      'ea5a634e19c207a5d52ead6c6817a163cf2f2fe3406c5dfdfc2ecdf8e42c5e16',
    );
    final yb = decodeHex(
      '046a51180b6ebabaf5ed0af8cd786886d93342bcae4c158ce1617a0acc8ec35448'
      '6f9ed2e9210913206d1e3f5e463d2d320c4f1f5ce8b677a7e38a26f752bf8f84',
    );
    const secret = '3e0e2f8976fb8d0deee30aef4b5cd3631eed249af32f53d0dd009b5d7b8f6b6c';

    test('matches the test vectors of the draft', () async {
      final generator = await CPace.generator(
        utf8.encode('Password'),
        decodeHex('6f630b425f726573706f6e6465720b415f696e69746961746f72'),
        sid,
      );
      expect(
        encodeHex(generator),
        '04eee577320b1c241a79419fcde5718c2b63f81ef8717d56a57d2fb26b65a8beb6'
        '3573b52605efb32ff4cf31aaef9a92df84e4e8408cc6c7cf27a535aad2b38a56',
      );
      final a = await _scalar('37574cfbf1b95ff6a8e2d7be462d4d01e6dde2618f34f4de9df869b24f532c5d');
      final b = await _scalar('e5672fc9eb4e721f41d80181ec4c9fd9886668acc48024d33c82bb102aecba52');
      // The draft allows both points with this x coordinate.
      expect((await CPace.withScalar(a, generator, sid)).share.sublist(0, 33), ya.sublist(0, 33));
      expect((await CPace.withScalar(b, generator, sid)).share.sublist(0, 33), yb.sublist(0, 33));
      for (final (mine, theirs) in [(a, yb), (b, ya)]) {
        final public = await EcdhPublicKey.importRawKey(theirs, EllipticCurve.p256);
        expect(encodeHex(await mine.deriveBits(256, public)), secret);
      }
      final key = await CPace.keyOf(
        sid,
        decodeHex(secret),
        ya,
        yb,
        initiatorData: utf8.encode('ADa'),
        responderData: utf8.encode('ADb'),
      );
      expect(encodeHex(key), '9565ed286b6e3cf1f943fd31746f9a22935537025a1328d4980005ba984f0c39');
    });

    test('gives both sides the same key, but only with the same code and session', () async {
      Future<bool> agree(String codeB, {Uint8List? sidB, String contextB = 'x'}) async {
        final a = await CPace.start(code: '057123', context: 'x', sid: sid);
        final b = await CPace.start(code: codeB, context: contextB, sid: sidB ?? sid);
        final keyA = await a.key(theirs: b.share, initiator: a.share, responder: b.share);
        final keyB = await b.key(theirs: a.share, initiator: a.share, responder: b.share);
        return encodeHex(keyA) == encodeHex(keyB);
      }

      for (var i = 0; i < 20; i++) {
        expect(await agree('057123'), isTrue);
      }
      expect(await agree('057124'), isFalse);
      expect(await agree('057123', sidB: Uint8List(16)), isFalse);
      expect(await agree('057123', contextB: 'y'), isFalse);
    });

    test('refuses what is not a point on the curve', () async {
      final a = await CPace.start(code: '1', context: 'x', sid: sid);
      for (final bad in [
        Uint8List(0),
        Uint8List(1),
        Uint8List(65),
        Uint8List(65)..[0] = 4,
        Uint8List.fromList(yb)..[64] ^= 1,
        Uint8List.sublistView(yb, 0, 33)..[0] = 2,
      ]) {
        await expectLater(a.key(theirs: bad, initiator: a.share, responder: bad), throwsFormatException);
      }
    });
  });

  test('short codes can be typed in any form', () {
    for (final text in ['482-913-057', ' 482 913 057 ', '482913057']) {
      final code = ShortCode.tryParse(text)!;
      expect([code.slot, code.secret, '$code'], ['482', '913057', '482-913-057']);
    }
    for (final text in ['', '482-913-05', '482-913-0571', '482-913-05x', 'antasync1:123456789']) {
      expect(ShortCode.tryParse(text), isNull, reason: text);
    }
  });

  test('names of devices cannot confuse a terminal', () {
    expect(cleanDeviceName('  Anna’s phone 📱 '), 'Anna’s phone 📱');
    expect(cleanDeviceName('a\u001b[2Jb\nc\u202ed'), 'a [2Jb c d');
    expect(cleanDeviceName('\n'), 'Unknown device');
    expect(cleanDeviceName('x' * 100), '${'x' * 60}…');
  });

  group('with a server', () {
    late TestServer server;
    late TestDevice a;

    setUpAll(() async => server = await TestServer.start());
    tearDownAll(() => server.stop());
    setUp(() async => a = await TestDevice.first(server, 'Laptop'));

    /// What the server or somebody else on the way would see.
    Future<PairingCode> enter(Object code, {void Function()? onWaiting}) {
      final request = PairingRequest(server.url);
      addTearDown(request.close);
      return request.send(ShortCode.tryParse('$code')!, deviceName: 'Phone', onWaiting: onWaiting);
    }

    test('a short code brings a device into the vault once the user agrees', () async {
      final offer = await a.vault.offerPairing();
      addTearDown(offer.close);
      final entered = enter(offer.code);
      expect(await offer.request(), 'Phone');
      await offer.accept();
      final code = await entered;
      expect(code.masterKey, a.vault.keys.masterKey);

      final home = Directory.systemTemp.createTempSync('antasync-code-');
      addTearDown(() => home.deleteSync(recursive: true));
      final phone = await Vault.join(
        ConfigStore(p.join(home.path, 'config')),
        code: code,
        deviceName: 'Phone',
        folder: p.join(home.path, 'files'),
      );
      addTearDown(phone.close);
      expect([for (final d in await a.vault.devices()) d.name], unorderedEquals(['Laptop', 'Phone']));
      // It works once.
      await expectLater(enter(offer.code), _fails(PairingProblem.unknownCode));
    });

    test('lost responses do not ruin the pairing', () async {
      // Passes everything on, but drops the response to the first of each PUT.
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => proxy.close(force: true));
      final client = HttpClient(), dropped = <String>{};
      addTearDown(() => client.close(force: true));
      proxy.listen((request) async {
        final onwards = await client.openUrl(request.method, server.url.resolve('${request.uri}'));
        final auth = request.headers.value('authorization');
        if (auth != null) onwards.headers.set('authorization', auth);
        await onwards.addStream(request);
        final response = await onwards.close();
        final body = await response.expand((part) => part).toList();
        if (request.method == 'PUT' && dropped.add(request.uri.path)) {
          // What a proxy in front of the server says at times.
          if (request.uri.path.startsWith('/v1/pairings/')) {
            request.response.statusCode = 502;
            await request.response.close();
            return;
          }
          return (await request.response.detachSocket(writeHeaders: false)).destroy();
        }
        request.response
          ..statusCode = response.statusCode
          ..add(body);
        await request.response.close();
      });
      final url = Uri.parse('http://127.0.0.1:${proxy.port}');
      final offer = await PairingOffer.start(
        Api(url, a.vault.config.token),
        () async => (await a.vault.createPairingCode()).code,
      );
      addTearDown(offer.close);
      final entered = PairingRequest(url).send(offer.code, deviceName: 'Phone');
      expect(await offer.request(), 'Phone');
      expect(offer.mayHaveKey, isFalse);
      await offer.accept();
      expect((await entered).masterKey, a.vault.keys.masterKey);
      expect(dropped, hasLength(2));
    });

    test('a wrong code gets nothing, and ends the right one', () async {
      final offer = await a.vault.offerPairing();
      final wrong = '${offer.code.slot}${offer.code.secret == '000000' ? '000001' : '000000'}';
      final entered = expectLater(enter(wrong), _fails(PairingProblem.ended));
      await expectLater(offer.request(), _fails(PairingProblem.wrongCode));
      await entered;
      await expectLater(enter(offer.code), _fails(PairingProblem.unknownCode));
    });

    test('the user can refuse, or never answer', () async {
      final offer = await a.vault.offerPairing();
      final entered = expectLater(enter(offer.code), _fails(PairingProblem.ended));
      await offer.request();
      await offer.cancel();
      await entered;

      final request = PairingRequest(server.url);
      final second = await a.vault.offerPairing();
      final waiting = request.send(
        ShortCode.tryParse('${second.code}')!,
        deviceName: 'Phone',
        onWaiting: request.close,
      );
      await expectLater(waiting, _fails(PairingProblem.ended));
      await second.cancel();
    });

    test('the new device can cancel, and then gets no key', () async {
      final offer = await a.vault.offerPairing();
      addTearDown(offer.close);
      final request = PairingRequest(server.url);
      final waiting = expectLater(request.send(offer.code, deviceName: 'Phone'), _fails(PairingProblem.ended));
      await offer.request();
      expect(request.isCodeUsed, isTrue);
      await request.cancel();
      await waiting;
      await expectLater(offer.accept(), _fails(PairingProblem.ended));
    });

    test('a new code ends the one before', () async {
      final first = await a.vault.offerPairing();
      final waiting = expectLater(first.request(), _fails(PairingProblem.ended));
      final second = await a.vault.offerPairing();
      await waiting;
      first.close();
      await second.cancel();
    });

    test('a server that answers itself without the code is found out', () async {
      final api = Api(server.url, a.vault.config.token);
      addTearDown(api.close);
      final sid = randomBytes(16), id = encodeHex(sid);
      final fake = await CPace.start(code: '000000', context: 'antasync/v1/pair', sid: sid);
      final (:slot, expiresAt: _) = await api.createPairing(id, encodeBase64Url(fake.share));
      final entered = expectLater(enter('${slot}111111'), _fails(PairingProblem.wrongCode));
      final reply = (await api.pairingReply(id))!;
      final theirs = decodeBase64Url(reply.share);
      final key = await fake.key(theirs: theirs, initiator: fake.share, responder: theirs);
      await expectLater(
        open(await deriveBytes(key, utf8.encode('pair-request')), reply.box, 'antasync/v1/pair-request\u0000$id'),
        throwsA(isA<DecryptionException>()),
      );
      final box = await seal(
        await deriveBytes(key, utf8.encode('pair-answer')),
        jsonEncode({'k': encodeBase64Url(randomBytes(32)), 'i': 'x'}),
        'antasync/v1/pair-answer\u0000$id',
      );
      await api.answerPairing(id, box);
      await entered;
    });
  });

  test('an older server is recognized', () async {
    final old = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => old.close(force: true));
    old.listen((request) {
      final health = request.uri.path == '/v1/health';
      final signedIn = request.headers.value('authorization') != null;
      request.response
        ..statusCode = health ? 200 : (signedIn ? 404 : 401)
        ..write(health ? '{"name":"antasync","protocol":1}' : '{"error":"x"}')
        ..close();
    });
    final url = Uri.parse('http://127.0.0.1:${old.port}');
    final request = PairingRequest(url).send(ShortCode.tryParse('123456789')!, deviceName: 'Phone');
    await expectLater(request, _fails(PairingProblem.unsupported));
    final offer = PairingOffer.start(Api(url, 'token'), () => throw StateError('not needed'));
    await expectLater(offer, _fails(PairingProblem.unsupported));
  });
}
