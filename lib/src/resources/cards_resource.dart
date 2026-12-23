import '../exceptions/invalid_argument_exception.dart';
import '../exceptions/transport_exception.dart';
import '../models/puente_card.dart';
import '../transport/puente_request.dart';
import '../transport/puente_response.dart';
import 'resource_base.dart';

/// `/v1/cards`: the virtual card of one person.
///
/// Every call names the person whose card it is as `userId` (their wallet's
/// user id), sent as `X-Puente-User-Id`. With a user's own ID token it must
/// be one of that user's ids.
///
/// [issue] never makes a second card, and asking for what is already so
/// changes nothing. But a change has no idempotency key: a copy of an old
/// request that arrives after a newer one undoes the newer one. So the SDK
/// sends [unfreeze], and [setControl] with `allowed: true`, only once,
/// whatever `PuenteConfig.maxRetries` says. When one of them throws a
/// [TransportException] or `issuer_unavailable`, read the card again and
/// let the person decide; do not repeat the call in the background.
/// [freeze], [cancel] and a block are repeated as usual: the late copy of
/// one can only stop a payment.
///
/// Refusals are `ApiException`s with a stable `code`: `card_exists`,
/// `card_pending`, `card_cancelled`, `card_busy`, `card_refused`,
/// `kyc_required`, `not_found`, `cards_unavailable` (cards are off on this
/// server) and `issuer_unavailable` (the issuer did not confirm: read the
/// card again, and see [PuenteCard.changingTo]).
class CardsResource extends ResourceBase {
  /// Build a [CardsResource]. Normally accessed as `client.cards`.
  CardsResource(super.transport);

  /// Ask for a virtual card, or finish one that is still
  /// [PuenteCardStatus.pending].
  ///
  /// Keep [idempotencyKey] for one tap of the person: the key that made a
  /// card always answers with that card, as it is now. Another key can
  /// finish a pending card, but does not own it: sent again, it is refused
  /// with `card_exists`, with the card's id in `ApiException.body`
  /// (`card_id`).
  Future<PuenteCard> issue({
    required String userId,
    String? idempotencyKey,
  }) async {
    final key = idempotencyKey ?? newIdempotencyKey();
    final response = await request(PuenteRequest(
      method: 'POST',
      path: '/cards',
      headers: _actingAs(userId),
      body: const <String, dynamic>{'kind': 'virtual'},
      idempotencyKey: key,
    ));
    return _card(response, idempotencyKey: key);
  }

  /// The person's cards, newest first. At most one is
  /// [PuenteCard.isOpen]; the others are cancelled.
  Future<List<PuenteCard>> list({required String userId}) async {
    final response = await request(PuenteRequest(
      method: 'GET',
      path: '/cards',
      headers: _actingAs(userId),
    ));
    // Strict on purpose: an answer with no list is an error, not "no card",
    // or an app would offer a new card to a person who has one.
    return decode(
      response,
      (json) => [
        for (final card in json['cards'] as List)
          PuenteCard.fromJson((card as Map).cast<String, dynamic>()),
      ],
      target: 'list of PuenteCard',
    );
  }

  /// One card of the person.
  Future<PuenteCard> retrieve(String id, {required String userId}) async =>
      _card(await request(PuenteRequest(
        method: 'GET',
        path: '/cards/${pathSegment(id, 'id')}',
        headers: _actingAs(userId),
      )));

  /// Freeze the card: it refuses payments until [unfreeze].
  Future<PuenteCard> freeze(String id, {required String userId}) =>
      _change(id, 'freeze', userId);

  /// Let a frozen card pay again. Sent once, never again by the SDK: a late
  /// copy could undo a newer [freeze].
  Future<PuenteCard> unfreeze(String id, {required String userId}) =>
      _change(id, 'unfreeze', userId, autoRetry: false);

  /// Cancel the card for good. The person can then ask for a new one.
  Future<PuenteCard> cancel(String id, {required String userId}) =>
      _change(id, 'cancel', userId);

  /// Block one kind of payment on the card, or allow it again. The other
  /// kinds stay as they are, and so does a freeze.
  ///
  /// [kind] is one of those in [PuenteCard.controls]; any other is refused
  /// with `not_found`. Allowing is sent once, as [unfreeze] is.
  Future<PuenteCard> setControl(
    String id,
    PuenteCardControlKind kind, {
    required bool allowed,
    required String userId,
  }) async =>
      _card(await request(PuenteRequest(
        method: 'PUT',
        path: '/cards/${pathSegment(id, 'id')}/controls/${kind.wire}',
        headers: _actingAs(userId),
        body: <String, dynamic>{'allowed': allowed},
        autoRetry: !allowed,
      )));

  Future<PuenteCard> _change(
    String id,
    String action,
    String userId, {
    bool autoRetry = true,
  }) async =>
      _card(await request(PuenteRequest(
        method: 'POST',
        path: '/cards/${pathSegment(id, 'id')}/$action',
        headers: _actingAs(userId),
        autoRetry: autoRetry,
      )));

  PuenteCard _card(PuenteResponse response, {String? idempotencyKey}) => decode(
        response,
        (json) => PuenteCard.fromJson(
          (json['card'] as Map).cast<String, dynamic>(),
        ),
        target: 'PuenteCard',
        idempotencyKey: idempotencyKey,
      );

  /// The server's characters and length for a user id, checked before
  /// anything is sent. One letter or digit at least: `..` names nobody.
  static final RegExp _userId =
      RegExp(r'^(?=.*[A-Za-z0-9])[A-Za-z0-9_.-]{1,128}$');

  Map<String, String> _actingAs(String userId) {
    if (!_userId.hasMatch(userId)) {
      throw InvalidArgumentException(
        'must be 1 to 128 letters, digits, "_", "-" or ".", '
        'with a letter or a digit',
        parameter: 'userId',
        value: userId,
      );
    }
    return <String, String>{'X-Puente-User-Id': userId};
  }
}
