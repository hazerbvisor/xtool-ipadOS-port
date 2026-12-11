#if os(iOS)
import SwiftUI

// SwiftUI in newer SDKs also provides a State macro whose plugin only runs on
// Apple hosts. Use the actual State property-wrapper type on every build host.
typealias XToolState<Value> = SwiftUI.State<Value>
#endif
