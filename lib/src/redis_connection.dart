import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:dox_convert/dox_convert.dart';
import 'package:ioredis/ioredis.dart';
import 'package:ioredis/src/default.dart';
import 'package:ioredis/src/redis_message_encoder.dart';
import 'package:ioredis/src/redis_parser.dart';

/// One command (or one pipeline) that waits for its replies.
class _PendingReply {
  final Completer<dynamic> completer = Completer<dynamic>();

  /// How many replies this entry needs before it is done.
  final int expected;

  /// When true, complete with all replies as a list, errors included.
  final bool isPipeline;

  /// True when this entry holds a blocking command, like BRPOP.
  final bool blocking;

  /// Replies so far. Only used when more than one reply is expected.
  List<dynamic>? replies;

  /// Time on [RedisConnection._clock] (ms) when this command times out.
  /// -1: no limit.
  int deadline = -1;

  /// The command, kept only while it waits for a connect.
  List<Object>? command;
  List<List<String>>? pipeline;

  _PendingReply(this.expected, this.isPipeline, this.blocking);
}

/// a function that gets each command and its time, see
/// [RedisConnection.commandListener]
typedef RedisCommandListener = void Function(
  List<Object> command,
  Duration elapsed,
);

class RedisConnection {
  /// Called after each [sendCommand] of every connection ends (also when
  /// it fails), with the command and its time, eg. for a debug tool. For
  /// [sendPipeline] it is called once for each command, with the time of
  /// the whole pipeline. It
  /// runs in the zone of the caller. An error in it is dropped. Null by
  /// default: then the cost is one null check.
  static RedisCommandListener? commandListener;

  /// Redis option
  RedisOptions option = defaultRedisOptions;

  /// Current status of redis connection
  RedisConnectionStatus status = RedisConnectionStatus.disconnected;

  /// Current active socket;
  Socket? _redisSocket;

  /// Listener of the current socket
  StreamSubscription<Uint8List>? _subscription;

  /// Total retry count
  int _totalRetry = 0;

  /// Commands that wait for a reply, in the order they were sent.
  /// Redis answers in the same order, so the first reply belongs to the first entry.
  final Queue<_PendingReply> _pending = Queue<_PendingReply>();

  /// Commands that wait for a connect. They are not written yet.
  final Queue<_PendingReply> _waiting = Queue<_PendingReply>();

  /// Checks command deadlines. Runs only while commands wait.
  Timer? _sweepTimer;

  /// Cheap clock for deadlines (no DateTime per command)
  static final Stopwatch _clock = Stopwatch()..start();

  /// Parser for the bytes of the current socket
  RedisParser _parser = RedisParser();

  /// Running connect, so many callers wait for the same connect
  Future<void>? _connecting;

  /// Bytes of commands that are not written to the socket yet
  final RedisMessageEncoder _encoder = RedisMessageEncoder();

  /// True when a microtask will write [_encoder] to the socket
  bool _flushScheduled = false;

  /// To check whether it should reconnect
  /// when socket is manually disconnect.
  bool _shouldReconnect = true;

  /// should not throw when disconnect is called programmatically
  bool _shouldThrowErrorOnConnection = true;

  /// Listeners of subscribers
  final Map<List<String>, RedisSubscriber> subscribeListeners =
      <List<String>, RedisSubscriber>{};

  /// Listeners of pattern subscribers, by pattern. One pattern can have
  /// many subscribers, in the order they were added. A pattern with no
  /// subscribers is removed, never kept as an empty list.
  final Map<String, List<RedisSubscriber>> patternListeners =
      <String, List<RedisSubscriber>>{};

  /// True after the first connect worked. A later connect is a reconnect.
  bool _connectedBefore = false;

  bool _keepBytes = false;

  /// True after onError got an error of the current socket. One failure
  /// can come as a stream error, a socket.done error and the stream end.
  /// Only the first one goes to onError.
  bool _socketFailed = false;

  RedisConnection([RedisOptions? opt]) {
    if (opt != null) {
      option = opt;
    }
  }

  /// check connection is free (no command waits for a reply or a connect)
  bool get isBusy => _pending.isNotEmpty || _waiting.isNotEmpty;

