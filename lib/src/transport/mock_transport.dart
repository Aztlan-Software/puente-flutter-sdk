import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:uuid/uuid.dart';

import '../exceptions/transport_exception.dart';
import '../models/currency.dart';
import '../models/money.dart';
import 'puente_request.dart';
import 'puente_response.dart';
import 'puente_transport.dart';

/// In-memory transport that serves canned responses for every route the
/// SDK calls. **Dev/test-only** — import it from
/// `package:puente_railway/testing.dart`, never ship it in a release
/// build (`PuenteClient` refuses `PuenteEnvironment.mock` in release
/// mode).
///
/// This is the SDK's `PuenteEnvironment.mock` backend and also the
/// default for unit tests. It is deterministic given a fixed seed, so
/// the same demo flow produces the same ids across runs.
///
/// ## Fixture policy (NOT production truth)
///
/// The mock performs **no financial computation of its own** beyond
/// emitting fixtures that follow the price list confirmed on 2026-12-26
/// (Aztlan-Software/Puente issue 111): $0 with no exchange margin between
/// Pesito accounts, and $0 for a standard withdrawal.
///
/// **This is ahead of the backend**, which adds US$1.00 to a `cross_border`
/// quote by default until that issue is done. An app must show the fee the
/// quote carries.
///
/// * Same-currency quotes → `p2p_same_region`, `fx_rate "1"`, destination
///   equals source, and a **zero** total fee (the backend's default
///   same-region policy).
/// * Cross-currency quotes → `cross_border`, a **zero** total fee, and a
///   destination amount converted at the fixed [_fixtureRates] table. A
///   transfer on one is paid out to a CLABE. The backend's `p2p_fx` type
///   (two accounts in two currencies) is not modelled.
///   [crossBorderFlatFeeUsdMinor] adds a flat fee, for a test of what an
///   app shows when a quote carries one.
/// * Fee-inclusive quotes (`fee_inclusive: true`) → the requested amount
///   is the total cost: a fee, if there is one, comes out of it (capped at
///   that amount, so an empty balance pays none), the remainder converts,
///   and `source_amount_minor` is that remainder.
/// * Quotes with `delivery: "own_balance"` → `balance_move`, always free
///   (not even [crossBorderFlatFeeUsdMinor] applies), at the same rates,
///   with what arrives rounded down.
/// * Quotes that stay between Pesito wallets (`p2p_same_region` and
///   `balance_move`) carry `arrival: "immediate"` and `cancellable: false`,
///   and a bank payout `arrival: null` and `cancellable: true`, as the
///   backend says of them. The mock still walks a P2P transfer through
///   [settlementLatency]; a move settles at once here too.
/// * Transfers always take their amounts and fees **verbatim from the
///   stored quote** they reference — the mock never recomputes them.
///
/// Real fees, FX rates, totals, and margins ALWAYS come from the Puente
/// backend quote; these fixtures exist only so offline demos and unit
/// tests exercise the same wire shapes the backend serves.
///
/// What's modelled:
/// * `POST /quotes` (alias `/quote`) — returns a quote in the current
///   backend shape (`quote_id`, `*_minor`, `fx_rate`, `fee_breakdown`, …)
///   plus the legacy keys, so old and new parsers both work.
/// * `POST /transfers` — accepts a `quote_id`, resolves the stored quote
///   (404 `quote_not_found` when unknown, 409 `quote_already_used` at any
///   age once it has paid, 409 `quote_expired` when past `expires_at`, then
///   422 `quote_purpose_mismatch` for a move's), and stores a
///   [Transfer]-shaped doc.
/// * `GET /transfers/:id` — returns the stored doc. Advances the status
///   from `pending` → `processing` → `settled` over [settlementLatency]
///   so demos see a real lifecycle.
/// * `GET /transfers/:id/receipt` — the settlement receipt (409-shaped
///   `receipt_unavailable: …` until settled), with a deterministic cNFT
///   fixture.
/// * `GET /users/:id/balances` and `POST /balance-moves` — what a person
///   holds, and moves between two of their own balances. Put money in with
///   [creditBalance] and read it with [balanceOf]. **Only moves touch these
///   balances**: a transfer on a `p2p_same_region` or `cross_border` quote,
///   and a deposit, leave them as they are. The checks of a move come in the
///   backend's order: who asks, the quote and whose it is, its kind, already
///   spent, expired, the limit ([moveLimitMinor]), the money. A quote of
///   another person is `404 quote_not_found`, as an id nobody has, whatever
///   its kind. The API answers `quote_party_mismatch` to a move only for a
///   person's own quote priced under another of their ids; the mock does not
///   play that case.
///   The mock knows whose a quote is when its request named a person
///   (`sender_user_id`, the header or [actingUserId]); a quote priced with
///   no person is taken for the caller's. An answer that is not 201 is never
///   stored under the key. [refuseNextMoveWith] and [loseNextMoveAnswer]
///   play the cases an app must survive. Not modelled: fixing the side that
///   arrives (`destination_amount_minor`), which the SDK never does, and the
///   deletion of old unspent quotes. A green test here proves nothing about
///   the backend.
/// * `GET /transfers` — returns the full list, newest first.
/// * `POST /transfers/:id/cancel` — flips to `cancelled` unless already
///   terminal.
/// * `POST /accounts`, `GET /accounts/:id`, `PATCH /accounts/:id`.
/// * `GET /clabe/:clabe` — returns a plausible bank-name lookup. CLABEs
///   ending in `00` are reported as `valid=false` for negative-path
///   testing.
/// * Onboarding/KYC (`/onboarding/*`, `/kyc/*`, `/wallet/readiness`,
///   `/me/personal-info*`) — mirrors the Puente KYC surface (migration
///   0012 + `kyc::router`): region policy (US/MX/BR; unsupported countries
///   come back calm with `supported=false`), profile validation
///   (underage → 422 `underage`, region-mismatched identifiers/documents
///   → 422, approved profiles → 409 `profile_locked`), versioned
///   consents, one-active-session semantics (`duplicate=true`), the mock
///   verification lifecycle driven by `POST /kyc/sessions/:id/mock-events`
///   (scenarios `document_captured | selfie_captured | processing |
///   approve | reject | manual_review | expire | error`; terminal → 409
///   `terminal_state`), backend-authoritative wallet readiness, and a
///   masked personal-info view (identifiers as type+last4, raw values
///   never echoed). Single-applicant semantics: the most recently created
///   applicant is "the" authenticated user; re-creating the same
///   `external_user_id` rotates the token (restart recovery). The mock
///   NEVER approves on its own — outcomes only move via mock-events.
/// * External-wallet deposits (`/deposit-assets`, `/deposit-sessions*`,
///   `/deposits`) — mirrors the Puente deposits wire contract
///   (`docs/deposits-external-wallet-design.md`): server-side asset
///   allowlist fixtures, per-user deterministic deposit addresses,
///   fixture route quotes (integer minor units; labeled NOT production
///   truth), prepare with exact-amount approval + route transaction
///   signing requests, submission acknowledgement, and a
///   [settlementLatency]-driven progression
///   `submitted → routing → destination_detected → credited`. Exceptional
///   paths are driven via `POST /deposit-sessions/:id/mock-events`
///   (scenarios `quote | prepared | submitted | routing | settle |
///   settle_finalized | underpay | wrong_asset | route_failed |
///   compliance_hold | compliance_release | credit | sweep |
///   quote_expired`), mirroring the VENDOR_MODE=mock backend. Error codes
///   are the design doc's stable vocabulary (`deposit_not_found`,
///   `quote_expired`, `quote_required`, `unsupported_asset`,
///   `capability_unavailable`, `amount_below_minimum`,
///   `amount_above_maximum`, `deposits_disabled`, `illegal_state`).
/// * Cards (`/cards`, `/cards/:id`, `/cards/:id/{freeze,unfreeze,cancel}`,
///   `/cards/:id/controls/{international,online,contactless}`):
///   test cards of the caller, one open card each (`409 card_exists`), with
///   the codes `card_cancelled`, `not_found` and `user_required`. The same
///   key answers with the card it made, as it is now. Here the header names
///   whose card it is and [actingUserId], when set, who is signed in: two
///   different ones are `403 user_mismatch`. Issuing is immediate; a card
///   that stays `pending` or in doubt (`changing_to`) is not modelled.
///   [cardsEnabled] turns them off.
/// * Idempotency: a `POST`/`PUT` that repeats an `Idempotency-Key` with
///   the same method, path and body replays the stored response; the same
///   key with a different method, path or body answers
///   `409 idempotency_key_reused` (the API's documented JSON error shape).
/// * Acting user: the caller is the `X-Puente-User-Id` request header, or
///   [actingUserId] when no header is sent. When the caller is known, a
///   request that names another user (`sender_user_id` or `user_id` in the
///   body, `user_id` in the query) answers `403 user_mismatch`: under the
///   API contract a request acts only for the user it is authenticated
///   as.
///   With [strictOwnership] on, a request that names a user while the
///   caller is unknown answers `400 user_required` too. `/balance-moves`
///   needs the header itself, once, whatever [actingUserId] says.
///
/// What's NOT modelled (and would mean the demo isn't testing the real
/// thing): rate limits, network jitter, server-side validation beyond
/// shape, real CETES / USDC ledger movement. For those, use the live
/// Puente backend.
class MockTransport implements PuenteTransport {
  /// Build a [MockTransport]. Pass [seed] for deterministic ids.
  MockTransport({
    int seed = 0,
    this.settlementLatency = const Duration(seconds: 2),
    this.networkLatency = const Duration(milliseconds: 80),
    Map<String, double>? exchangeRates,
    this.strictOwnership = false,
    this.actingUserId,
    this.crossBorderFlatFeeUsdMinor = 0,
  })  : assert(crossBorderFlatFeeUsdMinor >= 0, 'a fee is never negative'),
        _random = math.Random(seed),
        _uuid = const Uuid(),
        _rates = Map.unmodifiable(exchangeRates ?? _fixtureRates);

  /// Wall-clock delay between `pending` → `processing` → `settled`. The
  /// transport schedules a [Timer] when a transfer is created so reads
  /// after the latency reflect the next state.
  final Duration settlementLatency;

  /// Simulated per-request latency. Set to [Duration.zero] in unit tests
  /// for snappier runs.
  final Duration networkLatency;

  /// Refuse a request that names a user (a sender, a `user_id`) when the
  /// caller is unknown (no `X-Puente-User-Id` header and no
  /// [actingUserId]), with `400 user_required`.
  ///
  /// Off by default only because existing app tests send P2P transfers
  /// through the mock without saying who the caller is. New tests should
  /// turn it on: under the API contract the caller is the user the ID
  /// token belongs to, and a request on someone else's behalf is refused;
  /// a mock that accepts it hides that refusal.
  final bool strictOwnership;

  /// The signed-in user this mock acts for, standing in for the user the
  /// ID token belongs to. A request's `X-Puente-User-Id`
  /// header wins over it, except on `/cards` and for a person's balances and
  /// moves, which refuse a header that names someone else. Set it to "sign
  /// in" a different user mid-test.
  String? actingUserId;

  final Map<String, double> _rates;
  final math.Random _random;
  final Uuid _uuid;

  // In-memory stores keyed by id.
  final Map<String, Map<String, dynamic>> _quotes = {};
  final Map<String, Map<String, dynamic>> _transfers = {};
  final Map<String, Map<String, dynamic>> _accounts = {};
  final Map<String, Map<String, dynamic>> _applicants = {};
  final Map<String, String> _applicantIdByExternalId = {};
  final Map<String, Map<String, dynamic>> _kycSessions = {};
  final Map<String, Map<String, dynamic>> _deposits = {};
  final Map<String, List<Map<String, dynamic>>> _depositEvents = {};
  final Map<String, String> _depositAddressByUser = {};

  /// Cards by id, oldest first, and the card each (user, key) made.
  final Map<String, _MockCard> _cards = {};
  final Map<(String, String), String> _cardIdByKey = {};

  /// What each person holds. Only [creditBalance] and moves change it.
  final Map<String, Map<Currency, int>> _balances = {};

  /// Whose each `balance_move` quote is, and the move it made, by quote id.
  final Map<String, _MockMove> _moves = {};

  /// Whose each quote is, of any kind, by quote id. A quote priced with no
  /// person named has no entry.
  final Map<String, String> _quoteOwners = {};

  /// Dev toggle for the deposits master flag. Set `false` to make every
  /// deposit endpoint answer `503 deposits_disabled` — mirrors
  /// `DEPOSITS_ENABLED=false` on the backend.
  bool depositsEnabled = true;

  /// Set `false` to make every card route answer `503 cards_unavailable`,
  /// as a backend with `CARD_ISSUER` off does.
  bool cardsEnabled = true;

  /// The most a person can move out of one currency in 24 hours, in minor
  /// units of that currency; `null` for no limit. One figure for every
  /// currency: the backend has one for each, and a 30-day one as well.
  int? moveLimitMinor;

  /// Set `true` to lose the answer to the next move that is made, or
  /// replayed: the money moves, the answer is kept under the key, and the
  /// caller gets a [TransportException]. Goes back to `false` by itself. A
  /// refused move leaves it on.
  bool loseNextMoveAnswer = false;

  String? _refuseNextMoveWith;

  /// Refuse the next move with this code and change nothing, although it
  /// would have been made. Goes back to `null` by itself.
  ///
  /// It takes the place of the checks this mock has no data for, so it is
  /// read after "already spent" and "expired": `kyc_required`,
  /// `compliance_review`, `location_required`, `location_limit_exceeded`,
  /// `location_restricted`. `payment_in_progress` and `internal_error` work
  /// too, and so does every refusal the mock can give by itself.
  ///
  /// **A final answer stays final**, as in the API. After `quote_expired`
  /// the quote is dead: every later move on it answers `quote_expired`.
  /// After `quote_not_found` the quote is gone. `quote_purpose_mismatch` and
  /// `invalid_request` are also facts about the quote, and repeat for it.
  /// Every other code is given once, and the same call then moves the money.
  ///
  /// `in_progress` is not a code: it plays a first request that is still
  /// running under the same key. The answer is the API's `409` in plain
  /// text, "A request with this Idempotency-Key is already in progress",
  /// with no `code`. It is read before everything else, a stored answer
  /// too, by the next move that has a key and one person.
  ///
  /// Any other word is an [ArgumentError], and so are `quote_already_used`
  /// (that is never said of money that did not move) and
  /// `quote_party_mismatch` (the mock does not play it: the API sends it only
  /// for a person's own quote priced under another of their ids, and a quote
  /// of another person is `quote_not_found`).
  String? get refuseNextMoveWith => _refuseNextMoveWith;
  set refuseNextMoveWith(String? code) {
    if (code != null &&
        code != _inProgress &&
        !_moveRefusals.containsKey(code)) {
      throw ArgumentError.value(
          code, 'refuseNextMoveWith', 'not a refusal of a balance move');
    }
    _refuseNextMoveWith = code;
  }

