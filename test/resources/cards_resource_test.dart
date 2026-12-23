import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:puente_railway/puente_railway.dart';
import 'package:puente_railway/testing.dart';
import 'package:test/test.dart';

/// Answers every request with [body], and keeps the requests.
class _Canned implements PuenteTransport {
  _Canned(this.body);

  final Object body;
  final List<PuenteRequest> sent = [];

  @override
  Future<PuenteResponse> send(PuenteRequest request) async {
    sent.add(request);
    return PuenteResponse(
      statusCode: 200,
      headers: const {},
      body: jsonEncode(body),
    );
  }

  @override
  void close() {}
}

class _Seen extends PuenteObserver {
  _Seen();

  final List<Map<String, String>> headers = [];

  @override
  void onRequest(PuenteRequestEvent event) => headers.add(event.headers);
}

Map<String, dynamic> _card({
  String status = 'active',
  String? changingTo,
  List<Map<String, dynamic>> controls = const [],
  String? last4 = '0482',
}) =>
    <String, dynamic>{
      'id': '0b8f3c1e-6c1c-4a39-9c53-0f4f1f6f2f10',
      'kind': 'virtual',
      'status': status,
      'changing_to': changingTo,
      'controls': controls,
      'last4': last4,
      'test': true,
      'created_at': '2026-12-22T21:15:04.120394Z',
      'updated_at': '2026-12-22T21:15:04.131870Z',
      'cancelled_at': null,
    };

Matcher _refused(int status, String code) => throwsA(
      isA<ApiException>()
          .having((e) => e.statusCode, 'statusCode', status)
          .having((e) => e.code, 'code', code),
    );

