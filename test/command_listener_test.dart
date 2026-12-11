import 'package:ioredis/ioredis.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  tearDown(() => RedisConnection.commandListener = null);

  test('commandListener gets each command and its time', () async {
    List<String> seen = <String>[];
    RedisConnection.commandListener = (List<Object> c, Duration d) {
      seen.add('${c.join(' ')} ${d >= Duration.zero}');
    };
    String prefix = uniquePrefix('listener');
    Redis redis = Redis(testOptions(keyPrefix: prefix));
    await redis.set('a', '1');
    expect(await redis.get('a'), '1');
    expect(seen, contains('SET $prefix:a 1 true'));
    expect(seen, contains('GET $prefix:a true'));
    RedisConnection.commandListener = (List<Object> c, Duration d) =>
        throw StateError('x');
    expect(await redis.get('a'), '1');
    await redis.disconnect();
  });
}