  /// Put money in a person's balance, as a deposit would. Zero makes the
  /// row of an emptied balance.
  void creditBalance(String userId, Money amount) {
    if (amount.isNegative) {
      throw ArgumentError.value(amount, 'amount', 'must not be negative');
    }
    if (!_walletCurrencies.contains(amount.currency)) {
      throw ArgumentError.value(
          amount.currency.code, 'amount', 'no wallet holds this currency');
    }
    final held = _balances[userId]?[amount.currency] ?? 0;
    final after = Money.fromMinor(held, amount.currency) + amount;
    (_balances[userId] ??= {})[amount.currency] = after.minorUnits;
  }

  /// What a person holds in [currency], in minor units; `null` when they
  /// never had any.
  int? balanceOf(String userId, Currency currency) =>
      _balances[userId]?[currency];

  /// The applicant the mock treats as "the authenticated user" — the most
  /// recently created one (single-applicant semantics; see class doc).
  String? _currentApplicantId;

  // Idempotency map: idempotency-key → already-returned response body.
  final Map<String, _CachedResponse> _idempotencyCache = {};

  /// Quote ids that have already been used to create a transfer, so a
  /// second POST /transfers referencing the same quote returns
  /// 409 `quote_already_used` (mirrors the DB-enforced backend contract).
  final Set<String> _consumedQuotes = <String>{};

  // Timers we own; cancelled on close().
  final List<Timer> _timers = [];

  /// Dev fixture rates — the real rate ALWAYS comes from the backend
  /// quote. Fixed (never market-driven) so tests and demos are
  /// deterministic.
  ///
  /// Reais are anchored at **1 BRL = 3.45 MXN**, and the dollar legs are
  /// derived from that and the peso rate rather than chosen separately, so
  /// every route between the same two currencies prices alike.
  static const Map<String, double> _fixtureRates = <String, double>{
    'USD->MXN': 19.73,
    'MXN->USD': 1 / 19.73,
    'USD->USDC': 1.0,
    'USDC->USD': 1.0,
    'USDC->MXN': 19.73,
    'MXN->USDC': 1 / 19.73,
    'BRL->MXN': 3.45,
    'MXN->BRL': 1 / 3.45,
    'USD->BRL': 19.73 / 3.45,
    'BRL->USD': 3.45 / 19.73,
    'USDC->BRL': 19.73 / 3.45,
    'BRL->USDC': 3.45 / 19.73,
  };

  /// Flat fee on a cross-currency quote, in US cents. `0`, the confirmed
  /// price, unless a test asks for one; `100` is what the backend adds by
  /// default until Aztlan-Software/Puente issue 111 is done.
  ///
  /// A fee stays *denominated* in the source currency on the wire (matching
  /// the backend's `fee_breakdown.currency` contract), at the fixture rate:
  /// with `100`, a quote from pesos charges $19.73 MXN, never $1.00 MXN. The
  /// real fee ALWAYS comes from the backend quote.
  final int crossBorderFlatFeeUsdMinor;

  /// The currencies a balance can be in, in the order the backend lists
  /// them.
  static const List<Currency> _walletCurrencies = [
    Currency.usd,
    Currency.usdc,
    Currency.mxn,
    Currency.brl,
  ];

  /// The currencies a move can leave or reach.
  static const Set<Currency> _moveCurrencies = {
    Currency.usd,
    Currency.mxn,
    Currency.brl,
  };

  /// Every refusal of `POST /balance-moves`, by its code, but for
  /// `quote_already_used`, which names the transfer that was made.
  static const Map<String, _MockError> _moveRefusals = {
    // As the API words the four about who is asking: two in a sentence, one
    // with no `code` at all.
    'user_required': _MockError.coded(400, 'user_required',
        says: 'exactly one valid X-Puente-User-Id header is required'),
    'authentication_required': _MockError.coded(401, 'authentication_required',
        says: 'a valid merchant key is required'),
    'user_mismatch': _MockError.coded(403, 'user_mismatch'),
    'missing scope': _MockError.bare(403, 'missing scope: transfers:write'),
    'kyc_required': _MockError.coded(403, 'kyc_required'),
    'quote_not_found': _MockError.coded(404, 'quote_not_found'),
    'quote_expired': _MockError.coded(409, 'quote_expired'),
    'invalid_request':
        _MockError.coded(422, 'invalid_request', fields: {'field': 'quote_id'}),
    'quote_purpose_mismatch': _MockError.coded(422, 'quote_purpose_mismatch'),
    'insufficient_funds': _MockError.coded(422, 'insufficient_funds'),
    'location_required': _MockError.coded(422, 'location_required'),
    'location_limit_exceeded': _MockError.coded(422, 'location_limit_exceeded',
        fields: {'limit_minor': 100000, 'currency': 'USD'}),
    'limit_reached': _MockError.coded(429, 'limit_reached',
        fields: {
          'limit': 'balance_move_max_per_user_day',
          'retry_after_seconds': 3600,
        },
        retryAfterSeconds: 3600),
    'payment_in_progress':
        _MockError.coded(429, 'payment_in_progress', retryAfterSeconds: 1),
    'compliance_review': _MockError.coded(451, 'compliance_review'),
    'location_restricted': _MockError.coded(451, 'location_restricted'),
    'internal_error': _MockError.coded(500, 'internal_error'),
  };

  /// The refusals that are a fact about the quote: once given, they are the
  /// answer to every later move on it. `quote_not_found` is one too, and
  /// takes the quote away instead.
  static const Set<String> _finalRefusals = {
    'quote_expired',
    'quote_purpose_mismatch',
    'invalid_request',
  };

  /// The word that makes [refuseNextMoveWith] play a request still running.
  static const String _inProgress = 'in_progress';

  /// How long a mock quote stays valid. Mirrors the backend default.
  static const Duration _quoteTtl = Duration(minutes: 2);

  @override
  Future<PuenteResponse> send(PuenteRequest request) async {
    await Future<void>.delayed(networkLatency);

    final method = request.method.toUpperCase();
    final path = request.path;

    // A request may act only for its caller (see the class doc). Checked
    // before the idempotency replay so a stored response is never handed
    // to a different user.
    final ownershipRefusal = _checkActingUser(request);
    if (ownershipRefusal != null) return ownershipRefusal;

    // Idempotent replay for unsafe methods. The cache is keyed on the
    // Idempotency-Key and stores a fingerprint of the request (method,
    // path and body): the same request replays its stored response, and a
    // different request under the same key is 409
    // `idempotency_key_reused`. An app test therefore sees the same
    // refusal it would get from the API when it reuses a key by mistake.
    // `/cards` keeps its own keys: a replay there is the card as it is now.
    // The body of a move does not name the person, so their id is part of
    // the key, as it is in the API.
    final key = path == '/balance-moves' && request.idempotencyKey != null
        ? '${_headerUsers(request)} ${request.idempotencyKey}'
        : request.idempotencyKey;
    // A first request still running under this key: the API says so before
    // it looks at the quote, or at an answer it has stored.
    if (_refuseNextMoveWith == _inProgress &&
        method == 'POST' &&
        path == '/balance-moves' &&
        request.idempotencyKey != null &&
        _moveUserOf(request) != null) {
      _refuseNextMoveWith = null;
      return _textResponse(
        409,
        'A request with this Idempotency-Key is already in progress',
      );
    }
    String? fingerprint;
    if (key != null &&
        path != '/cards' &&
        (method == 'POST' || method == 'PUT')) {
      fingerprint = '$method $path ${request.encodedBody()}';
      final cached = _idempotencyCache[key];
      if (cached != null) {
        if (cached.fingerprint != fingerprint) {
          return _jsonResponse(409, <String, dynamic>{
            'error': 'this idempotency key was used for another request',
            'code': 'idempotency_key_reused',
          });
        }
        _maybeLoseMoveAnswer(request, cached.response);
        return PuenteResponse(
          statusCode: cached.response.statusCode,
          headers: {
            ...cached.response.headers,
            'idempotency-replayed': 'true',
          },
          body: cached.response.body,
        );
      }
    }

    try {
      final response = await _route(method, path, request);
      if (key != null && fingerprint != null) {
        _idempotencyCache[key] =
            _CachedResponse(response, clock.now(), fingerprint);
      }
      _maybeLoseMoveAnswer(request, response);
      return response;
    } on _MockError catch (e) {
      return _jsonResponse(e.statusCode, e.toJson(), headers: e.headers);
    }
  }

  /// Every `X-Puente-User-Id` of [request] (any case).
  static List<String> _headerUsers(PuenteRequest request) => [
        for (final entry in request.headers.entries)
          if (entry.key.toLowerCase() == 'x-puente-user-id') entry.value,
      ];

  /// The person a move is for: the one valid `X-Puente-User-Id` of
  /// [request], or `null` when it has none, or more than one.
  static String? _moveUserOf(PuenteRequest request) {
    final users = _headerUsers(request);
    return users.length == 1 && _userIdShape.hasMatch(users.single)
        ? users.single
        : null;
  }

  /// An answer in plain text, as the API's key layer gives.
  static PuenteResponse _textResponse(int status, String text) =>
      PuenteResponse(
        statusCode: status,
        headers: const {'content-type': 'text/plain; charset=utf-8'},
        body: text,
      );

  /// The caller for [request]: its `X-Puente-User-Id` header, otherwise
  /// [actingUserId].
  String? _callerOf(PuenteRequest request) =>
      _headerUsers(request).firstOrNull ?? actingUserId;

  /// Refuse a request that names a user other than the caller.
  PuenteResponse? _checkActingUser(PuenteRequest request) {
    final named = <String>{};
    final body = request.body;
    if (body is Map) {
      for (final field in const ['sender_user_id', 'user_id']) {
        final v = body[field];
        // An empty id names nobody, as in the API.
        if (v is String && v.isNotEmpty) named.add(v);
      }
    }
    final queryUser = request.query['user_id'];
    if (queryUser != null) named.add(queryUser);
    final pathUser = _balancesPath.firstMatch(request.path)?.group(1);
    if (pathUser != null) named.add(pathUser);
    // For a person's own balances the header is held to who is signed in.
    final signedIn = actingUserId;
    if (signedIn != null &&
        (pathUser != null ||
            request.path == '/balance-moves' ||
            (body is Map && body['delivery'] == 'own_balance'))) {
      named.add(signedIn);
    }
    if (named.isEmpty) return null;

    final caller = _callerOf(request);
    if (caller == null) {
      if (!strictOwnership) return null;
      return _jsonResponse(400, <String, dynamic>{
        'error': 'user_required',
        'message': 'the request names a user but the caller is unknown',
      });
    }
    if (named.any((u) => u != caller)) {
      return _jsonResponse(403, _moveRefusals['user_mismatch']!.toJson());
    }
    return null;
  }

  static final RegExp _balancesPath = RegExp(r'^/users/([^/]+)/balances$');

  Future<PuenteResponse> _route(
      String method, String path, PuenteRequest request) async {
    // /quotes (the backend also serves the /quote alias).
    if (method == 'POST' && (path == '/quotes' || path == '/quote')) {
      return _createQuote(request);
    }

    // /transfers + /transfers/:id (+ /cancel, /receipt)
    if (method == 'POST' && path == '/transfers') {
      return _createTransfer(request);
    }
    if (method == 'GET' && path == '/transfers') return _listTransfers(request);
    final transferIdMatch = RegExp(r'^/transfers/([^/]+)$').firstMatch(path);
    if (transferIdMatch != null) {
      if (method == 'GET') return _getTransfer(transferIdMatch.group(1)!);
    }
    final receiptMatch =
        RegExp(r'^/transfers/([^/]+)/receipt$').firstMatch(path);
    if (receiptMatch != null && method == 'GET') {
      return _transferReceipt(receiptMatch.group(1)!);
    }
    final cancelMatch = RegExp(r'^/transfers/([^/]+)/cancel$').firstMatch(path);
    if (cancelMatch != null && method == 'POST') {
      return _cancelTransfer(cancelMatch.group(1)!);
    }

    // /users/:id/balances + /balance-moves
    final balancesUser = _balancesPath.firstMatch(path)?.group(1);
    if (balancesUser != null && method == 'GET') {
      return _listBalances(balancesUser);
    }
    if (method == 'POST' && path == '/balance-moves') {
      return _createBalanceMove(request);
    }

    // /accounts
    if (method == 'POST' && path == '/accounts') return _createAccount(request);
    final accountIdMatch = RegExp(r'^/accounts/([^/]+)$').firstMatch(path);
    if (accountIdMatch != null) {
      final id = accountIdMatch.group(1)!;
      if (method == 'GET') return _getAccount(id);
      if (method == 'PATCH') return _updateAccount(id, request);
    }

    // /clabe/:clabe
    final clabeMatch = RegExp(r'^/clabe/([0-9]+)$').firstMatch(path);
    if (clabeMatch != null && method == 'GET') {
      return _lookupClabe(clabeMatch.group(1)!);
    }

    // Onboarding / KYC surface (mirrors Puente kyc::router).
    if (method == 'POST' && path == '/onboarding/applicants') {
      return _createApplicant(request);
    }
    if (method == 'GET' && path == '/onboarding/policy') {
      return _getPolicy(request);
    }
    if (path == '/onboarding/profile') {
      if (method == 'GET') return _getOnboardingProfile();
      if (method == 'PUT') return _updateOnboardingProfile(request);
    }
    if (method == 'POST' && path == '/onboarding/consents') {
      return _submitConsents(request);
    }
    if (method == 'POST' && path == '/kyc/sessions') {
      return _createKycSession();
    }
    if (method == 'GET' && path == '/kyc/sessions/current') {
      return _currentKycSession();
    }
    final mockEventMatch =
        RegExp(r'^/kyc/sessions/([^/]+)/mock-events$').firstMatch(path);
    if (mockEventMatch != null && method == 'POST') {
      return _kycMockEvent(mockEventMatch.group(1)!, request);
    }
    if (method == 'GET' && path == '/wallet/readiness') {
      return _walletReadiness();
    }
    if (method == 'GET' && path == '/me/personal-info') {
      return _personalInfo();
    }
    if (method == 'POST' && path == '/me/personal-info/correction-requests') {
      return _correctionRequest(request);
    }

    // External-wallet deposits surface (mirrors Puente deposits router).
    if (path == '/deposit-assets' ||
        path == '/deposits' ||
        path.startsWith('/deposit-sessions')) {
      return _routeDeposits(method, path, request);
    }

    if (path == '/cards' || path.startsWith('/cards/')) {
      return _routeCards(method, path, request);
    }

    return _jsonResponse(404, {
      'error': 'route_not_found',
      'message': 'mock transport has no handler for $method $path',
    });
  }

