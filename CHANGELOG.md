## Unreleased

- Changed: `dart compile exe` does not work with this package any more. Use `dart build cli`. The cause is the native library of `dox_convert`. `dart run` works as before.
- Faster: a text of 64 characters or more uses the UTF-8 code of `dox_convert`. On a local test (Linux, AOT), a value of 1,000 characters is approximately 2 times faster to write. It is approximately 4 to 6 times faster to read. Shorter text is not slower.
- This package now depends on `dox_convert`.

## 3.2.4

- Fix: a failed connect gave `onError` a `SocketException` without its `osError`. Now the error keeps the `OSError`, so the text shows the cause and the error number, for example `(OS Error: Connection refused, errno = 61)`.

## 3.2.3

- New: `RedisConnection.commandListener`, a function that gets each command of `sendCommand` and `sendPipeline` and its time, also when it fails. Null by default: then the cost is one null check.
- The AI agent skill (ioredis-guide) now covers many subscribers on one channel or pattern, errors from subscriber callbacks, and `subscribe` errors like `NOPERM`.

## 3.2.2

- Fix: two `subscribe(list)` calls with the same `List` (for example a `const`
  list) dropped the first subscriber. `subscribe` now copies the list.
- Fix: a `subscribe` or `psubscribe` callback that is `async` and throws
  ended the process. Its error now goes to `onError`, like a sync throw.
- Fix: `disconnect()` during a running connect left the socket open. The
  process did not exit, and the next command failed with `Bad state: Stream
  has already been listened to`. Now the socket is closed when it arrives.
- Fix: two `subscribe()` calls on the same channel gave messages to the first
  one only. Now every subscriber of the channel gets the message.
- Fix: a `subscribe` or `psubscribe` callback that throws no longer stops the
  other callbacks or the rest of the replies. The error goes to `onError`.
- Fix: `subscribe(['a', 'b'])` and `psubscribe([...])` with more than one name
  hung forever when Redis sent back one error, like `NOPERM` for an ACL user
  without channel rights. Now they throw the `RedisError`, and the client goes
  back to normal mode.
- Fix: two `psubscribe()` calls on the same pattern gave messages to the last
  one only. The first one silently stopped getting them. Now every subscriber
  of the pattern gets the message, once. A failed `psubscribe()` removes only
  its own subscriber. `punsubscribe()` still removes all subscribers of the
  pattern.
- Breaking: `RedisConnection.patternListeners` changed type from
  `Map<String, RedisSubscriber>` to `Map<String, List<RedisSubscriber>>`, so
  one pattern can hold many subscribers.
- Fix: `ping()` on a client in subscriber mode threw a type error, because
  Redis answers `["pong", message]` there. Now it returns the same as in normal
  mode: `PONG`, or the message you passed.
- Fix: `unsubscribe()` or `punsubscribe()` followed by a new `subscribe()` or
  `psubscribe()` before the first one ended removed the new subscriber too.
  Redis stayed subscribed, but the client went back to normal mode, the new
  subscriber got nothing, and later messages could be given to the next
  command as its reply. Now only the subscribers that existed when the
  unsubscribe started are removed. In subscriber mode, a message with no
  listener is dropped, so it never becomes a command reply.

## 3.2.1

- Faster: text with non-ASCII characters (like Burmese, accents or emoji) is
  now written as UTF-8 straight into the send buffer. Before, each such value
  was first encoded into its own list and then copied. The bytes on the wire
  are the same as before.
- Memory: the send buffer of a connection is now dropped after a flush when
  it grew bigger than 256 KB. Before, one big command could keep up to 1 MB
  per connection for ever.
