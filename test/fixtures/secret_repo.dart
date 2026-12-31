/// Helper library for integration testing `--library` private member access
/// and cross-call `obj_…` weak-reference handles.
library;

final class SecretRepo {
  SecretRepo._();

  static final SecretRepo instance = SecretRepo._();

  int _secretCount = 7;

  int bump(int delta) {
    _secretCount += delta;
    return _secretCount;
  }

  void resetVoid(int value) {
    _secretCount = value;
  }

  Future<String> fetchAsync(String prefix) async {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    return '$prefix:$_secretCount';
  }
}
