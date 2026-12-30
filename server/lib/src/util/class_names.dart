/// Comparison form of a class name: "05eG" and "5eg" are the same class.
/// Same rule in web/js/substitution-filter.js.
String normalizeClass(String name) =>
    name.trim().toLowerCase().replaceFirst(RegExp(r'^0+(?=.)'), '');
