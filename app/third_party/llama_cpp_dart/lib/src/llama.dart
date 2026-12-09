import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:llama_cpp_dart/src/sampling_params.dart';
import 'model_params.dart';

import 'llama_cpp.dart';
import 'context_params.dart';

/// The `Llama` class provides an interface to interact with the Llama model.
///
/// It includes methods for loading and managing the model and context,
/// as well as utilities for tokenization and decoding.
class Llama {
  static llama_cpp? _lib;

  /// Pointer to the Llama model.
  late Pointer<llama_model> model;

  /// Pointer to the Llama context.
  late Pointer<llama_context> context;

  /// Batch configuration for the Llama model.
  late llama_batch batch;

  /// List of tokens generated from the input prompt.
  List<int> tokensList = [];

  /// Temporary storage for invalid C characters.
  List<int> lastTokens = [];

  /// Bytes of the latest token whose UTF-8 sequence is not yet complete.
  ///
  /// Byte-level BPE tokenizers may split a multi-byte character across token
  /// boundaries; decoding each token in isolation would turn those partial
  /// sequences into U+FFFD replacement characters. The tail bytes are kept
  /// here until the following tokens complete the sequence.
  final List<int> _pendingBytes = [];

  /// Length of the ouput. Default is -1.
  int length = -1;

  /// Cursor position in the token list. Default is 0.
  int cursor = 0;

  int get contextCapacity => lib.llama_n_ctx(context);

  /// set llama.cpp library path
  static String? libraryPath = Platform.isAndroid
      ? "libllama.so"
      : (Platform.isIOS ? null : Platform.environment['LLAMA_LIBRARY_PATH']);

  /// Getter for the Llama library.
  ///
  /// Loads the library based on the current platform.
  static llama_cpp get lib {
    if (_lib == null) {
      if (libraryPath != null) {
        _lib = llama_cpp(DynamicLibrary.open(libraryPath!));
      } else {
        _lib = llama_cpp(DynamicLibrary.process());
      }
    }
    return _lib!;
  }

  llama_cpp get l => _lib!;

  ContextParams contextParams;
  ModelParams modelParams;
  SamplingParams? samplingParams;

  String loraBase;
  List<(String, double)> loraAdapters;

  /// Constructor for Llama.
  ///
  /// Loads the model and context based on provided model and context parameters.
  Llama(String modelPath,
      [ModelParams? modelParams,
      ContextParams? contextParams,
      SamplingParams? samplingParams,
      this.loraBase = "",
      this.loraAdapters = const []])
      : modelParams = modelParams ?? ModelParams(),
        contextParams = contextParams ?? ContextParams(),
        samplingParams = samplingParams ?? SamplingParams() {
    lib.llama_backend_init(false);
    llama_model_params modelParams = this.modelParams.get();

    Pointer<Char> char = modelPath.toNativeUtf8().cast<Char>();
    model = lib.llama_load_model_from_file(char, modelParams);
    malloc.free(char);

    if (model.address == 0) {
      throw Exception("Could not load model at $modelPath");
    }

    llama_context_params contextParams = this.contextParams.get();
    context = lib.llama_new_context_with_model(model, contextParams);
    if (context.address == 0) {
      throw Exception("Could not load context!");
    }

    batch = lib.llama_batch_init(this.contextParams.batch, 0, 1);

    Pointer<Char> cLoraBase = loraBase.toNativeUtf8().cast<Char>();
    for (int i = 0; i < loraAdapters.length; i++) {
      Pointer<Char> loraAdapter =
          loraAdapters[i].$1.toNativeUtf8().cast<Char>();
      double loraScale = loraAdapters[i].$2;
      int err = lib.llama_model_apply_lora_from_file(
          model,
          loraAdapter,
          loraScale,
          loraBase.isNotEmpty ? cLoraBase : nullptr,
          this.contextParams.threads);
      malloc.free(loraAdapter);
      if (err != 0) {
        lib.llama_batch_free(batch);
        lib.llama_free(context);
        lib.llama_free_model(model);
        throw Exception("failed to apply lora adapter");
      }
    }
    malloc.free(cLoraBase);
  }

