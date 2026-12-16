import 'dart:io';
import 'dart:typed_data';

/// An IPv4 or IPv6 network in CIDR notation (`10.0.0.0/8`, `::1/128`), used
/// by `security.allowed_networks` to restrict which clients may use the relay.
class IpNetwork {
  /// The network address bytes (4 for IPv4, 16 for IPv6), masked to
  /// [prefixLength].
  final Uint8List _network;

  /// Number of leading bits that must match.
  final int prefixLength;

  IpNetwork._(this._network, this.prefixLength);

  /// Parses `address/prefix` or a bare address (a single host).
  ///
  /// Throws [FormatException] on invalid input.
  factory IpNetwork.parse(String cidr) {
    final parts = cidr.trim().split('/');
    if (parts.length > 2) throw FormatException('invalid CIDR', cidr);
    final address = InternetAddress.tryParse(parts[0]);
    if (address == null) throw FormatException('invalid IP address', cidr);
    final bytes = address.rawAddress;
    final maxBits = bytes.length * 8;
    final prefix = parts.length == 2 ? int.tryParse(parts[1]) : maxBits;
    if (prefix == null || prefix < 0 || prefix > maxBits) {
      throw FormatException('invalid prefix length', cidr);
    }
    return IpNetwork._(_mask(bytes, prefix), prefix);
  }

  /// Whether [address] belongs to this network. An IPv4-mapped IPv6 address
  /// (`::ffff:10.1.2.3`, which dual-stack servers report) is compared as the
  /// IPv4 address it carries.
  bool contains(InternetAddress address) {
    var bytes = address.rawAddress;
    if (bytes.length == 16 && _network.length == 4 && _isV4Mapped(bytes)) {
      bytes = Uint8List.sublistView(bytes, 12);
    }
    if (bytes.length != _network.length) return false;
    final masked = _mask(bytes, prefixLength);
    for (var i = 0; i < masked.length; i++) {
      if (masked[i] != _network[i]) return false;
    }
    return true;
  }

  static bool _isV4Mapped(Uint8List bytes) {
    for (var i = 0; i < 10; i++) {
      if (bytes[i] != 0) return false;
    }
    return bytes[10] == 0xff && bytes[11] == 0xff;
  }

  static Uint8List _mask(Uint8List bytes, int prefix) {
    final out = Uint8List.fromList(bytes);
    for (var i = 0; i < out.length; i++) {
      final bitsInByte = (prefix - i * 8).clamp(0, 8);
      out[i] &= (0xff << (8 - bitsInByte)) & 0xff;
    }
    return out;
  }

  @override
  String toString() {
    final address = InternetAddress.fromRawAddress(_network);
    return '${address.address}/$prefixLength';
  }
}
