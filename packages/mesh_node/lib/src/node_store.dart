import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mesh_protocol/mesh_protocol.dart';

/// Schema version written into every persisted [NodeState]. Bump when the
/// layout changes and migrate the previous released version.
const int nodeStateSchemaVersion = 2;

/// Thrown when a persisted [NodeState] declares a version this build cannot
/// read. Never treat this as an empty first-run state: the file may contain a
/// newer build's contacts, channels, and messages.
class NodeStateVersionException implements Exception {
  const NodeStateVersionException(this.version);

  final Object? version;

  String get message => 'unsupported node state version $version '
      '(this build supports up to $nodeStateSchemaVersion)';

  @override
  String toString() => message;
}

/// Thrown when a candidate state would exceed the deterministic virtual quota.
///
/// This is distinct from a physical filesystem failure, which propagates as a
/// [FileSystemException] and maps to FILE_IO_ERROR rather than TABLE_FULL.
class NodeStorageQuotaError implements Exception {
  const NodeStorageQuotaError(this.bytes, this.maxBytes);

  final int bytes;
  final int maxBytes;

  @override
  String toString() =>
      'NodeStorageQuotaError($bytes bytes > $maxBytes byte quota)';
}

/// A serialisable snapshot of the node state that survives restarts:
/// preferences, contacts, channels, the offline message queue, advert-path
/// cache, and custom sensor settings.
///
/// The identity is intentionally *not* part of this snapshot; it is owned and
/// stored separately (see the app's secure identity store). Construction deep
/// copies every nested object so an in-flight save cannot observe later
/// mutations.
class NodeState {
  NodeState({
    required NodePrefs prefs,
    List<Contact>? contacts,
    Map<int, Channel>? channels,
    List<QueuedMessage>? queue,
    Map<String, AdvertPath>? advertPaths,
    Map<String, String>? customSettings,
    this.lastOutboundTimestamp = 0,
  })  : prefs = NodePrefs()..copyFrom(prefs),
        contacts = [
          for (final c in contacts ?? const <Contact>[]) c.clone(),
        ],
        channels = {
          for (final e in (channels ?? const <int, Channel>{}).entries)
            e.key: Channel(
              name: e.value.name,
              secret: Uint8List.fromList(e.value.secret),
            ),
        },
        queue = [
          for (final m in queue ?? const <QueuedMessage>[]) m.clone(),
        ],
        advertPaths = {
          for (final e in (advertPaths ?? const <String, AdvertPath>{}).entries)
            e.key: e.value.clone(),
        },
        customSettings =
            Map<String, String>.of(customSettings ?? const <String, String>{});

  final NodePrefs prefs;
  final List<Contact> contacts;
  final Map<int, Channel> channels;
  final List<QueuedMessage> queue;

  /// Keyed by the hex-encoded public-key prefix.
  final Map<String, AdvertPath> advertPaths;

  /// Provider-backed virtual sensor settings (not an arbitrary dictionary).
  final Map<String, String> customSettings;

  /// Highest outbound protocol timestamp this identity has emitted.
  ///
  /// Peers use this timestamp for replay protection, so it must keep increasing
  /// even when the virtual wall clock is set back or restarts from host time.
  final int lastOutboundTimestamp;

  /// UTF-8 byte length of the compact canonical serialization. This is the
  /// deterministic virtual storage usage, independent of file formatting.
  int get storageBytes => utf8.encode(jsonEncode(toJson())).length;

  NodeState copy() => NodeState(
        prefs: prefs,
        contacts: contacts,
        channels: channels,
        queue: queue,
        advertPaths: advertPaths,
        customSettings: customSettings,
        lastOutboundTimestamp: lastOutboundTimestamp,
      );

  /// Copy with one or more groups replaced. Every group is deep-copied by the
  /// [NodeState] constructor, so the result is safe to persist.
  NodeState copyWith({
    NodePrefs? prefs,
    List<Contact>? contacts,
    Map<int, Channel>? channels,
    List<QueuedMessage>? queue,
    Map<String, AdvertPath>? advertPaths,
    Map<String, String>? customSettings,
    int? lastOutboundTimestamp,
  }) =>
      NodeState(
        prefs: prefs ?? this.prefs,
        contacts: contacts ?? this.contacts,
        channels: channels ?? this.channels,
        queue: queue ?? this.queue,
        advertPaths: advertPaths ?? this.advertPaths,
        customSettings: customSettings ?? this.customSettings,
        lastOutboundTimestamp:
            lastOutboundTimestamp ?? this.lastOutboundTimestamp,
      );