  /// True while a blocking command (BLPOP, BRPOP, XREAD BLOCK, WAIT, ...)
  /// waits for its reply. Other commands should use another connection then.
  bool get isBlocked => _blocking > 0;

  /// Number of blocking commands sent and not answered yet
  int _blocking = 0;

  /// Get current connection status
  String getStatus() => status.name;

  /// When true, the parser keeps bulk strings as bytes, so pub/sub
  /// messages keep their exact bytes. Command replies are still `String`.
  /// [Redis.subscribe] and [Redis.psubscribe] turn this on.
  bool get keepBytes => _keepBytes;

  set keepBytes(bool value) {
    _keepBytes = value;
    _parser.keepBytes = value;
  }

  /// Set custom socket
  void setSocket(Socket socket) {
    // the socket in use: nothing to change, and it must not be closed
    if (identical(socket, _redisSocket)) return;
    if (status != RedisConnectionStatus.connected) {
      _redisSocket = socket;
      return;
    }

    /// Connected: nothing would listen to the new socket or watch it for
    /// write errors. So close the old socket and connect again on the new
    /// one, like a reconnect. Cancel the listener first, so _onDone does
    /// not run for the old socket.
    _subscription?.cancel();
    _subscription = null;
    _redisSocket?.destroy();
    _redisSocket = socket;
    _encoder.clear();
    _failPending(_socketError('Redis disconnected'));
    status = RedisConnectionStatus.disconnected;
    unawaited(connect().catchError(_throwSafeError));
  }

  /// Connect to redis connection
  /// ```
  /// await redis.connect()
  /// ```
  Future<void> connect() {
    _shouldReconnect = true;
    _shouldThrowErrorOnConnection = true;
    return _connecting ??= _connect().whenComplete(_clearConnecting);
  }

  void _clearConnecting() {
    _connecting = null;
  }

  /// Connect, and try again with the backoff until it works, or until the
  /// error is not one that goes away. A loop, not recursion, so a long
  /// run of retries does not grow the stack.
  Future<void> _connect() async {
    while (true) {
      _totalRetry++;
      _socketFailed = false;
      try {
        status = RedisConnectionStatus.connecting;

        /// Create new socket if not exist
        if (_redisSocket == null) {
          if (option.secure == true) {
            _redisSocket = await SecureSocket.connect(
              option.host,
              option.port,
              timeout: option.connectTimeout,
              onBadCertificate: option.onBadCertificate,
            );
          } else {
            _redisSocket = await Socket.connect(
              option.host,
              option.port,
              timeout: option.connectTimeout,
            );
          }
        }

        /// disconnect() was called while the socket was still connecting.
        /// It could not close a socket that did not exist yet. Close it now.
        if (!_shouldReconnect) {
          await _closeUnusedSocket();
          return;
        }

        /// Setting socket option to tcp no delay
        /// If tcpNoDelay is enabled, the socket will not buffer data internally,
        /// but instead write each data chunk as an individual TCP packet.
        _redisSocket?.setOption(SocketOption.tcpNoDelay, true);

        /// A failed write (like "Connection reset by peer") is reported on
        /// socket.done. Without a handler it is an uncaught error that
        /// kills the isolate.
        _watchWriteErrors(_redisSocket!);

        /// listening for response
        _listenResponseFromRedis();

        /// Status stays `connecting` until AUTH and SELECT are done.
        /// Other commands wait for this connect, so none of them can run
        /// before AUTH or on the wrong database.
        /// The handshake has its own connectTimeout, so a server that
        /// never replies cannot hang the connect.
        await _handshake().timeout(
          option.connectTimeout,
          onTimeout: _handshakeTimedOut,
        );
        _connectedBefore = true;

        /// Reset the retry count only after the handshake works. A handshake
        /// that fails (like LOADING) must still back off more each time.
        _totalRetry = 0;

        /// disconnect() was called during the handshake. Its socket close
        /// ends this connection, so do not mark it connected.
        if (!_shouldReconnect) {
          await _closeUnusedSocket();
          return;
        }

        /// Set status as connected
        status = RedisConnectionStatus.connected;
        return;
      } catch (error) {
        /// Close this socket. Cancel the listener first, so _onDone does not
        /// run for it.
        await _subscription?.cancel();
        _subscription = null;
        _redisSocket?.destroy();
        _redisSocket = null;
        _encoder.clear();
        _failPending(error);
        status = RedisConnectionStatus.disconnected;

        /// disconnect() was called. The error is only a result of the close
        /// (like a write to a closed socket), so do not report it.
        if (!_shouldReconnect) return;

        if (error is SocketException) {
          /// Keep the OS error: it has the cause and the error number
          /// also when the message has not (`Cannot connect`).
          _reportSocketError(
            _socketError(error.message, osError: error.osError),
          );
        } else if (error is OSError) {
          /// When the server resets the connection during connect,
          /// Socket.connect or setOption can throw a plain OSError.
          /// It is a network error too, so try again.
          _reportSocketError(_socketError(error.message, osError: error));
        } else if (_isTemporary(error)) {
          /// The server is not ready yet, like LOADING after a restart.
          /// Try again with the normal backoff.
          _throwSafeError(error);
        } else {
          /// AUTH or SELECT failed for good, like a wrong password.
          /// No reconnect. The next command connects again and gets the error.
          rethrow;
        }
      }

      /// SocketException or a temporary error. Wait, then try again.
      if (!_shouldReconnect) return;
      await Future<void>.delayed(
        (option.retryStrategy ?? defaultRedisOptions.retryStrategy!)(
          _totalRetry,
        ),
      );

      /// disconnect() can be called during the wait.
      if (!_shouldReconnect) return;
    }
  }

