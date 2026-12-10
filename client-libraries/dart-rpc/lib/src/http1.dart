import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:skir_client/skir_client.dart';

/// Parsed HTTP/1.1 request passed to the server dispatcher.
final class Http1Request {
  final String method;
  final String rawTarget;
  final String path;
  final String rawQuery;
  final Headers headers;
  final Stream<Uint8List> bodyStream;
  final bool keepAlive;

  const Http1Request({
    required this.method,
    required this.rawTarget,
    required this.path,
    required this.rawQuery,
    required this.headers,
    required this.bodyStream,
    required this.keepAlive,
  });
}

/// Writable HTTP/1.1 response supporting both fixed-length and chunked
/// streaming responses.
final class Http1ResponseWriter {
  final Socket _socket;
  final bool _keepAlive;
  bool _forceClose = false;
  bool _headersSent = false;
  bool _chunked = false;
  bool _closed = false;

  Http1ResponseWriter(this._socket, this._keepAlive);

  bool get headersSent => _headersSent;
  bool get isClosed => _closed;
  bool get shouldClose => _forceClose || !_keepAlive;

  /// Sends a complete response with a known [body] length.
  Future<void> sendComplete(
    int statusCode,
    Headers headers,
    Uint8List body, {
    bool closeConnection = false,
  }) async {
    if (_closed) return;
    if (closeConnection) {
      _forceClose = true;
    }
    _headersSent = true;
    _closed = true;
    final effectiveKeepAlive = _keepAlive && !_forceClose;
    final sb =
        StringBuffer()
          ..write('HTTP/1.1 $statusCode ${_reasonPhrase(statusCode)}\r\n');
    for (final entry in headers.entries) {
      if (entry.key == 'content-length' ||
          entry.key == 'transfer-encoding' ||
          entry.key == 'connection') {
        continue;
      }
      sb.write('${entry.key}: ${entry.value}\r\n');
    }
    sb
      ..write('content-length: ${body.length}\r\n')
      ..write('connection: ${effectiveKeepAlive ? 'keep-alive' : 'close'}\r\n')
      ..write('\r\n');
    _socket.add(utf8.encode(sb.toString()));
    if (body.isNotEmpty) {
      _socket.add(body);
    }
    await _socket.flush();
  }

  /// Starts a streaming chunked HTTP/1.1 response.
  void startChunked(int statusCode, Headers headers) {
    if (_headersSent || _closed) return;
    _headersSent = true;
    _chunked = true;
    final sb =
        StringBuffer()
          ..write('HTTP/1.1 $statusCode ${_reasonPhrase(statusCode)}\r\n');
    for (final entry in headers.entries) {
      if (entry.key == 'content-length' ||
          entry.key == 'transfer-encoding' ||
          entry.key == 'connection') {
        continue;
      }
      sb.write('${entry.key}: ${entry.value}\r\n');
    }
    sb
      ..write('transfer-encoding: chunked\r\n')
      ..write('connection: ${_keepAlive ? 'keep-alive' : 'close'}\r\n')
      ..write('\r\n');
    _socket.add(utf8.encode(sb.toString()));
  }

  /// Writes a single chunk to an active chunked response.
  void writeChunk(Uint8List chunk) {
    if (_closed || !_chunked || chunk.isEmpty) return;
    _socket.add(utf8.encode('${chunk.length.toRadixString(16)}\r\n'));
    _socket.add(chunk);
    _socket.add(const <int>[13, 10]); // \r\n
  }

  /// Finishes a chunked response.
  Future<void> endChunked() async {
    if (_closed) return;
    _closed = true;
    if (_chunked) {
      _socket.add(const <int>[48, 13, 10, 13, 10]); // 0\r\n\r\n
      await _socket.flush();
    }
  }
}

