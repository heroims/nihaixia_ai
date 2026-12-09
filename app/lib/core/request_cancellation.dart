import 'dart:async';

class RequestCancelled implements Exception {
  const RequestCancelled();
}

/// One cancellation signal per question, shared by retrieval and generation.
class RequestCancellation {
  final _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (!isCancelled) _cancelled.complete();
  }

  void check() {
    if (isCancelled) throw const RequestCancelled();
  }

  Future<T> waitFor<T>(Future<T> work) => Future.any([
        work,
        whenCancelled.then<T>((_) => throw const RequestCancelled()),
      ]);
}