  /// Close the socket after disconnect() was called during a connect.
  /// The listener is cancelled first, so _onDone does not start a reconnect.
  Future<void> _closeUnusedSocket() async {
    await _subscription?.cancel();
    _subscription = null;
    _redisSocket?.destroy();
    _redisSocket = null;
    _encoder.clear();
    _totalRetry = 0;
    status = RedisConnectionStatus.disconnected;
  }

  /// Error replies that go away by themselves after a short time.
  static const List<String> _temporaryErrors = <String>[
    'LOADING',
    'BUSY',
    'MASTERDOWN',
    'TRYAGAIN',
  ];

  bool _isTemporary(Object error) {
    if (error is! RedisError) return false;
    String code = error.message.split(' ').first;
    return _temporaryErrors.contains(code);
  }

  /// AUTH, SELECT, and SUBSCRIBE again after a reconnect.
  Future<void> _handshake() async {
    /// If username is provided, we need to login before calling other commands
    await _login();

    /// Select database index
    await _selectDatabaseIndex();

    /// After a reconnect, subscribe again to the same channels and patterns
    if (_connectedBefore) await _resubscribe();
  }

  /// A SocketException, so the connect tries again like for a network error.
  Never _handshakeTimedOut() {
    throw _socketError('Redis handshake timed out');
  }

  /// Listen response from redis and sent to completer or callback.
  /// onDone callback is use to listen redis disconnect to reconnect
  void _listenResponseFromRedis() {
    _parser = RedisParser()..keepBytes = _keepBytes;
    _subscription = _redisSocket?.listen(
      _onData,
      onError: _onSocketError,
      onDone: _onDone,
    );
  }

  /// Parse new bytes and hand every complete reply to its owner
  void _onData(List<int> data) {
    List<dynamic> replies;
    try {
      replies = _parser.feed(data);
    } on FormatException catch (e) {
      /// Bad bytes from the server. Thrown here, it would be an uncaught
      /// error that kills the isolate. The parser state is broken too,
      /// so drop the connection like a network error.
      _drop(_socketError('Bad reply from Redis: ${e.message}'));
      return;
    }
    for (int i = 0; i < replies.length; i++) {
      dynamic reply = replies[i];
      if (reply is List && _dispatchPushMessage(reply)) continue;
      if (_pending.isEmpty) continue;
      if (_keepBytes) reply = _bytesToText(reply);

      _PendingReply entry = _pending.first;
      if (entry.expected > 1 && !entry.isPipeline && reply is RedisError) {
        // SUBSCRIBE a b waits for one reply per name. But Redis sends only
        // one error when the whole command fails (like -NOPERM). Fail now,
        // or the command waits forever.
        _takeFirst();
        entry.completer.completeError(reply);
        continue;
      }
      if (entry.expected > 1 || entry.isPipeline) {
        List<dynamic> got = entry.replies ??= <dynamic>[];
        got.add(reply);
        if (got.length < entry.expected) continue;
        _takeFirst();
        if (entry.isPipeline) {
          entry.completer.complete(got);
          continue;
        }
      } else {
        _takeFirst();
      }
      if (reply is RedisError) {
        entry.completer.completeError(reply);
      } else {
        entry.completer.complete(reply);
      }
    }
  }

