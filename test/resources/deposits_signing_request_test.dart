import 'dart:convert';

import 'package:puente_railway/puente_railway.dart';
import 'package:test/test.dart';

/// How `deposits.prepare` reads the signing requests of its answer, what a
/// session read does with one that cannot be read, and what the text of a
/// signing request holds.
///
/// This file runs on the Dart VM and in a browser (`dart test -p chrome`),
/// so it holds no integer literal that JavaScript cannot represent exactly.

/// Answers every request with one prepared answer.
class _Answer implements PuenteTransport {
  _Answer(Object? body) : body = body is String ? body : jsonEncode(body);

  final String body;

  @override
  Future<PuenteResponse> send(PuenteRequest request) async => PuenteResponse(
        statusCode: 200,
        headers: const {'content-type': 'application/json'},
        body: body,
      );

  @override
  void close() {}
}

// Addresses kept for fiction.
const String _wallet = '0x2222222222222222222222222222222222222222';
const String _token = '0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913';
const String _router = '0x1111111111111111111111111111111111111111';

final String _approveData = '0x095ea7b3${'0' * 128}';
final String _routeData = '0x38ed1739${'0' * 192}';

/// The approval of a prepare answer, as the API sends it.
Map<String, Object?> _approval([Map<String, Object?> change = const {}]) => {
      'type': 'evm_erc20_approval',
      'chain_id': 8453,
      'token': _token,
      'spender': _router,
      'amount_minor': '100000000',
      'from': _wallet,
      'to': _token,
      'data': _approveData,
      'value': '0',
      ...change,
    };

/// The route transaction of a prepare answer, as the API sends it.
Map<String, Object?> _transaction([Map<String, Object?> change = const {}]) => {
      'type': 'evm_transaction',
      'chain_id': 8453,
      'from': _wallet,
      'to': _router,
      'data': _routeData,
      'value': '0',
      'gas_limit': '250000',
      'max_fee_per_gas': null,
      'max_priority_fee_per_gas': null,
      ...change,
    };

/// A prepare answer that carries [approval] and [transaction].
Map<String, Object?> _prepared({
  Map<String, Object?>? approval,
  Map<String, Object?>? transaction,
}) =>
    {
      'object': 'deposit_session',
      'id': 'dep_x',
      'status': 'prepared',
      'source_amount_minor': 100000000,
      'created_at': '2026-12-28T12:00:00.000Z',
      'provider_route_id': 'rt_1',
      'spender': _router,
      'approval': approval,
      'transaction': transaction ?? _transaction(),
    };

Future<PreparedDeposit> _prepare(Object? body) =>
    DepositsResource(_Answer(body)).prepare('dep_x', idempotencyKey: 'p-1');

/// A [DecodeException] of `prepare` that keeps the key, and whose text
/// names no address.
Matcher get _unreadable => throwsA(
      isA<DecodeException>()
          .having((e) => e, 'a PuenteException', isA<PuenteException>())
          .having((e) => e.target, 'target', 'PreparedDeposit')
          .having((e) => e.idempotencyKey, 'idempotencyKey', 'p-1')
          .having(
            (e) => '$e ${e.message} ${e.cause}',
            'text',
            allOf(
              isNot(contains(_wallet)),
              isNot(contains(_token)),
              isNot(contains(_router)),
            ),
          ),
    );

/// [body] with the key [field] taken out.
Map<String, Object?> _without(Map<String, Object?> body, String field) =>
    {...body}..remove(field);