  factory NodeState.fromJson(Map<String, Object?> json) {
    final rawVersion = json['version'];
    // Versionless state predates the explicit version field and is read as v1.
    // v1 files may omit autoadd_max_hops, timezone_offset_hours, and
    // custom_settings; _prefsFromJson and the collection readers default them.
    final version = rawVersion == null
        ? 1
        : rawVersion is int
            ? rawVersion
            : null;
    if (version == null || version < 1 || version > nodeStateSchemaVersion) {
      throw NodeStateVersionException(rawVersion);
    }

    final contacts = <Contact>[];
    for (final raw in _listOf(json['contacts'])) {
      final contact = _contactFromJson(_asMap(raw));
      if (contact != null) contacts.add(contact);
    }

    final channels = <int, Channel>{};
    for (final raw in _listOf(json['channels'])) {
      final map = _asMap(raw);
      channels[_int(map['index'])] = _channelFromJson(map);
    }

    final queue = <QueuedMessage>[];
    for (final raw in _listOf(json['queue'])) {
      queue.add(_queuedMessageFromJson(_asMap(raw)));
    }

    final advertPaths = <String, AdvertPath>{};
    for (final raw in _listOf(json['advert_paths'])) {
      final map = _asMap(raw);
      final key = map['key'] as String?;
      if (key == null || key.isEmpty) continue;
      advertPaths[key] = _advertPathFromJson(map);
    }

    final customSettings = <String, String>{};
    final rawSettings = _asMap(json['custom_settings']);
    for (final e in rawSettings.entries) {
      if (e.value is String) customSettings[e.key] = e.value as String;
    }

    return NodeState(
      prefs: _prefsFromJson(_asMap(json['prefs'])),
      contacts: contacts,
      channels: channels,
      queue: queue,
      advertPaths: advertPaths,
      customSettings: customSettings,
      lastOutboundTimestamp: _int(json['last_outbound_timestamp']),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'version': nodeStateSchemaVersion,
        'prefs': _prefsToJson(prefs),
        'contacts': contacts.map(_contactToJson).toList(),
        'channels': channels.entries
            .map((e) =>
                <String, Object?>{'index': e.key, ..._channelToJson(e.value)})
            .toList(),
        'queue': queue.map(_queuedMessageToJson).toList(),
        'advert_paths': advertPaths.entries
            .map((e) =>
                <String, Object?>{'key': e.key, ..._advertPathToJson(e.value)})
            .toList(),
        'custom_settings': customSettings,
        'last_outbound_timestamp': lastOutboundTimestamp,
      };
}

/// Persistence backend for the node state.
abstract class NodeStore {
  /// Load the last saved state, or `null` if nothing has been persisted yet.
  Future<NodeState?> load();

  /// Persist [state], replacing any previously saved snapshot.
  ///
  /// Failures are observable through the returned future. A failed save must
  /// not poison later saves: implementations recover their internal queue.
  Future<void> save(NodeState state);

  /// Wait for all queued writes to settle. Errors were already reported by the
  /// corresponding [save] future and are not rethrown here.
  Future<void> flush();
}

/// In-memory [NodeStore]. Useful as a default and for tests.
class InMemoryNodeStore implements NodeStore {
  InMemoryNodeStore({this.maxBytes = virtualStorageQuotaBytes});

  final int maxBytes;
  NodeState? _state;
  int _lastBytes = 0;

  @override
  Future<NodeState?> load() async {
    _lastBytes = _state?.storageBytes ?? 0;
    return _state?.copy();
  }

  @override
  Future<void> save(NodeState state) async {
    final bytes = state.storageBytes;
    _checkVirtualQuota(bytes, _lastBytes, maxBytes);
    _state = state.copy();
    _lastBytes = bytes;
  }

  @override
  Future<void> flush() async {}
}

/// JSON-file [NodeStore]. Writes atomically (temp file + rename) and serialises
/// concurrent saves so a later mutation can never be clobbered by an earlier
/// in-flight write.
class JsonNodeStore implements NodeStore {
  JsonNodeStore({
    required this.file,
    this.pretty = false,
    this.maxBytes = virtualStorageQuotaBytes,
  });

  final File file;
  final bool pretty;
  final int maxBytes;
  Future<void> _tail = Future<void>.value();
  int _lastBytes = 0;