  /// Send pub/sub messages to the listeners.
  /// Returns true when the reply was a pub/sub message.
  /// With [keepBytes], the parts of the reply are bytes. Names are made
  /// `String` here, and the message stays bytes until a callback needs it.
  /// Only in subscriber mode ([keepBytes] is on). It is on before
  /// SUBSCRIBE or PSUBSCRIBE is sent and off only when no subscription is
  /// left. Then Redis allows only pub/sub commands, PING and QUIT, and none
  /// of their replies look like a message. In normal mode a reply like
  /// LRANGE can be ['message', 'a', 'b'], so it is never taken there.
  /// In subscriber mode a message with no listener is dropped, so it can
  /// never become the reply of a waiting command.
  bool _dispatchPushMessage(List<dynamic> reply) {
    if (reply.isEmpty || !_keepBytes) return false;
    dynamic kind = reply[0];
    if (kind is Uint8List) kind = _text(kind);

    if (kind == 'message' && reply.length == 3) {
      String channel = _text(reply[1]);
      dynamic message = reply[2];
      for (RedisSubscriber cb in _findSubscribeListeners(channel)) {
        /// One callback that throws must not stop the other callbacks.
        /// Its error goes to onError.
        try {
          _guard(cb.onMessageBytes?.call(channel, _bytes(message)));
        } catch (error) {
          _throwSafeError(error);
        }
        try {
          _guard(cb.onMessage?.call(channel, _textOrNull(message)));
        } catch (error) {
          _throwSafeError(error);
        }
      }
      return true;
    }

    if (kind == 'pmessage' && reply.length == 4) {
      String pattern = _text(reply[1]);
      String channel = _text(reply[2]);
      List<RedisSubscriber>? listeners = patternListeners[pattern];
      if (listeners == null) return true;
      dynamic message = reply[3];
      // A copy, so a callback can psubscribe or punsubscribe safely.
      for (RedisSubscriber cb in List<RedisSubscriber>.of(listeners)) {
        /// One callback that throws must not stop the other callbacks.
        /// Its error goes to onError.
        try {
          if (cb.onPatternMessageBytes != null) {
            _guard(
              cb.onPatternMessageBytes!(pattern, channel, _bytes(message)),
            );
          } else {
            _guard(cb.onMessageBytes?.call(channel, _bytes(message)));
          }
        } catch (error) {
          _throwSafeError(error);
        }
        try {
          if (cb.onPatternMessage != null) {
            _guard(
              cb.onPatternMessage!(pattern, channel, _textOrNull(message)),
            );
          } else {
            _guard(cb.onMessage?.call(channel, _textOrNull(message)));
          }
        } catch (error) {
          _throwSafeError(error);
        }
      }
      return true;
    }
    return false;
  }

  /// An async callback that throws gives a failed Future. Send that error
  /// to onError too, or it ends the process as an unhandled error.
  void _guard(void result) {
    Object? value = result as Object?;
    if (value is Future) unawaited(value.catchError(_throwSafeError));
  }

  /// Decode bytes as UTF-8. Bad bytes become U+FFFD, it never throws.
  String _text(dynamic value) => value is Uint8List
      ? utf8.decode(value, allowMalformed: true)
      : value as String;

  String? _textOrNull(dynamic value) => value == null ? null : _text(value);

  /// A copy of the message bytes, so the caller can keep it safely.
  Uint8List _bytes(dynamic value) {
    if (value is Uint8List) return Uint8List.fromList(value);
    return utf8.encode(value as String? ?? '');
  }