void main() {
  group('deposits.prepare reads a good answer', () {
    test('the requests are handed over as they came', () async {
      final prepared = await _prepare(_prepared(approval: _approval()));
      expect(
        prepared.transaction,
        EvmTransactionSigningRequest(
          chainId: 8453,
          from: _wallet,
          to: _router,
          data: _routeData,
          value: '0',
          gasLimit: '250000',
        ),
      );
      expect(
        prepared.approval,
        EvmErc20ApprovalSigningRequest(
          chainId: 8453,
          token: _token,
          spender: _router,
          amountMinor: '100000000',
          from: _wallet,
          to: _token,
          data: _approveData,
          value: '0',
        ),
      );
      expect(prepared.spender, _router);
      expect(prepared.providerRouteId, 'rt_1');
    });

    test('an answer with no approval is good', () async {
      final prepared = await _prepare(_prepared());
      expect(prepared.approval, isNull);
      expect(prepared.transaction, isA<EvmTransactionSigningRequest>());
    });

    test('an address is read in any letter case', () async {
      const mixed = '0xAbCdEf0123456789aBcDeF0123456789ABCDEF01';
      for (final address in [
        mixed,
        mixed.toLowerCase(),
        '0x${mixed.substring(2).toUpperCase()}',
      ]) {
        final prepared = await _prepare(_prepared(
          approval: _approval({'from': address, 'to': address}),
          transaction: _transaction({'from': address, 'to': address}),
        ));
        final transaction =
            prepared.transaction as EvmTransactionSigningRequest;
        final approval = prepared.approval! as EvmErc20ApprovalSigningRequest;
        // As it came: the SDK does not change the letter case.
        expect([transaction.from, transaction.to], [address, address]);
        expect([approval.from, approval.to], [address, address]);
      }
    });

    test('a chain id is a number, or the digits of one', () async {
      for (final (sent, read) in <(Object, int)>[
        (8453, 8453),
        (1, 1),
        ('8453', 8453),
        ('1', 1),
      ]) {
        final prepared = await _prepare(_prepared(
          approval: _approval({'chain_id': sent}),
          transaction: _transaction({'chain_id': sent}),
        ));
        expect(
          (prepared.transaction as EvmTransactionSigningRequest).chainId,
          read,
          reason: '$sent',
        );
        expect(
          (prepared.approval! as EvmErc20ApprovalSigningRequest).chainId,
          read,
          reason: '$sent',
        );
      }
    });

    test('a quantity is kept as it came: decimal digits, or 0x hex', () async {
      // Past 64 bits: no number type holds it, the string does.
      const large = '123456789012345678901234567890';
      for (final quantity in [
        '0',
        '1',
        '250000',
        large,
        '0x0',
        '0x3d090',
        '0xDE0B6B3A7640000',
      ]) {
        final prepared = await _prepare(_prepared(
          approval: _approval({'amount_minor': quantity, 'value': quantity}),
          transaction: _transaction({
            'value': quantity,
            'gas_limit': quantity,
            'max_fee_per_gas': quantity,
            'max_priority_fee_per_gas': quantity,
          }),
        ));
        final transaction =
            prepared.transaction as EvmTransactionSigningRequest;
        expect(
          [
            transaction.value,
            transaction.gasLimit,
            transaction.maxFeePerGas,
            transaction.maxPriorityFeePerGas,
          ],
          everyElement(quantity),
        );
        final approval = prepared.approval! as EvmErc20ApprovalSigningRequest;
        expect([approval.amountMinor, approval.value], everyElement(quantity));
      }
    });

    test('a quantity that is absent stays absent', () async {
      for (final transaction in [
        _transaction({'gas_limit': null}),
        _without(_transaction(), 'gas_limit'),
        _without(_without(_transaction(), 'max_fee_per_gas'),
            'max_priority_fee_per_gas'),
      ]) {
        final read = (await _prepare(_prepared(transaction: transaction)))
            .transaction as EvmTransactionSigningRequest;
        expect(read.maxFeePerGas, isNull);
        expect(read.maxPriorityFeePerGas, isNull);
        expect(read.gasLimit, transaction['gas_limit']);
      }
      // No value is a value of 0, as before.
      final plain = (await _prepare(
        _prepared(transaction: _without(_transaction(), 'value')),
      ))
          .transaction as EvmTransactionSigningRequest;
      expect(plain.value, '0');
    });

    test('a transaction can have no call data: 0x alone', () async {
      final read = (await _prepare(
        _prepared(transaction: _transaction({'data': '0x'})),
      ))
          .transaction as EvmTransactionSigningRequest;
      expect(read.data, '0x');
    });

    test('a request of a type this build does not know is not checked',
        () async {
      final prepared = await _prepare(_prepared(
        transaction: {'type': 'evm_user_operation', 'chain_id': 0, 'to': ''},
      ));
      expect(prepared.transaction, isA<UnknownSigningRequest>());
      final solana = await _prepare(_prepared(
        transaction: {
          'type': 'solana_transaction',
          'network': 'devnet',
          'encoding': 'base64',
          'serialized_transaction': 'AAAA',
          'required_signers': ['SignerPubkey111'],
        },
      ));
      expect(solana.transaction, isA<SolanaTransactionSigningRequest>());
    });
  });

  group('deposits.prepare refuses a request that cannot be read', () {
    /// One malformed field, in the transaction and in the approval.
    Future<void> refused(String field, Object? value, {String? reason}) async {
      final change = {field: value};
      final name = reason ?? '$field: ${jsonEncode(value)}';
      await expectLater(
        _prepare(_prepared(transaction: _transaction(change))),
        _unreadable,
        reason: 'transaction, $name',
      );
      await expectLater(
        _prepare(_prepared(approval: _approval(change))),
        _unreadable,
        reason: 'approval, $name',
      );
    }

    /// The same, with the field left out of the request.
    Future<void> refusedWithout(String field) async {
      await expectLater(
        _prepare(_prepared(transaction: _without(_transaction(), field))),
        _unreadable,
        reason: 'transaction with no $field',
      );
      await expectLater(
        _prepare(_prepared(approval: _without(_approval(), field))),
        _unreadable,
        reason: 'approval with no $field',
      );
    }

    test('an address that is not 0x and 40 hex digits', () async {
      final digits = _router.substring(2);
      for (final field in ['to', 'from']) {
        await refusedWithout(field);
        for (final address in <Object?>[
          null,
          '',
          '0x',
          digits,
          '0X$digits',
          '0x${digits.substring(1)}',
          '0x${digits}0',
          '0x${digits.substring(1)}g',
          ' 0x$digits',
          '0x$digits ',
          '0x$digits\n',
          'wallet.eth',
          7,
          true,
          <Object?>[],
          {'address': _router},
        ]) {
          await refused(field, address);
        }
      }
    });

    test('call data that is not 0x and whole bytes of hex', () async {
      await refusedWithout('data');
      for (final data in <Object?>[
        null,
        '',
        '095ea7b3',
        '0X095ea7b3',
        '0x095ea7b',
        '0x0',
        '0x095ea7bg',
        '0x095ea7b3 ',
        '0x095ea7b3\n',
        7,
        <Object?>[],
      ]) {
        await refused('data', data);
      }
      // An approval is a call: it cannot have no call data.
      await expectLater(
        _prepare(_prepared(approval: _approval({'data': '0x'}))),
        _unreadable,
      );
    });

    test('a chain id that is not a positive whole number', () async {
      await refusedWithout('chain_id');
      for (final chainId in <Object?>[
        null,
        0,
        -1,
        -8453,
        1.5,
        '',
        '0',
        '-1',
        '+1',
        '1.5',
        '8453 ',
        ' 8453',
        '0x2105',
        'base',
        '1e3',
        // More digits than any chain has, or than a number holds exactly.
        '99999999999999999999999999',
        true,
        <Object?>[8453],
      ]) {
        await refused('chain_id', chainId);
      }
      // A number too large for any type, written as JSON allows.
      for (final chainId in ['1e400', '8453.5e0']) {
        final body = jsonEncode(_prepared(
          transaction: _transaction({'chain_id': 44625}),
        )).replaceFirst('"chain_id":44625', '"chain_id":$chainId');
        expect(body, contains('"chain_id":$chainId'));
        await expectLater(_prepare(body), _unreadable, reason: chainId);
      }
    });

    test('a quantity that is not decimal digits or 0x hex', () async {
      const wrong = <Object?>[
        '',
        '-1',
        '+1',
        '1.5',
        '1e18',
        '1,000',
        ' 1',
        '1 ',
        '1\n',
        '0x',
        '0X1',
        '0xzz',
        '0x-1',
        'max',
        // A number is not a string: it may have lost digits on the way.
        250000,
        0,
        -1,
        1.5,
        true,
        <Object?>['1'],
      ];
      for (final quantity in wrong) {
        // In both requests.
        await refused('value', quantity);
        for (final field in [
          'gas_limit',
          'max_fee_per_gas',
          'max_priority_fee_per_gas',
        ]) {
          await expectLater(
            _prepare(_prepared(transaction: _transaction({field: quantity}))),
            _unreadable,
            reason: '$field: ${jsonEncode(quantity)}',
          );
        }
        await expectLater(
          _prepare(_prepared(approval: _approval({'amount_minor': quantity}))),
          _unreadable,
          reason: 'amount_minor: ${jsonEncode(quantity)}',
        );
      }
    });

    test('an answer with no transaction, as before', () async {
      await expectLater(
        _prepare(_without(_prepared(), 'transaction')),
        _unreadable,
      );
      await expectLater(
        _prepare({..._prepared(), 'transaction': null}),
        _unreadable,
      );
    });

    test('a good transaction does not carry a bad approval', () async {
      await expectLater(
        _prepare(_prepared(approval: _approval({'to': ''}))),
        _unreadable,
      );
    });
  });

  group('a session read hands over a request that cannot be read', () {
    /// A deposit after its prepare, as `retrieve` and `list` give it.
    Map<String, Object?> session(
      String id, {
      String status = 'submitted',
      Map<String, Object?>? approval,
      Map<String, Object?>? transaction,
    }) =>
        {
          ..._prepared(approval: approval, transaction: transaction),
          'id': id,
          'status': status,
        };

    /// [request], as a session read hands it over when it cannot be read.
    Matcher asItCame(Map<String, Object?> request) =>
        isA<UnknownSigningRequest>()
            .having((r) => r.type, 'type', request['type'])
            .having((r) => r.payload, 'payload', request);

    // One request for each rule.
    final wrongTransactions = <String, Map<String, Object?>>{
      'a gas limit as a number': _transaction({'gas_limit': 250000}),
      'no address to call': _transaction({'to': ''}),
      'no sender': _without(_transaction(), 'from'),
      'half a byte of call data': _transaction({'data': '0x0'}),
      'a chain id of 0': _transaction({'chain_id': 0}),
      'a value with a sign': _transaction({'value': '-1'}),
    };
    final wrongApprovals = <String, Map<String, Object?>>{
      'an amount as a number': _approval({'amount_minor': 100000000}),
      'no token to call': _approval({'to': ''}),
      'no call data': _approval({'data': '0x'}),
      'a chain id that is a name': _approval({'chain_id': 'base'}),
    };

    test('deposits.list returns every session', () async {
      final wrong = _transaction({'gas_limit': 250000});
      final sessions = await DepositsResource(_Answer({
        'data': [
          session('dep_1'),
          session('dep_2', transaction: wrong),
          session('dep_3', status: 'credited', approval: _approval()),
        ],
      })).list();
      expect(sessions.map((s) => s.id), ['dep_1', 'dep_2', 'dep_3']);
      // A request that can be read is the typed one, as before.
      expect(sessions[0].transaction, isA<EvmTransactionSigningRequest>());
      expect(sessions[2].approval, isA<EvmErc20ApprovalSigningRequest>());
      expect(sessions[2].transaction, isA<EvmTransactionSigningRequest>());
      // The other one is handed over, and the rest of its session is read.
      expect(sessions[1].transaction, asItCame(wrong));
      expect(sessions[1].status, DepositStatus.submitted);
      expect(sessions[1].sourceAmountMinor, 100000000);
    });

    test('the deposit can still be followed', () async {
      final wrong = _transaction({'gas_limit': 250000});
      final deposits = DepositsResource(
        _Answer(session('dep_x', status: 'credited', transaction: wrong)),
      );
      final read = await deposits.retrieve('dep_x');
      expect(read.status, DepositStatus.credited);
      expect(read.transaction, asItCame(wrong));
      final watched = await deposits.watch('dep_x').toList();
      expect(watched.map((s) => s.status), [DepositStatus.credited]);
    });

    test('every call that answers with a session reads it so', () async {
      final wrong = _approval({'to': ''});
      final deposits = DepositsResource(
        _Answer(session('dep_x', approval: wrong)),
        environment: PuenteEnvironment.mock,
      );
      for (final call in <Future<DepositSession> Function()>[
        () => deposits.createSession(
              userId: 'u1',
              sourceNetwork: 'base',
              sourceAssetId: 'base:$_token',
              sourceWalletAddress: _wallet,
              sourceAmountMinor: 100000000,
            ),
        () => deposits.getQuote('dep_x'),
        () => deposits.reportSubmission(
              'dep_x',
              transactionHash: '0x${'ab' * 32}',
            ),
        () => deposits.sendMockEvent('dep_x', 'routing'),
        () => deposits.retrieve('dep_x'),
      ]) {
        final read = await call();
        expect(read.approval, asItCame(wrong));
        expect(read.transaction, isA<EvmTransactionSigningRequest>());
      }
    });

    test('for each rule, and deposits.prepare still refuses the same body',
        () async {
      for (final MapEntry(key: name, value: wrong)
          in wrongTransactions.entries) {
        final body = session('dep_x', status: 'prepared', transaction: wrong);
        final read = await DepositsResource(_Answer(body)).retrieve('dep_x');
        expect(read.transaction, asItCame(wrong), reason: name);
        await expectLater(_prepare(body), _unreadable, reason: name);
      }
      for (final MapEntry(key: name, value: wrong) in wrongApprovals.entries) {
        final body = session('dep_x', status: 'prepared', approval: wrong);
        final read = await DepositsResource(_Answer(body)).retrieve('dep_x');
        expect(read.approval, asItCame(wrong), reason: name);
        expect(read.transaction, isA<EvmTransactionSigningRequest>(),
            reason: name);
        await expectLater(_prepare(body), _unreadable, reason: name);
      }
    });

    test('such a request is not an EVM request, and its text is quiet',
        () async {
      final wrong = _transaction({'gas_limit': 250000});
      final read = await DepositsResource(
        _Answer(session('dep_x', transaction: wrong)),
      ).retrieve('dep_x');
      final request = read.transaction!;
      final kind = switch (request) {
        EvmTransactionSigningRequest() ||
        EvmErc20ApprovalSigningRequest() =>
          'evm',
        SolanaTransactionSigningRequest() => 'solana',
        UnknownSigningRequest() => 'unknown',
      };
      expect(kind, 'unknown');
      // The type is the one the server sent.
      expect(request.type, 'evm_transaction');
      for (final hidden in [_wallet, _router, _routeData]) {
        expect('$request $read', isNot(contains(hidden)), reason: hidden);
      }
      // It is written again as it came.
      expect(read.toJson()['transaction'], wrong);
      expect(DepositSession.fromJson(read.toJson()), read);
    });

    test('the models: a session hands it over, the request types refuse it',
        () {
      final wrong = _transaction({'to': ''}).cast<String, dynamic>();
      expect(() => PuenteSigningRequest.fromJson(wrong), throwsFormatException);
      expect(
        () => EvmTransactionSigningRequest.fromJson(wrong),
        throwsFormatException,
      );
      final body = session('dep_x', transaction: wrong).cast<String, dynamic>();
      expect(DepositSession.fromJson(body).transaction, asItCame(wrong));
      expect(() => PreparedDeposit.fromJson(body), throwsFormatException);
    });
  });

  group('the text of a signing request', () {
    // Figures that stand nowhere else in the text.
    const value = '777000777';
    const gasLimit = '250001';
    const maxFee = '31000000007';
    const tip = '1500000003';
    const amount = '123456789012345678901234567890';

    test('an EVM transaction: its type and chain, nothing else', () {
      final request = PuenteSigningRequest.fromJson(_transaction({
        'value': value,
        'gas_limit': gasLimit,
        'max_fee_per_gas': maxFee,
        'max_priority_fee_per_gas': tip,
      }).cast<String, dynamic>());
      final text = '$request';
      expect(text, contains('EvmTransactionSigningRequest'));
      expect(text, contains('8453'));
      for (final hidden in [
        _wallet,
        _router,
        _routeData,
        '38ed1739',
        value,
        gasLimit,
        maxFee,
        tip,
      ]) {
        expect(text, isNot(contains(hidden)), reason: hidden);
      }
      expect(text.toLowerCase(), isNot(contains('0x')));
    });

    test('an ERC-20 approval: its type and chain, nothing else', () {
      final request = PuenteSigningRequest.fromJson(_approval({
        'amount_minor': amount,
        'value': value,
      }).cast<String, dynamic>());
      final text = '$request';
      expect(text, contains('EvmErc20ApprovalSigningRequest'));
      expect(text, contains('8453'));
      for (final hidden in [
        _wallet,
        _token,
        _router,
        _approveData,
        '095ea7b3',
        amount,
        value,
      ]) {
        expect(text, isNot(contains(hidden)), reason: hidden);
      }
      expect(text.toLowerCase(), isNot(contains('0x')));
    });

    test('a Solana transaction: its type and network, nothing else', () {
      const serialized = 'AQABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fICE=';
      const signer = 'SignerPubkey1111111111111111111111111111111';
      final request = PuenteSigningRequest.fromJson(<String, dynamic>{
        'type': 'solana_transaction',
        'network': 'devnet',
        'encoding': 'base64',
        'serialized_transaction': serialized,
        'required_signers': [signer],
      });
      final text = '$request';
      expect(text, contains('SolanaTransactionSigningRequest'));
      expect(text, contains('devnet'));
      expect(text, isNot(contains(serialized)));
      expect(text, isNot(contains(signer)));
    });

    test('a request of an unknown type: its type, nothing else', () {
      final request = PuenteSigningRequest.fromJson(<String, dynamic>{
        'type': 'evm_user_operation',
        'chain_id': 8453,
        'sender': _wallet,
        'call_data': _routeData,
        'value': value,
      });
      final text = '$request';
      expect(text, contains('UnknownSigningRequest'));
      expect(text, contains('evm_user_operation'));
      for (final hidden in [_wallet, _routeData, value]) {
        expect(text, isNot(contains(hidden)), reason: hidden);
      }
    });
  });
}