  /// Releases all resources associated with the Llama instance.
  ///
  /// Frees the memory allocated for the model, context, and batch,
  /// and calls the backend cleanup routines.
  /// This method should be called when the Llama instance is no longer needed.
  dispose() {
    lib.llama_batch_free(batch);

    if (context.address != 0) {
      lib.llama_free(context);
    }

    if (model.address != 0) {
      lib.llama_free_model(model);
    }

    lib.llama_backend_free();
  }

  /// Sets the initial prompt for the model to begin generating text.
  ///
  /// Tokenizes the input prompt and prepares the model for text generation.
  /// An exception is thrown if the required KV cache size exceeds the context's limit.
  /// The function also initializes the batch for token processing.
  setPrompt(String prompt) {
    // context = lib.llama_new_context_with_model(model, contextParams.get());
    tokensList = tokenize(prompt, true);
    _pendingBytes.clear();

    if (length != -1) {
      int nCtx = contextCapacity;
      int nKvReq = tokensList.length + (length - tokensList.length);

      if (nKvReq > nCtx) {
        throw Exception("error: the required KV cache size is not big enough");
      }
    }

    // 硬性上下文守卫：原检查在首次调用时被跳过（length == -1），超长
    // prompt 会写爆按 nCtx 分配的 batch 缓冲区导致原生堆溢出崩溃。
    // 这里无条件校验，把原生崩溃转为可被上层捕获降级的 Dart 异常。
    final nCtxHard = contextCapacity;
    if (tokensList.length + 8 > nCtxHard) {
      throw Exception(
          "prompt too long: ${tokensList.length} tokens > n_ctx $nCtxHard");
    }

    batch.n_tokens = 0;

    for (var i = 0; i < tokensList.length; i++) {
      batchAdd(batch, tokensList[i], i, [0], false);
    }

    batch.logits[batch.n_tokens - 1] = 1;

    if (lib.llama_decode(context, batch) != 0) {
      throw Exception("llama_decode() failed");
    }

    cursor = batch.n_tokens;
  }

  /// Generates and returns the next token in the sequence based on the current context.
  ///
  /// This function handles the selection and decoding of the next token.
  /// Returns generated text and whether the sequence or context has ended.
  /// Unexpected decoder failures still throw.
  (String, bool) getNext() {
    final capacity = contextCapacity;
    if (cursor >= capacity) return ('', true);

    // Allocate memory for the new token ID.
    Pointer<Int32> newTokenId = calloc<Int32>();

    // Get the number of vocabulary items.
    final int nVocab = lib.llama_n_vocab(model);

    // Get the logits for the last token generated.
    final logits = lib.llama_get_logits(context);

    // Prepare candidates array to hold token data for all vocabulary items.
    final Pointer<llama_token_data> candidates =
        calloc<llama_token_data>(nVocab);
    for (int tokenId = 0; tokenId < nVocab; tokenId++) {
      candidates[tokenId].id = tokenId;
      candidates[tokenId].logit = logits[tokenId];
      candidates[tokenId].p = 0.0; // Initialize probabilities to 0.0.
    }

    // Create a structure to hold the candidates array.
    final Pointer<llama_token_data_array> candidatesP =
        calloc<llama_token_data_array>();
    candidatesP.ref.data = candidates;
    candidatesP.ref.size = nVocab;
    candidatesP.ref.sorted = false;

    // Apply sampling strategies (e.g., top-k, top-p, temperature) based on SamplingParams.
    if (samplingParams != null) {
      int minSize = min(samplingParams!.nPrev, lastTokens.length);
      Pointer<Int32> lastTokensP = calloc<Int32>(samplingParams!.nPrev);
      List<int> safeLastTokens = lastTokens.take(minSize).toList();
      lastTokensP.asTypedList(minSize).setAll(0, safeLastTokens);
      lib.llama_sample_repetition_penalties(
          context,
          candidatesP,
          lastTokensP,
          samplingParams!.penaltyLastN,
          samplingParams!.penaltyRepeat,
          samplingParams!.penaltyFreq,
          samplingParams!.penaltyPresent);
      lib.llama_sample_top_k(context, candidatesP, samplingParams!.topK, 1);
      lib.llama_sample_top_p(context, candidatesP, samplingParams!.topP, 1);
      lib.llama_sample_temperature(context, candidatesP, samplingParams!.temp);
    }

    // Sample a token from the adjusted logits/probabilities.
    newTokenId.value = lib.llama_sample_token(context, candidatesP);

    // Check if the sampled token is an EOS token.
    bool isEOSToken = newTokenId.value == lib.llama_token_eos(model);

    // Prepare the string representation of the sampled token.
    String newTokenStr = "";

    // Render the token text only when it is neither BOS nor EOS; otherwise the
    // special-token spelling (e.g. "<|im_end|>") would leak into the output.
    if (!isEOSToken && newTokenId.value != lib.llama_token_bos(model)) {
      // Accumulate raw bytes and emit only complete UTF-8 sequences so that
      // characters split across token boundaries are not corrupted.
      _pendingBytes.addAll(tokenToPieceBytes(newTokenId.value));
      newTokenStr = _drainUtf8();
    }

    // Update the batch and context for the next token generation.
    batch.n_tokens = 0;
    batchAdd(batch, newTokenId.value, cursor, [0], true);

    final decodeStatus = lib.llama_decode(context, batch);
    final sampledToken = newTokenId.value;
    calloc.free(newTokenId);
    calloc.free(candidates);
    calloc.free(candidatesP);

    // llama.cpp returns 1 when no KV slot can fit this batch.
    if (decodeStatus == 1) return ('', true);
    if (decodeStatus != 0) {
      throw StateError(
          'llama_decode failed (code $decodeStatus, position $cursor/$capacity)');
    }
    lastTokens.add(sampledToken);
    cursor++;

    // Return the generated text and whether the EOS token was reached.
    return (newTokenStr, isEOSToken);
  }