- Faster: the `+OK` reply no longer builds a new string each time.
- Change: commands now have a timeout, on by default. A queue limit is new too (opt-in).
  - The problem: while Redis was down, or up but not replying, every command
    waited forever. Each waiting command kept its data in memory, and in a web
    app the HTTP request behind it hung too. Memory grew without limit.
  - `commandTimeout` (default 10 seconds): a command with no reply in this
    time fails with `RedisTimeoutError`. It counts the wait for a connect too.
    When a sent command times out, the client closes that connection, fails
    the other commands that wait on it with the same error, and reconnects.
    A late reply could else go to the wrong command.
  - `maxQueuedCommands` (default `null`, off): set it to cap the commands that
    wait for a connect. One more fails at once with `RedisQueueFullError`.
  - Blocking commands (BLPOP, BRPOP, BLMOVE, BZPOPMIN, XREAD BLOCK, WAIT, ...)
    and subscriber connections (SUBSCRIBE, PSUBSCRIBE) never time out.
  - To turn the timeout off: `RedisOptions(commandTimeout: null)`.
    `commandTimeout: Duration.zero` also turns it off. To turn the queue limit
    on: `RedisOptions(maxQueuedCommands: 1000)`.
  - Both errors extend `RedisError`. Their text never holds command arguments.
- Fix: a bad byte from the server (an unknown reply type) threw an uncaught
  error that could crash the app. Now the client drops the connection, fails
  the waiting commands with a `SocketException`, and reconnects.
- Fix: a command with an argument that cannot be sent (like a `double`) while
  Redis was down could stop the other waiting commands and steal the next
  reply. Now only that command fails with the error. The others are sent.

- Change: a connection error that has no `onError` handler is now printed as `[redis] <error>`. It had no prefix.

## 3.2.0

- Ships an AI agent skill (ioredis-guide). Install it in your app with `dart run skills@ get`.
- Fix: one socket failure could call `onError` two or three times (from the
  stream, from `socket.done` and from the disconnect). Now it calls
  `onError` once, with the first error.
- Fix: `setSocket()` on a connected client did not use the new socket. Nothing
  read its replies or watched it for write errors. Now the client closes the
  old socket and connects on the new one, like a reconnect.
- Fix: `connect()` threw when a fake socket given to `setSocket()` had no
  `done` (it was null or threw). Now such a socket connects.

## 3.0.2

- Fix: the client was marked connected before AUTH and SELECT were done. A
  command sent in that gap could run before AUTH, or on database 0. Now the
  client waits for AUTH, SELECT and the resubscribe first.
- Fix: a failed AUTH on reconnect now goes to `onError`. Before, it could
  crash the app.
- Fix: the handshake now retries when the server is not ready yet (`LOADING`,
  `BUSY`, `MASTERDOWN`, `TRYAGAIN`). A wrong password still throws.
- Fix: the handshake now has a timeout (`connectTimeout`). Before, a server
  that never answered made the connect hang forever.
- Fix: the retry wait grows with each failed handshake, and retries run in a
  loop, so a long run of retries no longer ends in a stack overflow.
  `disconnect()` now stops a retry that is waiting.
- CI: the tests run on a release tag before publishing.
- Fix a crash when the server closes the connection right after connect,
  like a Redis that is restarting. The next write failed with
  `Connection reset by peer`, and nothing handled that error, so it killed
  the app. Now the waiting commands fail and the client reconnects as usual.
- New `RedisOptions.fromUrl(url)`. It reads the host, port, user, password
  and db from a `redis://` URL. A `rediss://` URL turns on TLS. Other
  options are named arguments. The db can also come from `?db=`. Other
  query params are ignored. Error messages hide the user and password.
  The old constructor does not change.
- `RedisSetOption` is now deprecated. It was empty and not used. It will be
  removed in the next major version.
- New tests for AUTH (right and wrong password) and for TLS.

## 3.0.1

- Fix a crash when `host` is a hostname, like `localhost` or a Docker
  service name like `redis`. The client built its `SocketException` errors
  with `InternetAddress(host)`, which only takes an IP address. So it threw
  `Invalid internet address` when the connection closed, when a connect
  failed, or when a command was sent while not connected. Now the error has
  no address for a hostname, and an `InternetAddress` for an IP address.

## 3.0.0

First stable release. It has all the changes from the 2.0.0 alpha
versions below. There are no new changes since 2.0.0-alpha.3.

## 2.0.0-alpha.3

Binary pub/sub. Before, every message was decoded as UTF-8 text, so binary
data like msgpack (used by the Socket.IO Redis adapter) was broken.

- `publish(String channel, Object message)` now takes a `String` or a
  `Uint8List`. Bytes are sent as they are. Other types throw `ArgumentError`.