  // ---------------------------------------------------------------- quotes
  PuenteResponse _createQuote(PuenteRequest request) {
    final body = _decodeBody(request);
    if (body['delivery'] == 'own_balance') return _createMoveQuote(body);

    // Prefer the current backend keys; fall back to the legacy SDK shape.
    final Money src;
    if (body['source_amount_minor'] is int &&
        body['source_currency'] is String) {
      src = Money.fromMinor(
        body['source_amount_minor'] as int,
        Currency.fromCode(body['source_currency'] as String),
      );
    } else {
      src = _readMoney(body, 'source_amount');
    }
    final tgtCode =
        (body['destination_currency'] ?? body['target_currency']) as String?;
    if (tgtCode == null) {
      throw const _MockError(
          422, 'invalid_request', 'destination_currency required');
    }
    final tgtCurrency = Currency.fromCode(tgtCode);

    // Fixture policy: the confirmed prices, documented above.
    // Not production truth: the real backend decides fees, FX, and legs.
    final double? rate;
    final String fxRate;
    final int policyFlatFeeMinor;
    final String transferType;
    final String currencyLeg;
    if (src.currency == tgtCurrency) {
      // Same-region P2P fixture: zero fee, rate "1", destination == source.
      rate = null;
      fxRate = '1';
      policyFlatFeeMinor = 0;
      transferType = 'p2p_same_region';
      currencyLeg = 'USDC';
    } else {
      final pair = '${src.currency.code}->${tgtCurrency.code}';
      rate = _rates[pair];
      if (rate == null) {
        throw _MockError(
          422,
          'unsupported_pair',
          'mock transport has no fixture rate for $pair',
        );
      }
      fxRate = rate.toString();
      policyFlatFeeMinor = _usdAnchoredFlatFeeMinor(src.currency);
      transferType = 'cross_border';
      currencyLeg = tgtCurrency == Currency.mxn ? 'CETES' : 'USDC';
    }
    // Fee-inclusive: the requested amount is the total cost, and the fee
    // comes out of it before anything converts. The fee never exceeds that
    // total — an empty balance pays nothing, one below the fee pays itself.
    final feeInclusive = body['fee_inclusive'] == true;
    final flatFeeMinor = feeInclusive
        ? math.min(policyFlatFeeMinor, src.minorUnits)
        : policyFlatFeeMinor;
    // The principal is what converts; total cost is always principal + fee.
    final principal = feeInclusive
        ? Money.fromMinor(src.minorUnits - flatFeeMinor, src.currency)
        : src;
    final tgt = rate == null
        ? Money.fromMinor(principal.minorUnits, tgtCurrency)
        : _convert(principal, tgtCurrency, rate);
    // Whose it is: the sender it names, or else the caller.
    final sender = body['sender_user_id'];
    return _storeQuote(
      principal: principal,
      target: tgt,
      fxRate: fxRate,
      transferType: transferType,
      currencyLeg: currencyLeg,
      flatFeeMinor: flatFeeMinor,
      toWallet: transferType == 'p2p_same_region',
      id: 'qt_${_uuid.v4().replaceAll('-', '').substring(0, 12)}',
      owner:
          sender is String && sender.isNotEmpty ? sender : _callerOf(request),
    );
  }

  /// [amount] in [into] at a fixture rate, rounded down.
  static Money _convert(Money amount, Currency into, double rate) =>
      Money.fromMinor(
        (amount.minorUnits * into.scale * rate ~/ amount.currency.scale)
            .toInt(),
        into,
      );

  /// Keep a quote and answer with it. [toWallet]: the money stays between
  /// Pesito wallets, so it arrives at once and nothing can call it back. A
  /// bank payout has no arrival time to promise, and can be cancelled while it
  /// is `pending`.
  PuenteResponse _storeQuote({
    required Money principal,
    required Money target,
    required String fxRate,
    required String transferType,
    required String currencyLeg,
    required bool toWallet,
    required String id,
    String? owner,
    int flatFeeMinor = 0,
  }) {
    // Fixture components: fx-spread and vendor are always 0 in the mock.
    const fxSpreadFeeMinor = 0;
    const vendorFeeMinor = 0;
    final totalFeeMinor = flatFeeMinor + fxSpreadFeeMinor + vendorFeeMinor;
    final now = clock.now();
    final quote = <String, dynamic>{
      // Current backend shape (POST /v1/quotes response).
      'quote_id': id,
      'source_amount_minor': principal.minorUnits,
      'source_currency': principal.currency.code,
      'destination_amount_minor': target.minorUnits,
      'destination_currency': target.currency.code,
      'fx_rate': fxRate,
      'total_fee_minor': totalFeeMinor,
      'total_cost_minor': principal.minorUnits + totalFeeMinor,
      'expires_at': now.add(_quoteTtl).toUtc().toIso8601String(),
      'transfer_type': transferType,
      'currency_leg': currencyLeg,
      'fee_breakdown': <String, dynamic>{
        'flat_fee_minor': flatFeeMinor,
        'fx_spread_fee_minor': fxSpreadFeeMinor,
        'vendor_fee_minor': vendorFeeMinor,
        'total_fee_minor': totalFeeMinor,
        'currency': principal.currency.code,
      },
      'amount_basis': 'source',
      'kitty_id': null,
      'payment_request_id': null,
      'arrival': toWallet ? 'immediate' : null,
      'cancellable': !toWallet,
      // Legacy shape, kept alongside so older parsers keep working.
      'id': id,
      'source_amount': principal.toJson(),
      'target_amount': target.toJson(),
      'exchange_rate': double.parse(fxRate),
      'fee': Money.fromMinor(totalFeeMinor, principal.currency).toJson(),
      'created_at': now.toUtc().toIso8601String(),
    };
    _quotes[id] = quote;
    if (owner != null) _quoteOwners[id] = owner;
    return _jsonResponse(200, quote);
  }

  /// [crossBorderFlatFeeUsdMinor] expressed in [source] minor units at the
  /// fixture rate, floored the same way destination amounts are. Keeps the
  /// wire denomination in the source currency while anchoring the fee's
  /// VALUE to US dollars.
  int _usdAnchoredFlatFeeMinor(Currency source) {
    if (crossBorderFlatFeeUsdMinor == 0) return 0;
    if (source == Currency.usd) return crossBorderFlatFeeUsdMinor;
    final rate = _rates['USD->${source.code}'];
    if (rate == null) {
      throw _MockError(
        422,
        'unsupported_pair',
        'mock transport has no USD fixture rate for ${source.code}',
      );
    }
    return (crossBorderFlatFeeUsdMinor *
            source.scale *
            rate ~/
            Currency.usd.scale)
        .toInt();
  }

  // -------------------------------------------- balances + balance moves
  PuenteResponse _listBalances(String user) {
    final held = _balances[user] ?? const <Currency, int>{};
    return _jsonResponse(200, <String, dynamic>{
      'user_id': user,
      'balances': [
        for (final currency in _walletCurrencies)
          if (held[currency] case final minor?)
            {
              'currency': currency.code,
              'available_minor': minor,
              'decimals': currency.decimals,
            },
      ],
    });
  }

  /// `POST /quotes` with `delivery: "own_balance"`. Of two mistakes in one
  /// request the API names the one it looks at first; the order here is its.
  PuenteResponse _createMoveQuote(Map<String, dynamic> body) {
    Never refuse(String error) => throw _MockError.bare(422, error);

    final fromCode = body['source_currency'];
    final intoCode = body['destination_currency'];
    Currency supported(Object? code) {
      final currency = Currency.tryFromCode(code is String ? code : null);
      if (currency == null || !_moveCurrencies.contains(currency)) {
        refuse('unsupported currency: $code');
      }
      return currency;
    }

    final from = supported(fromCode);
    final into = supported(intoCode);
    if (from == into) {
      refuse('invalid_request: a balance move needs two currencies');
    }
    final minor = body['source_amount_minor'];
    if (minor is! int) {
      refuse('invalid_request: source_amount_minor or '
          'destination_amount_minor is required');
    }
    if (minor <= 0) refuse('source_amount_minor must be positive');
    final rate = _rates['${from.code}->${into.code}'];
    if (rate == null) {
      refuse('unsupported corridor: ${from.code} -> ${into.code}');
    }
    final amount = Money.fromMinor(minor, from);
    final target = _convert(amount, into, rate);
    if (target.minorUnits <= 0) {
      refuse('source_amount_minor is too small to convert');
    }
    final receiver = body['receiver_user_id'];
    if (receiver != null && receiver != '') {
      refuse('invalid_request: a balance move names no receiver');
    }
    final user = body['sender_user_id'];
    if (user is! String || user.isEmpty) {
      refuse('invalid_request: sender_user_id is required for a balance move');
    }
    final answer = _storeQuote(
      principal: amount,
      target: target,
      fxRate: _rateText(rate),
      transferType: 'balance_move',
      currencyLeg: from == Currency.mxn ? 'CETES' : 'USDC',
      toWallet: true,
      id: _uuid.v4(),
      owner: user,
    );
    _moves[answer.jsonObject['quote_id'] as String] = _MockMove(user, amount);
    return answer;
  }

  /// A rate as the API writes the one of a move: cut after eight decimals,
  /// with no zeros at the end. The two more that are cut take up what a
  /// `double` is off by.
  static String _rateText(double rate) {
    final text = rate.toStringAsFixed(10);
    return text
        .substring(0, text.length - 2)
        .replaceFirst(RegExp(r'\.?0+$'), '');
  }

  static final RegExp _userIdShape = RegExp(r'^[A-Za-z0-9_.-]{1,128}$');
  static final RegExp _uuidShape = RegExp(
      r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$',
      caseSensitive: false);

  /// `POST /balance-moves`. Everything here happens in one turn, so two
  /// requests never see each other half done.
  PuenteResponse _createBalanceMove(PuenteRequest request) {
    if (request.idempotencyKey == null) {
      return _textResponse(400, 'Missing Idempotency-Key');
    }
    final user = _moveUserOf(request);
    if (user == null) throw _moveRefusals['user_required']!;

    // Facts that never change come first.
    final quoteId = _decodeBody(request)['quote_id'];
    final quote = _quotes[quoteId];
    if (quoteId is! String || quote == null) {
      // Every quote of the API has a UUID; the mock's other quotes do not.
      throw quoteId is String && _uuidShape.hasMatch(quoteId)
          ? _moveRefusals['quote_not_found']!
          : _moveRefusals['invalid_request']!;
    }
    // Another person's quote is no quote at all, whatever its kind: the
    // answer does not say that the id exists.
    final owner = _quoteOwners[quoteId];
    if (owner != null && owner != user) throw _moveRefusals['quote_not_found']!;
    final move = _moves[quoteId];
    if (move == null) throw _moveRefusals['quote_purpose_mismatch']!;
    // A final answer stays final.
    final ended = move.refusal;
    if (ended != null) throw _moveRefusals[ended]!;
    // Before "expired": a repeat, days later, must hear that it moved.
    if (move.transferId != null) {
      throw _MockError.coded(409, 'quote_already_used', fields: {
        'outcome': 'done',
        'transfer_id': move.transferId,
      });
    }

    // Then what can change.
    final now = clock.now().toUtc();
    if (!now.isBefore(DateTime.parse(quote['expires_at'] as String))) {
      throw _moveRefusals['quote_expired']!;
    }
    final asked = _refuseNextMoveWith;
    if (asked != null) {
      _refuseNextMoveWith = null;
      if (asked == 'quote_not_found') {
        // Gone, as an old unspent quote is.
        _quotes.remove(quoteId);
        _moves.remove(quoteId);
        _quoteOwners.remove(quoteId);
      } else if (_finalRefusals.contains(asked)) {
        move.refusal = asked;
      }
      throw _moveRefusals[asked]!;
    }
    final amount = move.amount;
    final limit = moveLimitMinor;
    if (limit != null) {
      final dayAgo = now.subtract(const Duration(hours: 24));
      var moved = amount;
      for (final other in _moves.values) {
        if (other.userId == user &&
            other.amount.currency == amount.currency &&
            (other.movedAt?.isAfter(dayAgo) ?? false)) {
          moved += other.amount;
        }
      }
      if (moved.minorUnits > limit) throw _moveRefusals['limit_reached']!;
    }
    final held = balanceOf(user, amount.currency) ?? 0;
    if (held < amount.minorUnits) throw _moveRefusals['insufficient_funds']!;

    creditBalance(
      user,
      Money.fromMinor(
        quote['destination_amount_minor'] as int,
        Currency.fromCode(quote['destination_currency'] as String),
      ),
    );
    _balances[user]![amount.currency] = held - amount.minorUnits;
    final id = 'tx_${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
    move
      ..transferId = id
      ..movedAt = now;
    final at = now.toIso8601String();
    final stored = <String, dynamic>{
      'id': id,
      'status': 'settled',
      'source_amount': quote['source_amount'],
      'target_amount': quote['target_amount'],
      'receiver_clabe': null,
      'receiver_name': null,
      'memo': null,
      'reference': null,
      'created_at': at,
      'updated_at': at,
      'quote_id': quoteId,
      'transfer_type': quote['transfer_type'],
      'fee_breakdown': quote['fee_breakdown'],
    };
    _transfers[id] = stored;
    return _jsonResponse(201, stored);
  }

  /// Throw instead of returning [answer], when it is a move's and
  /// [loseNextMoveAnswer] asks for it.
  void _maybeLoseMoveAnswer(PuenteRequest request, PuenteResponse answer) {
    if (!loseNextMoveAnswer ||
        request.path != '/balance-moves' ||
        answer.statusCode != 201) {
      return;
    }
    loseNextMoveAnswer = false;
    throw TransportException(
      'mock transport: the answer to this move was lost',
      idempotencyKey: request.idempotencyKey,
    );
  }

  // ------------------------------------------------------------- transfers
  PuenteResponse _createTransfer(PuenteRequest request) {
    final body = _decodeBody(request);
    final quoteId = body['quote_id'] as String?;
    if (quoteId == null) {
      throw const _MockError(422, 'invalid_request', 'quote_id required');
    }

    // Resolve the referenced quote — amounts and fees come from it
    // verbatim; the mock NEVER recomputes them.
    final quote = _quotes[quoteId];
    if (quote == null) {
      throw _MockError(404, 'quote_not_found', 'quote $quoteId not found');
    }
    // Single-use quotes match the real backend contract (DB-enforced by
    // the unique index on external_transfers.metadata->>quote_id).
    // Marking on first consumption; any subsequent transfer against the
    // same quote_id gets a 409 quote_already_used just like the server.
    // Before "expired": a quote that has paid says so at any age.
    if (_consumedQuotes.contains(quoteId)) {
      throw _MockError(
          409, 'quote_already_used', 'quote $quoteId was already consumed');
    }
    final expiresAt = DateTime.parse(quote['expires_at'] as String);
    if (!clock.now().toUtc().isBefore(expiresAt) ||
        _moves[quoteId]?.refusal == 'quote_expired') {
      throw _MockError(
          409, 'quote_expired', 'quote $quoteId expired at $expiresAt');
    }
    // After "expired" here, and before it in `POST /balance-moves`.
    if (quote['transfer_type'] == 'balance_move') {
      throw _moveRefusals['quote_purpose_mismatch']!;
    }

    final receiverName = body['receiver_name'] as String?;
    if (receiverName == null || receiverName.trim().isEmpty) {
      throw const _MockError(422, 'invalid_request', 'receiver_name required');
    }
    final receiverClabe = body['receiver_clabe'] as String?;
    final memo = body['memo'] as String?;
    final transferType = quote['transfer_type'] as String;
    if (transferType == 'cross_border') {
      if (receiverClabe == null || receiverClabe.length != 18) {
        throw const _MockError(
            422, 'invalid_request', 'receiver_clabe must be 18 digits');
      }
    } else {
      // P2P mirrors the backend contract: both user ids are required.
      if (body['sender_user_id'] is! String ||
          body['receiver_user_id'] is! String) {
        throw const _MockError(422, 'invalid_request',
            'sender_user_id and receiver_user_id required for p2p transfers');
      }
    }

    final id = 'tx_${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
    final now = clock.now();
    final stored = <String, dynamic>{
      'id': id,
      'status': 'pending',
      // Verbatim from the quote — never recomputed here.
      'source_amount': <String, dynamic>{
        'amount': quote['source_amount_minor'],
        'currency': quote['source_currency'],
      },
      'target_amount': <String, dynamic>{
        'amount': quote['destination_amount_minor'],
        'currency': quote['destination_currency'],
      },
      if (receiverClabe != null) 'receiver_clabe': receiverClabe,
      'receiver_name': receiverName,
      if (memo != null) 'memo': memo,
      'created_at': now.toUtc().toIso8601String(),
      'updated_at': now.toUtc().toIso8601String(),
      'reference': null,
      'quote_id': quoteId,
      'transfer_type': transferType,
      'fee_breakdown': quote['fee_breakdown'],
      // Carried for the receipt route (harmless extra keys on the wire).
      'currency_leg': quote['currency_leg'],
      'fx_rate': quote['fx_rate'],
    };
    _consumedQuotes.add(quoteId);
    _transfers[id] = stored;

    // Advance status over real time so polling demos see a lifecycle.
    if (settlementLatency > Duration.zero) {
      _timers.add(Timer(settlementLatency ~/ 2, () {
        final doc = _transfers[id];
        if (doc == null || doc['status'] != 'pending') return;
        doc['status'] = 'processing';
        doc['updated_at'] = clock.now().toUtc().toIso8601String();
      }));
      _timers.add(Timer(settlementLatency, () {
        final doc = _transfers[id];
        if (doc == null || doc['status'] != 'processing') return;
        final settledAt = clock.now().toUtc().toIso8601String();
        doc['status'] = 'settled';
        doc['updated_at'] = settledAt;
        doc['settled_at'] = settledAt;
        doc['reference'] =
            'SPEI-${_random.nextInt(0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';
      }));
    } else {
      // No latency configured (unit tests) — settle synchronously.
      stored['status'] = 'settled';
      stored['settled_at'] = now.toUtc().toIso8601String();
      stored['reference'] = 'SPEI-MOCK';
    }

    return _jsonResponse(201, stored);
  }