  /// Asynchronously generates text based on a given prompt.
  ///
  /// This is a generator function that continuously yields generated text.
  /// It continues generating text until an end-of-sequence condition is met.
  /// This is ideal for use cases that require streaming output.
  Stream<String> prompt(String prompt) async* {
    setPrompt(prompt);
    while (true) {
      var (text, done) = getNext();
      yield text;
      if (done) {
        break;
      }
    }
  }

  /// Resets the state of the Llama instance.
  ///
  /// Clears the current token list and temporary data, and flushes the KV cache.
  /// This method should be used to reset the state before starting a new text generation session.
  void clear() {
    tokensList.clear();
    lastTokens.clear();
    lib.llama_kv_cache_clear(context);
    batch.n_tokens = 0;
    cursor = 0;
  }

  // Utility methods

  /// Adds a token to the batch for processing.
  ///
  /// Appends a token with its associated position and sequence IDs to the batch.
  /// The 'logits' flag indicates whether logits should be calculated for this token.
  /// This is a utility method used internally during token processing.
  void batchAdd(
      llama_batch batch, int id, int pos, List<int> seqIds, bool logits) {
    batch.token[batch.n_tokens] = id;
    batch.pos[batch.n_tokens] = pos;
    batch.n_seq_id[batch.n_tokens] = seqIds.length;
    for (int i = 0; i < seqIds.length; i++) {
      batch.seq_id[batch.n_tokens][i] = seqIds[i];
    }
    batch.logits[batch.n_tokens] = logits ? 1 : 0;
    batch.n_tokens += 1;
  }

  /// Converts a text string to a list of token IDs.
  ///
  /// This function tokenizes the given string into a sequence of integers representing tokens.
  /// An optional flag 'addBos' indicates whether to prepend a beginning-of-sentence token.
  /// The function handles memory allocation and conversion between Dart strings and native character arrays.
  List<int> tokenize(String text, bool addBos) {
    Pointer<Char> cchar = text.toNativeUtf8().cast<Char>();

    int nUtf8CodeUnits = utf8.encode(text).length;
    int nTokens = nUtf8CodeUnits + (addBos ? 1 : 0) + 1;

    Pointer<llama_token> tokens =
        malloc.allocate<llama_token>(nTokens * sizeOf<llama_token>());

    try {
      int tokenCount = lib.llama_tokenize(
          model, cchar, nUtf8CodeUnits, tokens, nTokens, addBos, true);

      List<int> tokensList = [];
      for (int i = 0; i < tokenCount; i++) {
        tokensList.add(tokens[i]);
      }

      return tokensList;
    } finally {
      malloc.free(tokens);
      malloc.free(cchar);
    }
  }

