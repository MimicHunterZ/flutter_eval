/// Error codes returned by [EvalException].
enum EvalErrorCode {
  invalidArgs('INVALID_ARGS'),
  notFound('NOT_FOUND'),
  ambiguous('AMBIGUOUS'),
  unsupported('UNSUPPORTED'),
  compileError('COMPILE_ERROR'),
  evalFailed('EVAL_FAILED'),
  staleRef('STALE_REF'),
  notMounted('NOT_MOUNTED'),
  timeout('TIMEOUT'),
  disconnected('DISCONNECTED'),
  internal('INTERNAL');

  const EvalErrorCode(this.wireValue);

  final String wireValue;

  static EvalErrorCode? fromWire(String? value) {
    for (final code in EvalErrorCode.values) {
      if (code.wireValue == value) return code;
    }
    return null;
  }
}

/// Whether user code may have started executing when an error occurred.
enum EvalExecutionState {
  notStarted('not_started'),
  failed('failed'),
  unknown('unknown');

  const EvalExecutionState(this.wireValue);

  final String wireValue;
}

/// Structured error raised across discovery, compilation, and evaluation.
final class EvalException implements Exception {
  const EvalException(
    this.code,
    this.message, {
    this.execution = EvalExecutionState.notStarted,
    this.details,
  });

  final EvalErrorCode code;
  final String message;
  final EvalExecutionState execution;
  final Map<String, Object?>? details;

  Map<String, Object?> toJson() => {
    'code': code.wireValue,
    'message': message,
    'execution': execution.wireValue,
    if (details != null) 'details': details,
  };

  @override
  String toString() => '${code.wireValue}: $message';
}
