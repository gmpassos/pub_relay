/// A `dart_service_manager` wired to an in-memory platform driver and a
/// registry in a temporary directory, so the `service` and `update` commands
/// can be tested without installing anything on the machine.
library;

import 'package:dart_service_manager/dart_service_manager.dart' as svc;
import 'package:path/path.dart' as p;

/// A platform driver that records what it is asked to do and keeps each
/// installed service's status in memory.
class FakeServiceDriver implements svc.PlatformServiceDriver {
  /// The calls made, as `<action> <service name>`.
  final List<String> calls = [];

  /// The installed services by qualified name, with their status.
  final Map<String, svc.ServiceStatus> statuses = {};

  /// The last descriptor installed, by qualified name.
  final Map<String, svc.ServiceDescriptor> installed = {};

  /// The platform reported (`linux` makes `service info` name the journal).
  String platformName = 'fake';

  /// When set, [install] and [start] throw it, as a failing OS would.
  Object? failure;

  @override
  String get platform => platformName;

  @override
  bool get supportsPauseResume => false;

  @override
  bool get supportsEnvironmentFile => false;

  @override
  String render(svc.ServiceDescriptor service) => [
    '[fake ${service.qualifiedName} ${service.scope.name}]',
    'exec: ${[service.executablePath, ...service.arguments].join(' ')}',
    for (final MapEntry(:key, :value) in service.environment.entries)
      'env: $key=$value',
  ].join('\n');

  void _record(String action, svc.ServiceDescriptor service) =>
      calls.add('$action ${service.serviceName}');

  @override
  Future<void> install(svc.ServiceDescriptor service) async {
    if (failure case final Object error) throw error;
    _record('install', service);
    installed[service.qualifiedName] = service;
    statuses[service.qualifiedName] = svc.ServiceStatus.stopped;
  }

  @override
  Future<void> uninstall(svc.ServiceDescriptor service) async {
    _record('uninstall', service);
    installed.remove(service.qualifiedName);
    statuses.remove(service.qualifiedName);
  }

  @override
  Future<void> start(svc.ServiceDescriptor service) async {
    if (failure case final Object error) throw error;
    _record('start', service);
    statuses[service.qualifiedName] = svc.ServiceStatus.running;
  }

  @override
  Future<void> stop(svc.ServiceDescriptor service) async {
    _record('stop', service);
    statuses[service.qualifiedName] = svc.ServiceStatus.stopped;
  }

  @override
  Future<void> restart(svc.ServiceDescriptor service) async {
    _record('restart', service);
    statuses[service.qualifiedName] = svc.ServiceStatus.running;
  }

  @override
  Future<void> pause(svc.ServiceDescriptor service) =>
      throw const svc.PlatformNotSupportedException('no pause');

  @override
  Future<void> resume(svc.ServiceDescriptor service) =>
      throw const svc.PlatformNotSupportedException('no resume');

  @override
  Future<svc.ServiceStatus> status(svc.ServiceDescriptor service) async =>
      statuses[service.qualifiedName] ?? svc.ServiceStatus.unknown;
}

/// A privilege checker that reports a fixed answer.
class FakePrivilegeChecker implements svc.PrivilegeChecker {
  final bool elevated;

  const FakePrivilegeChecker({this.elevated = false});

  @override
  Future<bool> isElevated() async => elevated;
}

/// Builds a [svc.DartServiceManager] around [driver], with its registry
/// under [directory].
svc.DartServiceManager fakeServiceManager(
  FakeServiceDriver driver,
  String directory,
) => svc.DartServiceManager(
  resolver: svc.PackageResolver(),
  manifestLoader: const svc.ManifestLoader(),
  compiler: svc.ServiceCompiler(
    outputDirectory: p.join(directory, 'bin'),
    processRunner: const svc.SystemProcessRunner(),
  ),
  registry: svc.JsonServiceRegistry(p.join(directory, 'registry.json')),
  driver: driver,
  privilegeChecker: const FakePrivilegeChecker(),
);