/// Runs an HTTP/1.1 request loop over [socket], reading from [incoming]
/// (which may include already-peeked initial bytes).
Future<void> serveHttp1Connection({
  required Socket socket,
  required Stream<Uint8List> incoming,
  required Future<void> Function(
    Http1Request request,
    Http1ResponseWriter response,
    Future<void> onDisconnect,
  )
  onRequest,
}) async {
  final disconnectCompleter = Completer<void>();
  final reader = _SocketByteReader(
    incoming,
    onDone: () {
      if (!disconnectCompleter.isCompleted) {
        disconnectCompleter.complete();
      }
    },
  );

  try {
    while (true) {
      final Uint8List? headerBytes;
      try {
        headerBytes = await reader.readUntilCrlfCrlf();
      } on TimeoutException {
        if (reader.hasBufferedBytes) {
          await Http1ResponseWriter(socket, false).sendComplete(
            408,
            Headers.of({'content-type': 'text/plain; charset=utf-8'}),
            Uint8List.fromList(utf8.encode('Request Timeout')),
            closeConnection: true,
          );
        }
        break;
      }
      if (headerBytes == null) {
        break;
      }
      final headerText = latin1.decode(headerBytes);
      final lines = headerText.split('\r\n');
      if (lines.isEmpty) break;
      final requestLine = lines[0].split(' ');
      if (requestLine.length < 3) {
        await Http1ResponseWriter(socket, false).sendComplete(
          400,
          Headers.of({'content-type': 'text/plain; charset=utf-8'}),
          Uint8List.fromList(utf8.encode('Bad Request')),
        );
        break;
      }

      final method = requestLine[0].toUpperCase();
      final rawTarget = requestLine[1];
      final version = requestLine[2].toUpperCase();

      final qIndex = rawTarget.indexOf('?');
      final path = qIndex >= 0 ? rawTarget.substring(0, qIndex) : rawTarget;
      final rawQuery = qIndex >= 0 ? rawTarget.substring(qIndex + 1) : '';

      final hdrBuilder = HeadersBuilder();
      for (var i = 1; i < lines.length; i++) {
        final line = lines[i];
        if (line.isEmpty) continue;
        final colon = line.indexOf(':');
        if (colon <= 0) continue;
        final name = line.substring(0, colon).trim();
        final value = line.substring(colon + 1).trim();
        hdrBuilder.append(name, value);
      }
      final headers = hdrBuilder.build();

      final connHeader = headers.get('connection')?.toLowerCase() ?? '';
      final keepAlive =
          version == 'HTTP/1.1'
              ? !connHeader.contains('close')
              : connHeader.contains('keep-alive');

      final transferEncoding =
          headers.get('transfer-encoding')?.toLowerCase() ?? '';
      final isChunkedReq = transferEncoding.contains('chunked');
      final contentLengthStr = headers.getFirst('content-length');
      final contentLength =
          contentLengthStr != null
              ? int.tryParse(contentLengthStr.trim())
              : null;

      var bodyCancelled = false;
      final bodyController = StreamController<Uint8List>(
        onCancel: () {
          bodyCancelled = true;
        },
      );
      final bodyDone = Completer<void>();

      Future<void>(() async {
        try {
          if (isChunkedReq) {
            while (!bodyCancelled && !bodyController.isClosed) {
              final sizeLine = await reader.readLine();
              if (sizeLine == null || bodyCancelled) break;
              final semi = sizeLine.indexOf(';');
              final sizeHex =
                  (semi >= 0 ? sizeLine.substring(0, semi) : sizeLine).trim();
              final chunkSize = int.parse(sizeHex, radix: 16);
              if (chunkSize < 0) {
                throw const FormatException('Negative HTTP/1.1 chunk size');
              }
              if (chunkSize == 0) {
                // Consume trailing headers until empty line.
                while (true) {
                  final trailerLine = await reader.readLine();
                  if (trailerLine == null || trailerLine.isEmpty) break;
                }
                break;
              }
              var remainingChunk = chunkSize;
              while (remainingChunk > 0 &&
                  !bodyCancelled &&
                  !bodyController.isClosed) {
                final want = remainingChunk > 65536 ? 65536 : remainingChunk;
                final slice = await reader.readUpTo(want);
                if (slice == null) {
                  remainingChunk = -1;
                  break;
                }
                remainingChunk -= slice.length;
                if (!bodyCancelled && !bodyController.isClosed) {
                  bodyController.add(slice);
                }
              }
              if (remainingChunk != 0 || bodyCancelled) break;
              // Consume trailing CRLF after chunk data.
              await reader.readExact(2);
            }
          } else if (contentLength != null && contentLength > 0) {
            var remaining = contentLength;
            while (remaining > 0 &&
                !bodyCancelled &&
                !bodyController.isClosed) {
              final want = remaining > 65536 ? 65536 : remaining;
              final chunk = await reader.readUpTo(want);
              if (chunk == null) break;
              remaining -= chunk.length;
              if (!bodyCancelled && !bodyController.isClosed) {
                bodyController.add(chunk);
              }
            }
          }
        } catch (e, st) {
          if (!bodyCancelled && !bodyController.isClosed) {
            bodyController.addError(e, st);
          }
        } finally {
          if (!bodyController.isClosed) {
            await bodyController.close();
          }
          if (!bodyDone.isCompleted) {
            bodyDone.complete();
          }
        }
      });

      final req = Http1Request(
        method: method,
        rawTarget: rawTarget,
        path: path,
        rawQuery: rawQuery,
        headers: headers,
        bodyStream: bodyController.stream,
        keepAlive: keepAlive,
      );
      final resp = Http1ResponseWriter(socket, keepAlive);

      await onRequest(req, resp, disconnectCompleter.future);
      if (resp.shouldClose) {
        bodyCancelled = true;
        break;
      }
      // Ensure request body is fully drained before reading next keep-alive request.
      if (!bodyDone.isCompleted) {
        await bodyController.stream.drain<void>().catchError((_) {});
        await bodyDone.future;
      }
    }
  } catch (_) {
    // Connection closed or reset by peer.
  } finally {
    if (!disconnectCompleter.isCompleted) {
      disconnectCompleter.complete();
    }
    await reader.cancel();
    try {
      await socket.close();
    } catch (_) {}
  }
}