  @override
  Future<NodeState?> load() async {
    try {
      if (!await file.exists()) return null;
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final state = NodeState.fromJson(decoded.cast<String, Object?>());
      _lastBytes = state.storageBytes;
      return state;
    } on NodeStateVersionException {
      // A future schema is not corruption: surface it so the owner can keep
      // the file and the user can recover with a newer build.
      rethrow;
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<void> save(NodeState state) {
    final json = state.toJson();
    final canonical = jsonEncode(json);
    final bytes = utf8.encode(canonical).length;
    _checkVirtualQuota(bytes, _lastBytes, maxBytes);
    final encoded =
        pretty ? const JsonEncoder.withIndent('  ').convert(json) : canonical;

    final write = _tail.then(
      (_) => _write(encoded),
      onError: (Object _) => _write(encoded),
    );
    // Keep the queue alive after a failed write so later saves still execute.
    _tail = write.then((_) {}, onError: (Object _) {});
    return write.then((_) {
      _lastBytes = bytes;
    });
  }

  @override
  Future<void> flush() => _tail;

  Future<void> _write(String encoded) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(encoded, flush: true);
    await tmp.rename(file.path);
  }
}

void _checkVirtualQuota(int bytes, int lastBytes, int maxBytes) {
  // A shrinking mutation is allowed even when legacy state is over quota.
  if (bytes > maxBytes && bytes > lastBytes) {
    throw NodeStorageQuotaError(bytes, maxBytes);
  }
}

// ---------------------------------------------------------------------------
// JSON helpers
// ---------------------------------------------------------------------------

Iterable<Object?> _listOf(Object? value) =>
    value is List ? value : const <Object?>[];

Map<String, Object?> _asMap(Object? value) =>
    value is Map ? value.cast<String, Object?>() : <String, Object?>{};

int _int(Object? value, [int fallback = 0]) =>
    value is num ? value.toInt() : fallback;

double _double(Object? value, [double fallback = 0.0]) =>
    value is num ? value.toDouble() : fallback;

String _str(Object? value, [String fallback = '']) =>
    value is String ? value : fallback;

Uint8List _bytes(Object? value) {
  if (value is String && value.isNotEmpty) return hexToBytes(value);
  return Uint8List(0);
}

Map<String, Object?> _prefsToJson(NodePrefs p) => <String, Object?>{
      'node_name': p.nodeName,
      'adv_type': p.advType,
      'tx_power_dbm': p.txPowerDbm,
      'max_tx_power': p.maxTxPower,
      'frequency_hz': p.frequencyHz,
      'bandwidth_hz': p.bandwidthHz,
      'spreading_factor': p.spreadingFactor,
      'coding_rate': p.codingRate,
      'latitude': p.latitude,
      'longitude': p.longitude,
      'advert_loc_policy': p.advertLocPolicy,
      'multi_acks': p.multiAcks,
      'telemetry_mode_base': p.telemetryModeBase,
      'telemetry_mode_location': p.telemetryModeLocation,
      'telemetry_mode_environment': p.telemetryModeEnvironment,
      'manual_add_contacts': p.manualAddContacts,
      'autoadd_config': p.autoaddConfig,
      'autoadd_max_hops': p.autoaddMaxHops,
      'timezone_offset_hours': p.timezoneOffsetHours,
      'path_hash_mode': p.pathHashMode,
      'rx_delay_base_ms': p.rxDelayBaseMs,
      'airtime_factor_ms': p.airtimeFactorMs,
      'default_scope_name': p.defaultScopeName,
      'default_scope_key':
          p.defaultScopeKey == null ? null : bytesToHex(p.defaultScopeKey!),
    };

NodePrefs _prefsFromJson(Map<String, Object?> j) {
  final defaults = NodePrefs();
  return NodePrefs(
    nodeName: _str(j['node_name'], defaults.nodeName),
    advType: _int(j['adv_type'], defaults.advType),
    txPowerDbm: _int(j['tx_power_dbm'], defaults.txPowerDbm),
    maxTxPower: _int(j['max_tx_power'], defaults.maxTxPower),
    frequencyHz: _int(j['frequency_hz'], defaults.frequencyHz),
    bandwidthHz: _int(j['bandwidth_hz'], defaults.bandwidthHz),
    spreadingFactor: _int(j['spreading_factor'], defaults.spreadingFactor),
    codingRate: _int(j['coding_rate'], defaults.codingRate),
    latitude: _double(j['latitude']),
    longitude: _double(j['longitude']),
    advertLocPolicy: _int(j['advert_loc_policy'], defaults.advertLocPolicy),
    multiAcks: _int(j['multi_acks'], defaults.multiAcks),
    telemetryModeBase:
        _int(j['telemetry_mode_base'], defaults.telemetryModeBase),
    telemetryModeLocation:
        _int(j['telemetry_mode_location'], defaults.telemetryModeLocation),
    telemetryModeEnvironment: _int(
        j['telemetry_mode_environment'], defaults.telemetryModeEnvironment),
    manualAddContacts:
        _int(j['manual_add_contacts'], defaults.manualAddContacts),
    autoaddConfig: _int(j['autoadd_config'], defaults.autoaddConfig),
    autoaddMaxHops: _int(j['autoadd_max_hops'], defaults.autoaddMaxHops),
    timezoneOffsetHours:
        _int(j['timezone_offset_hours'], defaults.timezoneOffsetHours),
    pathHashMode: _int(j['path_hash_mode'], defaults.pathHashMode),
    rxDelayBaseMs: _int(j['rx_delay_base_ms'], defaults.rxDelayBaseMs),
    airtimeFactorMs: _int(j['airtime_factor_ms'], defaults.airtimeFactorMs),
    defaultScopeName: _str(j['default_scope_name'], defaults.defaultScopeName),
    defaultScopeKey:
        j['default_scope_key'] == null ? null : _bytes(j['default_scope_key']),
  );
}

Map<String, Object?> _contactToJson(Contact c) => <String, Object?>{
      'public_key': bytesToHex(c.publicKey),
      'name': c.name,
      'adv_type': c.advType,
      'flags': c.flags,
      'out_path_len': c.outPathLen,
      'out_path': bytesToHex(c.outPath),
      'last_advert_timestamp': c.lastAdvertTimestamp,
      'lastmod': c.lastmod,
      'gps_lat': c.gpsLat,
      'gps_lon': c.gpsLon,
      'sync_since': c.syncSince,
      'raw_advert': c.rawAdvert == null ? null : bytesToHex(c.rawAdvert!),
    };

Contact? _contactFromJson(Map<String, Object?> j) {
  final publicKey = _bytes(j['public_key']);
  if (publicKey.length != pubKeySize) return null;
  return Contact(
    publicKey: publicKey,
    name: _str(j['name']),
    advType: _int(j['adv_type']),
    flags: _int(j['flags']),
    outPathLen: _int(j['out_path_len'], -1),
    outPath: _bytes(j['out_path']),
    lastAdvertTimestamp: _int(j['last_advert_timestamp']),
    lastmod: _int(j['lastmod']),
    gpsLat: _double(j['gps_lat']),
    gpsLon: _double(j['gps_lon']),
    syncSince: _int(j['sync_since']),
    rawAdvert: j['raw_advert'] == null ? null : _bytes(j['raw_advert']),
  );
}

Map<String, Object?> _channelToJson(Channel c) => <String, Object?>{
      'name': c.name,
      'secret': bytesToHex(c.secret),
    };

Channel _channelFromJson(Map<String, Object?> j) => Channel(
      name: _str(j['name']),
      secret: _bytes(j['secret']),
    );

Map<String, Object?> _queuedMessageToJson(QueuedMessage m) => <String, Object?>{
      'sender_key': bytesToHex(m.senderKey),
      'txt_type': m.txtType,
      'timestamp': m.timestamp,
      'text': m.text,
      'is_channel': m.isChannel,
      'channel_idx': m.channelIdx,
      'path_len': m.pathLen,
      'snr': m.snr,
      'rssi': m.rssi,
      if (m.senderPrefix != null) 'sender_prefix': bytesToHex(m.senderPrefix!),
      if (m.isChannelData) 'is_channel_data': true,
      'channel_data_type': m.channelDataType,
      if (m.channelDataPayload != null)
        'channel_data_payload': bytesToHex(m.channelDataPayload!),
    };

QueuedMessage _queuedMessageFromJson(Map<String, Object?> j) => QueuedMessage(
      senderKey: _bytes(j['sender_key']),
      txtType: _int(j['txt_type']),
      timestamp: _int(j['timestamp']),
      text: _str(j['text']),
      isChannel: j['is_channel'] == true,
      channelIdx: _int(j['channel_idx']),
      pathLen: _int(j['path_len']),
      snr: _double(j['snr']),
      rssi: _int(j['rssi']),
      senderPrefix:
          j['sender_prefix'] == null ? null : _bytes(j['sender_prefix']),
      isChannelData:
          j['is_channel_data'] == true || _int(j['channel_data_type']) != 0,
      channelDataType: _int(j['channel_data_type']),
      channelDataPayload: j['channel_data_payload'] == null
          ? null
          : _bytes(j['channel_data_payload']),
    );

Map<String, Object?> _advertPathToJson(AdvertPath p) => <String, Object?>{
      'prefix': bytesToHex(p.publicKeyPrefix),
      'name': p.name,
      'path_len': p.pathLen,
      'path': bytesToHex(p.path),
      'recv_timestamp': p.recvTimestamp,
    };

AdvertPath _advertPathFromJson(Map<String, Object?> j) => AdvertPath(
      publicKeyPrefix: _bytes(j['prefix']),
      name: _str(j['name']),
      pathLen: _int(j['path_len']),
      path: _bytes(j['path']),
      recvTimestamp: _int(j['recv_timestamp']),
    );
