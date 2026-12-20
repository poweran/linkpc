import '../utils/formatters.dart';

enum SubscriptionIssue {
  none,
  trafficExhausted,
  expired,
  disabled,
  notFound,
}

class UserProfile {
  final String token;
  final String clientName;
  final String planName;
  final double trafficUsedGb;
  final double trafficTotalGb;
  final bool hasTrafficLimit;
  final DateTime? expiresAt;
  final bool isExpired;
  final bool isTrafficExhausted;
  final bool isDisabled;
  final SubscriptionIssue issue;
  final String rawSingboxConfig;

  UserProfile({
    required this.token,
    required this.clientName,
    required this.planName,
    this.trafficUsedGb = 0.0,
    this.trafficTotalGb = 100.0,
    this.hasTrafficLimit = true,
    this.expiresAt,
    this.isExpired = false,
    this.isTrafficExhausted = false,
    this.isDisabled = false,
    SubscriptionIssue? issue,
    this.rawSingboxConfig = '',
  }) : issue = issue ??
            (isTrafficExhausted
                ? SubscriptionIssue.trafficExhausted
                : (isExpired
                    ? SubscriptionIssue.expired
                    : (isDisabled
                        ? SubscriptionIssue.disabled
                        : SubscriptionIssue.none)));

  bool get isBlocked =>
      issue != SubscriptionIssue.none ||
      isTrafficExhausted ||
      isExpired ||
      isDisabled;

  double get remainingGb {
    if (!hasTrafficLimit || trafficTotalGb <= 0) return double.infinity;
    final rem = trafficTotalGb - trafficUsedGb;
    return rem < 0 ? 0.0 : rem;
  }

  double get usagePercent {
    if (!hasTrafficLimit || trafficTotalGb <= 0) return 0.0;
    if (isTrafficExhausted) return 1.0;
    final pct = trafficUsedGb / trafficTotalGb;
    return pct.clamp(0.0, 1.0);
  }

  String get blockTitle {
    switch (issue) {
      case SubscriptionIssue.trafficExhausted:
        return 'ЛИМИТ ТРАФИКА ИСЧЕРПАН';
      case SubscriptionIssue.expired:
        return 'СРОК ПОДПИСКИ ИСТЕК';
      case SubscriptionIssue.disabled:
        return 'ПОДПИСКА ПРИОСТАНОВЛЕНА';
      case SubscriptionIssue.notFound:
        return 'ПОДПИСКА НЕ НАЙДЕНА';
      case SubscriptionIssue.none:
        return '';
    }
  }

  String get blockMessage {
    switch (issue) {
      case SubscriptionIssue.trafficExhausted:
        final usedStr = trafficUsedGb.toStringAsFixed(1);
        final totalStr = trafficTotalGb > 0
            ? trafficTotalGb.toStringAsFixed(0)
            : usedStr;
        return 'Израсходовано $usedStr из $totalStr ГБ. Туннель остановлен — продлите или расширьте тариф в личном кабинете.';
      case SubscriptionIssue.expired:
        final datePart = expiresAt != null
            ? ' (${Formatters.formatDate(expiresAt)})'
            : '';
        return 'Срок действия подписки истек$datePart. Туннель остановлен — продлите доступ в личном кабинете.';
      case SubscriptionIssue.disabled:
        return 'Доступ для профиля "$clientName" отключен на сервере. Проверьте статус подписки в личном кабинете.';
      case SubscriptionIssue.notFound:
        return 'Токен подписки удален или перевыпущен на сервере. Импортируйте актуальный ключ из личного кабинета.';
      case SubscriptionIssue.none:
        return '';
    }
  }

  String get statusBadgeText {
    switch (issue) {
      case SubscriptionIssue.trafficExhausted:
        return 'ЛИМИТ ИСЧЕРПАН';
      case SubscriptionIssue.expired:
        return 'СРОК ИСТЕК';
      case SubscriptionIssue.disabled:
        return 'ОТКЛЮЧЕНА';
      case SubscriptionIssue.notFound:
        return 'НЕ НАЙДЕНА';
      case SubscriptionIssue.none:
        return token.isEmpty ? 'НЕ АКТИВИРОВАН' : 'АКТИВНА';
    }
  }

  factory UserProfile.empty() => UserProfile(
        token: '',
        clientName: 'Гость',
        planName: 'Не активирован',
      );
}
