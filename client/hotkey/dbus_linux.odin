#+build linux
#+private
package hotkey

// The portal backend's libdbus-1 binding lives in client/dbusload (loaded at runtime, shared
// with client/screencast's ScreenCast portal); these names keep this package's code and its
// mock portal test unchanged.

import "../dbusload"

DBUS_LIBRARY :: dbusload.DBUS_LIBRARY
DBUS_MESSAGE_TYPE_METHOD_CALL :: dbusload.DBUS_MESSAGE_TYPE_METHOD_CALL
DBUS_MESSAGE_TYPE_SIGNAL :: dbusload.DBUS_MESSAGE_TYPE_SIGNAL
DBUS_NAME_FLAG_DO_NOT_QUEUE :: dbusload.DBUS_NAME_FLAG_DO_NOT_QUEUE
DBUS_TIMEOUT_DEFAULT :: dbusload.DBUS_TIMEOUT_DEFAULT
DBusConnection :: dbusload.DBusConnection
DBusMessage :: dbusload.DBusMessage
DBusError :: dbusload.DBusError
DBusMessageIter :: dbusload.DBusMessageIter
DBusType :: dbusload.DBusType
DBusSymbols :: dbusload.DBusSymbols
DBusWriter :: dbusload.DBusWriter
DBusClient :: dbusload.DBusClient
DBusClient_open :: dbusload.DBusClient_open
DBusClient_call :: dbusload.DBusClient_call
DBusClient_addMatch :: dbusload.DBusClient_addMatch
DBusClient_send :: dbusload.DBusClient_send
DBusClient_next :: dbusload.DBusClient_next
DBusClient_queued :: dbusload.DBusClient_queued
DBusClient_close :: dbusload.DBusClient_close
dbusLoad :: dbusload.dbusLoad
dbusUnload :: dbusload.dbusUnload
dbusWriter :: dbusload.dbusWriter
DBusWriter_top :: dbusload.DBusWriter_top
DBusWriter_string :: dbusload.DBusWriter_string
DBusWriter_u32 :: dbusload.DBusWriter_u32
DBusWriter_u64 :: dbusload.DBusWriter_u64
DBusWriter_open :: dbusload.DBusWriter_open
DBusWriter_close :: dbusload.DBusWriter_close
DBusWriter_entryString :: dbusload.DBusWriter_entryString
dbusReadString :: dbusload.dbusReadString
dbusReadU32 :: dbusload.dbusReadU32
dbusFindEntry :: dbusload.dbusFindEntry
dbusMessageIs :: dbusload.dbusMessageIs