  PuenteResponse _getTransfer(String id) {
    final doc = _transfers[id];
    if (doc == null) {
      throw _MockError(404, 'not_found', 'transfer $id not found');
    }
    return _jsonResponse(200, doc);
  }

  PuenteResponse _transferReceipt(String id) {
    final doc = _transfers[id];
    if (doc == null) {
      throw _MockError(404, 'not_found', 'transfer $id not found');
    }
    final status = doc['status'] as String;
    if (status != 'settled') {
      // 409 with the backend's `receipt_unavailable: …` error shape.
      throw _MockError(
        409,
        'receipt_unavailable: transfer $id is $status',
        'receipt unavailable: transfer $id is $status',
      );
    }
    final sourceCurrency = (doc['source_amount'] as Map)['currency'] as String;
    // What the answer to a move does not hold is on its quote. No collectible
    // is minted for one.
    final own = doc['transfer_type'] == 'balance_move';
    final priced = own ? _quotes[doc['quote_id']]! : doc;
    final suffix = id.length > 6 ? id.substring(id.length - 6) : id;
    return _jsonResponse(200, <String, dynamic>{
      'transaction_id': id,
      'status': 'settled',
      'transfer_type': doc['transfer_type'],
      'currency_leg': priced['currency_leg'],
      'source_amount': doc['source_amount'],
      'target_amount': doc['target_amount'],
      'fx_rate': priced['fx_rate'],
      'fee_breakdown': doc['fee_breakdown'],
      // Vendor-cost fixture: all zeros — real costs come from the backend.
      'vendor_costs': <String, dynamic>{
        'etherfuse_minor': 0,
        'network_minor': 0,
        'other_minor': 0,
        'currency': sourceCurrency,
      },
      'reference': doc['reference'],
      'memo': doc['memo'],
      'receiver_name': doc['receiver_name'],
      'created_at': doc['created_at'],
      'settled_at': doc['settled_at'] ?? doc['updated_at'],
      // Deterministic cNFT fixture.
      'cnft': own
          ? null
          : <String, dynamic>{
              'folio': 'PES-${suffix.toUpperCase()}',
              'asset_id': null,
              'metadata_uri': 'mock://receipts/$id',
              'mint_signature': null,
            },
    });
  }

  PuenteResponse _listTransfers(PuenteRequest request) {
    final limit = int.tryParse(request.query['limit'] ?? '20') ?? 20;
    final docs = _transfers.values.toList()
      ..sort((a, b) {
        final ai = a['created_at'] as String? ?? '';
        final bi = b['created_at'] as String? ?? '';
        return bi.compareTo(ai);
      });
    final slice = docs.take(limit).toList();
    return _jsonResponse(200, <String, dynamic>{'data': slice});
  }

  PuenteResponse _cancelTransfer(String id) {
    final doc = _transfers[id];
    if (doc == null) {
      throw _MockError(404, 'not_found', 'transfer $id not found');
    }
    final status = doc['status'] as String;
    if (status == 'settled' || status == 'failed' || status == 'cancelled') {
      throw _MockError(409, 'terminal_state', 'transfer $id is $status');
    }
    doc['status'] = 'cancelled';
    doc['updated_at'] = clock.now().toUtc().toIso8601String();
    return _jsonResponse(200, doc);
  }

  // -------------------------------------------------------------- accounts
  PuenteResponse _createAccount(PuenteRequest request) {
    final body = _decodeBody(request);
    final firstName = body['first_name'] as String?;
    final lastName = body['last_name'] as String?;
    final email = body['email'] as String?;
    final phone = body['phone'] as String?;
    if (firstName == null ||
        lastName == null ||
        email == null ||
        phone == null) {
      throw const _MockError(422, 'invalid_request',
          'first_name, last_name, email, phone required');
    }
    final id = 'acct_${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
    final now = clock.now();
    final stored = <String, dynamic>{
      'id': id,
      'first_name': firstName,
      'last_name': lastName,
      'email': email,
      'phone': phone,
      'kyc_tier': 'none',
      'created_at': now.toUtc().toIso8601String(),
    };
    _accounts[id] = stored;
    return _jsonResponse(201, stored);
  }

  PuenteResponse _getAccount(String id) {
    final doc = _accounts[id];
    if (doc == null) {
      throw _MockError(404, 'not_found', 'account $id not found');
    }
    return _jsonResponse(200, doc);
  }

  PuenteResponse _updateAccount(String id, PuenteRequest request) {
    final doc = _accounts[id];
    if (doc == null) {
      throw _MockError(404, 'not_found', 'account $id not found');
    }
    final body = _decodeBody(request);
    if (body['phone'] is String) doc['phone'] = body['phone'];
    return _jsonResponse(200, doc);
  }

  // ----------------------------------------------------------------- clabe
  PuenteResponse _lookupClabe(String clabe) {
    if (clabe.length != 18) {
      throw const _MockError(422, 'invalid_request', 'clabe must be 18 digits');
    }
    final prefix = clabe.substring(0, 3);
    final banks = <String, String>{
      '012': 'BBVA México',
      '014': 'Santander',
      '021': 'HSBC',
      '044': 'Scotiabank',
      '072': 'Banorte',
      '646': 'STP',
    };
    final bankName = banks[prefix] ?? 'Unknown Bank';
    // Suffix `00` flips invalid for negative-path testing.
    final valid = !clabe.endsWith('00') && banks.containsKey(prefix);
    return _jsonResponse(200, <String, dynamic>{
      'clabe': clabe,
      'bank_name': bankName,
      'bank_code': prefix,
      'valid': valid,
    });
  }

  // -------------------------------------------------- onboarding / kyc ----
  //
  // Fixture policy: mirrors the Puente backend DEFAULTS (kyc::policy
  // POLICY_VERSION 2026-12-22.1) — same error codes, same wire shapes,
  // same state machine. The mock never approves on its own; outcomes are
  // driven exclusively through /kyc/sessions/:id/mock-events, exactly like
  // the VENDOR_MODE=mock backend.

  /// Mirrors `kyc::policy::POLICY_VERSION`.
  static const String kycPolicyVersion = '2026-12-22.1';

  /// Mirrors `kyc::policy::DISCLOSURE_VERSION` for the US and MX. Older than
  /// the policy: adding Brazil changed no text anyone there had agreed to.
  static const String kycDisclosureVersion = '2026-07-07.1';

  /// The disclosure version of the BR policy. Brazil has its own disclosure
  /// set (`aviso_de_privacidade` among it), so it has its own version.
  static const String kycDisclosureVersionBr = '2026-12-22.1';

  /// The disclosure version of the policy for [residence] (alpha-2, any case).
  static String _disclosureVersionFor(String residence) =>
      residence.toUpperCase() == 'BR'
          ? kycDisclosureVersionBr
          : kycDisclosureVersion;

  static const List<String> _activeSessionStatuses = <String>[
    'session_created',
    'document_capture_started',
    'selfie_started',
    'processing',
  ];

  static const List<String> _lockedKycStatuses = <String>[
    'processing',
    'approved',
    'manual_review',
  ];

  Map<String, dynamic> _policyFixture(String residence) {
    final upper = residence.toUpperCase();
    final base = <String, dynamic>{
      'policy_version': kycPolicyVersion,
      'residence_country': upper,
      'min_age': 18,
      'disclosure_version': _disclosureVersionFor(upper),
      'intended_use_options': <Map<String, dynamic>>[
        {'id': 'family_support', 'manual_review': false},
        {'id': 'personal_expenses', 'manual_review': false},
        {'id': 'education', 'manual_review': false},
        {'id': 'medical', 'manual_review': false},
        {'id': 'business', 'manual_review': true},
        {'id': 'other', 'manual_review': false},
      ],
      'source_of_funds_options': <String>[
        'employment',
        'savings',
        'business_income',
        'family_gift',
        'government_benefits',
        'other',
      ],
      'expected_volume_bands': <Map<String, dynamic>>[
        {'id': 'under_500', 'manual_review': false},
        {'id': '500_2000', 'manual_review': false},
        {'id': '2000_10000', 'manual_review': false},
        {'id': 'over_10000', 'manual_review': true},
      ],
    };
    switch (upper) {
      case 'US':
        return <String, dynamic>{
          ...base,
          'supported': true,
          'region': 'us',
          'corridors': <String>['us_mx'],
          'document_options': <Map<String, dynamic>>[
            {
              'document_type': 'us_drivers_license',
              'issuing_countries': ['US'],
              'legal_review_status': 'approved_policy',
              'manual_review_required': false,
            },
            {
              'document_type': 'us_state_id',
              'issuing_countries': ['US'],
              'legal_review_status': 'approved_policy',
              'manual_review_required': false,
            },
            {
              'document_type': 'us_passport',
              'issuing_countries': ['US'],
              'legal_review_status': 'approved_policy',
              'manual_review_required': false,
            },
            {
              'document_type': 'mexican_passport',
              'issuing_countries': ['MX'],
              'legal_review_status': 'requires_legal_review',
              'manual_review_required': true,
            },
            {
              'document_type': 'foreign_passport',
              'issuing_countries': <String>[],
              'legal_review_status': 'requires_legal_review',
              'manual_review_required': true,
            },
            {
              'document_type': 'consular_id',
              'issuing_countries': ['MX'],
              'legal_review_status': 'mock_only',
              'manual_review_required': true,
            },
          ],
          'identifier_requirements': <Map<String, dynamic>>[
            {
              'identifier_type': 'ssn',
              'requirement': 'required_one_of',
              'reason_key': 'kycWhyTaxId',
              'legal_review_status': 'approved_policy',
            },
            {
              'identifier_type': 'itin',
              'requirement': 'required_one_of',
              'reason_key': 'kycWhyTaxId',
              'legal_review_status': 'requires_legal_review',
            },
          ],
          'disclosures': <Map<String, dynamic>>[
            _disclosure('terms_of_service', '/legal/terms'),
            _disclosure('privacy_policy', '/legal/privacy'),
            _disclosure('esign_consent', '/legal/esign'),
            _disclosure('remittance_terms', '/legal/remittance-terms'),
          ],
        };
      case 'MX':
        return <String, dynamic>{
          ...base,
          'supported': true,
          'region': 'mx',
          'corridors': <String>['mx_us', 'us_mx'],
          'document_options': <Map<String, dynamic>>[
            {
              'document_type': 'ine',
              'issuing_countries': ['MX'],
              'legal_review_status': 'approved_policy',
              'manual_review_required': false,
            },
            {
              'document_type': 'mexican_passport',
              'issuing_countries': ['MX'],
              'legal_review_status': 'approved_policy',
              'manual_review_required': false,
            },
          ],
          'identifier_requirements': <Map<String, dynamic>>[
            {
              'identifier_type': 'curp',
              'requirement': 'optional',
              'reason_key': 'kycWhyCurp',
              'legal_review_status': 'requires_legal_review',
            },
          ],
          'disclosures': <Map<String, dynamic>>[
            _disclosure('terms_of_service', '/legal/terms'),
            _disclosure('aviso_de_privacidad', '/legal/aviso-de-privacidad'),
          ],
        };
      case 'BR':
        // No Brazilian path has had its legal review, so every document goes
        // to a person even after the provider approves.
        return <String, dynamic>{
          ...base,
          'supported': true,
          'region': 'br',
          'corridors': <String>['br_br'],
          'document_options': <Map<String, dynamic>>[
            for (final type in const <String>[
              'brazilian_id',
              'cnh',
              'brazilian_passport',
              'crnm',
            ])
              {
                'document_type': type,
                'issuing_countries': ['BR'],
                'legal_review_status': 'requires_legal_review',
                'manual_review_required': true,
              },
          ],
          'identifier_requirements': <Map<String, dynamic>>[
            {
              'identifier_type': 'cpf',
              'requirement': 'required',
              'reason_key': 'kycWhyCpf',
              'legal_review_status': 'requires_legal_review',
            },
          ],
          'disclosures': <Map<String, dynamic>>[
            _disclosure('terms_of_service', '/legal/terms',
                version: kycDisclosureVersionBr),
            _disclosure('aviso_de_privacidade', '/legal/aviso-de-privacidade',
                version: kycDisclosureVersionBr),
          ],
        };
      default:
        return <String, dynamic>{
          ...base,
          'supported': false,
          'unsupported_reason': 'region_not_supported',
          'corridors': <String>[],
          'document_options': <Map<String, dynamic>>[],
          'identifier_requirements': <Map<String, dynamic>>[],
          'disclosures': <Map<String, dynamic>>[],
          'intended_use_options': <Map<String, dynamic>>[],
          'source_of_funds_options': <String>[],
          'expected_volume_bands': <Map<String, dynamic>>[],
        };
    }
  }

  static Map<String, dynamic> _disclosure(
    String id,
    String url, {
    String version = kycDisclosureVersion,
  }) =>
      <String, dynamic>{
        'id': id,
        'version': version,
        'required': true,
        'url_placeholder': url,
      };

  Map<String, dynamic> _requireApplicant() {
    final id = _currentApplicantId;
    final doc = id == null ? null : _applicants[id];
    if (doc == null) {
      throw const _MockError(
          401, 'applicant_auth_required', 'applicant auth required');
    }
    return doc;
  }