- New `RedisSubscriber.onMessageBytes` and
  `RedisSubscriber.onPatternMessageBytes` callbacks. They get the exact
  message bytes as `Uint8List`. Bytes that are not valid UTF-8 never throw.
- A subscriber now subscribes again to its channels and patterns after a
  reconnect. Before, it stayed connected but got no more messages.
- `RedisConnection.sendCommand` now takes `List<Object>`. Each argument is a
  `String` or a `Uint8List`.
- New `RedisConnection.keepBytes`. When true, the parser keeps bulk strings
  as bytes. `subscribe()` and `psubscribe()` turn it on. Command replies are
  still `String`. Normal (non pub/sub) connections do not change.

## 2.0.0-alpha.2

Faster. With 64 commands in flight, a GET costs about 10 times less CPU
(13.8 µs down to 1.2 µs per command on an Apple M-series Mac), and
throughput goes from about 76k to 345k ops/s.

Changes:

- Auto-pipelining. Commands sent in the same event-loop turn are written
  together in one socket write. Replies still go to the right caller.
- Commands share the main connection. Before, every command that came while
  the connection was waiting went to another pool connection, so each write
  held only one command. Now the pool is only used while a blocking command
  (BLPOP, BRPOP, BLMOVE, BLMPOP, BZPOPMIN, BZPOPMAX, BZMPOP, BRPOPLPUSH,
  XREAD/XREADGROUP with BLOCK, WAIT, WAITAOF) waits on a connection.
- New `RedisConnection.isBlocked` getter.
- The pool no longer creates and cancels a `Timer` for every command. One
  timer closes idle connections. A connection that still waits for a reply
  is not closed.
- The encoder writes straight into one reusable byte buffer.
- The reply parser reads the socket chunks in place. It no longer copies
  all unread bytes for every chunk, and it reads numbers from the bytes
  without making a `String`. Large replies split over many chunks are now
  read in linear time.
- A null value is now encoded as `$-1\r\n` (the `\r\n` was missing).
- Needs Dart 3.11 or newer (for the latest `test` and `lints`).

## 2.0.0-alpha.1

This is a prerelease. The API can still change before 2.0.0.

Breaking changes:

- Integer replies are now `int`, not `String`. For example `INCR` gives `1`, not `'1'`.
- An error reply from Redis now throws `RedisError`. Before, the error text was returned as a value, or `null`.
- A lost connection now fails the waiting commands with `SocketException`. Before, they could wait forever.
- `set()` now returns the reply (`'OK'`, `null` for NX/XX, or the old value for GET). Before, it threw when the reply was not `OK`.
- `set()` with an option and no value now sends the option (for `'NX'`, `'XX'`, `'GET'`, `'KEEPTTL'`). Before, the option was dropped.
- `multi().exec()` throws `RedisError` (EXECABORT) when Redis rejects a queued command. Errors of single commands are `RedisError` items in the result.
- `publish()` now returns the number of clients that got the message.
- `RedisConnection.isBusy` is now a getter.
- `Redis()` without options no longer shares one global options object.

Fixes:

- New streaming RESP2 parser. It works when a reply is split over many TCP chunks, when one chunk has many replies, with nested arrays, with bulk strings that contain `\r\n`, and with UTF-8 characters split across chunks. Fixes #8 (GEOSEARCH) and #10 (large SMEMBERS).
- `multi()` now runs MULTI, the commands and EXEC on one connection, in one write.
- The connection keeps working after an error reply.
- A `RedisOptions` without `retryStrategy` no longer crashes on reconnect.

New:

- `call()` to send any command.
- `pipeline()` to send many commands in one write.
- `multi()` and `pipeline()` accept any command with `.call()`.
- Typed methods for keys, strings, hashes, lists, sets, sorted sets, server, scripting and pub/sub (`psubscribe`, `unsubscribe`, `punsubscribe`).
- `RedisError` is exported.

## 1.0.3

- Add onBadCertificate field and improve code consistency

## 1.0.2

- Add support for pool connections
- Bug fixed on array result
- Add support for multi commands (pipelining)

## 1.0.1

- Bug fixed on parallel request

## 1.0.0

- Release stable version.

## 1.0.0-beta.0

- Initial version.
