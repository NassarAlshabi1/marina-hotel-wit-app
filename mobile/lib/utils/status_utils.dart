// lib/utils/status_utils.dart
// Utility functions for status handling.

/// Utility class for booking status checks.
class StatusUtils {
  /// Check if a booking status is active.
  static bool isActiveBooking(String status) {
    final activeStatuses = [
      'checked_in',
      'reserved',
      'confirmed',
      'in_house',
      'staying',
    ];
    return activeStatuses.contains(status.toLowerCase());
  }

  /// Check if a booking status is completed.
  static bool isCompletedBooking(String status) {
    final completedStatuses = [
      'checked_out',
      'completed',
      'finished',
    ];
    return completedStatuses.contains(status.toLowerCase());
  }

  /// Check if a booking status is cancelled.
  static bool isCancelledBooking(String status) {
    final cancelledStatuses = [
      'cancelled',
      'canceled',
      'void',
    ];
    return cancelledStatuses.contains(status.toLowerCase());
  }
}