void main() {
  group('the mock backend', () {
    late MockTransport mock;
    late CardsResource cards;

    setUp(() {
      mock = MockTransport(networkLatency: Duration.zero);
      cards = CardsResource(mock);
    });

    tearDown(() => mock.close());

    test('a card is issued, read, frozen, unfrozen and cancelled', () async {
      final card = await cards.issue(userId: 'ana');
      expect(card.status, PuenteCardStatus.active);
      expect(card.changingTo, isNull);
      expect(card.last4, matches(RegExp(r'^\d{4}$')));
      expect(card.isTest, isTrue);
      expect(card.isOpen, isTrue);
      expect(await cards.list(userId: 'ana'), [card]);
      expect(await cards.retrieve(card.id, userId: 'ana'), card);

      final steps = [
        (cards.freeze, PuenteCardStatus.frozen),
        (cards.unfreeze, PuenteCardStatus.active),
        (cards.cancel, PuenteCardStatus.cancelled),
      ];
      for (final (change, status) in steps) {
        final changed = await change(card.id, userId: 'ana');
        expect(changed.status, status);
        // Asking for the state it is in already changes nothing.
        expect(await change(card.id, userId: 'ana'), changed);
      }
      final over = await cards.retrieve(card.id, userId: 'ana');
      expect(over.isOpen, isFalse);
      expect(over.cancelledAt, isNotNull);
      for (final change in [cards.freeze, cards.unfreeze]) {
        await expectLater(
          change(card.id, userId: 'ana'),
          _refused(409, 'card_cancelled'),
        );
      }
    });

    test('each kind of payment is blocked and allowed on its own', () async {
      const kinds = [
        PuenteCardControlKind.international,
        PuenteCardControlKind.online,
        PuenteCardControlKind.contactless,
      ];
      List<PuenteCardControl> except(PuenteCardControlKind? blocked) => [
            for (final kind in kinds)
              PuenteCardControl(kind: kind, allowed: kind != blocked),
          ];
      final card = await cards.issue(userId: 'ana');
      expect(card.controls, except(null));
      Future<PuenteCard> set(PuenteCardControlKind kind, bool allowed) =>
          cards.setControl(card.id, kind, allowed: allowed, userId: 'ana');

      for (final kind in kinds) {
        final blocked = await set(kind, false);
        expect(blocked.controls, except(kind));
        expect(blocked.status, PuenteCardStatus.active);
        // Asking for what is already so changes nothing.
        expect(await set(kind, false), blocked);
        // A block outlives a freeze.
        final frozen = await cards.freeze(card.id, userId: 'ana');
        expect(frozen.controls, except(kind));
        await cards.unfreeze(card.id, userId: 'ana');
        expect((await set(kind, true)).controls, except(null));
      }

      await expectLater(
        set(PuenteCardControlKind.unknown, false),
        _refused(404, 'not_found'),
      );
      final over = await cards.cancel(card.id, userId: 'ana');
      expect(over.controls, isEmpty);
      await expectLater(
        set(PuenteCardControlKind.online, false),
        _refused(409, 'card_cancelled'),
      );
    });

    test('one open card each, and one card for each key', () async {
      final card = await cards.issue(userId: 'ana', idempotencyKey: 'tap-1');
      await expectLater(
        cards.issue(userId: 'ana', idempotencyKey: 'tap-2'),
        throwsA(
          isA<ApiException>()
              .having((e) => e.code, 'code', 'card_exists')
              .having((e) => e.body?['card_id'], 'card_id', card.id),
        ),
      );
      // Another person has a place of their own, and may use the same key.
      final other = await cards.issue(userId: 'luis', idempotencyKey: 'tap-1');
      expect(other.id, isNot(card.id));

      final over = await cards.cancel(card.id, userId: 'ana');
      final second = await cards.issue(userId: 'ana', idempotencyKey: 'tap-3');
      expect(await cards.list(userId: 'ana'), [second, over]);
      // The first key still names the first card, as it is now.
      expect(
        await cards.issue(userId: 'ana', idempotencyKey: 'tap-1'),
        over,
      );
    });

    test("another person's card is not found", () async {
      final card = await cards.issue(userId: 'ana');
      for (final call in [
        cards.retrieve,
        cards.freeze,
        cards.unfreeze,
        cards.cancel,
        (String id, {required String userId}) => cards.setControl(
              id,
              PuenteCardControlKind.online,
              allowed: false,
              userId: userId,
            ),
      ]) {
        await expectLater(
          call(card.id, userId: 'luis'),
          _refused(404, 'not_found'),
        );
      }
      expect(await cards.list(userId: 'luis'), isEmpty);
    });

    test('a signed-in person reaches only their own card', () async {
      final card = await cards.issue(userId: 'ana');
      mock.actingUserId = 'ana';
      expect(await cards.list(userId: 'ana'), [card]);
      for (final call in [
        () => cards.list(userId: 'luis'),
        () => cards.issue(userId: 'luis'),
        () => cards.freeze(card.id, userId: 'luis'),
      ]) {
        await expectLater(call(), _refused(403, 'user_mismatch'));
      }
    });

    test('cards can be off', () async {
      mock.cardsEnabled = false;
      await expectLater(
        cards.list(userId: 'ana'),
        _refused(503, 'cards_unavailable'),
      );
      await expectLater(
        cards.issue(userId: 'ana'),
        _refused(503, 'cards_unavailable'),
      );
    });
  });

  group('the wire', () {
    test('each call names the person and its own route', () async {
      final one = _Canned({'card': _card()});
      final cards = CardsResource(one);
      await cards.issue(userId: 'ana', idempotencyKey: 'tap-1');
      await cards.issue(userId: 'ana');
      await cards.retrieve('c1', userId: 'ana');
      await cards.freeze('c1', userId: 'ana');
      await cards.unfreeze('c1', userId: 'ana');
      await cards.cancel('c1', userId: 'ana');
      await cards.setControl(
        'c1',
        PuenteCardControlKind.online,
        allowed: false,
        userId: 'ana',
      );

      expect(one.sent.map((r) => '${r.method} ${r.path}'), [
        'POST /cards',
        'POST /cards',
        'GET /cards/c1',
        'POST /cards/c1/freeze',
        'POST /cards/c1/unfreeze',
        'POST /cards/c1/cancel',
        'PUT /cards/c1/controls/online',
      ]);
      expect(one.sent.last.body, {'allowed': false});
      expect(
        one.sent.map((r) => r.headers['X-Puente-User-Id']),
        everyElement('ana'),
      );
      expect(one.sent.first.idempotencyKey, 'tap-1');
      expect(one.sent[1].idempotencyKey, isNotEmpty);
    });

    test('an id that is not one is refused before anything is sent', () async {
      final wire = _Canned({'card': _card()});
      final cards = CardsResource(wire);
      for (final user in [
        '',
        '.',
        '..',
        '-_-',
        'a b',
        'ana\r\nX-Evil: 1',
        'ana\n',
        'á',
        'a' * 129,
      ]) {
        await expectLater(
          cards.issue(userId: user),
          throwsA(isA<InvalidArgumentException>()),
        );
      }
      await expectLater(
        cards.cancel('../transfers', userId: 'ana'),
        throwsA(isA<InvalidArgumentException>()),
      );
      expect(wire.sent, isEmpty);
    });

    // A copy that waited three times could arrive after a newer freeze.
    test('what lets a card pay is sent once, what stops it is repeated',
        () async {
      const online = PuenteCardControlKind.online;
      Future<PuenteCard> setOnline(CardsResource c, {required bool allowed}) =>
          c.setControl('c1', online, allowed: allowed, userId: 'ana');
      final calls = <(String, Future<PuenteCard> Function(CardsResource), int)>[
        ('unfreeze', (c) => c.unfreeze('c1', userId: 'ana'), 1),
        ('allow', (c) => setOnline(c, allowed: true), 1),
        ('block', (c) => setOnline(c, allowed: false), 3),
        ('freeze', (c) => c.freeze('c1', userId: 'ana'), 3),
        ('cancel', (c) => c.cancel('c1', userId: 'ana'), 3),
        ('issue', (c) => c.issue(userId: 'ana'), 3),
      ];
      final failures = <String, (http.Response Function(), Matcher)>{
        'no answer': (
          () => throw http.ClientException('connection reset'),
          isA<TransportException>(),
        ),
        'a 503': (
          () => http.Response('{"code":"issuer_unavailable"}', 503),
          isA<ApiException>(),
        ),
      };
      for (final MapEntry(key: name, value: (fail, error))
          in failures.entries) {
        for (final (call, send, times) in calls) {
          var sent = 0;
          final client = PuenteClient(
            config: PuenteConfig(
              environment: PuenteEnvironment.testnet,
              tokenProvider: () async => 'id-token',
              maxRetries: 2,
              baseRetryDelay: Duration.zero,
            ),
            innerHttpClient: MockClient((_) async {
              sent += 1;
              return fail();
            }),
          );
          await expectLater(send(client.cards), throwsA(error));
          expect(sent, times, reason: '$call, $name');
          client.close();
        }
      }
      const once = PuenteRequest(method: 'POST', path: '/x', autoRetry: false);
      expect(once.copyWith(path: '/y').autoRetry, isFalse);
    });

    test('a change in doubt is visible next to the last known state', () async {
      final cards = CardsResource(
        _Canned({'card': _card(status: 'frozen', changingTo: 'active')}),
      );
      final card = await cards.retrieve('c1', userId: 'ana');
      expect(card.status, PuenteCardStatus.frozen);
      expect(card.changingTo, PuenteCardStatus.active);
    });

    test('so is a control in doubt, and a new kind is no crash', () async {
      final cards = CardsResource(
        _Canned({
          'card': _card(
            controls: [
              {'control': 'online', 'allowed': false, 'changing_to': true},
              {'control': 'atm', 'allowed': true, 'changing_to': null},
            ],
          ),
        }),
      );
      final card = await cards.retrieve('c1', userId: 'ana');
      expect(card.controls, const [
        PuenteCardControl(
          kind: PuenteCardControlKind.online,
          allowed: false,
          changingTo: true,
        ),
        PuenteCardControl(kind: PuenteCardControlKind.unknown, allowed: true),
      ]);
    });

    test('a pending card has no digits, and a new status is no crash',
        () async {
      final cards = CardsResource(
        _Canned({
          'cards': [
            _card(status: 'pending', last4: null),
            _card(status: 'embossing', changingTo: 'mailed'),
          ],
        }),
      );
      final [pending, later] = await cards.list(userId: 'ana');
      expect(pending.status, PuenteCardStatus.pending);
      expect(pending.last4, isNull);
      expect(later.status, PuenteCardStatus.unknown);
      expect(later.changingTo, PuenteCardStatus.unknown);
      expect(later.isOpen, isTrue);
    });

    test('an answer with no list is an error, not "no card"', () async {
      final cards = CardsResource(_Canned({'data': <Object>[]}));
      await expectLater(
        cards.list(userId: 'ana'),
        throwsA(isA<DecodeException>()),
      );
    });

    test('an observer never sees the user id', () async {
      final seen = _Seen();
      final client = PuenteClient(
        config: PuenteConfig.testnet(tokenProvider: () async => 'id-token'),
        observer: seen,
        innerHttpClient: MockClient((request) async {
          expect(request.headers['x-puente-user-id'], '5215512345678');
          return http.Response(jsonEncode({'cards': <Object>[]}), 200);
        }),
      );
      addTearDown(client.close);
      expect(await client.cards.list(userId: '5215512345678'), isEmpty);
      expect(seen.headers.single['X-Puente-User-Id'], '***');
    });
  });
}