final class _SocketByteReader {
  final StreamSubscription<Uint8List> _sub;
  final List<int> _buf = <int>[];
  bool _done = false;
  Object? _error;
  Completer<void>? _waiter;

  _SocketByteReader(Stream<Uint8List> stream, {required void Function() onDone})
    : _sub = stream.listen(null) {
    _sub.onData((chunk) {
      if (chunk.isNotEmpty) {
        _buf.addAll(chunk);
        _wake();
      }
    });
    _sub.onError((Object err, StackTrace st) {
      _error = err;
      _done = true;
      _wake();
      onDone();
    });
    _sub.onDone(() {
      _done = true;
      _wake();
      onDone();
    });
  }

  void _wake() {
    final w = _waiter;
    if (w != null && !w.isCompleted) {
      _waiter = null;
      w.complete();
    }
  }

  Future<bool> _fill() async {
    if (_buf.isNotEmpty) return true;
    if (_done) {
      if (_error != null) throw _error!;
      return false;
    }
    _waiter = Completer<void>();
    await _waiter!.future;
    if (_buf.isNotEmpty) return true;
    if (_error != null) throw _error!;
    return false;
  }

  bool get hasBufferedBytes => _buf.isNotEmpty;

  Future<Uint8List?> readUntilCrlfCrlf({
    int maxBytes = 64 * 1024,
    Duration headerTimeout = const Duration(seconds: 30),
    Duration keepAliveTimeout = const Duration(seconds: 60),
  }) async {
    while (true) {
      for (var i = 0; i <= _buf.length - 4; i++) {
        if (_buf[i] == 13 &&
            _buf[i + 1] == 10 &&
            _buf[i + 2] == 13 &&
            _buf[i + 3] == 10) {
          final result = Uint8List.fromList(_buf.sublist(0, i));
          _buf.removeRange(0, i + 4);
          return result;
        }
      }
      if (_buf.length > maxBytes) {
        throw const FormatException('HTTP/1.1 header section too large');
      }
      if (_done) return null;
      final timeout = _buf.isEmpty ? keepAliveTimeout : headerTimeout;
      _waiter = Completer<void>();
      await _waiter!.future.timeout(timeout);
      if (_error != null) throw _error!;
    }
  }

  Future<String?> readLine() async {
    while (true) {
      for (var i = 0; i <= _buf.length - 2; i++) {
        if (_buf[i] == 13 && _buf[i + 1] == 10) {
          final line = latin1.decode(_buf.sublist(0, i));
          _buf.removeRange(0, i + 2);
          return line;
        }
      }
      if (_done) return null;
      _waiter = Completer<void>();
      await _waiter!.future;
      if (_error != null) throw _error!;
    }
  }

  Future<Uint8List?> readExact(int count) async {
    while (_buf.length < count) {
      if (_done) return null;
      _waiter = Completer<void>();
      await _waiter!.future;
      if (_error != null) throw _error!;
    }
    final result = Uint8List.fromList(_buf.sublist(0, count));
    _buf.removeRange(0, count);
    return result;
  }

  Future<Uint8List?> readUpTo(int maxCount) async {
    if (_buf.isEmpty) {
      final ok = await _fill();
      if (!ok) return null;
    }
    final take = _buf.length < maxCount ? _buf.length : maxCount;
    final result = Uint8List.fromList(_buf.sublist(0, take));
    _buf.removeRange(0, take);
    return result;
  }

  Future<void> cancel() async {
    await _sub.cancel();
  }
}

String _reasonPhrase(int statusCode) {
  switch (statusCode) {
    case 200:
      return 'OK';
    case 204:
      return 'No Content';
    case 400:
      return 'Bad Request';
    case 401:
      return 'Unauthorized';
    case 403:
      return 'Forbidden';
    case 404:
      return 'Not Found';
    case 405:
      return 'Method Not Allowed';
    case 408:
      return 'Request Timeout';
    case 409:
      return 'Conflict';
    case 412:
      return 'Precondition Failed';
    case 413:
      return 'Payload Too Large';
    case 416:
      return 'Range Not Satisfiable';
    case 429:
      return 'Too Many Requests';
    case 499:
      return 'Client Closed Request';
    case 500:
      return 'Internal Server Error';
    case 501:
      return 'Not Implemented';
    case 502:
      return 'Bad Gateway';
    case 503:
      return 'Service Unavailable';
    case 504:
      return 'Gateway Timeout';
    default:
      return 'Status $statusCode';
  }
}