  /// Converts a token ID to its corresponding string representation.
  ///
  /// This utility function takes a token ID and returns the associated text piece.
  /// It handles the conversion and memory management involved in this process.
  /// This is typically used in decoding the output of the model.
  String tokenToPiece(int token) {
    int bufferSize = 64;
    Pointer<Char> result = malloc.allocate<Char>(bufferSize);
    try {
      int bytesWritten =
          lib.llama_token_to_piece(model, token, result, bufferSize);

      bytesWritten = min(bytesWritten, bufferSize - 1);

      final byteBuffer = result.cast<Uint8>().asTypedList(bytesWritten);

      return utf8.decode(byteBuffer, allowMalformed: true);
    } finally {
      malloc.free(result);
    }
  }

  /// Raw UTF-8 bytes of a token piece, without any decoding.
  Uint8List tokenToPieceBytes(int token) {
    const bufferSize = 256;
    Pointer<Char> result = malloc.allocate<Char>(bufferSize);
    try {
      int bytesWritten =
          lib.llama_token_to_piece(model, token, result, bufferSize);
      if (bytesWritten < 0) bytesWritten = 0;
      if (bytesWritten > bufferSize) bytesWritten = bufferSize;
      return Uint8List.fromList(
          result.cast<Uint8>().asTypedList(bytesWritten));
    } finally {
      malloc.free(result);
    }
  }

  /// Decodes complete UTF-8 sequences from [_pendingBytes] and keeps the
  /// incomplete tail for the next call. See [drainUtf8Incremental].
  String _drainUtf8() {
    if (_pendingBytes.isEmpty) return "";
    final (out, consumed) = drainUtf8Incremental(_pendingBytes);
    if (consumed > 0) _pendingBytes.removeRange(0, consumed);
    return out;
  }
}

/// Incremental UTF-8 decoder for token streams (pure function; unit-testable
/// without native lib). Returns `(decodedText, consumedByteCount)`; removing
/// the consumed prefix from the stream buffer is the caller's job.
///
/// CJK characters are frequently split across token boundaries, so a buffer
/// may end mid-sequence. Strategy:
/// - complete valid sequences are emitted;
/// - an incomplete tail whose bytes so far are consistent with its leading
///   byte's expected length is KEPT for the next token (never flushed as
///   U+FFFD — that produced visible "�" artifacts);
/// - genuinely invalid bytes (bad leading byte or broken continuation) are
///   skipped one byte at a time so decoding can never throw nor stall.
(String, int) drainUtf8Incremental(List<int> bytes) {
  final out = StringBuffer();
  var i = 0;

  /// Expected total length for a sequence starting with [lead], or -1 if the
  /// leading byte can never start a valid sequence.
  int needOf(int lead) {
    if (lead < 0x80) return 1;
    if (lead >= 0xC2 && lead <= 0xDF) return 2;
    if (lead >= 0xE0 && lead <= 0xEF) return 3;
    if (lead >= 0xF0 && lead <= 0xF4) return 4;
    return -1; // continuation byte as head, 0xC0/0xC1 overlong, 0xF5+ invalid
  }

  while (i < bytes.length) {
    final need = needOf(bytes[i]);
    if (need < 0) {
      i++; // junk leading byte: skip
      continue;
    }
    if (i + need > bytes.length) break; // incomplete tail: keep for next token
    var ok = true;
    for (var k = 1; k < need; k++) {
      if ((bytes[i + k] & 0xC0) != 0x80) {
        ok = false;
        break;
      }
    }
    if (!ok) {
      i++; // broken continuation: skip this head, rescan from next byte
      continue;
    }
    try {
      out.write(utf8.decode(bytes.sublist(i, i + need)));
    } on FormatException {
      i++; // surrogate half / other invalid sequence: skip head byte
      continue;
    }
    i += need;
  }
  return (out.toString(), i);
}
