import 'package:pub_relay/src/config/config_fields.dart';
import 'package:pub_relay/src/config/config_keys.dart';
import 'package:test/test.dart';

/// Every key a group's fields write, dotted from the group's map.
Set<String> covered(FieldGroup group) => {
  for (final f in group.fields) ...f.covers,
};

/// [keys] of a nested map, dotted under [prefix].
Set<String> under(String prefix, Set<String> keys) => {
  for (final k in keys) '$prefix.$k',
};

void main() {
  // The table must cover exactly the keys the loader accepts, so a key added
  // to the loader cannot be forgotten by the editor (and the editor never
  // writes a key the loader would reject).
  group('the field table covers every configuration key', () {
    test('sections', () {
      expect(covered(ConfigFields.server), ConfigKeys.server);
      expect(covered(ConfigFields.cache), ConfigKeys.cache);
      expect(covered(ConfigFields.logging), ConfigKeys.logging);
      expect(covered(ConfigFields.security), ConfigKeys.security);
      expect(
        covered(ConfigFields.auth),
        ConfigKeys.auth.difference({'tokens'}),
      );
      expect(covered(ConfigFields.clientToken), ConfigKeys.clientToken);
      expect(covered(ConfigFields.root), {'default_upstream'});
      // The other top-level keys are sections or lists edited on screens.
      expect(ConfigKeys.root, {
        'server',
        'cache',
        'logging',
        'security',
        'auth',
        'upstreams',
        'default_upstream',
        'routes',
        'git',
      });
      expect(ConfigKeys.git, {'sources'});
    });

    test('hosted upstreams', () {
      expect(covered(ConfigFields.upstream), {
        ...ConfigKeys.upstream.difference({
          'auth',
          'cache',
          'timeouts',
          'retry',
        }),
        ...under('auth', ConfigKeys.upstreamAuth),
        ...under('cache', ConfigKeys.cachePolicy),
        ...under('timeouts', ConfigKeys.timeouts),
        ...under('retry', ConfigKeys.retry),
      });
    });

    test('git views and their packages', () {
      expect(covered(ConfigFields.gitView), {
        ...ConfigKeys.gitView.difference({'git'}),
        ...under(
          'git',
          ConfigKeys.gitViewGit.difference({'packages', 'convention'}),
        ),
        ...under('git.convention', ConfigKeys.gitConvention),
      });
      expect(covered(ConfigFields.gitPackage), {
        'name',
        ...ConfigKeys.gitPackage,
      });
    });

    test('routes and git sources', () {
      expect(covered(ConfigFields.route), ConfigKeys.route);
      expect(covered(ConfigFields.gitSource), {
        ...ConfigKeys.gitSource.difference({'auth'}),
        ...under('auth', ConfigKeys.gitSourceAuth),
      });
    });
  });

  group('ConfigField', () {
    test('paths and display', () {
      final mode = ConfigFields.upstream.field('auth.mode');
      expect(mode.pathUnder(['upstreams', 1]), [
        'upstreams',
        1,
        'auth',
        'mode',
      ]);
      final secret = ConfigFields.clientToken.field('');
      expect(secret.pathUnder(['auth', 'tokens', 0]), ['auth', 'tokens', 0]);
      expect(mode.display(null), '');
      expect(mode.display(['a', 'b']), 'a, b');
      expect(mode.display(8080), '8080');
    });

    test('parse checks each kind and maps blank to unset', () {
      ({Object? value, String? error}) parse(
        FieldGroup g,
        String key,
        String t,
      ) => g.field(key).parse(t);

      expect(parse(ConfigFields.server, 'port', ' 8888 ').value, 8888);
      expect(parse(ConfigFields.server, 'port', 'x').error, contains('whole'));
      expect(parse(ConfigFields.server, 'port', '').value, isNull);
      expect(parse(ConfigFields.server, 'port', '').error, isNull);
      expect(
        parse(ConfigFields.server, 'trust_proxy_headers', 'yes').value,
        isTrue,
      );
      expect(
        parse(ConfigFields.server, 'trust_proxy_headers', 'off').value,
        isFalse,
      );
      expect(
        parse(ConfigFields.server, 'trust_proxy_headers', 'maybe').error,
        isNotNull,
      );
      expect(parse(ConfigFields.cache, 'metadata_ttl', '2m').value, '2m');
      expect(parse(ConfigFields.cache, 'metadata_ttl', '2 x').error, isNotNull);
      expect(
        parse(ConfigFields.server, 'max_request_body', '1MiB').value,
        '1MiB',
      );
      expect(
        parse(ConfigFields.server, 'max_request_body', 'big').error,
        isNotNull,
      );
      expect(parse(ConfigFields.logging, 'level', 'debug').value, 'debug');
      expect(parse(ConfigFields.logging, 'level', 'loud').error, isNotNull);
      expect(parse(ConfigFields.security, 'allowed_networks', 'a, ,b').value, [
        'a',
        'b',
      ]);
      expect(
        parse(ConfigFields.security, 'allowed_networks', ' , ').value,
        isNull,
      );
      expect(
        parse(ConfigFields.upstream, 'id', '').error,
        contains('required'),
      );
      expect(parse(ConfigFields.upstream, 'id', ' x ').value, 'x');
    });
  });
}