  /// Turn bytes into `String` in a command reply, also inside arrays.
  dynamic _bytesToText(dynamic reply) {
    if (reply is Uint8List) return _text(reply);
    if (reply is List) {
      for (int i = 0; i < reply.length; i++) {
        reply[i] = _bytesToText(reply[i]);
      }
    }
    return reply;
  }

  /// Send SUBSCRIBE and PSUBSCRIBE again for all listeners.
  Future<void> _resubscribe() async {
    List<String> channels = subscribeListeners.keys
        .expand((List<String> c) => c)
        .toList();
    if (channels.isNotEmpty) {
      await _sendHandshake(<String>['SUBSCRIBE', ...channels]);
    }
    List<String> patterns = patternListeners.keys.toList();
    if (patterns.isNotEmpty) {
      await _sendHandshake(<String>['PSUBSCRIBE', ...patterns]);
    }
  }

  /// Handle an error from socket.done (a failed write).
  /// Fail the waiting commands and close the socket. The read side then
  /// ends, and _onDone (or the catch in _connect) reconnects as usual.
  void _watchWriteErrors(Socket socket) {
    Future<dynamic> done;
    try {
      done = socket.done;
    } catch (_) {
      // A fake socket (like a test mock) with no done. Nothing to watch.
      return;
    }
    done.catchError((Object error) {
      // An old socket that was already replaced. Nothing to do.
      if (!identical(socket, _redisSocket)) return null;
      _onSocketError(error);
      socket.destroy();
      return null;
    });
  }

  void _onSocketError(Object error) {
    _reportSocketError(error);
    _failPending(error);
  }

  /// Give a socket error to onError, but only the first one of a socket.
  void _reportSocketError(Object error) {
    if (_socketFailed) return;
    _socketFailed = true;
    _throwSafeError(error);
  }

  Future<void> _onDone() async {
    /// Destroy existing socket
    /// and setting null to create again on reconnect
    _redisSocket?.destroy();
    _redisSocket = null;
    _encoder.clear();
    status = RedisConnectionStatus.disconnected;

    SocketException error = _socketError('Redis disconnected');
    _failPending(error);
    _reportSocketError(error);
    if (_shouldReconnect) {
      /// Nobody waits for this reconnect, so its error (like a failed
      /// AUTH) must go to onError. Thrown here, it would crash the app.
      try {
        await connect();
      } catch (error) {
        _throwSafeError(error);
      }
    }
  }

  /// Fail every waiting command, so no caller waits forever
  void _failPending(Object error) {
    while (_pending.isNotEmpty) {
      _takeFirst().completer.completeError(error);
    }
    _stopSweepIfIdle();
  }

  _PendingReply _takeFirst() {
    _PendingReply entry = _pending.removeFirst();
    if (entry.blocking) _blocking--;
    return entry;
  }

  /// Disconnect redis connection
  Future<void> disconnect() async {
    _shouldReconnect = false;
    _shouldThrowErrorOnConnection = false;
    await _redisSocket?.close();
    _stopSweepIfIdle();
  }

  /// Send QUIT, then close the connection without reconnect
  Future<dynamic> quit() async {
    if (status != RedisConnectionStatus.connected) {
      await connect();
    }
    // Set the flags first. Redis closes the socket right after the reply.
    _shouldReconnect = false;
    _shouldThrowErrorOnConnection = false;
    dynamic reply = await sendCommand(<String>['QUIT']);
    await disconnect();
    return reply;
  }

  /// Disconnect redis connection
  void destroy() async {
    _shouldReconnect = false;
    _shouldThrowErrorOnConnection = false;
    _redisSocket?.destroy();
    _stopSweepIfIdle();
  }

  /// Send redis command and wait for its reply.
  /// Each argument is a `String` or a `Uint8List` (sent as raw bytes).
  /// An error reply from redis throws [RedisError].
  /// ```
  /// await redis.sendCommand(['SET', 'foo', 'bar']);
  /// await redis.sendCommand(['GET', 'foo']);
  /// ```
  Future<dynamic> sendCommand(List<Object> commandList) {
    RedisCommandListener? listener = commandListener;
    if (listener != null) return _sendTold(commandList, listener);
    return _send(
      commandList,
      null,
      _expectedReplies(commandList),
      _isBlocking(commandList),
    );
  }

