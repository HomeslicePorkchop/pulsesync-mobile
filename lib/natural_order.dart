/// Compares names so that runs of digits sort by value: "Patient 2" before
/// "Patient 13", not after it as plain text would put it. Case-sensitive
/// otherwise, like [String.compareTo].
int compareNatural(String a, String b) {
  var i = 0, j = 0;
  while (i < a.length && j < b.length) {
    if (_isDigit(a, i) && _isDigit(b, j)) {
      final endA = _digitsEnd(a, i), endB = _digitsEnd(b, j);
      // Compare by value without parsing, so any length works: skip leading
      // zeros, then the longer number is larger, then digit by digit.
      final startA = _skipZeros(a, i, endA), startB = _skipZeros(b, j, endB);
      final byLength = (endA - startA).compareTo(endB - startB);
      if (byLength != 0) return byLength;
      final byDigits = a
          .substring(startA, endA)
          .compareTo(b.substring(startB, endB));
      if (byDigits != 0) return byDigits;
      i = endA;
      j = endB;
    } else {
      final byChar = a.codeUnitAt(i).compareTo(b.codeUnitAt(j));
      if (byChar != 0) return byChar;
      i++;
      j++;
    }
  }
  final byRest = (a.length - i).compareTo(b.length - j);
  // Equal by value ("01" and "1"): fall back to plain text, so the order is
  // still total and consistent.
  return byRest != 0 ? byRest : a.compareTo(b);
}

bool _isDigit(String s, int i) {
  final c = s.codeUnitAt(i);
  return c >= 0x30 && c <= 0x39;
}

int _digitsEnd(String s, int i) {
  while (i < s.length && _isDigit(s, i)) {
    i++;
  }
  return i;
}

int _skipZeros(String s, int i, int end) {
  while (i < end - 1 && s.codeUnitAt(i) == 0x30) {
    i++;
  }
  return i;
}