  PuenteResponse _createApplicant(PuenteRequest request) {
    final body = _decodeBody(request);
    final externalUserId = (body['external_user_id'] as String?)?.trim();
    if (externalUserId == null || externalUserId.isEmpty) {
      throw const _MockError(
          422, 'invalid_request', 'external_user_id must not be empty');
    }
    final phone = body['phone'] as String?;
    final email = body['email'] as String?;
    if (phone == null && email == null) {
      throw const _MockError(422, 'contact_required', 'provide phone or email');
    }

    final existingId = _applicantIdByExternalId[externalUserId];
    final token = 'pat_mock_${_uuid.v4().replaceAll('-', '')}'.substring(0, 40);
    final now = clock.now().toUtc().toIso8601String();
    if (existingId != null) {
      // Token rotation — the restart-recovery path, mirroring the backend
      // ON CONFLICT upsert.
      final doc = _applicants[existingId]!;
      doc['applicant_token'] = token;
      doc['phone'] = phone ?? doc['phone'];
      doc['email'] = email ?? doc['email'];
      doc['updated_at'] = now;
      _currentApplicantId = existingId;
      return _jsonResponse(201, <String, dynamic>{
        'applicant_id': existingId,
        'applicant_token': token,
        'kyc_status': doc['kyc_status'],
        'kyc_tier': doc['kyc_tier'],
        'created': false,
      });
    }

    final id = 'apl_${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
    _applicants[id] = <String, dynamic>{
      'id': id,
      'external_user_id': externalUserId,
      'applicant_token': token,
      'phone': phone,
      'email': email,
      'kyc_status': 'not_started',
      'kyc_tier': 'none',
      'requires_manual_review': false,
      'manual_review_reason': null,
      'profile': <String, dynamic>{},
      'sensitive_identifier': null, // {'type','last4'} — raw NEVER stored
      'document': null,
      'policy_version': null,
      'disclosure_version': null,
      'consent_at': null,
      'created_at': now,
      'updated_at': now,
    };
    _applicantIdByExternalId[externalUserId] = id;
    _currentApplicantId = id;
    return _jsonResponse(201, <String, dynamic>{
      'applicant_id': id,
      'applicant_token': token,
      'kyc_status': 'not_started',
      'kyc_tier': 'none',
      'created': true,
    });
  }

  PuenteResponse _getPolicy(PuenteRequest request) {
    var residence = request.query['residence_country'];
    if (residence == null) {
      final doc = _requireApplicant();
      residence = (doc['profile'] as Map<String, dynamic>)['residence_country']
          as String?;
      if (residence == null) {
        throw const _MockError(422, 'residence_country_required',
            'pass ?residence_country= or set it on the profile');
      }
    }
    if (residence.length != 2) {
      throw const _MockError(
          422, 'invalid_request', 'country must be a 2-letter ISO code');
    }
    return _jsonResponse(200, _policyFixture(residence));
  }

  static final RegExp _cpfPlain = RegExp(r'^\d{11}$');
  static final RegExp _cpfPrinted = RegExp(r'^\d{3}\.\d{3}\.\d{3}-\d{2}$');

  /// The 11 digits of [raw] if it is a real CPF in one of the two accepted
  /// shapes, else null. Mirrors the backend: only ASCII spaces around the
  /// value are dropped, then the value is `ddddddddddd` or `ddd.ddd.ddd-dd`.
  static String? _cpfDigits(String? raw) {
    if (raw == null) return null;
    var start = 0;
    var end = raw.length;
    while (start < end && raw.codeUnitAt(start) == 0x20) {
      start++;
    }
    while (end > start && raw.codeUnitAt(end - 1) == 0x20) {
      end--;
    }
    final trimmed = raw.substring(start, end);
    if (!_cpfPlain.hasMatch(trimmed) && !_cpfPrinted.hasMatch(trimmed)) {
      return null;
    }
    final digits = trimmed.replaceAll(RegExp(r'[.-]'), '');
    return _isCpf(digits) ? digits : null;
  }

  /// Mirrors `is_cpf` in the backend: 11 ASCII digits, not all equal, and
  /// both check digits valid (`sum mod 11`, below 2 gives 0, else `11 - r`).
  static bool _isCpf(String digits) {
    if (digits.length != 11) return false;
    final d = <int>[];
    for (final unit in digits.codeUnits) {
      if (unit < 0x30 || unit > 0x39) return false;
      d.add(unit - 0x30);
    }
    // Eleven equal digits pass the arithmetic and are never issued.
    if (d.every((x) => x == d[0])) return false;
    int checkDigit(int count) {
      var sum = 0;
      for (var i = 0; i < count; i++) {
        sum += d[i] * (count + 1 - i);
      }
      final r = sum % 11;
      return r < 2 ? 0 : 11 - r;
    }

    return d[9] == checkDigit(9) && d[10] == checkDigit(10);
  }

  PuenteResponse _updateOnboardingProfile(PuenteRequest request) {
    final doc = _requireApplicant();
    if (_lockedKycStatuses.contains(doc['kyc_status'] as String)) {
      throw const _MockError(409, 'profile_locked',
          'identity fields need review to change — submit a correction request');
    }

    final body = _decodeBody(request);
    const allowed = <String>{
      'legal_first_name', 'legal_middle_name', 'legal_last_name',
      'date_of_birth', 'address_line1', 'address_line2', 'address_city',
      'address_state', 'address_postal_code', 'address_country',
      'residence_country', 'region', 'transfer_corridor', 'intended_use',
      'source_of_funds', 'expected_volume_band', 'sensitive_identifier',
      'document', //
    };
    for (final key in body.keys) {
      if (!allowed.contains(key)) {
        // deny_unknown_fields — kyc_status/kyc_tier can't be smuggled in.
        throw _MockError(422, 'invalid_request', 'unknown field: $key');
      }
    }
    if (body.isEmpty) {
      throw const _MockError(422, 'empty_update', 'empty_update');
    }

    final profile = doc['profile'] as Map<String, dynamic>;
    final residence = (body['residence_country'] as String?)?.toUpperCase() ??
        profile['residence_country'] as String?;
    final needsPolicy = body.keys.any((k) => k != 'legal_middle_name');
    Map<String, dynamic>? policy;
    if (needsPolicy && residence != null) {
      policy = _policyFixture(residence);
      if (policy['supported'] != true) {
        throw const _MockError(422, 'region_not_supported',
            'Pesito is not available for this residence country yet');
      }
    }

    final reviewReasons = <String>[];

    if (body['date_of_birth'] is String) {
      final dob = DateTime.tryParse(body['date_of_birth'] as String);
      if (dob == null) {
        throw const _MockError(422, 'invalid_dob', 'expected YYYY-MM-DD');
      }
      final today = clock.now().toUtc();
      if (dob.isAfter(today)) {
        throw const _MockError(422, 'invalid_dob', 'invalid_dob');
      }
      var years = today.year - dob.year;
      if (today.month < dob.month ||
          (today.month == dob.month && today.day < dob.day)) {
        years -= 1;
      }
      if (years > 120) {
        throw const _MockError(422, 'invalid_dob', 'invalid_dob');
      }
      if (years < 18) {
        throw const _MockError(422, 'underage',
            'applicants must meet the minimum age for this region');
      }
    }

    if (body['region'] is String) {
      final expected = policy?['region'];
      if (expected == null || body['region'] != expected) {
        throw const _MockError(422, 'unsupported_region_combination',
            'region must match residence country');
      }
    }
    if (body['transfer_corridor'] is String) {
      final corridors =
          (policy?['corridors'] as List<dynamic>? ?? const <dynamic>[])
              .cast<String>();
      if (!corridors.contains(body['transfer_corridor'])) {
        throw const _MockError(422, 'invalid_corridor', 'invalid_corridor');
      }
    }
    void checkChoice(String field, String listKey) {
      final raw = body[field];
      if (raw is! String) return;
      final options = (policy?[listKey] as List<dynamic>? ?? const <dynamic>[])
          .cast<Map<String, dynamic>>();
      final match = options.where((o) => o['id'] == raw).toList();
      if (match.isEmpty) {
        throw _MockError(422, 'invalid_choice', 'invalid_choice: $field');
      }
      if (match.first['manual_review'] == true) {
        reviewReasons.add('${field}_review');
      }
    }

    checkChoice('intended_use', 'intended_use_options');
    checkChoice('expected_volume_band', 'expected_volume_bands');
    if (body['source_of_funds'] is String) {
      final options = (policy?['source_of_funds_options'] as List<dynamic>? ??
              const <dynamic>[])
          .cast<String>();
      if (!options.contains(body['source_of_funds'])) {
        throw const _MockError(
            422, 'invalid_choice', 'invalid_choice: source_of_funds');
      }
    }

    Map<String, dynamic>? maskedIdentifier;
    if (body['sensitive_identifier'] is Map) {
      final input =
          (body['sensitive_identifier'] as Map).cast<String, dynamic>();
      final type = input['type'] as String?;
      final raw = input['value'] as String?;
      final value = type == 'cpf'
          ? _cpfDigits(raw)
          : raw?.replaceAll(RegExp(r'[\s-]'), '');
      final requirements =
          (policy?['identifier_requirements'] as List<dynamic>? ??
                  const <dynamic>[])
              .cast<Map<String, dynamic>>();
      final req =
          requirements.where((r) => r['identifier_type'] == type).toList();
      if (req.isEmpty) {
        throw const _MockError(422, 'identifier_not_allowed',
            'this identifier is not collected for your region');
      }
      if (value == null || value.length < 4) {
        throw const _MockError(
            422, 'invalid_identifier_value', 'invalid_identifier_value');
      }
      if (req.first['legal_review_status'] == 'requires_legal_review') {
        reviewReasons.add('identifier_review');
      }
      // Raw value discarded here — only type + last4 are ever stored,
      // mirroring the backend's hash+last4 contract.
      maskedIdentifier = <String, dynamic>{
        'type': type,
        'last4': value.substring(value.length - 4),
      };
    }

    Map<String, dynamic>? document;
    if (body['document'] is Map) {
      final input = (body['document'] as Map).cast<String, dynamic>();
      final type = input['type'] as String?;
      final issuing = (input['issuing_country'] as String?)?.toUpperCase();
      final options =
          (policy?['document_options'] as List<dynamic>? ?? const <dynamic>[])
              .cast<Map<String, dynamic>>();
      final match = options.where((o) {
        if (o['document_type'] != type) return false;
        final countries =
            (o['issuing_countries'] as List<dynamic>).cast<String>();
        return countries.isEmpty || countries.contains(issuing);
      }).toList();
      if (match.isEmpty) {
        throw const _MockError(422, 'document_not_supported',
            'not an accepted ID for your region yet');
      }
      if (match.first['manual_review_required'] == true) {
        reviewReasons.add('document_review');
      }
      document = <String, dynamic>{'type': type, 'issuing_country': issuing};
    }

    // All validation passed — apply.
    final previousResidence = profile['residence_country'] as String?;
    if (needsPolicy &&
        residence != null &&
        previousResidence != null &&
        residence != previousResidence) {
      // A new residence means a new policy: the consent was given to another
      // disclosure set, and a stored corridor or document may not be offered
      // there. Clear what this request does not replace, so `missing` names it.
      doc['disclosure_version'] = null;
      doc['consent_at'] = null;
      if (body['transfer_corridor'] is! String) {
        profile.remove('transfer_corridor');
      }
      if (document == null) doc['document'] = null;
    }
    for (final key in const <String>[
      'legal_first_name', 'legal_middle_name', 'legal_last_name',
      'date_of_birth', 'address_line1', 'address_line2', 'address_city',
      'address_state', 'address_postal_code', 'address_country',
      'transfer_corridor', 'intended_use', 'source_of_funds',
      'expected_volume_band', //
    ]) {
      if (body[key] is String) profile[key] = body[key];
    }
    if (residence != null && needsPolicy) {
      profile['residence_country'] = residence;
      profile['region'] = policy?['region'];
      doc['policy_version'] = kycPolicyVersion;
    }
    if (maskedIdentifier != null) {
      doc['sensitive_identifier'] = maskedIdentifier;
    }
    if (document != null) doc['document'] = document;
    if (reviewReasons.isNotEmpty) {
      doc['requires_manual_review'] = true;
      doc['manual_review_reason'] = reviewReasons.join(',');
    }
    if (doc['kyc_status'] == 'not_started') {
      doc['kyc_status'] = 'in_progress';
    }
    doc['updated_at'] = clock.now().toUtc().toIso8601String();
    return _jsonResponse(200, _profileView(doc));
  }

  PuenteResponse _getOnboardingProfile() =>
      _jsonResponse(200, _profileView(_requireApplicant()));