  Future<dynamic> _sendTold(
    List<Object> commandList,
    RedisCommandListener listener,
  ) async {
    Stopwatch watch = Stopwatch()..start();
    try {
      return await _send(
        commandList,
        null,
        _expectedReplies(commandList),
        _isBlocking(commandList),
      );
    } finally {
      try {
        listener(commandList, watch.elapsed);
      } catch (_) {
        // a listener never fails the command
      }
    }
  }

  /// Send many commands in one write and wait for all replies.
  /// Error replies do not throw. They are [RedisError] items in the result.
  /// ```
  /// List<dynamic> res = await connection.sendPipeline([
  ///   ['SET', 'foo', 'bar'],
  ///   ['GET', 'foo'],
  /// ]);
  /// ```
  Future<List<dynamic>> sendPipeline(List<List<String>> commands) async {
    if (commands.isEmpty) return <dynamic>[];
    // Inside MULTI a blocking command does not block.
    bool blocking = false;
    if (commands.first.isEmpty ||
        commands.first.first.toUpperCase() != 'MULTI') {
      for (List<String> c in commands) {
        if (_isBlocking(c)) blocking = true;
      }
    }
    RedisCommandListener? listener = commandListener;
    if (listener == null) {
      return await _send(null, commands, commands.length, blocking);
    }
    Stopwatch watch = Stopwatch()..start();
    try {
      return await _send(null, commands, commands.length, blocking);
    } finally {
      for (List<String> command in commands) {
        try {
          listener(command, watch.elapsed);
        } catch (_) {
          // a listener never fails the pipeline
        }
      }
    }
  }

  /// Send one command, or many commands as one pipeline.
  /// Commands sent in the same event-loop turn are written together.
  Future<dynamic> _send(
    List<Object>? command,
    List<List<String>>? pipeline,
    int expected,
    bool blocking,
  ) {
    _PendingReply entry = _PendingReply(expected, pipeline != null, blocking);
    Duration? timeout = option.commandTimeout;
    // Blocking commands and subscriber connections ([keepBytes] is on
    // after SUBSCRIBE or PSUBSCRIBE) wait on purpose: no deadline.
    if (timeout != null &&
        !blocking &&
        !_keepBytes &&
        timeout > Duration.zero) {
      entry.deadline = _clock.elapsedMilliseconds + timeout.inMilliseconds;
      _sweepTimer ??= Timer.periodic(_sweepEvery(timeout), _sweep);
    }
    if (blocking) _blocking++;
    // Older commands may still wait for _sendWaiting. Stay behind them.
    if (status != RedisConnectionStatus.connected ||
        _redisSocket == null ||
        _waiting.isNotEmpty) {
      return _connectThenSend(entry, command, pipeline);
    }
    _enqueue(entry, command, pipeline);
    return entry.completer.future;
  }

  void _enqueue(
    _PendingReply entry,
    List<Object>? command,
    List<List<String>>? pipeline,
  ) {
    // Encode first. Add to _pending only when the encode worked, so a bad
    // argument cannot leave an entry that steals the next reply.
    int start = _encoder.length;
    try {
      if (command != null) {
        _encoder.write(command);
      } else {
        for (int i = 0; i < pipeline!.length; i++) {
          _encoder.write(pipeline[i]);
        }
      }
    } catch (error) {
      // Remove the half-written bytes. Bytes of earlier commands stay.
      _encoder.truncate(start);
      if (entry.blocking) _blocking--;
      entry.completer.completeError(error);
      // The check timer may have started for this entry. Stop it if idle.
      _stopSweepIfIdle();
      return;
    }
    _pending.add(entry);
    // Auto-pipelining: write once, after the code of this turn is done.
    if (!_flushScheduled) {
      _flushScheduled = true;
      scheduleMicrotask(_flush);
    }
  }

