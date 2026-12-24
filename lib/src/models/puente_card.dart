import 'package:equatable/equatable.dart';

/// Lifecycle states of a [PuenteCard].
///
/// Unknown wire values map to [PuenteCardStatus.unknown] so a server-side
/// extension never crashes an older client.
enum PuenteCardStatus {
  /// Puente saved the request; the card issuer has not confirmed it yet.
  /// Ask again with `CardsResource.issue`: it finishes this same card.
  pending('pending'),

  /// The card can pay.
  active('active'),

  /// The card refuses payments until it is unfrozen.
  frozen('frozen'),

  /// The card is over, for good.
  cancelled('cancelled'),

  /// Wire value not recognized by this SDK build.
  unknown('unknown');

  const PuenteCardStatus(this.wire);

  /// JSON wire value.
  final String wire;

  /// Parse a wire value, defaulting to [unknown] on miss.
  static PuenteCardStatus fromWire(String? value) => values.firstWhere(
        (s) => s.wire == value,
        orElse: () => PuenteCardStatus.unknown,
      );
}

/// A kind of payment a person can block on their card while the others keep
/// working.
///
/// A payment can be of more than one kind, and is refused when any of them is
/// blocked. Unknown wire values map to [PuenteCardControlKind.unknown].
enum PuenteCardControlKind {
  /// To a merchant outside the country the card was issued in, which need not
  /// be the country the person lives in.
  international('international'),

  /// On a website or in an app.
  online('online'),

  /// In a store, held to the reader. The card is virtual, so it is held there
  /// by a phone.
  contactless('contactless'),

  /// Wire value not recognized by this SDK build.
  unknown('unknown');

  const PuenteCardControlKind(this.wire);

  /// JSON wire value.
  final String wire;

  /// Parse a wire value, defaulting to [unknown] on miss.
  static PuenteCardControlKind fromWire(String? value) => values.firstWhere(
        (k) => k.wire == value,
        orElse: () => PuenteCardControlKind.unknown,
      );
}

/// Whether a card may be used for one kind of payment.
class PuenteCardControl extends Equatable {
  /// Build a [PuenteCardControl].
  const PuenteCardControl({
    required this.kind,
    required this.allowed,
    this.changingTo,
  });

  /// Decode from the JSON shape Puente uses on the wire.
  factory PuenteCardControl.fromJson(Map<String, dynamic> json) =>
      PuenteCardControl(
        kind: PuenteCardControlKind.fromWire(json['control'] as String?),
        allowed: json['allowed'] as bool,
        changingTo: json['changing_to'] as bool?,
      );

  /// The kind of payment.
  final PuenteCardControlKind kind;

  /// As the issuer last confirmed it. Read [changingTo] with it.
  final bool allowed;

  /// What a change is making of [allowed], or `null` when [allowed] is
  /// certain.
  ///
  /// While it is set, never tell a person that this kind of payment is
  /// blocked: blocking or allowing it again settles it.
  final bool? changingTo;

  @override
  List<Object?> get props => [kind, allowed, changingTo];
}

/// A person's card, as `/v1/cards` answers it.
///
/// It never carries a card number, a security code or an expiry date: Puente
/// does not have them.
class PuenteCard extends Equatable {
  /// Build a [PuenteCard].
  const PuenteCard({
    required this.id,
    required this.status,
    required this.isTest,
    required this.createdAt,
    required this.updatedAt,
    this.changingTo,
    this.controls = const [],
    this.last4,
    this.cancelledAt,
  });

  /// Decode from the JSON shape Puente uses on the wire.
  factory PuenteCard.fromJson(Map<String, dynamic> json) {
    final changingTo = json['changing_to'] as String?;
    final cancelledAt = json['cancelled_at'] as String?;
    return PuenteCard(
      id: json['id'] as String,
      status: PuenteCardStatus.fromWire(json['status'] as String?),
      changingTo:
          changingTo == null ? null : PuenteCardStatus.fromWire(changingTo),
      controls: [
        for (final control in json['controls'] as List)
          PuenteCardControl.fromJson((control as Map).cast<String, dynamic>()),
      ],
      last4: json['last4'] as String?,
      isTest: json['test'] as bool,
      createdAt: DateTime.parse(json['created_at'] as String).toUtc(),
      updatedAt: DateTime.parse(json['updated_at'] as String).toUtc(),
      cancelledAt:
          cancelledAt == null ? null : DateTime.parse(cancelledAt).toUtc(),
    );
  }

  /// Server-side identifier (a UUID).
  final String id;

  /// The last state the issuer confirmed. Read [changingTo] with it.
  final PuenteCardStatus status;

  /// The state a change is taking the card to, or `null` when [status] is
  /// certain.
  ///
  /// While it is set, the card may already be in this state. Never tell a
  /// person that their card is frozen because [status] says so: freezing,
  /// unfreezing or cancelling again settles it.
  final PuenteCardStatus? changingTo;

  /// The kinds of payment the person can block on this card, in the order to
  /// show them. What the issuer cannot block is not listed. Empty while the
  /// card is pending, and once it is cancelled.
  final List<PuenteCardControl> controls;

  /// The last four digits of the card number; `null` until the issuer
  /// confirms the card.
  final String? last4;

  /// True for a test card, which cannot pay for anything.
  final bool isTest;

  /// When the card was asked for.
  final DateTime createdAt;

  /// When the issuer last confirmed a change to the card or its [controls].
  final DateTime updatedAt;

  /// When the card was cancelled, if it was.
  final DateTime? cancelledAt;

  /// True while this card takes the person's one place for a card. A status
  /// this build does not know counts as open.
  bool get isOpen => status != PuenteCardStatus.cancelled;

  @override
  String toString() => 'PuenteCard($id, ${status.wire})';

  @override
  List<Object?> get props => [
        id,
        status,
        changingTo,
        controls,
        last4,
        isTest,
        createdAt,
        updatedAt,
        cancelledAt,
      ];
}
