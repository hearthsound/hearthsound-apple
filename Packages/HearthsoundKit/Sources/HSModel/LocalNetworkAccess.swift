// SPDX-License-Identifier: MPL-2.0
// LocalNetworkAccess: how local network privacy affected one connection attempt.
import Foundation

/// How local network privacy affected one connection attempt.
///
/// `notBlocked` means local network privacy did not stop the connection.
/// `granted` means it did stop it and the listener then allowed it.
/// `denied` means it stopped it and access is off.
public enum LocalNetworkAccess: Sendable, Equatable {
    /// Local network privacy did not stop the connection.
    case notBlocked
    /// Local network privacy stopped the connection, and access is now allowed.
    case granted
    /// Local network privacy stopped the connection, and access is off.
    case denied
}