  /// Keep the command until the connect is done, then send it.
  Future<dynamic> _connectThenSend(
    _PendingReply entry,
    List<Object>? command,
    List<List<String>>? pipeline,
  ) {
    int? max = option.maxQueuedCommands;
    if (max != null && _waiting.length >= max) {
      if (entry.blocking) _blocking--;
      // The check timer may have started for this entry. Stop it if idle.
      _stopSweepIfIdle();
      return Future<dynamic>.error(
        RedisQueueFullError(
          'Redis is not connected and $max commands already wait',
        ),
      );
    }
    entry.command = command;
    entry.pipeline = pipeline;
    _waiting.add(entry);
    if (status == RedisConnectionStatus.connected && _redisSocket != null) {
      // Already connected: no new connect. Send the waiting commands in
      // order after this turn.
      scheduleMicrotask(_sendWaiting);
    } else {
      unawaited(connect().then<void>(_sendWaiting, onError: _failWaiting));
    }
    return entry.completer.future;
  }

  /// The connect is done: send all waiting commands, in order.
  void _sendWaiting([void _]) {
    if (_redisSocket == null) {
      _failWaiting(_socketError('Redis is not connected'));
      return;
    }
    while (_waiting.isNotEmpty) {
      _PendingReply entry = _waiting.removeFirst();
      List<Object>? command = entry.command;
      List<List<String>>? pipeline = entry.pipeline;
      entry.command = null;
      entry.pipeline = null;
      _enqueue(entry, command, pipeline);
    }
  }

  /// The connect failed for good: fail all waiting commands.
  void _failWaiting(Object error) {
    while (_waiting.isNotEmpty) {
      _failWaitingEntry(_waiting.removeFirst(), error);
    }
    _stopSweepIfIdle();
  }

  /// Stop the check timer when no command waits, so it does not keep the
  /// process alive.
  void _stopSweepIfIdle() {
    if (_pending.isEmpty && _waiting.isEmpty) {
      _sweepTimer?.cancel();
      _sweepTimer = null;
    }
  }

  void _failWaitingEntry(_PendingReply entry, Object error) {
    if (entry.blocking) _blocking--;
    entry.command = null;
    entry.pipeline = null;
    entry.completer.completeError(error);
  }

  /// How often to check deadlines. A command fails at most a tenth of
  /// [timeout] late.
  /// ponytail: one fixed check interval per connection, set by the first
  /// timed command. A one-shot timer at the next deadline is the upgrade
  /// if the late margin ever matters.
  static Duration _sweepEvery(Duration timeout) {
    int ms = timeout.inMilliseconds ~/ 10;
    return Duration(milliseconds: ms < 1 ? 1 : ms);
  }

  /// Fail commands that are past their deadline.
  void _sweep(Timer timer) {
    if (_pending.isEmpty && _waiting.isEmpty) {
      timer.cancel();
      _sweepTimer = null;
      return;
    }
    int now = _clock.elapsedMilliseconds;
    // ponytail: scans all waiting commands each check. Fine for the few
    // thousand that can wait; set maxQueuedCommands to cap it.
    // One pass that keeps the order of the commands that stay.
    for (int i = _waiting.length; i > 0; i--) {
      _PendingReply e = _waiting.removeFirst();
      if (e.deadline >= 0 && e.deadline <= now) {
        _failWaitingEntry(e, _timeoutError());
      } else {
        _waiting.add(e);
      }
    }
    // Redis replies in order, so only the first sent command can be late
    // on its own. When it is a blocking command, the others wait for it
    // (as the docs say). Only the first sent command is checked.
    if (_pending.isNotEmpty) {
      int deadline = _pending.first.deadline;
      if (deadline >= 0 && deadline <= now) _drop(_timeoutError());
    }
  }

  RedisTimeoutError _timeoutError() {
    return RedisTimeoutError(
      'Redis command got no reply within '
      '${option.commandTimeout!.inMilliseconds} ms',
    );
  }

  /// Close this connection, fail the commands that wait on it, and
  /// reconnect. A late reply on this socket would go to the wrong command,
  /// so the socket cannot be used again.
  void _drop(Object error) {
    _subscription?.cancel();
    _subscription = null;
    _redisSocket?.destroy();
    _redisSocket = null;
    _encoder.clear();
    _failPending(error);
    _reportSocketError(error);
    status = RedisConnectionStatus.disconnected;
    if (_shouldReconnect) unawaited(connect().catchError(_throwSafeError));
  }

