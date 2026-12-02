// App compatibility names; the ADB transport lives in the DeviceControl module.
#if os(macOS)
import DeviceControl

typealias ADB = DeviceControl.ADB
typealias ADBDevice = DeviceControl.ADBDevice
typealias ADBError = DeviceControl.ADBError
#endif
