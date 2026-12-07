import 'package:cloud_firestore/cloud_firestore.dart';

/// Single source of truth for "is this user premium right now?" in the app.
///
/// Mirrors the web `isPremiumActive()` helper so app + web always agree:
/// a user is premium when they have a paid plan (`isPaid == true` OR
/// `subscription == 'paid'`) that has not passed its `planEndDate`.
///
/// `verified` (the blue tick) is granted/cleared server-side by the
/// `activatePremium` / `expireSubscriptions` Cloud Functions and mirrors this.
class PremiumStatus {
  /// Returns true when the given `usersData` document map represents an
  /// active premium member.
  static bool isActive(Map<String, dynamic>? data) {
    if (data == null) return false;
    final bool paid = data['isPaid'] == true || data['subscription'] == 'paid';
    if (!paid) return false;
    // A real active plan always carries a future planEndDate (set by
    // activatePremium). A paid flag with no / past end date is a stale or
    // cancelled state and is NOT premium.
    final end = data['planEndDate'];
    if (end is Timestamp) {
      return !DateTime.now().isAfter(end.toDate());
    }
    return false;
  }

  /// True when the user already has the verified blue tick OR is premium.
  /// Use this to decide whether to HIDE "Go Premium" upsell UI.
  static bool isPremiumOrVerified(Map<String, dynamic>? data) {
    if (data == null) return false;
    if (data['verified'] == true) return true;
    return isActive(data);
  }
}