  List<String> _profileMissing(Map<String, dynamic> doc) {
    final profile = doc['profile'] as Map<String, dynamic>;
    final missing = <String>[];
    for (final field in const <String>[
      'legal_first_name', 'legal_last_name', 'date_of_birth',
      'address_line1', 'address_city', 'address_postal_code',
      'address_country', 'residence_country', 'region', 'transfer_corridor',
      'intended_use', 'source_of_funds', 'expected_volume_band', //
    ]) {
      if (profile[field] == null) missing.add(field);
    }
    if (doc['document'] == null) missing.add('document');
    final residence = profile['residence_country'] as String?;
    if (residence != null) {
      final policy = _policyFixture(residence);
      final requirements = (policy['identifier_requirements'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      // A policy uses `required` or `required_one_of`, never both: one field
      // could not satisfy the two (`kyc::policy::identifier_satisfied`).
      final needed = requirements
          .where((r) =>
              r['requirement'] == 'required' ||
              r['requirement'] == 'required_one_of')
          .map((r) => r['identifier_type'])
          .toList();
      final provided =
          (doc['sensitive_identifier'] as Map<String, dynamic>?)?['type'];
      if (needed.isNotEmpty && !needed.contains(provided)) {
        missing.add('sensitive_identifier');
      }
    }
    return missing;
  }

  bool _consentCurrent(Map<String, dynamic> doc) {
    final residence = (doc['profile']
        as Map<String, dynamic>)['residence_country'] as String?;
    return residence != null &&
        doc['consent_at'] != null &&
        doc['disclosure_version'] == _disclosureVersionFor(residence);
  }

  Map<String, dynamic> _profileView(Map<String, dynamic> doc) {
    final profile = doc['profile'] as Map<String, dynamic>;
    final missing = _profileMissing(doc);
    final locked = _lockedKycStatuses.contains(doc['kyc_status'] as String);
    return <String, dynamic>{
      'applicant_id': doc['id'],
      'external_user_id': doc['external_user_id'],
      'kyc_status': doc['kyc_status'],
      'kyc_tier': doc['kyc_tier'],
      'requires_manual_review': doc['requires_manual_review'],
      'contact': <String, dynamic>{
        'phone': doc['phone'],
        'email': doc['email'],
      },
      'profile': <String, dynamic>{
        'legal_first_name': profile['legal_first_name'],
        'legal_middle_name': profile['legal_middle_name'],
        'legal_last_name': profile['legal_last_name'],
        'date_of_birth': profile['date_of_birth'],
        'address': <String, dynamic>{
          'line1': profile['address_line1'],
          'line2': profile['address_line2'],
          'city': profile['address_city'],
          'state': profile['address_state'],
          'postal_code': profile['address_postal_code'],
          'country': profile['address_country'],
        },
        'residence_country': profile['residence_country'],
        'region': profile['region'],
        'transfer_corridor': profile['transfer_corridor'],
        'intended_use': profile['intended_use'],
        'source_of_funds': profile['source_of_funds'],
        'expected_volume_band': profile['expected_volume_band'],
      },
      if (doc['sensitive_identifier'] != null)
        'sensitive_identifier': doc['sensitive_identifier'],
      if (doc['document'] != null) 'document': doc['document'],
      'consent': <String, dynamic>{
        'disclosure_version': doc['disclosure_version'],
        'consent_at': doc['consent_at'],
        'current': _consentCurrent(doc),
      },
      'policy_version': doc['policy_version'],
      'field_editability': locked ? 'review_required' : 'editable',
      'complete': missing.isEmpty,
      'missing': missing,
      'updated_at': doc['updated_at'],
    };
  }

  PuenteResponse _submitConsents(PuenteRequest request) {
    final body = _decodeBody(request);
    final version = body['disclosure_version'] as String?;
    final doc = _requireApplicant();
    final residence = (doc['profile']
        as Map<String, dynamic>)['residence_country'] as String?;
    if (residence == null) {
      throw const _MockError(422, 'residence_country_required',
          'set the profile region before consenting');
    }
    // The version is the one of the policy for the current residence.
    final policy = _policyFixture(residence);
    if (version != policy['disclosure_version']) {
      throw const _MockError(409, 'stale_disclosure_version',
          'refresh the policy and re-present disclosures');
    }
    final accepted = (body['accepted'] as List<dynamic>? ?? const <dynamic>[])
        .cast<String>();
    final required = (policy['disclosures'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .where((d) => d['required'] == true)
        .map((d) => d['id'] as String);
    final missing = required.where((id) => !accepted.contains(id)).toList();
    if (missing.isNotEmpty) {
      throw _MockError(422, 'consent_incomplete',
          'consent_incomplete: missing ${missing.join(",")}');
    }
    doc['disclosure_version'] = version;
    doc['consent_at'] = clock.now().toUtc().toIso8601String();
    doc['updated_at'] = doc['consent_at'];
    return _jsonResponse(200, <String, dynamic>{
      'disclosure_version': version,
      'consent_captured': true,
    });
  }

  Map<String, dynamic>? _activeSessionFor(String applicantId) {
    for (final s in _kycSessions.values) {
      if (s['applicant_id'] == applicantId &&
          _activeSessionStatuses.contains(s['status'] as String)) {
        return s;
      }
    }
    return null;
  }

  Map<String, dynamic> _sessionResponse(
    Map<String, dynamic> session,
    String kycStatus, {
    required bool duplicate,
    String? clientToken,
  }) =>
      <String, dynamic>{
        'session_id': session['id'],
        'provider': session['provider'],
        'provider_session_ref': session['provider_session_ref'],
        'status': session['status'],
        'failure_reason': session['failure_reason'],
        'kyc_status': kycStatus,
        'expires_at': session['expires_at'],
        'duplicate': duplicate,
        // The handoff fields travel together or not at all, mirroring
        // `attach_handoff` in Puente (`kyc/mod.rs`): a plain duplicate carries
        // exactly the eight keys above, so clients never see a null where they
        // do not expect a key.
        if (clientToken != null) ...<String, dynamic>{
          'client_token': clientToken,
          // The mock has a token but nothing to open with it — its lifecycle
          // advances through POST /kyc/sessions/{id}/mock-events. The backend
          // says `none` here for exactly this reason, and saying so beats
          // omitting the key and having the client read `unknown`, which means
          // "a surface this build predates" and would mask a real vendor change.
          'verification_surface': 'none',
          'provider_environment': 'mock',
        },
      };

  PuenteResponse _createKycSession() {
    final doc = _requireApplicant();
    final status = doc['kyc_status'] as String;
    if (status == 'approved') {
      throw const _MockError(409, 'already_approved', 'already_approved');
    }
    if (status == 'manual_review') {
      throw const _MockError(409, 'manual_review_pending',
          'verification is being reviewed — no new session needed');
    }
    final missing = _profileMissing(doc);
    if (missing.isNotEmpty) {
      throw _MockError(422, 'profile_incomplete',
          'profile_incomplete: missing ${missing.join(",")}');
    }
    if (!_consentCurrent(doc)) {
      throw const _MockError(
          422, 'consent_required', 'accept the current disclosures first');
    }
    final existing = _activeSessionFor(doc['id'] as String);
    if (existing != null) {
      return _jsonResponse(
          200, _sessionResponse(existing, status, duplicate: true));
    }
    final id = 'ksn_${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
    final ref = _uuid.v4().replaceAll('-', '').substring(0, 24);
    final now = clock.now().toUtc();
    final session = <String, dynamic>{
      'id': id,
      'applicant_id': doc['id'],
      'provider': 'mock',
      'provider_session_ref': ref,
      'status': 'session_created',
      'failure_reason': null,
      'expires_at': now.add(const Duration(minutes: 30)).toIso8601String(),
      'created_at': now.toIso8601String(),
    };
    _kycSessions[id] = session;
    doc['kyc_status'] = 'in_progress';
    return _jsonResponse(
      201,
      _sessionResponse(
        session,
        'in_progress',
        duplicate: false,
        clientToken: 'mock_session_token_$ref',
      ),
    );
  }

  PuenteResponse _currentKycSession() {
    final doc = _requireApplicant();
    Map<String, dynamic>? latest;
    for (final s in _kycSessions.values) {
      if (s['applicant_id'] != doc['id']) continue;
      if (latest == null ||
          (s['created_at'] as String)
                  .compareTo(latest['created_at'] as String) >
              0) {
        latest = s;
      }
    }
    if (latest == null) {
      throw const _MockError(404, 'no_session', 'no_session');
    }
    // Lazy expiry, mirroring the backend.
    if (_activeSessionStatuses.contains(latest['status'] as String) &&
        DateTime.parse(latest['expires_at'] as String)
            .isBefore(clock.now().toUtc())) {
      latest['status'] = 'expired';
      if (doc['kyc_status'] == 'in_progress' ||
          doc['kyc_status'] == 'processing') {
        doc['kyc_status'] = 'expired';
      }
    }
    return _jsonResponse(
        200,
        _sessionResponse(latest, doc['kyc_status'] as String,
            duplicate: false));
  }

  PuenteResponse _kycMockEvent(String sessionId, PuenteRequest request) {
    final doc = _requireApplicant();
    final session = _kycSessions[sessionId];
    if (session == null || session['applicant_id'] != doc['id']) {
      throw const _MockError(404, 'not_found', 'session not found');
    }
    final body = _decodeBody(request);
    final scenario = body['scenario'] as String?;
    const transitions = <String, String>{
      'document_captured': 'document_capture_started',
      'selfie_captured': 'selfie_started',
      'processing': 'processing',
      'approve': 'approved',
      'reject': 'rejected',
      'manual_review': 'manual_review',
      'expire': 'expired',
      'error': 'error',
    };
    final next = transitions[scenario];
    if (next == null) {
      throw const _MockError(422, 'unknown_scenario', 'unknown_scenario');
    }
    if (!_activeSessionStatuses.contains(session['status'] as String)) {
      throw const _MockError(409, 'terminal_state',
          'session already finished — create a new session to retry');
    }
    session['status'] = next;
    if (next == 'rejected') {
      session['failure_reason'] = body['reason'] as String? ?? 'mock_rejected';
    } else if (next == 'error') {
      session['failure_reason'] =
          body['reason'] as String? ?? 'mock_provider_error';
    }

    // Applicant-level consequence — identical to the backend's
    // applicant_status_after: policy-flagged paths NEVER auto-approve. The
    // verdict also rechecks the applicant as it is now, like the backend's
    // session transition: a Brazilian applicant, or a profile that is no
    // longer complete for its current policy, goes to a person.
    final requiresReview = doc['requires_manual_review'] == true ||
        (doc['profile'] as Map<String, dynamic>)['region'] == 'br' ||
        _profileMissing(doc).isNotEmpty;
    String kycStatus;
    var tier = 'none';
    switch (next) {
      case 'approved':
        if (requiresReview) {
          kycStatus = 'manual_review';
        } else {
          kycStatus = 'approved';
          tier = 'tier1';
        }
      case 'rejected':
        kycStatus = 'rejected';
      case 'manual_review':
        kycStatus = 'manual_review';
      case 'expired':
        kycStatus = 'expired';
      case 'processing':
        kycStatus = 'processing';
      default:
        kycStatus = 'in_progress';
    }
    doc['kyc_status'] = kycStatus;
    doc['kyc_tier'] = tier;
    doc['updated_at'] = clock.now().toUtc().toIso8601String();

    return _jsonResponse(200, <String, dynamic>{
      'session_id': session['id'],
      'status': next,
      'kyc_status': kycStatus,
    });
  }

  PuenteResponse _walletReadiness() {
    final doc = _requireApplicant();
    final missing = <String>[];
    if (_profileMissing(doc).isNotEmpty) missing.add('profile_incomplete');
    if (!_consentCurrent(doc)) missing.add('consent_required');
    if (doc['kyc_status'] != 'approved') missing.add('kyc_not_approved');
    return _jsonResponse(200, <String, dynamic>{
      'ready': missing.isEmpty,
      'kyc_status': doc['kyc_status'],
      'kyc_tier': doc['kyc_tier'],
      'missing': missing,
    });
  }

  PuenteResponse _personalInfo() {
    final doc = _requireApplicant();
    Map<String, dynamic>? latest;
    for (final s in _kycSessions.values) {
      if (s['applicant_id'] != doc['id']) continue;
      if (latest == null ||
          (s['created_at'] as String)
                  .compareTo(latest['created_at'] as String) >
              0) {
        latest = s;
      }
    }
    final view = _profileView(doc);
    view['verification'] = latest == null
        ? null
        : <String, dynamic>{
            'status': latest['status'],
            'provider': latest['provider'],
            'failure_reason': latest['failure_reason'],
          };
    view['manual_review'] = <String, dynamic>{
      'required': doc['requires_manual_review'],
      'pending': doc['kyc_status'] == 'manual_review',
    };
    return _jsonResponse(200, view);
  }

  PuenteResponse _correctionRequest(PuenteRequest request) {
    _requireApplicant();
    final body = _decodeBody(request);
    const correctable = <String>{
      'legal_name', 'date_of_birth', 'address', 'phone', 'email',
      'document', 'sensitive_identifier', 'residence_country', 'other', //
    };
    final field = body['field'] as String?;
    if (field == null || !correctable.contains(field)) {
      throw const _MockError(422, 'invalid_field', 'invalid_field');
    }
    final id = 'cor_${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
    return _jsonResponse(201, <String, dynamic>{'id': id, 'status': 'pending'});
  }

  // ------------------------------------------------- deposits (external) --
  //
  // Fixture policy: mirrors the Puente deposits backend DEFAULTS
  // (`docs/deposits-external-wallet-design.md`) — same wire shapes, same
  // stable error codes, same state machine. Every number below is a dev
  // FIXTURE and NOT production truth: real quotes, fees, and settlement
  // amounts ALWAYS come from the Puente backend. Amounts are integer
  // minor units end to end; the only doubles are display-only estimate
  // strings, mirroring the backend's labeled-indicative display block.

  /// Fixture: provider gas-receiver fee on a deposit route, in 6-decimal
  /// USDC minor units ($0.18) — mirrors the backend `MockDepositProvider`
  /// (`crates/puente-deposits/src/mock.rs`). NOT production truth.
  static const int depositGasFeeUsdcFixtureMinor = 180000;

  /// Fixture: provider service fee in basis points of the source amount
  /// (0.4%) — mirrors the backend `MockDepositProvider`. NOT production
  /// truth.
  static const int depositServiceFeeBpsFixture = 40;

  /// Fixture: settled amounts at/above this go to `compliance_hold`
  /// instead of crediting — mirrors the backend default
  /// `DEPOSIT_COMPLIANCE_HOLD_THRESHOLD_USDC_MINOR` (5 000 USDC).
  static const int depositComplianceHoldThresholdFixtureMinor = 5000000000;

  /// Fixture: mainnet native Circle USDC mint used as the deposit
  /// destination (verified constant, but the address assignment is mock).
  static const String depositUsdcMintFixture =
      'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v';

  /// Fixture: the "route provider contract" spender echoed by prepare.
  /// Clearly fake — a real spender is validated server-side per route.
  static const String depositSpenderFixture =
      '0x1111111111111111111111111111111111111111';

  /// Server-side source-asset allowlist fixture — mirrors the design
  /// doc's `DEPOSIT_ALLOWED_SOURCE_ASSETS` default (USDC on Base and
  /// Ethereum, 1–10 000 USDC bounds).
  static const List<Map<String, dynamic>> depositAssetFixtures =
      <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'base:0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913',
      'network': 'base',
      'chain_id': '8453',
      'symbol': 'USDC',
      'name': 'USDC',
      'decimals': 6,
      'min_amount_minor': 1000000,
      'max_amount_minor': 10000000000,
      'enabled': true,
    },
    <String, dynamic>{
      'id': 'ethereum:0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48',
      'network': 'ethereum',
      'chain_id': '1',
      'symbol': 'USDC',
      'name': 'USDC',
      'decimals': 6,
      'min_amount_minor': 1000000,
      'max_amount_minor': 10000000000,
      'enabled': true,
    },
  ];

  Future<PuenteResponse> _routeDeposits(
      String method, String path, PuenteRequest request) async {
    // Master flag — mirrors DEPOSITS_ENABLED=false → 503 on every route.
    if (!depositsEnabled) {
      throw const _MockError(503, 'deposits_disabled', 'deposits are disabled');
    }

    // Idempotency middleware parity: every POST requires an
    // Idempotency-Key. The real backend answers 400 with a PLAIN-TEXT
    // body (not the JSON error envelope) — mirror that exactly.
    if (method == 'POST' && request.idempotencyKey == null) {
      return const PuenteResponse(
        statusCode: 400,
        headers: <String, String>{'content-type': 'text/plain'},
        body: 'Missing Idempotency-Key',
      );
    }

    if (method == 'GET' && path == '/deposit-assets') {
      return _jsonResponse(
          200, <String, dynamic>{'data': depositAssetFixtures});
    }
    if (method == 'POST' && path == '/deposit-sessions') {
      return _createDepositSession(request);
    }
    if (method == 'GET' && path == '/deposits') {
      return _listDeposits(request);
    }
    final idMatch = RegExp(r'^/deposit-sessions/([^/]+)$').firstMatch(path);
    if (idMatch != null && method == 'GET') {
      return _jsonResponse(200, _requireDeposit(idMatch.group(1)!));
    }
    final subMatch =
        RegExp(r'^/deposit-sessions/([^/]+)/([a-z-]+)$').firstMatch(path);
    if (subMatch != null) {
      final id = subMatch.group(1)!;
      final action = subMatch.group(2)!;
      if (method == 'POST' && action == 'quotes') {
        return _quoteDepositSession(id);
      }
      if (method == 'POST' && action == 'prepare') {
        return _prepareDepositSession(id);
      }
      if (method == 'POST' && action == 'submission') {
        return _depositSubmission(id, request);
      }
      if (method == 'GET' && action == 'events') {
        _requireDeposit(id);
        return _jsonResponse(200, <String, dynamic>{
          'data': _depositEvents[id] ?? const <Map<String, dynamic>>[],
        });
      }
      if (method == 'POST' && action == 'mock-events') {
        return _depositMockEvent(id, request);
      }
    }
    return _jsonResponse(404, <String, dynamic>{
      'error': 'route_not_found',
      'message': 'mock transport has no deposit handler for $method $path',
    });
  }

  Map<String, dynamic> _requireDeposit(String id) {
    final doc = _deposits[id];
    if (doc == null) {
      throw _MockError(404, 'deposit_not_found', 'deposit $id not found');
    }
    return doc;
  }

  /// Deterministic fake Solana deposit address per user — mirrors
  /// `MockDepositAddresses` on the backend (base58-alphabet, stable for
  /// the same user across calls, obviously not a real keypair).
  String _mockDepositAddress(String userId) =>
      _depositAddressByUser.putIfAbsent(userId, () {
        const alphabet =
            '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';
        // FNV-1a 32-bit over the user id → seed a local PRNG so the
        // address is stable per user (and across runs).
        var h = 0x811c9dc5;
        for (final c in userId.codeUnits) {
          h = ((h ^ c) * 0x01000193) & 0xFFFFFFFF;
        }
        final rng = math.Random(h);
        final buf = StringBuffer();
        for (var i = 0; i < 44; i++) {
          buf.write(alphabet[rng.nextInt(alphabet.length)]);
        }
        return buf.toString();
      });

  void _depositTransition(
    Map<String, dynamic> doc,
    String? from,
    String to, {
    Map<String, dynamic>? detail,
  }) {
    final now = clock.now().toUtc().toIso8601String();
    doc['status'] = to;
    doc['updated_at'] = now;
    // Event shape mirrors `GET …/events` on the real backend exactly:
    // {from_status, to_status, detail, created_at} — no `actor` key, and
    // no event is recorded for session creation (the first event is
    // created → quoted).
    if (from == null) return;
    _depositEvents
        .putIfAbsent(doc['id'] as String, () => <Map<String, dynamic>>[])
        .add(<String, dynamic>{
      'from_status': from,
      'to_status': to,
      'detail': detail,
      'created_at': now,
    });
  }

  PuenteResponse _createDepositSession(PuenteRequest request) {
    final body = _decodeBody(request);
    final userId = body['user_id'] as String?;
    final sourceNetwork = body['source_network'] as String?;
    final sourceAssetId = body['source_asset_id'] as String?;
    final sourceWalletAddress = body['source_wallet_address'] as String?;
    final sourceAmountMinor = body['source_amount_minor'];
    if (userId == null ||
        userId.trim().isEmpty ||
        sourceNetwork == null ||
        sourceAssetId == null ||
        sourceWalletAddress == null ||
        sourceWalletAddress.trim().isEmpty ||
        sourceAmountMinor is! int) {
      throw const _MockError(
          422,
          'invalid_request',
          'user_id, source_network, source_asset_id, source_wallet_address, '
              'source_amount_minor required');
    }
    // Allowlist resolution mirrors the backend `resolve_asset`: unknown
    // network → 422 unsupported_network; known network but unlisted
    // asset → 422 unsupported_asset.
    final networkKnown =
        depositAssetFixtures.any((a) => a['network'] == sourceNetwork);
    if (!networkKnown) {
      throw _MockError(422, 'unsupported_network',
          'network $sourceNetwork is not supported');
    }
    final asset = depositAssetFixtures
        .where((a) =>
            a['network'] == sourceNetwork &&
            a['id'] == sourceAssetId &&
            a['enabled'] == true)
        .toList();
    if (asset.isEmpty) {
      throw _MockError(422, 'unsupported_asset',
          'asset $sourceAssetId on $sourceNetwork is not supported');
    }
    final minMinor = asset.first['min_amount_minor'] as int;
    final maxMinor = asset.first['max_amount_minor'] as int;
    if (sourceAmountMinor < minMinor) {
      throw _MockError(422, 'amount_below_minimum',
          'minimum deposit is $minMinor minor units');
    }
    if (sourceAmountMinor > maxMinor) {
      throw _MockError(422, 'amount_above_maximum',
          'maximum deposit is $maxMinor minor units');
    }
    // EVM wallet shape gate, mirroring the backend's per-family check.
    final hex = sourceWalletAddress.startsWith('0x')
        ? sourceWalletAddress.substring(2)
        : null;
    if (hex == null ||
        hex.length != 40 ||
        !RegExp(r'^[0-9a-fA-F]+$').hasMatch(hex)) {
      throw const _MockError(422, 'invalid_request',
          'source_wallet_address is not valid for the source network');
    }
    final displayCurrency = body['display_currency'] as String?;
    if (displayCurrency != null &&
        displayCurrency != 'USD' &&
        displayCurrency != 'MXN') {
      throw const _MockError(
          422, 'invalid_request', 'display_currency must be USD or MXN');
    }

    final id = 'dep_${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
    final now = clock.now().toUtc().toIso8601String();
    // `source_asset_id` is `{network}:{contract}` — echo the contract.
    final token = sourceAssetId.contains(':')
        ? sourceAssetId.substring(sourceAssetId.indexOf(':') + 1)
        : sourceAssetId;
    final doc = <String, dynamic>{
      'object': 'deposit_session',
      'id': id,
      'user_id': userId,
      'status': 'created',
      'provider': 'mock',
      'risk_status': 'none',
      'source_network': sourceNetwork,
      'source_asset_id': sourceAssetId,
      'source_token': token,
      'source_token_decimals': asset.first['decimals'],
      'source_wallet_address': sourceWalletAddress,
      'source_amount_minor': sourceAmountMinor,
      'destination_network': 'solana',
      'destination_mint': depositUsdcMintFixture,
      'destination_address': _mockDepositAddress(userId),
      'destination_event_index': null,
      'expected_destination_minor': null,
      'minimum_destination_minor': null,
      'actual_destination_minor': null,
      'ledger_transaction_id': null,
      'quote': null,
      'provider_route_id': null,
      'spender': null,
      'approval': null,
      'transaction': null,
      'source_tx_hash': null,
      'destination_tx_signature': null,
      'failure_code': null,
      'failure_details': null,
      'display_currency': displayCurrency,
      'display_estimate': null,
      'created_at': now,
      'updated_at': now,
      'submitted_at': null,
      'detected_at': null,
      'confirmed_at': null,
      'credited_at': null,
      'swept_at': null,
    };
    _deposits[id] = doc;
    return _jsonResponse(201, doc);
  }

  /// Fixture quote math mirroring the backend `MockDepositProvider`
  /// (labeled — NOT production truth): service fee = 0.4% of source, gas
  /// receiver fee = $0.18, destination = source − fees, minimum = 99% of
  /// expected (1% slippage), TTL mirrors `DEPOSIT_QUOTE_TTL_SECS` (2 min).
  /// All integer arithmetic on minor units.
  PuenteResponse _quoteDepositSession(String id) {
    final doc = _requireDeposit(id);
    final status = doc['status'] as String;
    if (status != 'created' && status != 'quoted') {
      // quoted → quoted (re-quote) is legal until prepared; nothing else.
      throw _MockError(409, 'illegal_state', 'cannot quote a $status deposit');
    }
    final src = doc['source_amount_minor'] as int;
    final serviceFee = src * depositServiceFeeBpsFixture ~/ 10000;
    const gasFee = depositGasFeeUsdcFixtureMinor;
    final totalFeesMinor = serviceFee + gasFee;
    final expected = src - totalFeesMinor;
    final minimum = expected * 99 ~/ 100;
    final now = clock.now();
    final expiresAt = now.add(_quoteTtl).toUtc().toIso8601String();

    final display =
        _depositDisplayFixture(doc['display_currency'] as String?, expected);
    // Fee `kind` is the vendor string verbatim (kind == label on the real
    // wire); `amount_usd` is a 6-decimal display string.
    final quote = <String, dynamic>{
      'source_amount_minor': src,
      'expected_destination_minor': expected,
      'minimum_destination_minor': minimum,
      'fees': <Map<String, dynamic>>[
        <String, dynamic>{
          'kind': 'Service fee',
          'label': 'Service fee',
          'amount_minor': serviceFee,
          'amount_usd': _usdMinorToDecimalString(serviceFee),
        },
        <String, dynamic>{
          'kind': 'Gas receiver fee',
          'label': 'Gas receiver fee',
          'amount_minor': gasFee,
          'amount_usd': _usdMinorToDecimalString(gasFee),
        },
      ],
      'total_fees_usd': _usdMinorToDecimalString(totalFeesMinor),
      'expires_at': expiresAt,
      'display': display,
    };
    doc['quote'] = quote;
    doc['expected_destination_minor'] = expected;
    doc['minimum_destination_minor'] = minimum;
    doc['display_estimate'] = display;
    _depositTransition(doc, status, 'quoted', detail: <String, dynamic>{
      'expected_destination_minor': expected,
      'minimum_destination_minor': minimum,
      'expires_at': expiresAt,
    });
    return _jsonResponse(200, doc);
  }

  /// Display-only estimate block — mirrors the backend `display_estimate`
  /// exactly: USD is 1:1 with the expected USDC credit
  /// (`estimated_credit_minor` int, `fx_rate` `"1"`); MXN carries NO
  /// estimate and NO rate in this MVP (`null`s, labeled `indicative`) —
  /// no FX liability exists until a conversion actually executes.
  Map<String, dynamic> _depositDisplayFixture(
      String? currency, int expectedUsdcMinor) {
    if (currency == 'MXN') {
      return <String, dynamic>{
        'currency': 'MXN',
        'estimated_credit_minor': null,
        'fx_rate': null,
        'fx_type': 'indicative',
      };
    }
    return <String, dynamic>{
      'currency': 'USD',
      'estimated_credit_minor': expectedUsdcMinor,
      'fx_rate': '1',
      'fx_type': 'indicative',
    };
  }

  /// 6-decimal USD minor units → 6-decimal display string
  /// (`493827` → `"0.493827"`) — mirrors the backend
  /// `minor_to_decimal_string(…, 6)`.
  String _usdMinorToDecimalString(int minor) {
    final whole = minor ~/ 1000000;
    final frac = (minor % 1000000).toString().padLeft(6, '0');
    return '$whole.$frac';
  }

  PuenteResponse _prepareDepositSession(String id) {
    final doc = _requireDeposit(id);
    final status = doc['status'] as String;
    if (status == 'created') {
      throw const _MockError(
          409, 'quote_required', 'request a quote before preparing');
    }
    if (status != 'quoted') {
      throw _MockError(
          409, 'illegal_state', 'cannot prepare a $status deposit');
    }
    final quote = (doc['quote'] as Map).cast<String, dynamic>();
    final expiresAt = DateTime.parse(quote['expires_at'] as String);
    if (!clock.now().toUtc().isBefore(expiresAt)) {
      // The session stays quoted — the client re-quotes and retries.
      throw _MockError(
          409, 'quote_expired', 'deposit quote expired at $expiresAt');
    }

    final chainId = doc['source_network'] == 'base' ? 8453 : 1;
    final token = doc['source_token'] as String;
    final from = doc['source_wallet_address'] as String;
    final amount = doc['source_amount_minor'] as int;
    doc['provider_route_id'] = _uuid.v4();
    doc['spender'] = depositSpenderFixture;
    // Exact-amount approval (never unlimited) + route transaction. The
    // calldata below is an obviously-fake fixture payload.
    doc['approval'] = <String, dynamic>{
      'type': 'evm_erc20_approval',
      'chain_id': chainId,
      'token': token,
      'spender': depositSpenderFixture,
      'amount_minor': amount.toString(),
      'from': from,
      'to': token,
      'data': '0x095ea7b3${'0' * 128}',
      'value': '0',
    };
    doc['transaction'] = <String, dynamic>{
      'type': 'evm_transaction',
      'chain_id': chainId,
      'from': from,
      'to': depositSpenderFixture,
      'data': '0x38ed1739${'0' * 192}',
      'value': '0',
      'gas_limit': '250000',
      'max_fee_per_gas': null,
      'max_priority_fee_per_gas': null,
    };
    _depositTransition(doc, status, 'prepared', detail: <String, dynamic>{
      'provider_route_id': doc['provider_route_id'],
      'spender': doc['spender'],
    });
    return _jsonResponse(200, doc);
  }

  PuenteResponse _depositSubmission(String id, PuenteRequest request) {
    final doc = _requireDeposit(id);
    final status = doc['status'] as String;
    if (status != 'prepared') {
      throw _MockError(409, 'illegal_state',
          'cannot report a submission on a $status deposit');
    }
    final body = _decodeBody(request);
    final hash = body['transaction_hash'] as String?;
    if (hash == null || hash.trim().isEmpty) {
      throw const _MockError(
          422, 'invalid_request', 'transaction_hash required');
    }
    doc['source_tx_hash'] = hash;
    doc['submitted_at'] = clock.now().toUtc().toIso8601String();
    _depositTransition(doc, status, 'submitted',
        detail: <String, dynamic>{'source_tx_hash': hash});

    // Mirror the real backend: the session STAYS `submitted` — nothing
    // settles on its own. Progression is driven through the mock-events
    // scenarios (`settle`, `settle_finalized`, …), exactly like
    // `VENDOR_MODE=mock` on the server (smoke.sh precedent).
    return _jsonResponse(200, doc);
  }

  void _detectDepositSettlement(Map<String, dynamic> doc) {
    doc['detected_at'] = clock.now().toUtc().toIso8601String();
    doc['destination_tx_signature'] ??= 'mock${_uuid.v4().replaceAll('-', '')}';
    doc['destination_event_index'] ??= 0;
    _depositTransition(doc, doc['status'] as String, 'destination_detected',
        detail: <String, dynamic>{
          'tx_signature': doc['destination_tx_signature'],
          'event_index': doc['destination_event_index'],
        });
  }

  /// Ledger-credit attempt, mirroring the backend `finalize_and_credit`
  /// gates: a settled amount at/above the compliance threshold parks in
  /// `compliance_hold` (risk_status `hold`, NO ledger credit) until an
  /// explicit `compliance_release` + `credit`.
  void _creditDeposit(Map<String, dynamic> doc) {
    final now = clock.now().toUtc().toIso8601String();
    doc['detected_at'] ??= now;
    doc['confirmed_at'] = now;
    doc['destination_tx_signature'] ??= 'mock${_uuid.v4().replaceAll('-', '')}';
    doc['destination_event_index'] ??= 0;
    // The ledger credits the ACTUAL settled amount. The mock settles
    // exactly the expected fixture amount (source verbatim when never
    // quoted — mock-events can credit an unquoted session).
    final amount = (doc['expected_destination_minor'] ??
        doc['source_amount_minor']) as int;
    final held = amount >= depositComplianceHoldThresholdFixtureMinor &&
        doc['risk_status'] != 'released';
    if (held) {
      doc['risk_status'] = 'hold';
      _depositTransition(doc, doc['status'] as String, 'compliance_hold',
          detail: <String, dynamic>{'amount_minor': amount});
      return;
    }
    doc['actual_destination_minor'] = amount;
    doc['credited_at'] = now;
    doc['ledger_transaction_id'] = _uuid.v4();
    _depositTransition(doc, doc['status'] as String, 'credited',
        detail: <String, dynamic>{'amount_minor': amount});
  }

  void _failDeposit(Map<String, dynamic> doc, String code, String details) {
    doc['failure_code'] = code;
    doc['failure_details'] = details;
    _depositTransition(doc, doc['status'] as String, code);
  }

  static const Set<String> _terminalDepositStatuses = <String>{
    'swept', 'reconciled', 'cancelled', 'quote_expired', 'user_rejected',
    'source_failed', 'route_failed', 'wrong_asset', 'wrong_destination',
    'amount_mismatch', 'compliance_rejected', 'manual_review', //
  };

  /// Mock-events lifecycle driver — mirrors the backend's
  /// `VENDOR_MODE=mock` scenario vocabulary verbatim
  /// (`puente-api/src/deposits.rs`): `quote | prepared | submitted |
  /// routing | settle | settle_finalized | underpay | wrong_asset |
  /// route_failed | compliance_hold | compliance_release | credit |
  /// sweep`. Unknown scenarios answer `400 invalid_request: unknown
  /// scenario "…"` exactly like the server.
  PuenteResponse _depositMockEvent(String id, PuenteRequest request) {
    final doc = _requireDeposit(id);
    final body = _decodeBody(request);
    final scenario = body['scenario'] as String?;
    final status = doc['status'] as String;

    bool preCredit() =>
        status != 'credited' && !_terminalDepositStatuses.contains(status);

    switch (scenario) {
      case 'quote':
        return _quoteDepositSession(id);
      case 'prepared':
        return _prepareDepositSession(id);
      case 'submitted':
        if (status != 'prepared') {
          throw _MockError(
              409, 'illegal_state', 'cannot submit a $status deposit');
        }
        doc['source_tx_hash'] ??= 'mocktx${_uuid.v4().replaceAll('-', '')}';
        doc['submitted_at'] = clock.now().toUtc().toIso8601String();
        _depositTransition(doc, status, 'submitted',
            detail: <String, dynamic>{'source_tx_hash': doc['source_tx_hash']});
      case 'routing':
        if (status != 'submitted') {
          throw _MockError(
              409, 'illegal_state', 'cannot route a $status deposit');
        }
        _depositTransition(doc, status, 'routing');
      case 'settle':
        // Settlement at `confirmed` commitment: detected, not credited
        // (the default finalized policy waits for settle_finalized).
        if (status == 'credited') return _jsonResponse(200, doc);
        if (status != 'submitted' && status != 'routing') {
          throw _MockError(
              409, 'illegal_state', 'cannot settle a $status deposit');
        }
        _detectDepositSettlement(doc);
      case 'settle_finalized':
        // Re-finalizing a credited deposit is a no-op on the real
        // backend (the credit posts exactly once) — mirror the 200.
        if (status == 'credited') return _jsonResponse(200, doc);
        if (status != 'submitted' &&
            status != 'routing' &&
            status != 'destination_detected') {
          throw _MockError(
              409, 'illegal_state', 'cannot finalize a $status deposit');
        }
        if (status != 'destination_detected') _detectDepositSettlement(doc);
        _creditDeposit(doc);
      case 'compliance_hold':
        if (!preCredit()) {
          throw _MockError(
              409, 'illegal_state', 'cannot hold a $status deposit');
        }
        doc['risk_status'] = 'hold';
        _depositTransition(doc, status, 'compliance_hold');
      case 'compliance_release':
        // Mirrors the backend: releasing only flips risk_status to
        // `released` — the status STAYS compliance_hold until an explicit
        // `credit` scenario posts the ledger credit.
        if (status != 'compliance_hold') {
          throw _MockError(409, 'illegal_state', 'deposit $id is not on hold');
        }
        doc['risk_status'] = 'released';
        doc['updated_at'] = clock.now().toUtc().toIso8601String();
      case 'credit':
        if (status == 'credited') return _jsonResponse(200, doc);
        if (status != 'destination_detected' &&
            !(status == 'compliance_hold' &&
                doc['risk_status'] == 'released')) {
          throw _MockError(
              409, 'illegal_state', 'cannot credit a $status deposit');
        }
        _creditDeposit(doc);
      case 'sweep':
        // The backend sweep scenario sweeps whatever has credited and
        // returns 200 either way — an uncredited session is a no-op.
        if (status == 'credited') {
          doc['swept_at'] = clock.now().toUtc().toIso8601String();
          _depositTransition(doc, status, 'swept');
        }
      case 'underpay':
        if (!preCredit()) {
          throw _MockError(
              409, 'illegal_state', 'cannot underpay a $status deposit');
        }
        doc['detected_at'] ??= clock.now().toUtc().toIso8601String();
        _failDeposit(doc, 'amount_mismatch', 'settled below quoted minimum');
      case 'wrong_asset':
        if (!preCredit()) {
          throw _MockError(
              409, 'illegal_state', 'cannot mis-asset a $status deposit');
        }
        doc['detected_at'] ??= clock.now().toUtc().toIso8601String();
        _failDeposit(doc, 'wrong_asset', 'unexpected asset received');
      case 'route_failed':
        if (!preCredit()) {
          throw _MockError(
              409, 'illegal_state', 'cannot fail a $status deposit');
        }
        _failDeposit(doc, 'route_failed', 'provider route failed');
      default:
        // Backend shape verbatim: 400 {"error":"invalid_request: unknown
        // scenario \"x\""} — the SDK strips at ':' → code invalid_request.
        throw _MockError(400, 'invalid_request: unknown scenario "$scenario"',
            'unknown scenario');
    }
    return _jsonResponse(200, doc);
  }

  PuenteResponse _listDeposits(PuenteRequest request) {
    final userId = request.query['user_id'];
    final limit = int.tryParse(request.query['limit'] ?? '20') ?? 20;
    final startingAfter = request.query['starting_after'];
    var docs = _deposits.values
        .where((d) => userId == null || d['user_id'] == userId)
        .toList()
      ..sort((a, b) {
        final ai = a['created_at'] as String? ?? '';
        final bi = b['created_at'] as String? ?? '';
        final byDate = bi.compareTo(ai);
        // Stable tiebreak so paging is deterministic at equal timestamps.
        return byDate != 0
            ? byDate
            : (b['id'] as String).compareTo(a['id'] as String);
      });
    if (startingAfter != null) {
      final idx = docs.indexWhere((d) => d['id'] == startingAfter);
      docs = idx < 0 ? <Map<String, dynamic>>[] : docs.sublist(idx + 1);
    }
    return _jsonResponse(
        200, <String, dynamic>{'data': docs.take(limit).toList()});
  }

  // ----------------------------------------------------------------- cards
  PuenteResponse _routeCards(
      String method, String path, PuenteRequest request) {
    final user = _callerOf(request);
    if (user == null) {
      throw const _MockError(400, 'user_required', 'name the acting user');
    }
    if (actingUserId != null && user != actingUserId) {
      throw const _MockError(
          403, 'user_mismatch', 'the signed-in user is someone else');
    }
    if (!cardsEnabled) {
      throw const _MockError(503, 'cards_unavailable', 'cards are off');
    }
    if (path == '/cards') {
      return switch (method) {
        'POST' => _issueCard(user, request),
        'GET' => _jsonResponse(200, {
            'cards': [
              for (final card in _cards.values.toList().reversed)
                if (card.userId == user) card.toJson(),
            ],
          }),
        _ => throw _MockError(405, 'method_not_allowed', '$method $path'),
      };
    }
    final match = RegExp(
      r'^/cards/([^/]+)(?:/(freeze|unfreeze|cancel)|/controls/([^/]+))?$',
    ).firstMatch(path);
    final card = _cards[match?.group(1)];
    if (card == null || card.userId != user) {
      throw const _MockError(404, 'not_found', 'not found');
    }
    final control = match?.group(3);
    if (control != null) return _setCardControl(card, control, request);
    final target = switch ((method, match?.group(2))) {
      ('GET', null) => card.status,
      ('POST', 'freeze') => 'frozen',
      ('POST', 'unfreeze') => 'active',
      ('POST', 'cancel') => 'cancelled',
      _ => throw _MockError(405, 'method_not_allowed', '$method $path'),
    };
    if (target != card.status) {
      if (card.status == 'cancelled') {
        throw const _MockError(409, 'card_cancelled', 'the card was cancelled');
      }
      card
        ..status = target
        ..updatedAt = clock.now();
    }
    return _jsonResponse(200, {'card': card.toJson()});
  }

  PuenteResponse _setCardControl(
      _MockCard card, String control, PuenteRequest request) {
    if (request.method.toUpperCase() != 'PUT') {
      throw _MockError(
          405, 'method_not_allowed', '${request.method} ${request.path}');
    }
    if (!_MockCard.controls.contains(control)) {
      throw const _MockError(404, 'not_found', 'not found');
    }
    final allowed = _decodeBody(request)['allowed'];
    if (allowed is! bool) {
      throw const _MockError(
          422, 'invalid_request', 'allowed must be true or false');
    }
    if (card.status == 'cancelled') {
      throw const _MockError(409, 'card_cancelled', 'the card was cancelled');
    }
    final changed =
        allowed ? card.blocked.remove(control) : card.blocked.add(control);
    if (changed) card.updatedAt = clock.now();
    return _jsonResponse(200, {'card': card.toJson()});
  }

  PuenteResponse _issueCard(String user, PuenteRequest request) {
    final key = request.idempotencyKey;
    if (key == null) {
      throw const _MockError(
          400, 'idempotency_key_required', 'send an Idempotency-Key');
    }
    final kind = _decodeBody(request)['kind'];
    if (kind != null && kind != 'virtual') {
      throw const _MockError(422, 'invalid_request', 'kind must be virtual');
    }
    final made = _cards[_cardIdByKey[(user, key)]];
    if (made != null) return _jsonResponse(200, {'card': made.toJson()});
    for (final card in _cards.values) {
      if (card.userId == user && card.status != 'cancelled') {
        return _jsonResponse(409, {
          'error': 'there is an open card already',
          'code': 'card_exists',
          'card_id': card.id,
        });
      }
    }
    final card = _MockCard(
      id: _uuid.v4(),
      userId: user,
      last4: _random.nextInt(10000).toString().padLeft(4, '0'),
      createdAt: clock.now(),
    );
    _cards[card.id] = card;
    _cardIdByKey[(user, key)] = card.id;
    return _jsonResponse(201, {'card': card.toJson()});
  }

  // ------------------------------------------------------------- internals
  PuenteResponse _jsonResponse(
    int status,
    Object body, {
    Map<String, String> headers = const {},
  }) {
    final encoded = jsonEncode(body);
    final requestId = 'req_${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
    return PuenteResponse(
      statusCode: status,
      headers: <String, String>{
        'content-type': 'application/json',
        'x-request-id': requestId,
        ...headers,
      },
      body: encoded,
    );
  }

  Map<String, dynamic> _decodeBody(PuenteRequest request) {
    final body = request.body;
    if (body is Map<String, dynamic>) return body;
    if (body is Map) return body.cast<String, dynamic>();
    final encoded = request.encodedBody();
    if (encoded.isEmpty) return const <String, dynamic>{};
    return (jsonDecode(encoded) as Map).cast<String, dynamic>();
  }

  Money _readMoney(Map<String, dynamic> body, String key) {
    final raw = body[key];
    if (raw is! Map) {
      throw _MockError(422, 'invalid_request', '$key must be an object');
    }
    return Money.fromJson(raw.cast<String, dynamic>());
  }

  @override
  void close() {
    for (final t in _timers) {
      t.cancel();
    }
    _timers.clear();
    _quotes.clear();
    _transfers.clear();
    _accounts.clear();
    _idempotencyCache.clear();
    _consumedQuotes.clear();
    _applicants.clear();
    _applicantIdByExternalId.clear();
    _kycSessions.clear();
    _currentApplicantId = null;
    _deposits.clear();
    _depositEvents.clear();
    _depositAddressByUser.clear();
    _cards.clear();
    _cardIdByKey.clear();
    _balances.clear();
    _moves.clear();
    _quoteOwners.clear();
  }
}

/// A priced move, and the transfer it became.
class _MockMove {
  _MockMove(this.userId, this.amount);

  final String userId;

  /// What leaves.
  final Money amount;
  String? transferId;
  DateTime? movedAt;

  /// The final answer this quote was given through
  /// `MockTransport.refuseNextMoveWith`: the answer to every later move.
  String? refusal;
}

class _MockCard {
  _MockCard({
    required this.id,
    required this.userId,
    required this.last4,
    required this.createdAt,
  }) : updatedAt = createdAt;

  static const List<String> controls = [
    'international',
    'online',
    'contactless',
  ];

  final String id;
  final String userId;
  final String last4;
  final DateTime createdAt;
  DateTime updatedAt;
  String status = 'active';
  final Set<String> blocked = {};

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'kind': 'virtual',
        'status': status,
        'changing_to': null,
        'controls': [
          if (status != 'cancelled')
            for (final control in controls)
              {
                'control': control,
                'allowed': !blocked.contains(control),
                'changing_to': null,
              },
        ],
        'last4': last4,
        'test': true,
        'created_at': createdAt.toUtc().toIso8601String(),
        'updated_at': updatedAt.toUtc().toIso8601String(),
        'cancelled_at':
            status == 'cancelled' ? updatedAt.toUtc().toIso8601String() : null,
      };
}

class _MockError implements Exception {
  final int statusCode;
  final String code;