  /// Write all queued command bytes in one socket write.
  void _flush() {
    _flushScheduled = false;
    if (_encoder.length == 0) return;
    Socket? socket = _redisSocket;
    if (socket == null) {
      /// The socket closed after these commands were queued (like during
      /// the handshake). No reply can come, so fail them now. Else they
      /// wait until the handshake timeout.
      _encoder.clear();
      _failPending(_socketError('Redis disconnected'));
      return;
    }
    try {
      socket.add(_encoder.takeBytes());
    } catch (error) {
      _failPending(error);
    }
  }

  /// Blocking commands can wait a long time for their reply.
  bool _isBlocking(List<Object> command) {
    if (command.isEmpty) return false;
    Object name = command.first;
    if (name is! String || name.length < 4) return false;
    int c = name.codeUnitAt(0) | 0x20; // lower case
    if (c != 0x62 && c != 0x77 && c != 0x78) return false; // b w x
    switch (name.toUpperCase()) {
      case 'BLPOP':
      case 'BRPOP':
      case 'BRPOPLPUSH':
      case 'BLMOVE':
      case 'BLMPOP':
      case 'BZPOPMIN':
      case 'BZPOPMAX':
      case 'BZMPOP':
      case 'WAIT':
      case 'WAITAOF':
        return true;
      case 'XREAD':
      case 'XREADGROUP':
        for (Object arg in command) {
          if (arg is String && arg.toUpperCase() == 'BLOCK') return true;
        }
    }
    return false;
  }

  /// SUBSCRIBE a b c gets one reply per channel. Other commands get one reply.
  int _expectedReplies(List<Object> commandList) {
    Object first = commandList.first;
    // Only names of 9 to 12 letters can be one of these.
    if (first is! String || first.length < 9 || first.length > 12) return 1;
    String name = first;
    name = name.toUpperCase();
    if (name == 'SUBSCRIBE' ||
        name == 'PSUBSCRIBE' ||
        name == 'UNSUBSCRIBE' ||
        name == 'PUNSUBSCRIBE') {
      return commandList.length > 1 ? commandList.length - 1 : 1;
    }
    return 1;
  }

  /// Get every subscribe listener for the channel. Each subscriber is
  /// listed once, even if it has the channel in more than one list.
  Set<RedisSubscriber> _findSubscribeListeners(String channel) {
    Set<RedisSubscriber> found = Set<RedisSubscriber>.identity();
    subscribeListeners.forEach((List<String> channels, RedisSubscriber cb) {
      if (channels.contains(channel)) found.add(cb);
    });
    return found;
  }

  /// Login to redis
  Future<dynamic> _login() async {
    String? username = option.username;
    String? password = option.password;
    if (password != null) {
      List<String> commands = username != null
          ? <String>['AUTH', username, password]
          : <String>['AUTH', password];
      return await _sendHandshake(commands);
    }
  }

  /// Select database index
  Future<dynamic> _selectDatabaseIndex() async {
    return await _sendHandshake(<String>['SELECT', option.db.toString()]);
  }

  /// Send a command while connecting. It does not wait for the connect
  /// (that would wait for itself), so it goes straight to the socket.
  /// It has no command deadline: connectTimeout covers the handshake.
  Future<dynamic> _sendHandshake(List<String> command) {
    _PendingReply entry = _PendingReply(
      _expectedReplies(command),
      false,
      false,
    );
    _enqueue(entry, command, null);
    return entry.completer.future;
  }

  /// Build a SocketException for this connection.
  /// option.host can be a hostname like `localhost` or `redis`.
  /// InternetAddress() only takes an IP address and throws for a hostname,
  /// so use tryParse. It gives null for a hostname.
  SocketException _socketError(String message, {OSError? osError}) {
    return SocketException(
      message,
      osError: osError,
      address: InternetAddress.tryParse(option.host),
      port: option.port,
    );
  }

  /// Safely throw error
  /// If redis connection error,
  /// stop throwing error to prevent application crash.
  /// If onError is provided in redisOptions, it will be call to onError,
  /// else error will log safely.
  void _throwSafeError(dynamic err) {
    if (!_shouldThrowErrorOnConnection) return;
    void Function(dynamic)? onError = option.onError;
    if (onError != null) {
      onError(err);
    } else {
      print('[redis] ${err.toString()}');
    }
  }
}
