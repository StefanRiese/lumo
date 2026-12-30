/// Calendar arithmetic. Local days have 23 or 25 hours when the clock
/// changes, so days are never counted as multiples of 24 hours.
library;

/// Whole calendar days from [from] to [to] (negative if [to] is earlier);
/// the time of day is ignored.
int daysBetween(DateTime from, DateTime to) => DateTime.utc(
  to.year,
  to.month,
  to.day,
).difference(DateTime.utc(from.year, from.month, from.day)).inDays;

/// Midnight of the day [days] days after [date].
DateTime addDays(DateTime date, int days) =>
    DateTime(date.year, date.month, date.day + days);