  /// `null` in the two shapes that have no `message` field.
  final String? message;

  /// What stands in `error`, when that is not the code.
  final String? says;

  /// Whether the body has a `code` field.
  final bool coded;

  /// More fields for the body.
  final Map<String, Object?> fields;
  final int? retryAfterSeconds;

  const _MockError(this.statusCode, this.code, String this.message)
      : fields = const {},
        says = null,
        coded = false,
        retryAfterSeconds = null;

  /// `{"error": "<code>", "code": "<code>", ...}`, as the balance-move route
  /// answers. [says] replaces the code in `error`.
  const _MockError.coded(
    this.statusCode,
    this.code, {
    this.says,
    this.fields = const {},
    this.retryAfterSeconds,
  })  : message = null,
        coded = true;

  /// `{"error": "<text>"}` and nothing else, as the price route answers.
  const _MockError.bare(this.statusCode, this.code)
      : message = null,
        says = null,
        coded = false,
        fields = const {},
        retryAfterSeconds = null;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'error': says ?? code,
        if (coded) 'code': code,
        if (message != null) 'message': message,
        ...fields,
      };

  Map<String, String> get headers => {
        if (retryAfterSeconds != null) 'retry-after': '$retryAfterSeconds',
      };
}

class _CachedResponse {
  final PuenteResponse response;
  final DateTime cachedAt;

  /// Method, path and encoded body of the request that stored [response].
  final String fingerprint;
  const _CachedResponse(this.response, this.cachedAt, this.fingerprint);
}
